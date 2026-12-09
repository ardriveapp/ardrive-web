import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/mocks.dart';

void main() {
  const fileId = '2b7c9e1d-4f3a-4c8b-9e2d-1a0b3c4d5e6f';
  const otherId = '9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d';
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  const keyId2 = '7c1d2e3f-4a5b-4c6d-8e7f-901234567890';

  late MockDriveDao driveDao;
  late FileKeys fileKeys;
  final crypto = ArDriveCrypto();
  final cipherKey = SecretKey(List.filled(32, 1));
  final original = List<int>.filled(32, 2);
  final key1 = List<int>.filled(32, 5);

  final unchanged = DriveKeyRing.original(original);
  final changed = DriveKeyRing.stored(
    current: DriveKeyVersion(keyId1, key1),
    earlier: [DriveKeyVersion(originalDriveKeyId, original)],
  );

  Future<List<int>> derived(List<int> driveKey, [String id = fileId]) async =>
      (await crypto.deriveFileKey(SecretKey(driveKey), id)).extractBytes();

  void ringIs(DriveKeyRing? ring, {SecretKey? profileKey}) =>
      when(() => driveDao.getDriveKeyRing('drive', profileKey: profileKey))
          .thenAnswer((_) async => ring);

  void idsAre(FileKeyIds? ids, {String id = fileId, String? dataTxId}) =>
      when(() => driveDao.fileKeyIds(
            driveId: 'drive',
            fileId: id,
            dataTxId: dataTxId,
          )).thenAnswer((_) async => ids);

  Future<List<int>?> keyOf({String id = fileId, String? dataTxId}) async =>
      (await fileKeys.keyFor(
        driveId: 'drive',
        fileId: id,
        cipherKey: cipherKey,
        dataTxId: dataTxId,
      ))
          ?.extractBytes();

  setUpAll(() => registerFallbackValue(SecretKey(const [0])));

  setUp(() {
    driveDao = MockDriveDao();
    fileKeys = FileKeys(driveDao: driveDao);
    // The real derivation: what every reader got before key versions.
    when(() => driveDao.getFileKey(any(), any())).thenAnswer((call) =>
        crypto.deriveFileKey(call.positionalArguments[1] as SecretKey,
            call.positionalArguments[0] as String));
    idsAre((driveKeyId: null, dataDriveKeyId: null));
  });

  test('a signed-in profile opens with the keys it stored', () async {
    ringIs(unchanged, profileKey: cipherKey);

    expect(await keyOf(), await derived(original));
  });

  test('a visitor uses the drive key held in memory', () async {
    ringIs(unchanged);

    final key = await fileKeys.keyFor(
        driveId: 'drive', fileId: fileId, cipherKey: null);

    expect(await key!.extractBytes(), await derived(original));
  });

  test('no drive key, no file key', () async {
    ringIs(null, profileKey: cipherKey);
    ringIs(null);

    expect(await keyOf(), isNull);
    expect(await fileKeys.forDrive('drive', cipherKey: null), isNull);
    verifyNever(() => driveDao.getFileKey(any(), any()));
  });

  test('a ring asks for the drive keys once, for many files', () async {
    ringIs(unchanged, profileKey: cipherKey);
    idsAre((driveKeyId: null, dataDriveKeyId: null), id: otherId);

    final ring = (await fileKeys.forDrive('drive', cipherKey: cipherKey))!;
    await ring.keyFor(fileId);
    await ring.keyFor(otherId);

    verify(() => driveDao.getDriveKeyRing('drive', profileKey: cipherKey))
        .called(1);
  });

  test('with one key, data no revision here names still opens', () async {
    ringIs(unchanged, profileKey: cipherKey);
    idsAre(null, dataTxId: 'unknown-data');

    expect(await keyOf(dataTxId: 'unknown-data'), await derived(original));
  });

  group('a drive whose password has changed', () {
    setUp(() => ringIs(changed, profileKey: cipherKey));

    test('a file from before the change opens with the original key', () async {
      expect(await keyOf(), await derived(original));
    });

    test('a file written since opens with the key it names', () async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: null));

      expect(await keyOf(), await derived(key1));
    });

    test('a file renamed since keeps its data under the earlier key', () async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));

      expect(await keyOf(), await derived(original));
    });

    test('a dataKey no key made gives no key, not the metadata key', () async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: FileEntity.dataKeyUnmatched));

      expect(await keyOf(), isNull);
    });

    test('a key this device lacks gives no key', () async {
      idsAre((driveKeyId: keyId2, dataDriveKeyId: null));

      expect(await keyOf(), isNull);
    });

    test('a file not synced here takes the current key', () async {
      idsAre(null);

      expect(await keyOf(), await derived(key1));
    });

    test("a revision's data opens with that revision's key", () async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: null));
      idsAre((driveKeyId: null, dataDriveKeyId: null), dataTxId: 'old-data');

      expect(await keyOf(dataTxId: 'old-data'), await derived(original));
      expect(await keyOf(), await derived(key1));
    });

    test('data no revision here names gives no key: it may be another\'s',
        () async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: null));
      idsAre(null, dataTxId: 'unknown-data');

      expect(await keyOf(dataTxId: 'unknown-data'), isNull);
    });

    test('data of a file not synced here takes the current key', () async {
      idsAre(null);
      idsAre(null, dataTxId: 'unknown-data');

      expect(await keyOf(dataTxId: 'unknown-data'), await derived(key1));
    });
  });

  group('a private page', () {
    final pageKey = Uint8List.fromList(List.filled(32, 4));

    test('its files open with the keys it carries, without a drive key',
        () async {
      fileKeys.usePageKeys('drive', {fileId: pageKey});

      final key = await fileKeys.keyFor(
          driveId: 'drive', fileId: fileId, cipherKey: null);

      expect(await key!.extractBytes(), pageKey);
      verifyNever(() => driveDao.getDriveKeyRing(any(),
          profileKey: any(named: 'profileKey')));
    });

    test('a file it does not name has no key', () async {
      fileKeys.usePageKeys('drive', {fileId: pageKey});

      expect(
          await fileKeys.keyFor(
              driveId: 'drive', fileId: otherId, cipherKey: null),
          isNull);
      verifyNever(() => driveDao.getFileKey(any(), any()));
    });

    test('other drives still use their drive keys', () async {
      fileKeys.usePageKeys('page-drive', {fileId: pageKey});
      ringIs(unchanged);

      final key = await fileKeys.keyFor(
          driveId: 'drive', fileId: fileId, cipherKey: null);

      expect(await key!.extractBytes(), await derived(original));
    });

    test('later changes to the map it was given change nothing', () async {
      final files = {fileId: pageKey};
      fileKeys.usePageKeys('drive', files);
      files.remove(fileId);

      expect(
          await fileKeys.keyFor(
              driveId: 'drive', fileId: fileId, cipherKey: null),
          isNotNull);
    });
  });
}
