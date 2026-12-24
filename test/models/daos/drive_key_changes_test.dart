import 'dart:async';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/utils.dart';

/// A password change in progress is saved before anything is sent, so a
/// closed tab can't lose it, and follows the drive's keys: on disk only
/// where its keys are, gone with the drive, into memory on Forget.
void main() {
  const driveId = 'a2b7ba0a-3b2a-4c1b-8a2f-6d1a0b3c4d5e';
  const keyId = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';

  late Database db;
  final profileKey = SecretKey(List.filled(32, 1));
  final otherProfileKey = SecretKey(List.filled(32, 9));
  final newKey = List<int>.filled(32, 5);

  DriveKeyChangeInProgress change({
    DriveKeyChangeStep step = DriveKeyChangeStep.saved,
    String? txId,
  }) =>
      DriveKeyChangeInProgress(
        driveId: driveId,
        key: DriveKeyVersion(keyId, newKey),
        record: SealedDriveKeyRecord(
          keyId,
          Uint8List.fromList(List.filled(12, 3)),
          Uint8List.fromList(List.filled(1040, 4)),
        ),
        step: step,
        recordTxId: txId,
        createdAt: DateTime.utc(2026, 12, 7),
      );

  Future<void> privateDrive() => db.driveDao.writeDriveEntity(
        name: 'drive',
        entity: DriveEntity(
          id: driveId,
          name: 'drive',
          rootFolderId: 'root',
          privacy: DrivePrivacyTag.private,
          authMode: DriveAuthModeTag.password,
        )..ownerAddress = 'owner',
        driveKey: DriveKey(SecretKey(List.filled(32, 2)), true),
        profileKey: profileKey,
      );

  void expectSame(DriveKeyChangeInProgress? read,
      {DriveKeyChangeStep step = DriveKeyChangeStep.saved, String? txId}) {
    expect(read, isNotNull);
    expect(read!.key.id, keyId);
    expect(read.key.bytes, newKey);
    expect(read.record.keyId, keyId);
    expect(read.record.iv, List.filled(12, 3));
    expect(read.record.data, List.filled(1040, 4));
    expect(read.step, step);
    expect(read.recordTxId, txId);
    expect(read.createdAt.toUtc(), DateTime.utc(2026, 12, 7));
  }

  setUp(() async {
    db = getTestDb();
    await privateDrive();
  });
  tearDown(() => db.close());

  test('is saved on disk with its new key wrapped, and read back', () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);

    final row = await db.select(db.driveKeyChanges).getSingle();
    // Any one byte may match by chance; the key's 32 bytes in a row never.
    final stored = row.encryptedKey;
    final holdsPlain = [
      for (var i = 0; i + newKey.length <= stored.length; i++)
        listEquals(stored.sublist(i, i + newKey.length), newKey),
    ].any((found) => found);
    expect(holdsPlain, isFalse,
        reason: 'the key is wrapped, never stored as it is');
    expectSame(await db.driveDao.keyChange(driveId, profileKey: profileKey));
  });

  test('moves on step by step, keeping the transaction it was posted in',
      () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
    await db.driveDao.setKeyChangeStep(driveId, DriveKeyChangeStep.posted,
        recordTxId: 'tx-1', postedAt: DateTime.utc(2026, 12, 7, 9));
    await db.driveDao.setKeyChangeStep(driveId, DriveKeyChangeStep.confirmed);

    final read = await db.driveDao.keyChange(driveId, profileKey: profileKey);
    expectSame(read, step: DriveKeyChangeStep.confirmed, txId: 'tx-1');
    expect(read!.postedAt!.toUtc(), DateTime.utc(2026, 12, 7, 9));
  });

  test('another device key reads nothing, and leaves the row', () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);

    expect(await db.driveDao.keyChanges(profileKey: otherProfileKey), isEmpty);
    expect(await db.driveDao.hasKeyChange(driveId), isTrue);
    // Saved, but never going on with this key.
    expect(
        await db.driveDao
            .isKeyChangeOnDisk(driveId, profileKey: otherProfileKey),
        isFalse);
    expect(await db.driveDao.isKeyChangeOnDisk(driveId, profileKey: profileKey),
        isTrue);
  });

  test('with no profile key, is kept in memory only', () async {
    await db.driveDao.saveKeyChange(change());

    expect(await db.select(db.driveKeyChanges).get(), isEmpty);
    expectSame(await db.driveDao.keyChange(driveId));
    expect(await db.driveDao.hasKeyChange(driveId), isTrue);
    expect(await db.driveDao.isKeyChangeOnDisk(driveId, profileKey: profileKey),
        isFalse);
  });

  test('on a drive kept for this session only, is kept in memory only',
      () async {
    await db.driveDao.forgetDriveKey(driveId, profileKey);
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);

    expect(await db.select(db.driveKeyChanges).get(), isEmpty);
    expectSame(await db.driveDao.keyChange(driveId, profileKey: profileKey));
  });

  test('Forget on this device moves it to memory', () async {
    await db.driveDao.saveKeyChange(
        change(step: DriveKeyChangeStep.posted, txId: 'tx-1'),
        profileKey: profileKey);

    await db.driveDao.forgetDriveKey(driveId, profileKey);

    expect(await db.select(db.driveKeyChanges).get(), isEmpty);
    expectSame(await db.driveDao.keyChange(driveId, profileKey: profileKey),
        step: DriveKeyChangeStep.posted, txId: 'tx-1');
  });

  test('Unlock with Remember off moves it to memory too', () async {
    await db.driveDao.saveKeyChange(
        change(step: DriveKeyChangeStep.posted, txId: 'tx-1'),
        profileKey: profileKey);

    await db.driveDao.keepDriveKeyForSession(
      driveId: driveId,
      driveKey: DriveKey(SecretKey(List.filled(32, 2)), true),
      profileKey: profileKey,
    );

    expect(await db.select(db.driveKeyChanges).get(), isEmpty);
    expectSame(await db.driveDao.keyChange(driveId, profileKey: profileKey),
        step: DriveKeyChangeStep.posted, txId: 'tx-1');
  });

  test('Forget landing while a change is saved keeps it off the disk',
      () async {
    final saving = db.driveDao.saveKeyChange(change(), profileKey: profileKey);
    final forgetting = db.driveDao.forgetDriveKey(driveId, profileKey);
    await Future.wait([saving, forgetting]);

    expect(await db.select(db.driveKeyChanges).get(), isEmpty);
    expectSame(await db.driveDao.keyChange(driveId, profileKey: profileKey));
  });

  test('a step for a drive with no change moves nothing', () async {
    expect(
        await db.driveDao.setKeyChangeStep(driveId, DriveKeyChangeStep.posted),
        isFalse);
  });

  test('a step for a change no longer there moves nothing', () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
    await db.driveDao.detachDrive(driveId);
    expect(
        await db.driveDao.setKeyChangeStep(driveId, DriveKeyChangeStep.posted),
        isFalse);
  });

  test('detached while a session-only change is saved: not kept', () async {
    await db.driveDao.forgetDriveKey(driveId, profileKey);
    await Future.wait([
      db.driveDao.saveKeyChange(change(), profileKey: profileKey),
      db.driveDao.detachDrive(driveId),
    ]);
    expect(await db.driveDao.hasKeyChange(driveId), isFalse);
  });

  test('is not saved for a drive no longer attached', () async {
    await db.driveDao.detachDrive(driveId);

    expect(await db.driveDao.saveKeyChange(change(), profileKey: profileKey),
        isFalse);
    expect(await db.driveDao.hasKeyChange(driveId), isFalse);
  });

  test('signed out while a session-only change is saved: not kept', () async {
    await db.driveDao.forgetDriveKey(driveId, profileKey);
    var checks = 0;

    expect(
        await db.driveDao.saveKeyChange(change(),
            profileKey: profileKey, onlyIf: () => checks++ == 0),
        isFalse);
    expect(await db.driveDao.hasKeyChange(driveId), isFalse);
  });

  test('goes with the drive, and with the session', () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
    await db.driveDao.detachDrive(driveId);
    expect(await db.driveDao.hasKeyChange(driveId), isFalse);

    // Attached again, with a change kept in memory only (no device key).
    await privateDrive();
    expect(await db.driveDao.saveKeyChange(change()), isTrue);
    expect(await db.driveDao.hasKeyChange(driveId), isTrue);
    await db.driveDao.clearSessionMemory();
    expect(await db.driveDao.hasKeyChange(driveId), isFalse);
  });

  test('detached as a session-only change goes into memory: not kept',
      () async {
    await db.driveDao.forgetDriveKey(driveId, profileKey);
    Future<void>? detaching;
    var checks = 0;

    // The second check comes after the stored row is deleted, right before
    // the change goes into memory: the detach starts there.
    final saved = await db.driveDao
        .saveKeyChange(change(), profileKey: profileKey, onlyIf: () {
      if (++checks == 2) detaching = db.driveDao.detachDrive(driveId);
      return true;
    });
    await detaching;

    expect(saved, isFalse);
    expect(await db.driveDao.hasKeyChange(driveId), isFalse);
  });

  test('a post answered while Forget moves the change keeps its answer',
      () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);

    final results = await Future.wait([
      db.driveDao.forgetDriveKey(driveId, profileKey),
      db.driveDao.setKeyChangeStep(driveId, DriveKeyChangeStep.posted,
          recordTxId: 'tx-1', postedAt: DateTime.utc(2026)),
    ]);

    expect(results[1], isTrue);
    final kept = (await db.driveDao.keyChanges()).single;
    expect(kept.recordTxId, 'tx-1');
    expect(kept.step, DriveKeyChangeStep.posted);
  });

  test('signed out as memory is put back after a failed switch: none stays',
      () async {
    final ring = DriveKeyRing.stored(
        current: DriveKeyVersion(keyId, newKey), earlier: const []);
    var checks = 0;

    await db.driveDao.restoreDriveKeyMemory(
      driveId,
      (key: DriveKey(SecretKey(newKey), true), ring: ring),
      // Signed out while the vault is written: the second check fails.
      onlyIf: () => ++checks == 1,
    );

    final held = await db.driveDao.driveKeyMemory(driveId);
    expect(held.key, isNull);
    expect(held.ring, isNull);
  });

  test('a pending change does not follow an account switch into memory',
      () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
    final keeping = db.driveDao.keepDriveKeyForSession(
      driveId: driveId,
      driveKey: DriveKey(SecretKey(List.filled(32, 2)), true),
      profileKey: profileKey,
    );
    // The switch: the session ends and memory is cleared meanwhile.
    DriveKeyArgon2id.clearCache();
    await db.driveDao.clearSessionMemory();
    await keeping;

    expect(await db.driveDao.keyChanges(), isEmpty);
  });

  test(
      'the keys in use count its change in progress, items held for a key '
      'and the contents keys of files', () async {
    expect(await db.driveDao.keyIdsInUse(driveId), isNot(contains(keyId)));

    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
    expect(await db.driveDao.keyIdsInUse(driveId), contains(keyId));
    await db.driveDao.deleteKeyChange(driveId);

    await db.driveDao.addHeldTxs(
        driveId, {'held-tx': '1c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f'});
    await db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
          fileId: 'file',
          driveId: driveId,
          name: 'file',
          parentFolderId: 'root',
          size: 1,
          lastModifiedDate: DateTime(2026),
          metadataTxId: 'meta',
          dataTxId: 'data',
          action: 'create',
          dataDriveKeyId: const Value('2d3e4f5a-6b7c-4d8e-9f0a-1b2c3d4e5f6a'),
        ));
    expect(
        await db.driveDao.keyIdsInUse(driveId),
        containsAll([
          '1c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f',
          '2d3e4f5a-6b7c-4d8e-9f0a-1b2c3d4e5f6a',
        ]));
  });

  group('held on disk while a decision rests on it', () {
    test('a Forget waits until it ends, then moves the change to memory',
        () async {
      await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
      final inside = Completer<void>();
      final release = Completer<void>();
      final held = db.driveDao.whileKeyChangesOnDisk(
        [driveId],
        profileKey: profileKey,
        run: () async {
          inside.complete();
          await release.future;
          return await db.driveDao
              .isKeyChangeOnDisk(driveId, profileKey: profileKey);
        },
      );
      await inside.future;
      final forgetting = db.driveDao.forgetDriveKey(driveId, profileKey);
      await pumpEventQueue();
      release.complete();

      expect(await held, isTrue, reason: 'on disk all the while it ran');
      await forgetting;
      expect(
          await db.driveDao.isKeyChangeOnDisk(driveId, profileKey: profileKey),
          isFalse);
      expectSame(await db.driveDao.keyChange(driveId, profileKey: profileKey));
    });

    test('a key kept for this session only waits too', () async {
      await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
      final inside = Completer<void>();
      final release = Completer<void>();
      final held = db.driveDao.whileKeyChangesOnDisk(
        [driveId],
        profileKey: profileKey,
        run: () async {
          inside.complete();
          await release.future;
          return await db.driveDao
              .isKeyChangeOnDisk(driveId, profileKey: profileKey);
        },
      );
      await inside.future;
      final keeping = db.driveDao.keepDriveKeyForSession(
        driveId: driveId,
        driveKey: DriveKey(SecretKey(List.filled(32, 2)), true),
        profileKey: profileKey,
      );
      await pumpEventQueue();
      release.complete();

      expect(await held, isTrue);
      await keeping;
      expect(
          await db.driveDao.isKeyChangeOnDisk(driveId, profileKey: profileKey),
          isFalse);
    });

    test(
        'a session-only keep already under way ends first: the decision then '
        'finds the change in memory and runs nothing', () async {
      await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
      final started = Completer<void>();
      final release = Completer<void>();
      db.driveDao.keepForSessionStartedForTesting = () async {
        started.complete();
        await release.future;
      };
      final keeping = db.driveDao.keepDriveKeyForSession(
        driveId: driveId,
        driveKey: DriveKey(SecretKey(List.filled(32, 2)), true),
        profileKey: profileKey,
      );
      await started.future;
      var ran = false;
      final deciding = db.driveDao.whileKeyChangesOnDisk([driveId],
          profileKey: profileKey, run: () async => ran = true);
      await pumpEventQueue();
      release.complete();

      await keeping;
      expect(await deciding, isNull);
      expect(ran, isFalse);
      db.driveDao.keepForSessionStartedForTesting = null;
    });

    test('runs nothing when a change is already in memory only', () async {
      await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
      await db.driveDao.forgetDriveKey(driveId, profileKey);
      var ran = false;

      expect(
          await db.driveDao.whileKeyChangesOnDisk([driveId],
              profileKey: profileKey, run: () async => ran = true),
          isNull);
      expect(ran, isFalse);
    });
  });

  group('the finishing status', () {
    Future<List<bool>> watching(Future<void> Function() act) async {
      final seen = <bool>[];
      final sub = db.driveDao
          .watchHasKeyChange(ownerAddress: 'owner', profileKey: profileKey)
          .listen(seen.add);
      await pumpEventQueue();
      await act();
      await pumpEventQueue();
      await sub.cancel();
      return seen;
    }

    test('follows a change kept in memory only, in and out', () async {
      await db.driveDao.forgetDriveKey(driveId, profileKey);
      final seen = await watching(() async {
        await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
        await pumpEventQueue();
        await db.driveDao.deleteKeyChange(driveId);
      });
      expect(seen, [false, true, false]);
    });

    test('leaves out a change this profile key cannot open', () async {
      await db.driveDao.saveKeyChange(change(), profileKey: otherProfileKey);
      expect(await db.select(db.driveKeyChanges).get(), hasLength(1));

      expect(await watching(() async {}), [false]);
    });

    test('counts one it opens, and only for its owner', () async {
      await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
      expect(await watching(() async {}), [true]);
      expect(
          await db.driveDao
              .watchHasKeyChange(
                  ownerAddress: 'someone else', profileKey: profileKey)
              .first,
          isFalse);
    });
  });

  test('done: deleted', () async {
    await db.driveDao.saveKeyChange(change(), profileKey: profileKey);
    await db.driveDao.deleteKeyChange(driveId);

    expect(await db.driveDao.keyChanges(profileKey: profileKey), isEmpty);
    expect(await db.driveDao.hasKeyChange(driveId), isFalse);
  });
}
