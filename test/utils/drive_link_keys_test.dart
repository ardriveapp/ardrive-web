import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/utils/drive_link_keys.dart';
import 'package:arweave/utils.dart' show encodeBytesToBase64;
import 'package:flutter_test/flutter_test.dart';

/// A drive link made after a password change carries the earlier keys beside
/// `driveKey`, so it opens the whole drive (docs/ArweaveFS.md, "Drive key
/// versions").
void main() {
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  const keyId2 = '7c1d2e3f-4a5b-4c6d-8e7f-901234567890';
  final original = List<int>.filled(32, 1);
  final key1 = List<int>.filled(32, 2);
  final key2 = List<int>.filled(32, 3);

  final ring = DriveKeyRing.stored(
    current: DriveKeyVersion(keyId2, key2),
    earlier: [
      DriveKeyVersion(originalDriveKeyId, original),
      DriveKeyVersion(keyId1, key1),
    ],
  );

  test('a changed drive writes its newest key id and the earlier keys', () {
    final parameters = driveLinkRingParameters(ring);

    expect(parameters[driveKeyIdQueryParamName], keyId2);
    expect(parameters[driveKeysQueryParamName],
        'original.${encodeBytesToBase64(original)},$keyId1.${encodeBytesToBase64(key1)}');
  });

  test('a drive whose password never changed writes nothing more', () {
    expect(driveLinkRingParameters(DriveKeyRing.original(original)), isEmpty);
  });

  test('the ring reads back whole', () {
    final read = driveKeyRingFromLink(key2, driveLinkRingParameters(ring))!;

    expect(read.current.id, keyId2);
    expect(read.holdsAsCurrent(key2), isTrue);
    expect([for (final k in read.keys) k.id],
        unorderedEquals(['original', keyId1, keyId2]));
    expect(read.byId(keyId1)!.bytes, key1);
    expect(read.byId(null)!.bytes, original);
  });

  group('a link that carries no ring, or a damaged one, opens as before', () {
    final good = driveLinkRingParameters(ring);

    DriveKeyRing? readWith(Map<String, String> changes) =>
        driveKeyRingFromLink(key2, {...good, ...changes});

    test('none at all', () {
      expect(driveKeyRingFromLink(key2, const {}), isNull);
    });

    test('earlier keys without the newest key id', () {
      expect(
          driveKeyRingFromLink(
              key2, {driveKeysQueryParamName: good[driveKeysQueryParamName]!}),
          isNull);
    });

    test('a key cut short', () {
      expect(
          readWith({
            driveKeysQueryParamName:
                good[driveKeysQueryParamName]!.substring(0, 60),
          }),
          isNull);
    });

    test('an entry with no id', () {
      expect(
          readWith({
            driveKeysQueryParamName: encodeBytesToBase64(key1),
          }),
          isNull);
    });

    test('an id that is not a key id', () {
      expect(readWith({driveKeyIdQueryParamName: 'not-an-id'}), isNull);
    });

    test('more earlier keys than any drive has', () {
      String entries(int count) => [
            for (var i = 0; i < count; i++)
              '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}.'
                  '${encodeBytesToBase64(List.filled(32, 100 + i))}',
          ].join(',');

      expect(
          readWith({driveKeysQueryParamName: entries(maxDriveLinkEarlierKeys)}),
          isNotNull);
      expect(
          readWith({
            driveKeysQueryParamName: entries(maxDriveLinkEarlierKeys + 1),
          }),
          isNull);
    });

    test('the newest key listed again as an earlier one', () {
      expect(
          readWith({
            driveKeysQueryParamName: '$keyId1.${encodeBytesToBase64(key2)}',
          }),
          isNull);
    });
  });
}
