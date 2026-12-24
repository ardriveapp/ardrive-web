import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:arweave/utils.dart'
    show decodeBase64ToBytes, encodeBytesToBase64;

/// The id of the key a drive link's `driveKey` is, once the drive's password
/// has changed (docs/ArweaveFS.md, "Drive key versions").
const driveKeyIdQueryParamName = 'driveKeyId';

/// A drive link's earlier keys, each as `<id>.<base64url key>`, joined by
/// commas. Beside `driveKey`, which stays the newest key, so a build that
/// doesn't know this parameter still opens what the newest key opens.
const driveKeysQueryParamName = 'driveKeys';

/// The most earlier keys a link is read with. A drive gains one per password
/// change; a longer list is refused rather than parsed.
const maxDriveLinkEarlierKeys = 64;

/// The parameters that carry [ring]'s current key id and earlier keys, beside
/// `driveKey`. Empty for a drive whose password never changed: its links
/// stay exactly as they were.
Map<String, String> driveLinkRingParameters(DriveKeyRing ring) {
  if (!ring.hasVersions) return const {};
  return {
    driveKeyIdQueryParamName: ring.current.id,
    driveKeysQueryParamName: [
      for (final key in ring.earlier)
        '${key.id}.${encodeBytesToBase64(key.bytes)}',
    ].join(','),
  };
}

/// The ring a drive link carries beside its `driveKey` ([current]), or null
/// when it carries none or a damaged one: the link then opens what its
/// `driveKey` opens, as before. Never throws, and never logs a key.
DriveKeyRing? driveKeyRingFromLink(
  List<int> current,
  Map<String, String> parameters,
) {
  final currentId = parameters[driveKeyIdQueryParamName];
  final earlier = parameters[driveKeysQueryParamName];
  if (currentId == null ||
      currentId.isEmpty ||
      earlier == null ||
      earlier.isEmpty) {
    return null;
  }
  final entries = earlier.split(',');
  if (entries.length > maxDriveLinkEarlierKeys) {
    logger.e('Dropped the earlier drive keys in a drive link: '
        '${entries.length} is more than $maxDriveLinkEarlierKeys');
    return null;
  }
  try {
    return DriveKeyRing.stored(
      current: DriveKeyVersion(currentId, current),
      earlier: [
        for (final entry in entries) _earlierKey(entry),
      ],
    );
  } catch (e) {
    // The reason's type only: a decoder's message can quote the key.
    logger.e('Dropped the earlier drive keys in a drive link: '
        '${e is DriveKeyRecordException ? e.reason : e.runtimeType}');
    return null;
  }
}

DriveKeyVersion _earlierKey(String entry) {
  final dot = entry.indexOf('.');
  if (dot <= 0) {
    throw const DriveKeyRecordException('an earlier key is <id>.<key>');
  }
  return DriveKeyVersion(
    entry.substring(0, dot),
    decodeBase64ToBytes(entry.substring(dot + 1)),
  );
}
