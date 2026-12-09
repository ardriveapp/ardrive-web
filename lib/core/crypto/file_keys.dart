import 'dart:typed_data';

import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show EntityTag;
import 'package:ardrive/models/models.dart';
import 'package:ardrive_crypto/ardrive_crypto.dart'
    show Cipher, TransactionDecryptionException;
import 'package:cryptography/cryptography.dart' hide Cipher;

/// Which of its drive's keys [key] was made from, when [FileKeys] gave it
/// from the drive's keys: [originalDriveKeyId] or a `Drive-Key-Id`. Null
/// for a key from anywhere else: a private page's, or a share link's.
String? driveKeyIdOf(SecretKey key) => _driveKeyIds[key];

final _driveKeyIds = Expando<String>('driveKeyId');

/// AES256-CTR data has no authentication tag: a wrong key opens it to
/// garbage, not an error. So the data transaction's `Drive-Key-Id` must name
/// the key about to open it (docs/ArweaveFS.md, "Drive key versions"); no
/// tag names the original key. Throws [DataKeyMismatchException] when it
/// names another.
///
/// AES256-GCM data checks itself. A key not from a drive's keys
/// ([driveKeyIdOf] is null) has nothing to compare.
void checkDataKeyId(
  SecretKey key, {
  required String? cipher,
  required String? dataKeyIdTag,
  String? dataTxId,
}) {
  if (cipher != Cipher.aes256ctr) return;
  final id = driveKeyIdOf(key);
  if (id == null) return;
  // Tags are compared lowercased, as every reader does.
  if ((dataKeyIdTag?.toLowerCase() ?? originalDriveKeyId) != id) {
    throw DataKeyMismatchException(corruptedTransactionId: dataTxId);
  }
}

/// AES256-CTR data whose `Drive-Key-Id` names another key than the one
/// about to open it ([checkDataKeyId]).
class DataKeyMismatchException extends TransactionDecryptionException {
  DataKeyMismatchException({super.corruptedTransactionId});
}

/// The one way the app asks for the key that opens a private file's data
/// (and its thumbnails): preview, download, zip, thumbnails, sharing and
/// file pages all ask here.
///
/// A key comes from one of two places:
///
/// - the file's drive keys, which this device holds for the signed-in
///   profile or, for a visitor, in memory. Once a drive's password has
///   changed it has several (docs/ArweaveFS.md, "Drive key versions"), and
///   each file is opened with the one sync recorded for its data;
/// - a private page (publication.json version 3), which carries its files'
///   keys and never the drive key ([usePageKeys]).
///
/// Writes that encrypt new metadata (upload, rename, move, hide, license,
/// pin) still derive keys themselves: they need the drive key anyway. The
/// guard test `test/core/crypto/file_keys_guard_test.dart` fails if new code
/// derives a file key anywhere else.
class FileKeys {
  FileKeys({
    required DriveDao driveDao,
    Future<Map<String, Map<String, String>>> Function(List<String> txIds)?
        tagsOf,
  })  : _driveDao = driveDao,
        _tagsOf = tagsOf;

  final DriveDao _driveDao;

  /// The tags of up to 100 transactions, by id
  /// (`ArweaveService.getTagsForTransactions`). Null: keys handed out are
  /// not checked against the chain.
  final Future<Map<String, Map<String, String>>> Function(List<String> txIds)?
      _tagsOf;

  /// Before a file key leaves this device, in a link or a page: each
  /// AES256-CTR data transaction's `Drive-Key-Id` must name the key given
  /// for it ([checkDataKeyId]), or whoever gets the key gets garbage.
  /// [keys] is data transaction ID to key.
  ///
  /// Throws [DataKeyMismatchException] for the first that doesn't. One the
  /// gateway doesn't know yet (a new upload), or tags that can't be read,
  /// is not refused: that is no evidence of a wrong key.
  Future<void> checkHandedOut(Map<String, SecretKey> keys) async {
    final tagsOf = _tagsOf;
    if (tagsOf == null) return;
    final ids = [
      for (final e in keys.entries)
        if (driveKeyIdOf(e.value) != null) e.key
    ];
    for (var i = 0; i < ids.length; i += 100) {
      final batch = ids.sublist(i, i + 100 > ids.length ? ids.length : i + 100);
      final Map<String, Map<String, String>> tags;
      try {
        tags = await tagsOf(batch);
      } catch (_) {
        continue;
      }
      for (final txId in batch) {
        final t = tags[txId];
        if (t == null) continue;
        checkDataKeyId(keys[txId]!,
            cipher: t[EntityTag.cipher],
            dataKeyIdTag: t[driveKeyIdTag],
            dataTxId: txId);
      }
    }
  }

  /// [keyFor] for a file whose key is about to be handed out, checked with
  /// [checkHandedOut] against its data now.
  Future<SecretKey?> keyForHandingOut({
    required String driveId,
    required String fileId,
    required SecretKey? cipherKey,
  }) async {
    final key =
        await keyFor(driveId: driveId, fileId: fileId, cipherKey: cipherKey);
    if (key == null) return null;
    final files = await _driveDao.fileById(fileId: fileId).get();
    for (final file in files.where((f) => f.driveId == driveId)) {
      await checkHandedOut({file.dataTxId: key});
    }
    return key;
  }

  /// The keys a private page opened with, by drive. Held in memory only, for
  /// as long as the page is open.
  final _pageKeys = <String, _PageKeyRing>{};

  /// Gives the files of [driveId] the keys a private page carries, File ID to
  /// file key. A page names only the files in its scope: any other file of
  /// the drive has no key here.
  void usePageKeys(String driveId, Map<String, Uint8List> files) {
    _pageKeys[driveId] = _PageKeyRing(Map.unmodifiable(files));
  }

  /// The keys of [driveId]'s files, or null when this device can't open the
  /// drive. [cipherKey] is the signed-in profile's key; a visitor has none,
  /// and their drive key is looked up in memory.
  ///
  /// A private page's keys, when it gave some, come first: a page's visitor
  /// has no drive key.
  ///
  /// Asks for the drive key once; for many files of one drive (a zip), get
  /// the ring once and ask it for each file.
  Future<FileKeyRing?> forDrive(
    String driveId, {
    required SecretKey? cipherKey,
  }) async {
    final page = _pageKeys[driveId];
    if (page != null) return page;
    final ring = await _driveDao.getDriveKeyRing(
      driveId,
      profileKey: cipherKey,
    );
    if (ring == null) return null;
    return _DriveFileKeys(_driveDao, driveId, ring);
  }

  /// The key of one file's data, or null when this device can't open it.
  /// [dataTxId] picks a revision's data; without it, the file's data now.
  Future<SecretKey?> keyFor({
    required String driveId,
    required String fileId,
    required SecretKey? cipherKey,
    String? dataTxId,
  }) async {
    final ring = await forDrive(driveId, cipherKey: cipherKey);
    return ring?.keyFor(fileId, dataTxId: dataTxId);
  }
}

/// The file keys of one drive.
abstract class FileKeyRing {
  /// The key of [fileId]'s data, or null when this ring has none for it.
  /// [dataTxId] picks a revision's data; without it, the file's data now.
  /// Its thumbnails are under the same key.
  Future<SecretKey?> keyFor(String fileId, {String? dataTxId});
}

class _DriveFileKeys implements FileKeyRing {
  _DriveFileKeys(this._driveDao, this._driveId, this._ring);

  final DriveDao _driveDao;
  final String _driveId;
  final DriveKeyRing _ring;

  @override
  Future<SecretKey?> keyFor(String fileId, {String? dataTxId}) async {
    var ids = await _driveDao.fileKeyIds(
      driveId: _driveId,
      fileId: fileId,
      dataTxId: dataTxId,
    );
    if (ids == null && dataTxId != null) {
      ids = await _driveDao.fileKeyIds(driveId: _driveId, fileId: fileId);
      // Data no revision here names, of a file this device has: the file's
      // key may be another data's. With one key there is no other.
      if (ids != null && _ring.hasVersions) return null;
    }
    final DriveKeyVersion? driveKey;
    if (ids == null) {
      // Not synced to this device: the key new writes use, as before key
      // versions.
      driveKey = _ring.current;
    } else {
      // Never the metadata's key for data that names another: that opens
      // the wrong data, or garbage for a large file. A `dataKey` no key on
      // the ring makes (`FileEntity.dataKeyUnmatched`) names none, so gets
      // none.
      driveKey = _ring.byId(ids.dataDriveKeyId ?? ids.driveKeyId);
    }
    if (driveKey == null) return null;
    final key = await _driveDao.getFileKey(fileId, driveKey.key);
    _driveKeyIds[key] = driveKey.id;
    return key;
  }
}

class _PageKeyRing implements FileKeyRing {
  _PageKeyRing(this._files);

  final Map<String, Uint8List> _files;

  @override
  Future<SecretKey?> keyFor(String fileId, {String? dataTxId}) async {
    final key = _files[fileId];
    return key == null ? null : SecretKey(key);
  }
}
