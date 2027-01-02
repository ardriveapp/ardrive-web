// TODO: move for the ARFS package
import 'package:arweave/arweave.dart';

class EntityTag {
  static const appName = 'App-Name';
  static const appPlatform = 'App-Platform';
  static const appPlatformVersion = 'App-Platform-Version';
  static const appVersion = 'App-Version';
  static const contentType = 'Content-Type';
  static const unixTime = 'Unix-Time';

  static const arFs = 'ArFS';
  static const entityType = 'Entity-Type';

  static const driveId = 'Drive-Id';
  static const folderId = 'Folder-Id';
  static const parentFolderId = 'Parent-Folder-Id';
  static const fileId = 'File-Id';
  static const snapshotId = 'Snapshot-Id';
  static const driveStateId = 'Drive-State-Id';

  /// The drive key a private entity is encrypted with, when it is not the
  /// drive's original (docs/ArweaveFS.md, "Drive key versions").
  static const driveKeyId = 'Drive-Key-Id';
  static const publicationId = 'Publication-Id';
  static const publicationScope = 'Publication-Scope';

  /// The file a file page shows. Never `File-Id`: file lookups match that tag
  /// alone, and would find the page in place of the file.
  static const publicationFileId = 'Publication-File-Id';
  static const publicationVersion = 'Publication-Version';

  /// `app` on a private app's Publication, and on no other. Optional: no
  /// reader depends on it.
  static const publicationKind = 'Publication-Kind';

  static const drivePrivacy = 'Drive-Privacy';
  static const driveAuthMode = 'Drive-Auth-Mode';

  static const cipher = 'Cipher';
  static const cipherIv = 'Cipher-IV';

  static const protocolName = 'Protocol-Name';
  static const action = 'Action';
  static const input = 'Input';
  static const contract = 'Contract';

  static const contentEncoding = 'Content-Encoding';
  static const stateVersion = 'State-Version';
  static const entityCount = 'Entity-Count';

  static const blockStart = 'Block-Start';
  static const blockEnd = 'Block-End';
  static const dataStart = 'Data-Start';
  static const dataEnd = 'Data-End';

  static const pinnedDataTx = 'Pinned-Data-Tx';
  static const arFsPin = 'ArFS-Pin';

  static const tipType = 'Tip-Type';

  static const arnsName = 'ArNS-Name';

  static const signatureType = 'Signature-Type';
  static const signatureFormat = 'Signature-Format';
}

class ContentTypeTag {
  static const json = 'application/json';
  static const octetStream = 'application/octet-stream';
  static const manifest = 'application/x.arweave-manifest+json';
}

class EntityTypeTag {
  static const drive = 'drive';
  static const folder = 'folder';
  static const file = 'file';
  static const snapshot = 'snapshot';
  static const driveSignature = 'drive-signature';
  static const driveState = 'drive-state';
  static const publication = 'publication';

  /// The record a private drive's password change writes
  /// (docs/ArweaveFS.md, "Drive key versions").
  static const driveKey = 'drive-key';
}

class ContentEncodingTag {
  static const gzip = 'gzip';
}

class CipherTag {
  static const aes256 = 'AES256-GCM';
}

class DrivePrivacyTag {
  static const public = 'public';
  static const private = 'private';
}

class DriveAuthModeTag {
  static const password = 'password';
  static const none = 'none';
}

String getJsonFromListOfTags(List<Tag> tags) {
  final jsonTags = tags.map((tag) => tag.toJson()).toList();
  return jsonTags.toString();
}
