import 'dart:async';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/device_unlock/domain/device_key.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/database/database_helpers.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/utils.dart';

/// A drive whose password was changed has a ring of keys. The current one is
/// kept where a drive's one key always was; the earlier ones follow every
/// rule it follows: remembered, kept for the session, forgotten, detached.
void main() {
  const driveId = 'b3c8cb1b-4c3b-4d2c-9b3f-7e2b1c4d5e6f';
  const otherId = 'c4d9dc2c-5d4c-4e3d-ac4f-8f3c2d5e6f70';
  const keyId1 = '3f0e6c1a-8d2b-4f57-9a61-0c5d7e2b4a10';
  const keyId2 = 'b7a4d9e2-15c3-4e88-a0f6-92d1c3b5e7f4';

  late Database db;
  late DriveDao dao;

  final deviceKey = SecretKey(List.filled(32, 7));
  final original = DriveKeyVersion(originalDriveKeyId, List.filled(32, 1));
  final first = DriveKeyVersion(keyId1, List.filled(32, 2));
  final second = DriveKeyVersion(keyId2, List.filled(32, 3));
  final ring = DriveKeyRing.stored(current: second, earlier: [original, first]);

  DriveEntity entity(String id) => DriveEntity(
        id: id,
        name: 'drive $id',
        rootFolderId: 'root-$id',
        privacy: DrivePrivacyTag.private,
      )
        ..ownerAddress = 'owner'
        ..createdAt = DateTime(2026);

  Future<void> remember(String id, DriveKeyRing ring) async {
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(id),
      driveKey: DriveKey(ring.current.key, true),
      profileKey: deviceKey,
    );
    await dao.putDriveKeyRing(driveId: id, ring: ring, profileKey: deviceKey);
  }

  Map<String, List<int>> keysOf(DriveKeyRing? ring) =>
      {for (final k in ring?.keys ?? <DriveKeyVersion>[]) k.id: k.bytes};

  final whole = {
    originalDriveKeyId: original.bytes,
    keyId1: first.bytes,
    keyId2: second.bytes,
  };

  Future<int> storedRows([String? id]) async =>
      (await db.select(db.driveKeys).get())
          .where((k) => id == null || k.driveId == id)
          .length;

  Future<void> newSession() => dao.clearSessionMemory();

  setUp(() {
    db = getTestDb();
    dao = db.driveDao;
  });
  tearDown(() => db.close());

  test('a remembered ring is stored wrapped and opens whole after a reload',
      () async {
    await remember(driveId, ring);
    await newSession();

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
    expect(read.hasVersions, isTrue);
    expect(await dao.hasKeyVersions(driveId), isTrue);

    // On disk the keys are not in the clear, and the current one is where
    // every reader of a drive's key already looks.
    for (final row in await db.select(db.driveKeys).get()) {
      expect(row.encryptedKey, isNot(original.bytes));
      expect(row.encryptedKey, isNot(first.bytes));
      expect(row.encryptedKey.length, 32 + 16);
    }
    expect(await storedRows(), 2);
    expect(
        await (await dao.getDriveKey(driveId, deviceKey))!.key.extractBytes(),
        second.bytes);
  });

  test('a drive whose password never changed has no rows and no mark',
      () async {
    await remember(driveId, DriveKeyRing.original(original.bytes));
    await newSession();

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), {originalDriveKeyId: original.bytes});
    expect(read!.hasVersions, isFalse);
    expect(await storedRows(), 0);
    expect(await dao.hasKeyVersions(driveId), isFalse);
    expect((await dao.driveById(driveId: driveId).getSingle()).currentKeyId,
        isNull);
  });

  test('an earlier key opens only for its own drive and its own id', () async {
    await remember(driveId, ring);
    await remember(otherId, ring);
    // Another drive's rows, and the two ids swapped, put in this drive's.
    final rows = await db.select(db.driveKeys).get();
    final mine = rows.where((k) => k.driveId == driveId).toList();
    final theirs = rows.firstWhere(
        (k) => k.driveId == otherId && k.keyId == originalDriveKeyId);
    Future<void> put(String keyId, StoredDriveKey from) =>
        (db.update(db.driveKeys)
              ..where((k) => k.driveId.equals(driveId) & k.keyId.equals(keyId)))
            .write(DriveKeysCompanion(
          encryptedKey: Value(from.encryptedKey),
          keyEncryptionIv: Value(from.keyEncryptionIv),
        ));

    await newSession();
    await put(originalDriveKeyId, theirs);
    await expectLater(dao.getDriveKeyRing(driveId, profileKey: deviceKey),
        throwsA(isA<SecretBoxAuthenticationError>()));

    await put(originalDriveKeyId, mine.firstWhere((k) => k.keyId == keyId1));
    await expectLater(dao.getDriveKeyRing(driveId, profileKey: deviceKey),
        throwsA(isA<SecretBoxAuthenticationError>()));
  });

  test('kept for the session: nothing on disk, whole in memory, gone after',
      () async {
    await dao.keepDriveKeyForSession(
        driveId: driveId, driveKey: DriveKey(second.key, true));
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(second.key, true),
      profileKey: deviceKey,
    );
    await dao.putDriveKeyRing(
        driveId: driveId, ring: ring, profileKey: deviceKey);

    expect(await storedRows(), 0);
    expect(keysOf(await dao.getDriveKeyRing(driveId, profileKey: deviceKey)),
        whole);
    expect(
        (await dao.getDriveKeyRing(driveId, profileKey: deviceKey))!.current.id,
        keyId2);

    await newSession();
    expect(await dao.getDriveKeyRing(driveId, profileKey: deviceKey), isNull);
    // What it remembers is that the password was changed.
    expect(await dao.hasKeyVersions(driveId), isTrue);
  });

  test(
      'signed in, a private row with no key gets no ring from memory unless '
      'kept for the session, as getDriveKey', () async {
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(second.key, true),
    );
    await dao.putDriveKeyInMemory(
        driveID: driveId, driveKey: DriveKey(second.key, true));

    expect(await dao.getDriveKeyRing(driveId, profileKey: deviceKey), isNull);
    expect(await dao.getDriveKey(driveId, deviceKey), isNull);
    // A visitor still opens with what is in memory.
    expect(await dao.getDriveKeyRing(driveId), isNotNull);
  });

  test('"Forget on this device" moves the whole ring to memory', () async {
    await remember(driveId, ring);
    await newSession();

    expect(await dao.forgetDriveKey(driveId, deviceKey), isTrue);
    expect(await storedRows(), 0);
    expect((await dao.driveById(driveId: driveId).getSingle()).encryptedKey,
        isNull);
    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);

    await newSession();
    expect(await dao.getDriveKeyRing(driveId, profileKey: deviceKey), isNull);
  });

  test(
      'a password changed in another tab locks the drive here: stored and '
      'in-memory keys go, and it is not marked forgotten', () async {
    await remember(driveId, ring);
    await remember(otherId, ring);
    // Kept for the session too, as "Forget on this device" would leave it.
    expect(await dao.forgetDriveKey(driveId, deviceKey), isTrue);
    expect(
        await dao.getDriveKeyRing(driveId, profileKey: deviceKey), isNotNull);

    await dao.lockDriveForChangedKey(driveId);

    expect(await storedRows(driveId), 0);
    expect((await dao.driveById(driveId: driveId).getSingle()).encryptedKey,
        isNull);
    expect(await dao.getDriveKeyRing(driveId, profileKey: deviceKey), isNull);
    expect(await dao.getDriveKeyRing(driveId), isNull);
    expect(await dao.getDriveKeyFromMemory(driveId), isNull);
    expect(await dao.getDriveKey(driveId, deviceKey), isNull);
    // The other drive keeps its keys.
    expect(await storedRows(otherId), 2);
    expect(keysOf(await dao.getDriveKeyRing(otherId, profileKey: deviceKey)),
        whole);
  });

  test(
      'a drive locked for a changed key is not marked forgotten: the new '
      'key, once entered, is remembered again', () async {
    await remember(driveId, ring);
    await dao.lockDriveForChangedKey(driveId);
    expect(await db.select(db.forgottenDrives).get(), isEmpty);

    final newer = DriveKeyRing.stored(
        current: DriveKeyVersion(
            'd8e5f0a3-26d4-4f99-b1a7-a3e2d4c6f805', List.filled(32, 4)),
        earlier: [original, first, second]);
    await remember(driveId, newer);
    await newSession();

    expect(keysOf(await dao.getDriveKeyRing(driveId, profileKey: deviceKey)),
        keysOf(newer));
  });

  test(
      'a drive this tab knew under its original key only is marked changed '
      'when locked: no sync opens it with that key again', () async {
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(original.key, true),
      profileKey: deviceKey,
    );
    expect(await dao.hasKeyVersions(driveId), isFalse);

    await dao.lockDriveForChangedKey(driveId);

    expect(await dao.hasKeyVersions(driveId), isTrue);
    expect(await dao.getDriveKey(driveId, deviceKey), isNull);
  });

  test('forgetting without the device key deletes the ring unread', () async {
    await remember(driveId, ring);
    await remember(otherId, ring);
    await dao.forgetStoredDriveKeyUnread(driveId);
    expect(await storedRows(driveId), 0);
    expect(await storedRows(otherId), 2);
  });

  test('detaching a drive deletes its keys and keeps the mark', () async {
    await remember(driveId, ring);
    await remember(otherId, ring);
    await dao.detachDrive(driveId);

    expect(await storedRows(driveId), 0);
    expect(await storedRows(otherId), 2);
    expect(await dao.hasKeyVersions(driveId), isTrue);
  });

  test('keys no device key can open any more all go', () async {
    await remember(driveId, ring);
    // Rows left without a drive row are dropped too.
    await db.into(db.driveKeys).insert(DriveKeysCompanion.insert(
          driveId: otherId,
          keyId: originalDriveKeyId,
          encryptedKey: Uint8List(48),
          keyEncryptionIv: Uint8List(12),
        ));
    await dao.discardStoredDriveKeys(ownerAddress: 'owner');
    expect(await storedRows(), 0);
  });

  test('a drive opened before signing in keeps its ring once signed in',
      () async {
    // No profile yet: the key and the ring are in memory only.
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(second.key, true),
    );
    await dao.putDriveKeyRing(driveId: driveId, ring: ring);
    expect(await storedRows(), 0);
    expect(keysOf(await dao.getDriveKeyRing(driveId)), whole);

    expect(await dao.persistInMemoryDriveKeys(deviceKey), [driveId]);
    await newSession();

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
  });

  test('a ring that knows less for the same current key keeps the fuller one',
      () async {
    // A visitor, signed out: the key is in memory only
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(second.key, true),
      profileKey: null,
    );
    await dao.putDriveKeyRing(driveId: driveId, ring: ring);
    // then opens an older link made with the same current key
    await dao.putDriveKeyRing(
        driveId: driveId,
        ring: DriveKeyRing.stored(current: second, earlier: [original]));

    expect(keysOf(await dao.getDriveKeyRing(driveId)), whole);
  });

  test('a new ring replaces the stored one', () async {
    await remember(
        driveId, DriveKeyRing.stored(current: first, earlier: [original]));
    await remember(driveId, ring);
    await newSession();

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
    expect(await storedRows(), 2);
  });

  test('the ring may be put before the drive has a row', () async {
    await dao.putDriveKeyRing(
        driveId: driveId, ring: ring, profileKey: deviceKey);
    expect(await storedRows(), 0);

    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(second.key, true),
      profileKey: deviceKey,
    );
    await newSession();

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
  });

  test('a row given another key keeps nothing of the old ring', () async {
    await remember(driveId, ring);
    // A key that is no part of the ring. (One of its earlier keys would
    // change nothing: the drive never goes back to one.)
    final other = List.filled(32, 66);
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(SecretKey(other), true),
      profileKey: deviceKey,
    );

    for (final reload in [false, true]) {
      if (reload) await newSession();
      final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
      expect(keysOf(read), {originalDriveKeyId: other});
      expect(read!.current.id, originalDriveKeyId);
    }
    expect(await storedRows(), 0);
    expect((await dao.driveById(driveId: driveId).getSingle()).currentKeyId,
        isNull);
    // What it still knows is that the password was changed.
    expect(await dao.hasKeyVersions(driveId), isTrue);
  });

  test('a later sync pass that writes the same key keeps the ring', () async {
    await remember(driveId, ring);
    await dao.updateUserDrives(
        {entity(driveId): DriveKey(second.key, true)}, deviceKey);
    await newSession();

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
  });

  test('after a reload, writing the same key again keeps the ring', () async {
    await remember(driveId, ring);
    await newSession();

    // Nothing in memory says what ring this key belongs to: the row does.
    await dao.updateUserDrives(
        {entity(driveId): DriveKey(second.key, true)}, deviceKey);
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(second.key, true),
      profileKey: deviceKey,
    );

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
    expect(await storedRows(), 2);
  });

  test('after a reload, a batch write of another key leaves a lone key',
      () async {
    await remember(driveId, ring);
    await newSession();
    final unrelated = SecretKey(List.filled(32, 77));
    await dao.updateUserDrives(
        {entity(driveId): DriveKey(unrelated, true)}, deviceKey);

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), {originalDriveKeyId: List.filled(32, 77)});
    expect(await storedRows(), 0);
  });

  test('a write of an earlier key never takes the drive back to it', () async {
    await remember(driveId, ring);

    // With the ring in memory, and after a reload.
    for (final reload in [false, true]) {
      if (reload) await newSession();
      for (final earlier in [original, first]) {
        await dao.updateUserDrives(
            {entity(driveId): DriveKey(earlier.key, true)}, deviceKey);
        await dao.writeDriveEntity(
          name: 'drive',
          entity: entity(driveId),
          driveKey: DriveKey(earlier.key, true),
          profileKey: deviceKey,
        );
      }
      final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
      expect(keysOf(read), whole, reason: 'reload: $reload');
      expect(read!.current.id, keyId2);
    }
  });

  test(
      'a ring put with a device key from before a password change '
      'changes nothing stored', () async {
    await remember(driveId, ring);
    final before = await db.select(db.driveKeys).get();
    final staleKey = SecretKey(List.filled(32, 8));

    await dao.putDriveKeyRing(
        driveId: driveId,
        ring: DriveKeyRing.stored(current: second, earlier: [original]),
        profileKey: staleKey);
    await newSession();

    expect(await db.select(db.driveKeys).get(), before);
    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
  });

  test('a ring whose current key is not the row\'s is not stored beside it',
      () async {
    await remember(driveId, ring);
    await dao.putDriveKeyRing(
        driveId: driveId,
        ring: DriveKeyRing.stored(current: first, earlier: [original]),
        profileKey: deviceKey);
    await newSession();

    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
  });

  group('read for a write, with the row at one moment:', () {
    Future<void> keptForSession() async {
      await dao.keepDriveKeyForSession(
          driveId: driveId, driveKey: DriveKey(second.key, true));
      await dao.writeDriveEntity(
        name: 'drive',
        entity: entity(driveId),
        driveKey: DriveKey(second.key, true),
        profileKey: deviceKey,
      );
      await dao.putDriveKeyRing(
          driveId: driveId, ring: ring, profileKey: deviceKey);
    }

    test('an attached drive gives its privacy and its whole ring', () async {
      await keptForSession();
      final read =
          await dao.attachedDriveKeyRing(driveId, profileKey: deviceKey);
      expect(read!.privacy, DrivePrivacyTag.private);
      expect(read.ring!.current.id, keyId2);
      expect(keysOf(read.ring), whole);
    });

    test('a detached drive gives nothing, though its key is still in memory',
        () async {
      await keptForSession();
      await dao.deleteDriveRow(driveId);
      // The key a write must not pick up: alone, it reads as the original.
      expect(await dao.getDriveKeyFromMemory(driveId), isNotNull);
      expect(await dao.attachedDriveKeyRing(driveId, profileKey: deviceKey),
          isNull);

      await keptForSession();
      await dao.detachDrive(driveId);
      expect(await dao.attachedDriveKeyRing(driveId, profileKey: deviceKey),
          isNull);
    });

    for (final detach in ['deleteDriveRow', 'detachDrive']) {
      test('$detach that fails to commit keeps the whole ring', () async {
        await keptForSession();
        // A deferred reference to the row fails the detach at COMMIT, after
        // everything inside its transaction has run.
        await db.customStatement('PRAGMA foreign_keys = ON');
        await db.customStatement('CREATE TABLE pin_drive (drive_id TEXT '
            'REFERENCES drives(id) DEFERRABLE INITIALLY DEFERRED)');
        await db.customStatement("INSERT INTO pin_drive VALUES ('$driveId')");

        await expectLater(
            detach == 'deleteDriveRow'
                ? dao.deleteDriveRow(driveId)
                : dao.detachDrive(driveId),
            throwsA(anything));

        final read =
            await dao.attachedDriveKeyRing(driveId, profileKey: deviceKey);
        expect(read!.ring!.current.id, keyId2);
        expect(keysOf(read.ring), whole);
      });
    }

    for (final detach in ['deleteDriveRow', 'detachDrive']) {
      test(
          '$detach landing anywhere in the read gives nothing or the whole '
          'ring, never a lone key', () async {
        // Each run starts the detach a few more event-loop turns into the
        // read, so some land between reading the row and using it.
        for (var turns = 0; turns <= 40; turns++) {
          await keptForSession();
          final reading =
              dao.attachedDriveKeyRing(driveId, profileKey: deviceKey);
          for (var t = 0; t < turns; t++) {
            await Future<void>(() {});
          }
          await (detach == 'deleteDriveRow'
              ? dao.deleteDriveRow(driveId)
              : dao.detachDrive(driveId));
          final read = await reading;
          if (read != null) {
            expect(read.ring!.current.id, keyId2, reason: 'after $turns turns');
            expect(keysOf(read.ring), whole, reason: 'after $turns turns');
          }
        }
      });
    }
  });

  test('detaching from the menu, then attaching with the first password',
      () async {
    await remember(driveId, ring);
    // What DrivesCubit.detachDrive does.
    await dao.deleteDriveRow(driveId);
    expect(await storedRows(), 0);

    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(original.key, true),
      profileKey: deviceKey,
    );
    final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(keysOf(read), {originalDriveKeyId: original.bytes});
  });

  test('an earlier key that cannot be read is forgotten all the same',
      () async {
    await remember(driveId, ring);
    await newSession();
    await (db.update(db.driveKeys)..where((k) => k.keyId.equals(keyId1)))
        .write(DriveKeysCompanion(encryptedKey: Value(Uint8List(48))));

    await expectLater(dao.getDriveKeyRing(driveId, profileKey: deviceKey),
        throwsA(isA<SecretBoxAuthenticationError>()));
    expect(await dao.forgetDriveKey(driveId, deviceKey), isTrue);
    expect(await storedRows(), 0);
    expect((await dao.driveById(driveId: driveId).getSingle()).encryptedKey,
        isNull);
    // The drive's own key is still open for this session.
    expect(
        await (await dao.getDriveKey(driveId, deviceKey))!.key.extractBytes(),
        second.bytes);
    // Under its own id: writes with it are tagged as the newest key, never
    // as the original, and an edit that needs an earlier key is refused.
    final session = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
    expect(session!.current.id, keyId2);
    expect(session.keys.map((k) => k.id), [keyId2]);
  });

  test('a forget that lands while the ring is being stored wins', () async {
    await remember(driveId, ring);
    final put = dao.putDriveKeyRing(
        driveId: driveId, ring: ring, profileKey: deviceKey);
    final forget = dao.forgetStoredDriveKeyUnread(driveId);
    await Future.wait([put, forget]);
    expect(await storedRows(), 0);
  });

  group('"Forget on this device" while a key write is under way wins:', () {
    Future<void> expectNothingStored() async {
      expect(await storedRows(), 0);
      final row = await dao.driveById(driveId: driveId).getSingle();
      expect(row.encryptedKey, isNull);
      expect(row.currentKeyId, isNull);
      expect(await dao.forgottenDriveIds(), {driveId});
      // Still open for this session.
      expect(
          await (await dao.getDriveKey(driveId, deviceKey))!.key.extractBytes(),
          second.bytes);
    }

    // The forget begins after the write has decided and wrapped its keys,
    // inside the write's transaction: as for real, it marks the drive at
    // once and its own transaction waits for the write's to end. Started
    // in the root zone so that it is not taken for part of that transaction.
    Future<void>? forgetting;
    void forgetOnceKeysAreWrapped() {
      forgetting = null;
      dao.afterKeysWrappedForTesting = () async {
        dao.afterKeysWrappedForTesting = null;
        forgetting = Zone.root.run(() => dao.keepDriveKeyForSession(
            driveId: driveId, driveKey: DriveKey(second.key, true)));
      };
    }

    Future<void> forgotten() async {
      expect(forgetting, isNotNull, reason: 'the forget never began');
      await forgetting;
    }

    test('writeDriveEntity', () async {
      await remember(driveId, ring);
      forgetOnceKeysAreWrapped();
      await dao.writeDriveEntity(
        name: 'drive',
        entity: entity(driveId),
        driveKey: DriveKey(second.key, true),
        profileKey: deviceKey,
      );
      await forgotten();
      await expectNothingStored();
    });

    test('updateUserDrives', () async {
      await remember(driveId, ring);
      forgetOnceKeysAreWrapped();
      await dao.updateUserDrives(
          {entity(driveId): DriveKey(second.key, true)}, deviceKey);
      await forgotten();
      await expectNothingStored();
    });

    test('persistInMemoryDriveKeys', () async {
      await dao.writeDriveEntity(
        name: 'drive',
        entity: entity(driveId),
        driveKey: DriveKey(second.key, true),
      );
      await dao.putDriveKeyRing(driveId: driveId, ring: ring);
      forgetOnceKeysAreWrapped();
      expect(await dao.persistInMemoryDriveKeys(deviceKey), isEmpty);
      await forgotten();
      await expectNothingStored();
    });
  });

  group('writers of one drive, whatever order they commit in:', () {
    test('a ring put that knows less than what is stored drops nothing',
        () async {
      await remember(driveId, ring);
      await newSession();

      await dao.putDriveKeyRing(
          driveId: driveId,
          ring: DriveKeyRing.stored(current: second, earlier: [original]),
          profileKey: deviceKey);
      await newSession();

      expect(keysOf(await dao.getDriveKeyRing(driveId, profileKey: deviceKey)),
          whole);
    });

    test('a row write whose session ring knows less drops nothing', () async {
      await remember(driveId, ring);
      await newSession();
      // Memory only: a ring for the same current key with less history.
      await dao.putDriveKeyRing(
          driveId: driveId,
          ring: DriveKeyRing.stored(current: second, earlier: [original]));

      await dao.updateUserDrives(
          {entity(driveId): DriveKey(second.key, true)}, deviceKey);
      await newSession();

      final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
      expect(keysOf(read), whole);
      expect(read!.current.id, keyId2);
    });

    test(
        'a session ring that calls an earlier key current does not take the '
        'stored drive back to it', () async {
      await remember(driveId, ring);
      await newSession();
      await dao.putDriveKeyRing(
          driveId: driveId,
          ring: DriveKeyRing.stored(current: first, earlier: [original]),
          profileKey: deviceKey);

      await dao.updateUserDrives(
          {entity(driveId): DriveKey(first.key, true)}, deviceKey);
      await newSession();

      final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
      expect(keysOf(read), whole);
      expect(read!.current.id, keyId2);
    });

    test('a ring stored while another writer was mid-write survives it',
        () async {
      await remember(driveId, DriveKeyRing.original(original.bytes));
      await newSession();
      Future<void>? other;
      dao.afterKeysWrappedForTesting = () async {
        dao.afterKeysWrappedForTesting = null;
        other = Zone.root.run(() async {
          await dao.putDriveKeyRing(driveId: driveId, ring: ring);
          await dao.writeDriveEntity(
            name: 'drive',
            entity: entity(driveId),
            driveKey: DriveKey(second.key, true),
            profileKey: deviceKey,
          );
        });
      };

      await dao.updateUserDrives(
          {entity(driveId): DriveKey(original.key, true)}, deviceKey);
      await other;
      // And a late rewrite of the original key after that.
      await dao.updateUserDrives(
          {entity(driveId): DriveKey(original.key, true)}, deviceKey);
      await newSession();

      final read = await dao.getDriveKeyRing(driveId, profileKey: deviceKey);
      expect(keysOf(read), whole);
      expect(read!.current.id, keyId2);
    });
  });

  test('a key memory holds is not stored on a row another writer gave a key',
      () async {
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(first.key, true),
    );
    // Stored by another writer after sign-in listed the row as keyless.
    final row = await dao.driveById(driveId: driveId).getSingle();
    final box = await wrapDriveKey(second.bytes, deviceKey, driveId);
    await (db.update(db.drives)..where((d) => d.id.equals(driveId))).write(
      DrivesCompanion(
        encryptedKey: Value(box.concatenation(nonce: false)),
        keyEncryptionIv: Value(Uint8List.fromList(box.nonce)),
      ),
    );
    expect(row.encryptedKey, isNull);

    // As sign-in would run it had it read the list before that write.
    dao.afterKeysWrappedForTesting = null;
    expect(await dao.persistInMemoryDriveKeys(deviceKey), isEmpty);
    expect(
        await (await dao.getDriveKey(driveId, deviceKey))!.key.extractBytes(),
        second.bytes);
  });

  test(
      'forgetting keeps the session on the newest key, even when a stale '
      'write of an earlier key follows', () async {
    await remember(driveId, ring);
    await newSession();

    expect(await dao.forgetDriveKey(driveId, deviceKey), isTrue);
    await dao.updateUserDrives(
        {entity(driveId): DriveKey(original.key, true)}, deviceKey);

    final read = await dao.getDriveKeyRing(driveId);
    expect(keysOf(read), whole);
    expect(read!.current.id, keyId2);
    expect(await storedRows(), 0);
  });

  test(
      'a ring with one unreadable earlier key is not replaced by a write of '
      'a key it holds', () async {
    await remember(driveId, ring);
    await newSession();
    // One earlier key no longer opens with the device key.
    await (db.update(db.driveKeys)..where((k) => k.keyId.equals(keyId1))).write(
        DriveKeysCompanion(
            encryptedKey: Value(Uint8List.fromList(List.filled(48, 1)))));
    final before = await db.select(db.driveKeys).get();
    final rowBefore = await dao.driveById(driveId: driveId).getSingle();

    await dao.updateUserDrives(
        {entity(driveId): DriveKey(original.key, true)}, deviceKey);

    expect(await db.select(db.driveKeys).get(), before);
    final row = await dao.driveById(driveId: driveId).getSingle();
    expect(row.encryptedKey, rowBefore.encryptedKey);
    expect(row.currentKeyId, keyId2);
  });

  test('discarding stored keys leaves a drive whose detach failed its ring',
      () async {
    await remember(driveId, ring);
    // An earlier key beside no row at all goes; a drive's own stay until
    // its own detach.
    await db.into(db.driveKeys).insert(DriveKeysCompanion.insert(
          driveId: 'no-such-drive',
          keyId: originalDriveKeyId,
          encryptedKey: Uint8List(48),
          keyEncryptionIv: Uint8List(12),
        ));

    await dao.discardStoredDriveKeys(ownerAddress: 'someone');

    expect(await db.select(db.driveKeys).get(), isEmpty);
    expect(await dao.allDrives().get(), isEmpty);
  });

  test(
      'a cached ring is not stored over a lone key the given device key '
      'cannot open', () async {
    await remember(driveId, DriveKeyRing.original(original.bytes));
    await newSession();
    await dao.putDriveKeyRing(driveId: driveId, ring: ring);
    final rowBefore = await dao.driveById(driveId: driveId).getSingle();

    // A writer whose device key predates a sign-in password change.
    await dao.updateUserDrives({entity(driveId): DriveKey(second.key, true)},
        SecretKey(List.filled(32, 8)));

    final row = await dao.driveById(driveId: driveId).getSingle();
    expect(row.encryptedKey, rowBefore.encryptedKey);
    expect(row.currentKeyId, isNull);
    expect(await storedRows(), 0);
  });

  test('a row whose key this device key cannot open keeps its ring untouched',
      () async {
    await remember(driveId, ring);
    await newSession();
    final rowBefore = await dao.driveById(driveId: driveId).getSingle();
    final keysBefore = await db.select(db.driveKeys).get();

    await dao.updateUserDrives({entity(driveId): DriveKey(first.key, true)},
        SecretKey(List.filled(32, 8)));

    final row = await dao.driveById(driveId: driveId).getSingle();
    expect(row.encryptedKey, rowBefore.encryptedKey);
    expect(row.currentKeyId, rowBefore.currentKeyId);
    expect(await db.select(db.driveKeys).get(), keysBefore);
    expect(keysOf(await dao.getDriveKeyRing(driveId, profileKey: deviceKey)),
        whole);
  });

  test('a drive detached while its key was being wrapped gets nothing stored',
      () async {
    await dao.writeDriveEntity(
      name: 'drive',
      entity: entity(driveId),
      driveKey: DriveKey(second.key, true),
    );
    await dao.putDriveKeyRing(driveId: driveId, ring: ring);
    dao.afterKeysWrappedForTesting = () async {
      dao.afterKeysWrappedForTesting = null;
      await (db.delete(db.drives)..where((d) => d.id.equals(driveId))).go();
    };

    expect(await dao.persistInMemoryDriveKeys(deviceKey), isEmpty);
    expect(await storedRows(), 0);
  });

  test('stored keys that contradict each other are not a ring', () async {
    await remember(driveId, ring);
    await newSession();
    // The current key's id, given to an earlier key.
    await (db.update(db.drives)..where((d) => d.id.equals(driveId)))
        .write(const DrivesCompanion(currentKeyId: Value(keyId1)));
    await expectLater(dao.getDriveKeyRing(driveId, profileKey: deviceKey),
        throwsA(isA<DriveKeyRecordException>()));
  });

  test('sign-out leaves no key and no mark', () async {
    await remember(driveId, ring);
    await DatabaseHelpers(db).deleteAllTables(rethrowOnError: true);
    expect(await storedRows(), 0);
    expect(await dao.hasKeyVersions(driveId), isFalse);
  });

  // A file whose contents' key wasn't on the ring when it was read is
  // recorded as unmatched. The device never stores its dataKey, so only a
  // read again matches it once that key joins.
  group('a key joining the ring', () {
    Future<void> fileUnder(String dataDriveKeyId) =>
        db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
              fileId: 'file-$dataDriveKeyId',
              driveId: driveId,
              name: 'file',
              parentFolderId: 'root',
              size: 1,
              lastModifiedDate: DateTime(2026),
              metadataTxId: 'meta-$dataDriveKeyId',
              dataTxId: 'data-$dataDriveKeyId',
              action: 'create',
              dataDriveKeyId: Value(dataDriveKeyId),
            ));
    Future<void> syncedTo(int height) => dao.writeToDrive(DrivesCompanion(
        id: const Value(driveId), lastBlockHeight: Value(height)));
    Future<int?> position() async =>
        (await dao.driveById(driveId: driveId).getSingle()).lastBlockHeight;

    final before = DriveKeyRing.stored(current: first, earlier: [original]);

    test('reads a drive with an unmatched file again from the start', () async {
      await remember(driveId, before);
      await fileUnder(FileEntity.dataKeyUnmatched);
      await syncedTo(500);

      await dao.putDriveKeyRing(
          driveId: driveId, ring: ring, profileKey: deviceKey);

      expect(await position(), 0);
    });

    test('but not when every key on it was known', () async {
      await remember(driveId, ring);
      await fileUnder(FileEntity.dataKeyUnmatched);
      await syncedTo(500);

      await dao.putDriveKeyRing(
          driveId: driveId, ring: ring, profileKey: deviceKey);
      // A new session loads the stored ring: its keys are known too.
      await newSession();
      await dao.putDriveKeyRing(
          driveId: driveId, ring: ring, profileKey: deviceKey);

      expect(await position(), 500);
    });

    test('nor when no file is unmatched', () async {
      await remember(driveId, before);
      await fileUnder(keyId1);
      await syncedTo(500);

      await dao.putDriveKeyRing(
          driveId: driveId, ring: ring, profileKey: deviceKey);

      expect(await position(), 500);
    });

    test('kept for the session only, it reads the drive again too', () async {
      await remember(driveId, before);
      await fileUnder(FileEntity.dataKeyUnmatched);
      await syncedTo(500);

      // No device key: the ring lives in memory alone.
      await dao.putDriveKeyRing(driveId: driveId, ring: ring);

      expect(await position(), 0);
    });
  });
}
