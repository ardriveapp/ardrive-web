import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/drive_state_sqlite/artifact_key_ids.dart'
    show ArtifactRowKeys;
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:arweave/utils.dart' show encodeBytesToBase64;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;

/// Thrown when a write can't be made under the drive's newest key without
/// losing something: a file whose contents are under a key this device
/// doesn't hold.
class DriveWriteKeyException implements Exception {
  const DriveWriteKeyException(this.message);

  final String message;

  @override
  String toString() => 'DriveWriteKeyException: $message';
}

/// The one place a write to a private drive gets its key
/// (docs/ArweaveFS.md, "Drive key versions"; design D5): every write uses
/// the drive's newest key and names it with `Drive-Key-Id`, and an edit of
/// a file whose contents are under an older key carries that key as
/// `dataKey`.
///
/// On a drive whose password never changed this is the drive key every
/// write used before, with no tag and no `dataKey`: byte for byte as
/// before.
class DriveWriteKeys {
  DriveWriteKeys({required DriveDao driveDao, ArDriveCrypto? crypto})
      : _driveDao = driveDao,
        _crypto = crypto ?? ArDriveCrypto();

  final DriveDao _driveDao;
  final ArDriveCrypto _crypto;

  /// The key new writes to [driveId] use, or null when this device holds
  /// none for it (a public drive, or one it can't open).
  Future<DriveWriteKey?> forDrive(
    String driveId, {
    required SecretKey? profileKey,
  }) async {
    final ring =
        await _driveDao.getDriveKeyRing(driveId, profileKey: profileKey);
    if (ring == null) return null;
    return DriveWriteKey._(_driveDao, _crypto, driveId, ring);
  }
}

/// A drive's newest key, ready to write with. See [DriveWriteKeys].
///
/// Also the keys a drive state artifact's rows may name
/// ([ArtifactRowKeys]): the export writes each row's key id and `dataKey`
/// from the ring.
class DriveWriteKey implements ArtifactRowKeys {
  DriveWriteKey._(this._driveDao, this._crypto, this._driveId, this._ring);

  final DriveDao _driveDao;
  final ArDriveCrypto _crypto;
  final String _driveId;
  final DriveKeyRing _ring;

  /// The drive key itself: what a drive or folder entity is encrypted
  /// with, and what the uploader derives a new file's key from.
  SecretKey get key => _ring.current.key;

  /// The `Drive-Key-Id` writes carry: null for the drive's original key, so
  /// a drive that never changed writes no tag.
  String? get keyId =>
      _ring.current.id == originalDriveKeyId ? null : _ring.current.id;

  @override
  bool holds(String keyId) => _ring.byId(keyId) != null;

  @override
  Future<String?> dataKey(String fileId, String keyId) async {
    final version = _ring.byId(keyId);
    if (version == null) return null;
    final fileKey = await _crypto.deriveFileKey(version.key, fileId);
    return encodeBytesToBase64(await fileKey.extractBytes());
  }

  /// Marks a drive or folder [entity] as written under this key and returns
  /// the key to encrypt it with.
  SecretKey forDriveOrFolder(Entity entity) {
    entity.driveKeyId = keyId;
    return key;
  }

  /// Marks a new file's [entity] (an upload) as written under this key and
  /// returns its file key.
  Future<SecretKey> forNewFile(FileEntity entity) async {
    entity
      ..driveKeyId = keyId
      ..dataKey = null
      ..dataDriveKeyId = null;
    return _crypto.deriveFileKey(key, entity.id!);
  }

  /// Prepares an edit of an existing file (rename, move, hide, license and
  /// the like) whose contents stay where they are: marks [entity] as
  /// written under this key, sets its `dataKey` when the contents are under
  /// another key, and returns the key to encrypt its metadata with.
  ///
  /// The contents' key comes from the file's row ([ids], the newest
  /// revision this device synced). Throws [DriveWriteKeyException] when this
  /// device doesn't hold it: writing on would leave the contents unreadable
  /// to anyone who opens the new details.
  Future<SecretKey> forFileEdit(FileEntity entity, {FileKeyIds? ids}) async {
    final fileId = entity.id!;
    ids ??= await _driveDao.fileKeyIds(driveId: _driveId, fileId: fileId);
    if (ids == null) {
      throw const DriveWriteKeyException('the file is not on this device');
    }
    final dataId = ids.dataDriveKeyId ?? ids.driveKeyId ?? originalDriveKeyId;
    if (dataId == FileEntity.dataKeyUnmatched) {
      throw const DriveWriteKeyException('no held key opens the contents');
    }
    entity.driveKeyId = keyId;
    if (dataId == _ring.current.id) {
      entity
        ..dataKey = null
        ..dataDriveKeyId = null;
    } else {
      final dataVersion = _ring.byId(dataId);
      if (dataVersion == null) {
        throw const DriveWriteKeyException('no held key opens the contents');
      }
      final dataKey = await _crypto.deriveFileKey(dataVersion.key, fileId);
      entity
        ..dataKey = encodeBytesToBase64(await dataKey.extractBytes())
        // What a reader records for it, so the rows this write stores say
        // where the contents are.
        ..dataDriveKeyId = dataId;
    }
    return _crypto.deriveFileKey(key, fileId);
  }
}

/// [entry] as a write of [entity] left it: the keys its details and its
/// contents are now under, so readers on this device find them before the
/// next sync.
FileEntry stampFileEntry(FileEntry entry, FileEntity entity) => entry.copyWith(
      driveKeyId: Value(entity.driveKeyId),
      dataDriveKeyId: Value(entity.dataDriveKeyId),
    );

/// [entry] as a write of [entity] left it. See [stampFileEntry].
FolderEntry stampFolderEntry(FolderEntry entry, FolderEntity entity) =>
    entry.copyWith(driveKeyId: Value(entity.driveKeyId));
