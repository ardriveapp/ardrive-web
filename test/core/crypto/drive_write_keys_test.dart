import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:arweave/utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/mocks.dart';

/// Every write uses the drive's newest key and says so; an edit keeps the
/// contents' key (docs/ArweaveFS.md, "Drive key versions"; design D5).
void main() {
  const fileId = '2b7c9e1d-4f3a-4c8b-9e2d-1a0b3c4d5e6f';
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  const keyId2 = '7c1d2e3f-4a5b-4c6d-8e7f-901234567890';

  final crypto = ArDriveCrypto();
  final profileKey = SecretKey(List.filled(32, 1));
  final original = List<int>.filled(32, 2);
  final key1 = List<int>.filled(32, 5);

  final unchanged = DriveKeyRing.original(original);
  final changed = DriveKeyRing.stored(
    current: DriveKeyVersion(keyId1, key1),
    earlier: [DriveKeyVersion(originalDriveKeyId, original)],
  );

  late MockDriveDao driveDao;

  Future<List<int>> derived(List<int> driveKey) async =>
      (await crypto.deriveFileKey(SecretKey(driveKey), fileId)).extractBytes();

  Future<DriveWriteKey> writeKey(DriveKeyRing ring) async {
    when(() => driveDao.attachedDriveKeyRing('drive', profileKey: profileKey))
        .thenAnswer(
            (_) async => (privacy: DrivePrivacyTag.private, ring: ring));
    return (await DriveWriteKeys(driveDao: driveDao)
        .forDrive('drive', profileKey: profileKey))!;
  }

  FileEntity file() => FileEntity(id: fileId, driveId: 'drive', name: 'a');

  setUp(() => driveDao = MockDriveDao());

  group('a drive whose password never changed', () {
    test('the one key, no tag, no dataKey: as before', () async {
      final write = await writeKey(unchanged);
      final folder = FolderEntity(id: 'f');
      final edited = file();

      expect(await write.forDriveOrFolder(folder).extractBytes(), original);
      expect(folder.driveKeyId, isNull);
      expect(
          await (await write.forFileEdit(edited,
                  ids: (driveKeyId: null, dataDriveKeyId: null)))
              .extractBytes(),
          await derived(original));
      expect(edited.driveKeyId, isNull);
      expect(edited.dataKey, isNull);
    });
  });

  group('a drive whose password changed', () {
    test('a folder and a new file: the newest key, named', () async {
      final write = await writeKey(changed);
      final folder = FolderEntity(id: 'f');
      final uploaded = file();

      expect(await write.forDriveOrFolder(folder).extractBytes(), key1);
      expect(folder.driveKeyId, keyId1);
      expect(await (await write.forNewFile(uploaded)).extractBytes(),
          await derived(key1));
      expect(uploaded.driveKeyId, keyId1);
      expect(uploaded.dataKey, isNull);
    });

    test('an edit of a file from before: the old contents key as dataKey',
        () async {
      final write = await writeKey(changed);
      final edited = file();

      final metadataKey = await write
          .forFileEdit(edited, ids: (driveKeyId: null, dataDriveKeyId: null));

      expect(await metadataKey.extractBytes(), await derived(key1));
      expect(edited.driveKeyId, keyId1);
      expect(edited.dataKey, encodeBytesToBase64(await derived(original)));
      expect(edited.dataDriveKeyId, originalDriveKeyId);
    });

    test('an edit of a file renamed since keeps pointing at its contents',
        () async {
      final write = await writeKey(changed);
      final edited = file();

      await write.forFileEdit(edited,
          ids: (driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));

      expect(edited.dataKey, encodeBytesToBase64(await derived(original)));
    });

    test('an edit of a file uploaded since needs no dataKey', () async {
      final write = await writeKey(changed);
      final edited = file()..dataKey = 'stale';

      await write
          .forFileEdit(edited, ids: (driveKeyId: keyId1, dataDriveKeyId: null));

      expect(edited.dataKey, isNull);
      expect(edited.dataDriveKeyId, isNull);
    });

    test('the row is read when no ids are given', () async {
      final write = await writeKey(changed);
      when(() => driveDao.fileKeyIds(driveId: 'drive', fileId: fileId))
          .thenAnswer((_) async => (driveKeyId: null, dataDriveKeyId: null));
      final edited = file();

      await write.forFileEdit(edited);

      expect(edited.dataDriveKeyId, originalDriveKeyId);
    });

    test('an edit of a pin keeps the key its thumbnails are under', () async {
      final write = await writeKey(changed);
      final pin = file()..pinnedDataOwnerAddress = 'owner';

      await write
          .forFileEdit(pin, ids: (driveKeyId: null, dataDriveKeyId: null));

      expect(pin.dataKey, encodeBytesToBase64(await derived(original)));
      expect(pin.dataDriveKeyId, originalDriveKeyId);
    });

    test(
        'an edit of a pin no held key opens is refused: another device may '
        'hold the key its thumbnails are under', () async {
      final write = await writeKey(changed);
      final pin = file()..pinnedDataOwnerAddress = 'owner';

      expect(
          () => write.forFileEdit(pin, ids: (
                driveKeyId: null,
                dataDriveKeyId: FileEntity.dataKeyUnmatched
              )),
          throwsA(isA<DriveWriteKeyException>()));
    });

    group('refuses rather than lose the contents', () {
      for (final (why, ids) in <(String, FileKeyIds?)>[
        (
          'a contents key no held key makes',
          (driveKeyId: keyId1, dataDriveKeyId: FileEntity.dataKeyUnmatched)
        ),
        (
          'contents under a key this device lacks',
          (driveKeyId: keyId2, dataDriveKeyId: null)
        ),
      ]) {
        test(why, () async {
          final write = await writeKey(changed);

          expect(() => write.forFileEdit(file(), ids: ids),
              throwsA(isA<DriveWriteKeyException>()));
        });
      }

      test('a file not on this device', () async {
        final write = await writeKey(changed);
        when(() => driveDao.fileKeyIds(driveId: 'drive', fileId: fileId))
            .thenAnswer((_) async => null);

        expect(() => write.forFileEdit(file()),
            throwsA(isA<DriveWriteKeyException>()));
      });
    });
  });

  test('a public drive: no key, no write key', () async {
    when(() => driveDao.attachedDriveKeyRing('drive', profileKey: profileKey))
        .thenAnswer((_) async => (privacy: DrivePrivacyTag.public, ring: null));

    expect(
        await DriveWriteKeys(driveDao: driveDao)
            .forDrive('drive', profileKey: profileKey),
        isNull);
  });

  // A null key writes in the clear.
  test('a private drive with no key held is refused, never written in clear',
      () async {
    when(() => driveDao.attachedDriveKeyRing('drive', profileKey: profileKey))
        .thenAnswer(
            (_) async => (privacy: DrivePrivacyTag.private, ring: null));

    expect(
        () => DriveWriteKeys(driveDao: driveDao)
            .forDrive('drive', profileKey: profileKey),
        throwsA(isA<DriveWriteKeyException>()));
  });

  test('a drive detached meanwhile is refused, even with its key in memory',
      () async {
    // What the DAO reads for a detached drive, whatever key memory holds.
    when(() => driveDao.attachedDriveKeyRing('drive', profileKey: profileKey))
        .thenAnswer((_) async => null);

    expect(
        () => DriveWriteKeys(driveDao: driveDao)
            .forDrive('drive', profileKey: profileKey),
        throwsA(isA<DriveWriteKeyException>()));
  });

  group('with the app\'s key check', () {
    tearDown(() => DriveWriteKeys.keyCheck = null);

    test('an old key writes nothing: refused before the key is read', () async {
      DriveWriteKeys.keyCheck = (_, {required profileKey}) async => false;

      await expectLater(
          DriveWriteKeys(driveDao: driveDao)
              .forDrive('drive', profileKey: profileKey),
          throwsA(isA<DriveWriteKeyException>()
              .having((e) => e.passwordChanged, 'passwordChanged', isTrue)));
      verifyNever(() => driveDao.attachedDriveKeyRing(any(),
          profileKey: any(named: 'profileKey')));
    });

    test('the newest key writes as before', () async {
      DriveWriteKeys.keyCheck = (_, {required profileKey}) async => true;

      expect(await (await writeKey(unchanged)).key.extractBytes(), original);
    });
  });
}
