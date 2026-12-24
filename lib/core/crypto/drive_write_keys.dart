import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/drive_state_sqlite/artifact_key_ids.dart'
    show ArtifactRowKeys;
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:arweave/utils.dart' show encodeBytesToBase64;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;

/// Thrown when a write can't be made under the drive's newest key without
/// losing something: a file whose contents are under a key this device
/// doesn't hold.
class DriveWriteKeyException implements Exception {
  const DriveWriteKeyException(
    this.message, {
    this.driveNotAttached = false,
    this.passwordChanged = false,
  });

  final String message;

  /// The drive's password was changed on another device: the key this one
  /// holds is an old one, and the new password is asked for.
  final bool passwordChanged;

  /// The drive isn't on this device (never attached, or detached since),
  /// rather than locked.
  final bool driveNotAttached;

  @override
  String toString() => 'DriveWriteKeyException: $message';
}

/// Whether this device's key for [driveId] is still the drive's newest, asked
/// before a write. See [DriveWriteKeys.keyCheck].
typedef DriveWriteKeyCheck = Future<bool> Function(
  String driveId, {
  required SecretKey? profileKey,
});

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

  /// Asked before every write to a private drive, whoever makes it: the
  /// app's, set at startup ([DriveUnlocker.keyIsCurrentForWrite]). Null where
  /// there is none, as in a test.
  static DriveWriteKeyCheck? keyCheck;

  /// Throws [DriveWriteKeyException] when [driveId]'s password was changed
  /// on another device: anyone who still has the old key could read what is
  /// written under it.
  static Future<void> refuseOldKey(
    String driveId, {
    required SecretKey? profileKey,
  }) async {
    final isCurrent = await keyCheck?.call(driveId, profileKey: profileKey);
    if (isCurrent == false) {
      throw const DriveWriteKeyException(
        'the drive password was changed on another device',
        passwordChanged: true,
      );
    }
  }

  /// The key new writes to [driveId] use, or null for a public drive.
  ///
  /// Asks the network first ([refuseOldKey]) and may lock the drive, so
  /// never call it inside a database transaction: the lock would be rolled
  /// back with the refused write.
  ///
  /// Throws [DriveWriteKeyException] for a drive that isn't attached (a key
  /// kept in memory after a detach has lost its ring, so it would write
  /// untagged), and for a private drive this device holds no key for (a
  /// null key writes in the clear, which only a public drive may). The
  /// drive's row and ring are read at one moment, so a detach can't land
  /// between the two checks.
  Future<DriveWriteKey?> forDrive(
    String driveId, {
    required SecretKey? profileKey,
  }) async {
    await refuseOldKey(driveId, profileKey: profileKey);
    // Read after the check: an Unlock may have landed meanwhile.
    final attached =
        await _driveDao.attachedDriveKeyRing(driveId, profileKey: profileKey);
    if (attached == null) {
      throw const DriveWriteKeyException(
        'the drive is not attached',
        driveNotAttached: true,
      );
    }
    final (:privacy, :ring) = attached;
    if (ring == null) {
      if (privacy == DrivePrivacyTag.public) return null;
      throw const DriveWriteKeyException('no key for this private drive');
    }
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
    final dataVersion =
        dataId == FileEntity.dataKeyUnmatched ? null : _ring.byId(dataId);
    if (dataVersion == null) {
      // A pin too: its contents are public, but its thumbnails are under
      // that key, and another device may hold it.
      throw const DriveWriteKeyException('no held key opens the contents');
    }
    entity.driveKeyId = keyId;
    if (dataId == _ring.current.id) {
      entity
        ..dataKey = null
        ..dataDriveKeyId = null;
    } else {
      final dataKey = await _crypto.deriveFileKey(dataVersion.key, fileId);
      entity
        ..dataKey = encodeBytesToBase64(await dataKey.extractBytes())
        // What a reader records for it, so the rows this write stores say
        // where the contents are.
        ..dataDriveKeyId = dataId;
    }
    return _metadataKeyOf(fileId);
  }

  /// The key a file's details are encrypted with under this drive key.
  Future<SecretKey> _metadataKeyOf(String fileId) =>
      _crypto.deriveFileKey(key, fileId);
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
