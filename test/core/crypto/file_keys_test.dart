import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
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

    test("a file link's key opens the details; the contents key may differ",
        () async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));

      Future<List<int>?> details() async => (await fileKeys.detailsKeyFor(
              driveId: 'drive', fileId: fileId, cipherKey: cipherKey))
          ?.extractBytes();

      expect(await details(), await derived(key1));
      expect(await keyOf(), await derived(original));

      idsAre(null);
      expect(await details(), await derived(key1));
      idsAre((driveKeyId: keyId2, dataDriveKeyId: null));
      expect(await details(), isNull);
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

  group('large data under another key', () {
    // AES256-CTR has no tag: only the data's Drive-Key-Id can tell a wrong
    // key, which would otherwise give garbage.
    setUp(() => ringIs(changed, profileKey: cipherKey));

    Future<SecretKey> keyNamed(String? dataDriveKeyId) async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: dataDriveKeyId));
      return (await fileKeys.keyFor(
          driveId: 'drive', fileId: fileId, cipherKey: cipherKey))!;
    }

    test('a key from the drive keys says which it is', () async {
      expect(driveKeyIdOf(await keyNamed(null)), keyId1);
      expect(
          driveKeyIdOf(await keyNamed(originalDriveKeyId)), originalDriveKeyId);
      expect(driveKeyIdOf(SecretKey(List.filled(32, 9))), isNull);
    });

    test('data whose tag names the key opens, in any case', () async {
      final key = await keyNamed(null);
      checkDataKeyId(key, cipher: 'AES256-CTR', dataKeyIdTag: keyId1);
      checkDataKeyId(key,
          cipher: 'AES256-CTR', dataKeyIdTag: keyId1.toUpperCase());
    });

    test('untagged data is under the original key', () async {
      final key = await keyNamed(originalDriveKeyId);
      checkDataKeyId(key, cipher: 'AES256-CTR', dataKeyIdTag: null);
      expect(
          () => checkDataKeyId(key, cipher: 'AES256-CTR', dataKeyIdTag: keyId1),
          throwsA(isA<DataKeyMismatchException>()));
    });

    test('data whose tag names another key is refused', () async {
      final key = await keyNamed(null);
      expect(
          () => checkDataKeyId(key, cipher: 'AES256-CTR', dataKeyIdTag: null),
          throwsA(isA<DataKeyMismatchException>()));
      expect(
          () => checkDataKeyId(key, cipher: 'AES256-CTR', dataKeyIdTag: keyId2),
          throwsA(isA<DataKeyMismatchException>()));
    });

    test('GCM data, and a key from anywhere else, are not checked here',
        () async {
      final key = await keyNamed(null);
      checkDataKeyId(key, cipher: 'AES256-GCM', dataKeyIdTag: keyId2);
      checkDataKeyId(SecretKey(List.filled(32, 9)),
          cipher: 'AES256-CTR', dataKeyIdTag: keyId2);
    });

    test('decrypting refuses it before reading a byte', () async {
      final key = await keyNamed(null);
      final tx = MockTransactionCommonMixin();
      when(() => tx.id).thenReturn('data');
      when(() => tx.tags).thenReturn([
        TransactionCommonMixin$Tag()
          ..name = EntityTag.cipher
          ..value = 'AES256-CTR',
        TransactionCommonMixin$Tag()
          ..name = EntityTag.cipherIv
          ..value = base64Url.encode(List.filled(16, 0)),
      ]);

      await expectLater(
          crypto.decryptDataFromTransaction(tx, Uint8List(64), key),
          throwsA(isA<DataKeyMismatchException>()));
    });
  });

  group('the keys a link carries', () {
    Future<List<List<int>?>?> linkKeys({
      ({String metadataTxId, String dataTxId})? shown,
      void Function()? asked,
    }) async {
      final keys = await fileKeys.linkKeysFor(
        driveId: 'drive',
        fileId: fileId,
        cipherKey: cipherKey,
        revision: () async {
          asked?.call();
          return shown;
        },
      );
      if (keys == null) return null;
      return [
        List.of(await keys.key.extractBytes()),
        switch (keys.dataKey) {
          final k? => List.of(await k.extractBytes()),
          null => null,
        },
      ];
    }

    test('one key, as before, and no revision is read for it', () async {
      ringIs(unchanged, profileKey: cipherKey);
      var asked = false;

      expect(await linkKeys(asked: () => asked = true),
          [await derived(original), null]);
      expect(asked, isFalse);
    });

    test('large contents tagged with another key give no link', () async {
      ringIs(changed, profileKey: cipherKey);
      idsAre((driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));
      fileKeys = FileKeys(
        driveDao: driveDao,
        // The page's metadata isn't indexed yet: the newest keys, refused
        tagsOf: (ids) async => {
          'd': {'Cipher': 'AES256-CTR', 'Drive-Key-Id': keyId1}
        },
      );
      when(() => driveDao.revisionKeyIds(
          driveId: 'drive',
          fileId: fileId,
          metadataTxId: 'm')).thenAnswer((_) async => null);

      await expectLater(linkKeys(shown: (metadataTxId: 'm', dataTxId: 'd')),
          throwsA(isA<DataKeyMismatchException>()));
    });

    test('a renamed file: the newest details key, and the contents key',
        () async {
      ringIs(changed, profileKey: cipherKey);
      idsAre((driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));

      expect(await linkKeys(), [await derived(key1), await derived(original)]);
    });

    test("a page's revision from before the change: its own key, alone",
        () async {
      ringIs(changed, profileKey: cipherKey);
      idsAre((driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));
      when(() => driveDao.revisionKeyIds(
              driveId: 'drive', fileId: fileId, metadataTxId: 'm-old'))
          .thenAnswer((_) async => (driveKeyId: null, dataDriveKeyId: null));
      idsAre((driveKeyId: null, dataDriveKeyId: null), dataTxId: 'd-old');

      expect(await linkKeys(shown: (metadataTxId: 'm-old', dataTxId: 'd-old')),
          [await derived(original), null]);
    });

    test("a revision this device lacks gets the file's newest keys", () async {
      ringIs(changed, profileKey: cipherKey);
      when(() => driveDao.revisionKeyIds(
          driveId: 'drive',
          fileId: fileId,
          metadataTxId: 'm-gone')).thenAnswer((_) async => null);
      idsAre((driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));

      expect(
          await linkKeys(shown: (metadataTxId: 'm-gone', dataTxId: 'd-gone')),
          [await derived(key1), await derived(original)]);
    });

    test('a revision this device lacks gets the keys its transactions name',
        () async {
      ringIs(changed, profileKey: cipherKey);
      // The file was renamed under key 1 since; the page shows the original
      idsAre((driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));
      fileKeys = FileKeys(
        driveDao: driveDao,
        tagsOf: (ids) async => {
          'm-old': {'Entity-Type': 'file'},
          'd-old': {'Cipher': 'AES256-CTR'},
        },
      );
      when(() => driveDao.revisionKeyIds(
          driveId: 'drive',
          fileId: fileId,
          metadataTxId: 'm-old')).thenAnswer((_) async => null);

      expect(await linkKeys(shown: (metadataTxId: 'm-old', dataTxId: 'd-old')),
          [await derived(original), null]);
    });

    test(
        "a revision whose data the gateway doesn't know: the data's key "
        'from a revision here', () async {
      ringIs(changed, profileKey: cipherKey);
      // Uploaded under key 1: details and data alike
      idsAre((driveKeyId: keyId1, dataDriveKeyId: null));
      idsAre((driveKeyId: keyId1, dataDriveKeyId: null), dataTxId: 'd-old');
      fileKeys = FileKeys(
        driveDao: driveDao,
        tagsOf: (ids) async => {
          'm-new': {'Drive-Key-Id': keyId1},
        },
      );
      when(() => driveDao.revisionKeyIds(
          driveId: 'drive',
          fileId: fileId,
          metadataTxId: 'm-new')).thenAnswer((_) async => null);

      expect(await linkKeys(shown: (metadataTxId: 'm-new', dataTxId: 'd-old')),
          [await derived(key1), null]);
    });

    test("a renamed page revision: its row's own two keys", () async {
      ringIs(changed, profileKey: cipherKey);
      when(() => driveDao.revisionKeyIds(
              driveId: 'drive', fileId: fileId, metadataTxId: 'm-renamed'))
          .thenAnswer((_) async =>
              (driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));

      expect(
          await linkKeys(
              shown: (metadataTxId: 'm-renamed', dataTxId: 'd-original')),
          [await derived(key1), await derived(original)]);
      verifyNever(() => driveDao.fileKeyIds(
          driveId: any(named: 'driveId'),
          fileId: any(named: 'fileId'),
          dataTxId: any(named: 'dataTxId')));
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

  // A link or a page hands a key to someone else, who can't tell garbage
  // from a file: before it leaves, the chain's tag on large data must agree.
  group('a key handed out', () {
    setUp(() => ringIs(changed, profileKey: cipherKey));

    FileKeys withTags(Map<String, Map<String, String>> tags,
            {List<List<String>>? asked, bool fails = false}) =>
        FileKeys(
          driveDao: driveDao,
          tagsOf: (ids) async {
            asked?.add(ids);
            if (fails) throw Exception('gateway down');
            return {
              for (final id in ids)
                if (tags[id] != null) id: tags[id]!
            };
          },
        );

    Future<SecretKey> currentKey() async {
      idsAre((driveKeyId: keyId1, dataDriveKeyId: null));
      return (await fileKeys.keyFor(
          driveId: 'drive', fileId: fileId, cipherKey: cipherKey))!;
    }

    test('large data whose tag names another key is refused', () async {
      final key = await currentKey();
      final keys = withTags({
        'data': {'Cipher': 'AES256-CTR'}
      });
      await expectLater(keys.checkHandedOut({'data': key}),
          throwsA(isA<DataKeyMismatchException>()));
    });

    test('large data whose tag names the key, and any GCM data, pass',
        () async {
      final key = await currentKey();
      await withTags({
        'ctr': {'Cipher': 'AES256-CTR', 'Drive-Key-Id': keyId1.toUpperCase()},
        'gcm': {'Cipher': 'AES256-GCM'},
      }).checkHandedOut({'ctr': key, 'gcm': key});
    });

    test('data the gateway has no tags for yet, or a failed read, passes',
        () async {
      final key = await currentKey();
      await withTags({}).checkHandedOut({'new-upload': key});
      await withTags({}, fails: true).checkHandedOut({'data': key});
    });

    test('a page key, which names no drive key, is not asked about', () async {
      final asked = <List<String>>[];
      await withTags({
        'data': {'Cipher': 'AES256-CTR'}
      }, asked: asked)
          .checkHandedOut({'data': SecretKey(List.filled(32, 9))});
      expect(asked, isEmpty);
    });

    test('many keys are asked about a hundred at a time', () async {
      final key = await currentKey();
      final asked = <List<String>>[];
      await withTags({}, asked: asked)
          .checkHandedOut({for (var i = 0; i < 250; i++) 'tx-$i': key});
      expect(asked.map((b) => b.length), [100, 100, 50]);
    });
  });
}
