import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/shared_file_link.dart';
import 'package:arweave/utils.dart' show encodeBytesToBase64;

/// What a file page's share page is told about its file: the version it was
/// published with, pinned, as a v2 share link would tell it.
///
/// A private file's name, size and type are not in [config] and are not here
/// either; the share page shows a plain title until the key in the page's
/// link decrypts the file's metadata (`SharedFileLinkPayload.name`).
SharedFileLinkPayload filePagePayload(PublicationConfig config) {
  final file = config.file!;
  return SharedFileLinkPayload(
    dataTxId: file.dataTxId,
    metadataTxId: file.metadataTxId,
    ownerAddress: config.owner,
    name: file.name,
    size: file.size,
    contentType: file.contentType,
    cipher: file.cipher,
    cipherIv: file.cipherIv,
    isPinned: true,
  );
}

/// A file page's `file` block in `publication.json`: the version it shows.
///
/// A private file's ([cipher] set) name, size and type stay out: they are in
/// its encrypted metadata, which the key in the page's link opens. Its data
/// cipher and IV are not secret; they are on the data transaction's tags.
///
/// Nor is whether the file is stored gzipped: `dataContentEncoding` is in the
/// same encrypted metadata, and the share page decodes by it.
Map<String, Object> buildFilePageBlock({
  required FileRevision revision,
  ({String cipher, String cipherIv})? cipher,
}) =>
    {
      'dataTxId': revision.dataTxId,
      'metadataTxId': revision.metadataTxId,
      if (cipher == null) ...{
        'name': revision.name,
        'size': revision.size,
        if (revision.dataContentType case final type? when type.isNotEmpty)
          'contentType': type,
      } else ...{
        'cipher': cipher.cipher,
        'cipherIv': cipher.cipherIv,
      },
    };

/// A private file's keys, encoded for a link: [key] opens its details and
/// [dataKey], only when it differs, its contents.
typedef FileLinkKeys = ({String key, String? dataKey});

/// A private file's keys for a link, derived from the drive keys the
/// signed-in owner holds; null when this device does not hold them.
/// [revision] is the revision the page shows, when it may not be the newest
/// (see [FileKeys.linkKeysFor]).
Future<FileLinkKeys?> fileKeyForLink(
  FileKeys fileKeys,
  ProfileState profile, {
  required String driveId,
  required String fileId,
  Future<({String metadataTxId, String dataTxId})?> Function()? revision,
}) async {
  if (profile is! ProfileLoggedIn) return null;
  try {
    final keys = await fileKeys.linkKeysFor(
      driveId: driveId,
      fileId: fileId,
      cipherKey: profile.user.cipherKey,
      revision: revision,
    );
    if (keys == null) return null;
    final dataKey = keys.dataKey;
    return (
      key: encodeBytesToBase64(await keys.key.extractBytes()),
      dataKey: dataKey == null
          ? null
          : encodeBytesToBase64(await dataKey.extractBytes()),
    );
  } catch (e) {
    logger.w('[publication] the file key could not be derived: $e');
    return null;
  }
}

/// [page] with a private file's [key] after it, in the fragment: the app's
/// hash route, which never leaves the browser. [page] itself when there is
/// no key. [dataKey], the contents key when it isn't [key], goes beside it.
String withFileKey(String page, String? key, {String? dataKey}) {
  if (key == null) return page;
  final base = page.endsWith('/') ? page : '$page/';
  final contents =
      dataKey == null ? '' : '&${SharedFileLinkParams.dataKey}=$dataKey';
  return '$base#/?${SharedFileLinkParams.key}=$key$contents';
}

/// Whether [link] carries a file key, as [withFileKey] adds it.
bool linkHasKey(String link) =>
    link.contains('#/?${SharedFileLinkParams.key}=');
