import 'dart:async';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'dart:convert';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/device_unlock/domain/device_key.dart';
import 'package:ardrive/device_unlock/domain/device_unlocker.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/models.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/utils.dart';

const _password = 'correct horse battery staple';

/// Writes a profile the way every build before 3.0 did: the wallet and the
/// public key under PBKDF2(password, salt), both with the salt as the nonce.
Future<SecretKey> _addFormat1Profile(
  Database db,
  Wallet wallet,
  ProfileType type,
) async {
  final derived = await ArDriveCrypto().deriveProfileKey(_password);
  final salt = derived.salt;
  final publicKey = await wallet.getOwner();

  final encryptedPublicKey = await aesGcm.encrypt(
    utf8.encode(publicKey),
    secretKey: derived.key,
    nonce: salt,
  );
  final encryptedWallet = type == ProfileType.json
      ? (await aesGcm.encrypt(
          utf8.encode(json.encode(wallet.toJwk())),
          secretKey: derived.key,
          nonce: salt,
        ))
          .concatenation(nonce: false)
      : Uint8List(0);

  await db.into(db.profiles).insert(ProfilesCompanion.insert(
        id: await wallet.getAddress(),
        username: 'user.username',
        encryptedWallet: encryptedWallet,
        keySalt: Uint8List.fromList(salt),
        profileType: type.index,
        walletPublicKey: publicKey,
        encryptedPublicKey: encryptedPublicKey.concatenation(nonce: false),
      ));

  return derived.key;
}

/// A private drive row whose key is wrapped by [wrapKey], as the drive DAO
/// writes it.
Future<void> _addDriveWithKey(
  Database db,
  String id,
  List<int> driveKey,
  SecretKey wrapKey,
) async {
  final box = await aesGcm.encrypt(driveKey, secretKey: wrapKey);
  await db.into(db.drives).insert(DrivesCompanion.insert(
        id: id,
        rootFolderId: 'root-$id',
        ownerAddress: 'owner',
        name: 'drive $id',
        privacy: 'private',
        encryptedKey: Value(box.concatenation(nonce: false)),
        keyEncryptionIv: Value(Uint8List.fromList(box.nonce)),
      ));
}

/// Opens drive [id]'s stored key as the drive DAO does, or as if it were
/// the row of [asDrive].
Future<List<int>> _unwrap(Database db, String id, SecretKey key,
    {String? asDrive}) async {
  final row = await db.driveDao.driveById(driveId: id).getSingle();
  return unwrapDriveKey(
    encryptedKey: row.encryptedKey!,
    iv: row.keyEncryptionIv!,
    wrapKey: key,
    driveId: asDrive ?? id,
  );
}

void main() {
  late Database db;
  final wallet = getTestWallet();
  final driveKeyA = List.generate(32, (i) => i);
  final driveKeyB = List.generate(32, (i) => 255 - i);

  setUp(() => db = getTestDb());
  tearDown(() async {
    // A new session: no key replaced in it yet.
    RetiredWrapKeys.clear();
    await db.close();
  });

  group('a new profile', () {
    test('is in the current format, each value with its own nonce', () async {
      await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      final row = await db.profileDao.defaultProfile().getSingle();

      expect(row.formatVersion, currentProfileFormat);
      expect(row.unlockMethod, 'password');
      expect(row.deviceSalt, hasLength(deviceSaltLength));
      expect(row.keyCheck, isNotNull);
      final nonces = {
        base64.encode(row.encryptedWallet.sublist(0, 12)),
        base64.encode(row.encryptedPublicKey.sublist(0, 12)),
        base64.encode(row.keyCheck!.sublist(0, 12)),
      };
      expect(nonces, hasLength(3), reason: 'no nonce is used twice');
      expect(nonces, isNot(contains(base64.encode(row.keySalt))));
    });

    test('opens with its password, and not with another', () async {
      final key = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);

      final loaded = await db.profileDao.loadDefaultProfile(_password);
      expect(await loaded.wallet.getAddress(), await wallet.getAddress());
      expect(await loaded.key.extractBytes(), await key.extractBytes());

      expect(
        () => db.profileDao.loadDefaultProfile('wrong'),
        throwsA(isA<ProfilePasswordIncorrectException>()),
      );
    });

    test('a second profile on another device gets another device salt',
        () async {
      await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      final first = await db.profileDao.defaultProfile().getSingle();
      final other = getTestDb();
      addTearDown(other.close);
      await other.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      final second = await other.profileDao.defaultProfile().getSingle();

      expect(second.deviceSalt, isNot(first.deviceSalt));
    });
  });

  group('a profile in the format before 3.0', () {
    for (final type in ProfileType.values) {
      test('${type.name}: is rewritten on unlock, drive keys and all',
          () async {
        final format1Key = await _addFormat1Profile(db, wallet, type);
        await _addDriveWithKey(db, 'a', driveKeyA, format1Key);
        await _addDriveWithKey(db, 'b', driveKeyB, format1Key);

        final loaded = await db.profileDao.loadDefaultProfile(_password);

        final row = await db.profileDao.defaultProfile().getSingle();
        expect(row.formatVersion, currentProfileFormat);
        expect(row.deviceSalt, hasLength(deviceSaltLength));
        expect(await loaded.wallet.getAddress(), await wallet.getAddress());
        expect(await loaded.key.extractBytes(),
            isNot(await format1Key.extractBytes()));

        // Every drive key now opens with the device key, and not the old one.
        expect(await _unwrap(db, 'a', loaded.key), driveKeyA);
        expect(await _unwrap(db, 'b', loaded.key), driveKeyB);
        expect(() => _unwrap(db, 'a', format1Key),
            throwsA(isA<SecretBoxAuthenticationError>()));
        // Bound to its own drive: on another drive's row it opens nothing.
        expect(() => _unwrap(db, 'a', loaded.key, asDrive: 'b'),
            throwsA(isA<SecretBoxAuthenticationError>()));
        expect(await db.profileDao.needsOlderCopiesCleared(), isTrue);

        // And the next unlock reads the new format with the same key.
        final again = await db.profileDao.loadDefaultProfile(_password);
        expect(await again.key.extractBytes(), await loaded.key.extractBytes());
        if (type == ProfileType.json) {
          expect(again.wallet.toJwk(), wallet.toJwk());
        }
      });
    }

    test('a wrong password is still a wrong password, and rewrites nothing',
        () async {
      await _addFormat1Profile(db, wallet, ProfileType.json);

      await expectLater(
        db.profileDao.loadDefaultProfile('wrong'),
        throwsA(isA<ProfilePasswordIncorrectException>()),
      );
      expect(
          (await db.profileDao.defaultProfile().getSingle()).formatVersion, 1);
    });

    test('a rewrite that fails keeps the old profile, which still opens',
        () async {
      final format1Key = await _addFormat1Profile(db, wallet, ProfileType.json);
      await _addDriveWithKey(db, 'a', driveKeyA, format1Key);
      final before = await db.profileDao.defaultProfile().getSingle();
      // The profile row refuses the rewrite, as a full disk or a closed tab
      // would stop it.
      await db.customStatement('''
        CREATE TRIGGER refuse BEFORE UPDATE ON profiles
        BEGIN SELECT RAISE(ABORT, 'refused'); END''');

      final loaded = await db.profileDao.loadDefaultProfile(_password);

      final after = await db.profileDao.defaultProfile().getSingle();
      expect(after.formatVersion, 1);
      expect(after.encryptedWallet, before.encryptedWallet);
      expect(after.deviceSalt, isNull);
      expect(await loaded.key.extractBytes(), await format1Key.extractBytes());
      expect(await loaded.wallet.getAddress(), await wallet.getAddress());
      // The drive keys were rewrapped inside the same transaction, so they
      // rolled back with it and still open with the old key.
      expect(await _unwrap(db, 'a', format1Key), driveKeyA);

      // Once the obstacle is gone, the next unlock rewrites it.
      await db.customStatement('DROP TRIGGER refuse');
      final later = await db.profileDao.loadDefaultProfile(_password);
      expect((await db.profileDao.defaultProfile().getSingle()).formatVersion,
          currentProfileFormat);
      expect(await _unwrap(db, 'a', later.key), driveKeyA);
    });

    test(
        'a drive key the old key cannot open is dropped, its drive starts '
        'locked, and the rewrite finishes', () async {
      final format1Key = await _addFormat1Profile(db, wallet, ProfileType.json);
      await _addDriveWithKey(db, 'a', driveKeyA, format1Key);
      await _addDriveWithKey(
          db, 'corrupt', driveKeyB, SecretKey(List.filled(32, 7)));

      final loaded = await db.profileDao.loadDefaultProfile(_password);

      expect((await db.profileDao.defaultProfile().getSingle()).formatVersion,
          currentProfileFormat);
      expect(await _unwrap(db, 'a', loaded.key), driveKeyA);
      final corrupt =
          await db.driveDao.driveById(driveId: 'corrupt').getSingle();
      expect(corrupt.encryptedKey, isNull);
      expect(corrupt.keyEncryptionIv, isNull);
      expect(await db.driveDao.forgottenDriveIds(), {'corrupt'});
    });

    test('two unlocks at once both open, with one rewrite between them',
        () async {
      final format1Key = await _addFormat1Profile(db, wallet, ProfileType.json);
      await _addDriveWithKey(db, 'a', driveKeyA, format1Key);

      final both = await Future.wait([
        db.profileDao.loadDefaultProfile(_password),
        db.profileDao.loadDefaultProfile(_password),
      ]);

      expect(
          await both[0].key.extractBytes(), await both[1].key.extractBytes());
      expect(await _unwrap(db, 'a', both[0].key), driveKeyA);
      expect(both[1].wallet.toJwk(), wallet.toJwk());
    });

    test('a rewrite of a profile another unlock has rewritten changes nothing',
        () async {
      final format1Key = await _addFormat1Profile(db, wallet, ProfileType.json);
      await _addDriveWithKey(db, 'a', driveKeyA, format1Key);
      final stale = await db.profileDao.defaultProfile().getSingle();
      final publicKey = await wallet.getOwner();
      final walletJson = json.encode(wallet.toJwk());

      await db.profileDao.migrateToCurrentFormat(
        profile: stale,
        format1Key: format1Key,
        publicKey: publicKey,
        walletJson: walletJson,
      );
      final first = await db.profileDao.defaultProfile().getSingle();

      await expectLater(
        db.profileDao.migrateToCurrentFormat(
          profile: stale,
          format1Key: format1Key,
          publicKey: publicKey,
          walletJson: walletJson,
        ),
        throwsA(isA<ProfileAlreadyMigratedException>()),
      );
      final after = await db.profileDao.defaultProfile().getSingle();
      expect(after.deviceSalt, first.deviceSalt);
      expect(after.encryptedWallet, first.encryptedWallet);
      // The drive key the first rewrite wrapped was not dropped as
      // unreadable by the second: its transaction rolled back.
      final opened = await db.profileDao.loadDefaultProfile(_password);
      expect(await _unwrap(db, 'a', opened.key), driveKeyA);
      expect(await db.driveDao.forgottenDriveIds(), isEmpty);
    });
  });

  group('a profile unlocked by a wallet', () {
    Future<(SecretKey, DeviceRecord)> deviceKeyFrom(List<int> signature,
        {DeviceRecord? record}) async {
      final r = record ??
          DeviceRecord(
              method: DeviceUnlockMethod.wander, deviceSalt: newDeviceSalt());
      final key = await deriveDeviceKey(
          secret: signature, deviceSalt: r.deviceSalt, method: r.method);
      return (
        key,
        DeviceRecord(
          method: r.method,
          deviceSalt: r.deviceSalt,
          keyCheck: r.keyCheck ?? await makeKeyCheck(key),
        )
      );
    }

    test('opens with the same signature, and fails cleanly with another',
        () async {
      final (key, record) = await deviceKeyFrom([1, 2, 3]);
      await db.profileDao.addProfileWithDeviceKey(
        wallet: wallet,
        profileType: ProfileType.json,
        record: record,
        deviceKey: key,
      );

      final loaded = await db.profileDao.loadDefaultProfileWithDeviceKey(key);
      expect(loaded.wallet.toJwk(), wallet.toJwk());
      final stored = await db.profileDao.deviceRecord();
      expect(stored!.method, DeviceUnlockMethod.wander);
      expect(stored.deviceSalt, record.deviceSalt);

      final (otherKey, _) = await deviceKeyFrom([9, 9, 9], record: record);
      await expectLater(
        db.profileDao.loadDefaultProfileWithDeviceKey(otherKey),
        throwsA(isA<DeviceKeyMismatchException>()),
      );
      await expectLater(
        db.profileDao.loadDefaultProfile('any password'),
        throwsA(isA<ProfileUnlockMethodException>()),
      );
    });
  });

  group('replacing the password', () {
    const newPassword = 'Velvet harbour 47 lanterns drift';

    /// A drive row whose key is wrapped the current way, with [wrapKey].
    Future<void> addWrapped(
        String id, List<int> driveKey, SecretKey wrapKey) async {
      final box = await wrapDriveKey(driveKey, wrapKey, id);
      await db.into(db.drives).insert(DrivesCompanion.insert(
            id: id,
            rootFolderId: 'root-$id',
            ownerAddress: 'owner',
            name: 'drive $id',
            privacy: 'private',
            encryptedKey: Value(box.concatenation(nonce: false)),
            keyEncryptionIv: Value(Uint8List.fromList(box.nonce)),
          ));
    }

    test(
        'the next unlock takes the new password and not the old, with the '
        'same wallet and every stored drive key', () async {
      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      await addWrapped('a', driveKeyA, oldWrap);
      final before = await db.profileDao.defaultProfile().getSingle();

      final newWrap = await db.profileDao.replacePassword(
          currentPassword: _password, newPassword: newPassword);

      final after = await db.profileDao.defaultProfile().getSingle();
      expect(after.formatVersion, currentProfileFormat);
      expect(after.unlockMethod, 'password');
      expect(after.keySalt, isNot(before.keySalt));
      expect(after.deviceSalt, isNot(before.deviceSalt));
      expect(after.encryptedWallet, isNot(before.encryptedWallet));

      final opened = await db.profileDao.loadDefaultProfile(newPassword);
      expect(opened.wallet.toJwk(), wallet.toJwk());
      expect(await opened.key.extractBytes(), await newWrap.extractBytes());
      expect(await _unwrap(db, 'a', opened.key), driveKeyA);

      await expectLater(
        db.profileDao.loadDefaultProfile(_password),
        throwsA(isA<ProfilePasswordIncorrectException>()),
      );
    });

    test(
        'a drive key written with the old key after the change (a drive '
        'being made meanwhile) opens with the new one next session', () async {
      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      final newWrap = await db.profileDao.replacePassword(
          currentPassword: _password, newPassword: newPassword);

      // Took the profile before the change, writes after it.
      await addWrapped('late', driveKeyA, oldWrap);

      RetiredWrapKeys.clear();
      expect(await _unwrap(db, 'late', newWrap), driveKeyA);
    });

    test(
        'a drive made while the password is replaced, its key wrapped just '
        'before, opens with the new key next session', () async {
      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      Future<SecretKey>? replacing;
      db.driveDao.createDriveAfterWrapForTesting = () async {
        // Wrapped with the old key: the replacement starts now, and gets
        // as far as it can before the row is inserted.
        // From outside the transaction's zone, as another part of the app
        // would: started inside it, it would join that transaction.
        replacing = Zone.root.run(() => db.profileDao.replacePassword(
            currentPassword: _password, newPassword: newPassword));
        // Bounded: this proves the replacement can't get ahead (it waits on
        // the database this transaction holds), so nothing marks the moment.
        // Were the row inserted outside the hold, it would finish well
        // within this and the key below would not open.
        await Future.any([
          replacing!.then((_) {}),
          Future<void>.delayed(const Duration(seconds: 3)),
        ]);
      };

      final made = await db.driveDao.createDrive(
        name: 'made meanwhile',
        ownerAddress: await wallet.getAddress(),
        privacy: DrivePrivacyTag.private,
        wallet: wallet,
        password: _password,
        signatureType: null,
        profileKey: oldWrap,
      );
      db.driveDao.createDriveAfterWrapForTesting = null;
      final newWrap = await replacing!;

      RetiredWrapKeys.clear();
      expect(await _unwrap(db, made.driveId, newWrap),
          await made.driveKey!.extractBytes());
    });

    test('a replacement refused for a wrong password retires nothing',
        () async {
      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      await expectLater(
          db.profileDao.replacePassword(
              currentPassword: 'wrong', newPassword: newPassword),
          throwsA(anything));

      await addWrapped('a', driveKeyA, oldWrap);
      expect(await _unwrap(db, 'a', oldWrap), driveKeyA);
    });

    test(
        'two stored drive keys are both rewrapped; one the old key cannot '
        'open is dropped and its drive starts locked', () async {
      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      await addWrapped('a', driveKeyA, oldWrap);
      await addWrapped('b', driveKeyB, oldWrap);
      // Wrapped by some other key: useless under this profile.
      await addWrapped('stale', driveKeyA, SecretKey(List.filled(32, 9)));

      final newWrap = await db.profileDao.replacePassword(
          currentPassword: _password, newPassword: newPassword);

      expect(await _unwrap(db, 'a', newWrap), driveKeyA);
      expect(await _unwrap(db, 'b', newWrap), driveKeyB);
      final stale = await db.driveDao.driveById(driveId: 'stale').getSingle();
      expect(stale.encryptedKey, isNull);
      expect(stale.keyEncryptionIv, isNull);
      expect(await db.driveDao.forgottenDriveIds(), {'stale'});
    });

    test(
        'the earlier keys of a drive whose password was changed are '
        'rewrapped with it; a ring with a key the old key cannot open is '
        'dropped whole and its drive starts locked', () async {
      Future<void> addEarlier(
          String drive, String keyId, List<int> key, SecretKey wrap) async {
        final box = await wrapDriveKey(key, wrap, '$drive/$keyId');
        await db.into(db.driveKeys).insert(DriveKeysCompanion.insert(
              driveId: drive,
              keyId: keyId,
              encryptedKey: box.concatenation(nonce: false),
              keyEncryptionIv: Uint8List.fromList(box.nonce),
            ));
      }

      Future<List<int>> earlier(
          String drive, String keyId, SecretKey wrap) async {
        final row = await (db.select(db.driveKeys)
              ..where((k) => k.driveId.equals(drive) & k.keyId.equals(keyId)))
            .getSingle();
        return unwrapDriveKey(
          encryptedKey: row.encryptedKey,
          iv: row.keyEncryptionIv,
          wrapKey: wrap,
          driveId: '$drive/$keyId',
        );
      }

      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      await addWrapped('a', driveKeyA, oldWrap);
      await addEarlier('a', 'original', driveKeyB, oldWrap);
      await addWrapped('torn', driveKeyA, oldWrap);
      await addEarlier('torn', 'original', driveKeyB, oldWrap);
      await addEarlier(
          'torn', 'another', driveKeyA, SecretKey(List.filled(32, 9)));
      // Earlier keys whose drive has no stored key are no use to anyone.
      await addEarlier('gone', 'original', driveKeyB, oldWrap);

      final newWrap = await db.profileDao.replacePassword(
          currentPassword: _password, newPassword: newPassword);

      expect(await _unwrap(db, 'a', newWrap), driveKeyA);
      expect(await earlier('a', 'original', newWrap), driveKeyB);
      // The next session: only the new key opens it.
      RetiredWrapKeys.clear();
      await expectLater(earlier('a', 'original', oldWrap),
          throwsA(isA<SecretBoxAuthenticationError>()));

      final rows = await db.select(db.driveKeys).get();
      expect(rows.map((k) => k.driveId).toSet(), {'a'});
      final torn = await db.driveDao.driveById(driveId: 'torn').getSingle();
      expect(torn.encryptedKey, isNull);
      expect(await db.driveDao.forgottenDriveIds(), {'torn'});
    });

    test(
        'a password change saved to finish is rewrapped too, so it still '
        'finishes under the new password', () async {
      const keyId = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      await addWrapped('a', driveKeyA, oldWrap);
      await db.driveDao.saveKeyChange(
        DriveKeyChangeInProgress(
          driveId: 'a',
          key: DriveKeyVersion(keyId, driveKeyB),
          record: SealedDriveKeyRecord(
            keyId,
            Uint8List.fromList(List.filled(12, 3)),
            Uint8List.fromList(List.filled(1040, 4)),
          ),
          step: DriveKeyChangeStep.saved,
          createdAt: DateTime.utc(2026, 12, 7),
        ),
        profileKey: oldWrap,
      );

      final newWrap = await db.profileDao.replacePassword(
          currentPassword: _password, newPassword: newPassword);

      final change = await db.driveDao.keyChange('a', profileKey: newWrap);
      expect(change?.key.bytes, driveKeyB);
      // The next session: only the new key opens it.
      RetiredWrapKeys.clear();
      expect(await db.driveDao.keyChanges(profileKey: oldWrap), isEmpty);
    });

    test(
        'a profile update that fails after the drive keys were rewrapped '
        'rolls all of it back: the old password and old drive keys still '
        'work, the new password does not', () async {
      final oldWrap = await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      await addWrapped('a', driveKeyA, oldWrap);
      await addWrapped('b', driveKeyB, oldWrap);
      final before = await db.profileDao.defaultProfile().getSingle();
      // The profile row refuses the update, as a write that failed would:
      // the rewrap has already run inside the same transaction by then.
      await db.customStatement('CREATE TRIGGER refuse_profile_update '
          'BEFORE UPDATE ON profiles BEGIN '
          "SELECT RAISE(ABORT, 'refused'); END");

      await expectLater(
        db.profileDao.replacePassword(
            currentPassword: _password, newPassword: newPassword),
        throwsA(anything),
      );
      await db.customStatement('DROP TRIGGER refuse_profile_update');

      expect(await db.profileDao.defaultProfile().getSingle(), before);
      final opened = await db.profileDao.loadDefaultProfile(_password);
      expect(await opened.key.extractBytes(), await oldWrap.extractBytes());
      expect(await _unwrap(db, 'a', opened.key), driveKeyA);
      expect(await _unwrap(db, 'b', opened.key), driveKeyB);
      expect(await db.driveDao.forgottenDriveIds(), isEmpty);
      await expectLater(
        db.profileDao.loadDefaultProfile(newPassword),
        throwsA(isA<ProfilePasswordIncorrectException>()),
      );
    });

    test('a wrong current password changes nothing', () async {
      await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      final before = await db.profileDao.defaultProfile().getSingle();

      await expectLater(
        db.profileDao.replacePassword(
            currentPassword: 'wrong', newPassword: newPassword),
        throwsA(isA<ProfilePasswordIncorrectException>()),
      );

      expect(await db.profileDao.defaultProfile().getSingle(), before);
      final opened = await db.profileDao.loadDefaultProfile(_password);
      expect(opened.wallet.toJwk(), wallet.toJwk());
    });

    test('a profile a wallet unlocks is never given a password', () async {
      final key = await deriveDeviceKey(
          secret: [1, 2, 3],
          deviceSalt: newDeviceSalt(),
          method: DeviceUnlockMethod.wander);
      await db.profileDao.addProfileWithDeviceKey(
        wallet: wallet,
        profileType: ProfileType.json,
        record: DeviceRecord(
          method: DeviceUnlockMethod.wander,
          deviceSalt: newDeviceSalt(),
          keyCheck: await makeKeyCheck(key),
        ),
        deviceKey: key,
      );

      await expectLater(
        db.profileDao
            .replacePassword(currentPassword: '', newPassword: newPassword),
        throwsA(isA<ProfileUnlockMethodException>()),
      );
    });
  });

  group('a profile from a newer build', () {
    setUp(() async {
      await db.profileDao
          .addProfile('user', _password, wallet, ProfileType.json);
      await db.customStatement('UPDATE profiles SET formatVersion = 3');
    });

    test('is never read, and says so, whichever way it is opened', () async {
      await expectLater(
        db.profileDao.loadDefaultProfile(_password),
        throwsA(isA<ProfileFormatTooNewException>()),
      );
      await expectLater(
        db.profileDao
            .loadDefaultProfileWithDeviceKey(SecretKey(List.filled(32, 1))),
        throwsA(isA<ProfileFormatTooNewException>()),
      );
      expect(await db.profileDao.deviceRecord(), isNull);
      expect(await db.profileDao.needsOlderCopiesCleared(), isFalse);
    });
  });

  test('older copies: needed once for a current profile, then not', () async {
    await db.profileDao.addProfile('user', _password, wallet, ProfileType.json);
    expect(await db.profileDao.needsOlderCopiesCleared(), isTrue);

    await db.profileDao.markOlderCopiesCleared();

    expect(await db.profileDao.needsOlderCopiesCleared(), isFalse);
  });
}
