import 'dart:convert';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:arweave/arweave.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/locked_drive_fixtures.dart';
import '../test_utils/utils.dart';

const _driveA = '6939b9e0-cc98-42cb-bae0-5888eca78885';
const _driveB = '2c1d4b5e-0f3a-4c8b-9d7e-6a5b4c3d2e1f';
const _driveC = '9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d';

/// Opening ArFS 0.16 `argon2id-v1` drives (docs/ArweaveFS.md, "Drive
/// privacy"). The key is never chosen by the tag: every v2 drive is tried
/// with both keys before a password is called wrong.
void main() {
  late SignatureCounter signer;
  late Wallet wallet;
  late MockArweaveService arweave;
  late Database db;
  late DriveUnlockSession session;
  late CountingArgon2id argon2;
  late DriveKeyArgon2id kdf;
  late DriveUnlocker unlocker;

  setUpAll(() => registerFallbackValue(getTestWallet()));

  setUp(() async {
    DriveKeyArgon2id.clearCache();
    signer = SignatureCounter(json.decode(getWalletString));
    wallet = signer.wallet;
    arweave = MockArweaveService();
    db = getTestDb();
    session = DriveUnlockSession();
    argon2 = CountingArgon2id();
    kdf = DriveKeyArgon2id(sealing: Sealing(argon2id: argon2));
    unlocker = DriveUnlocker(
      crypto: ArDriveCrypto(),
      arweave: arweave,
      driveDao: db.driveDao,
      session: session,
      argon2id: kdf,
    );
  });

  tearDown(() async {
    DriveKeyArgon2id.clearCache();
    await db.close();
  });

  Future<DriveKeyAttempt> attempt(PrivateDriveFixture drive, String password) =>
      unlocker.tryPassword(
          wallet: wallet,
          driveTx: drive.tx,
          data: drive.data,
          password: password);

  test('the right password opens it, with its argon2id-v1 key', () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'pw', kdf: kdf, name: 'X');

    final result = await attempt(drive, 'pw');

    expect(result.opened, isTrue);
    expect(result.entity?.name, 'X');
    expect(await result.key!.key.extractBytes(),
        await drive.key.key.extractBytes());
  });

  test('it opens without its tag: the tag is only a hint', () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet,
        driveId: _driveA,
        password: 'pw',
        kdf: kdf,
        derivationTag: null);

    expect((await attempt(drive, 'pw')).opened, isTrue);
  });

  test('a wrong password is wrongPassword', () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'pw', kdf: kdf);

    expect((await attempt(drive, 'nope')).failure,
        DriveUnlockFailure.wrongPassword);
  });

  test('"é" typed either way is one password', () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'café', kdf: kdf);

    expect((await attempt(drive, 'café')).opened, isTrue);
  });

  test('an old drive still opens, and costs no hash', () async {
    final drive = await makeWebPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'pw');

    expect((await attempt(drive, 'pw')).opened, isTrue);
    expect(argon2.calls, 0);
  });

  test('one hash per password, however many drives it is tried on', () async {
    final drives = [
      for (final id in [_driveA, _driveB, _driveC])
        await makeArgon2idPrivateDrive(
            wallet: wallet, driveId: id, password: 'pw', kdf: kdf),
    ];
    DriveKeyArgon2id.clearCache();
    argon2.calls = 0;

    for (final drive in drives) {
      expect((await attempt(drive, 'pw')).opened, isTrue);
    }
    for (final drive in drives) {
      await attempt(drive, 'wrong');
    }

    expect(argon2.calls, 2);
  });

  test(
      'Argon2id failing on a tagged drive is unavailable, never a wrong '
      'password', () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'pw', kdf: kdf);
    DriveKeyArgon2id.clearCache();
    argon2.fail = true;

    expect(
        (await attempt(drive, 'pw')).failure, DriveUnlockFailure.unavailable);
  });

  test(
      'Argon2id failing on a drive whose tag was dropped is unavailable: the '
      'password may be right', () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet,
        driveId: _driveA,
        password: 'pw',
        kdf: kdf,
        derivationTag: null);
    DriveKeyArgon2id.clearCache();
    argon2.fail = true;

    expect(
        (await attempt(drive, 'pw')).failure, DriveUnlockFailure.unavailable);
  });

  test('an old drive still opens when Argon2id can\'t run', () async {
    final drive = await makeWebPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'pw');
    argon2.fail = true;

    expect((await attempt(drive, 'pw')).opened, isTrue);
  });

  test('a key this app does not know is unavailable, not a wrong password',
      () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet,
        driveId: _driveA,
        password: 'pw',
        kdf: kdf,
        derivationTag: 'argon2id-v9');

    expect(
        (await attempt(drive, 'nope')).failure, DriveUnlockFailure.unavailable);
    // It is still its argon2id-v1 key that opens it.
    expect((await attempt(drive, 'pw')).opened, isTrue);
  });

  test('sign-out forgets the hashed passwords', () async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'pw', kdf: kdf);
    argon2.calls = 0;
    await attempt(drive, 'pw');
    expect(argon2.calls, 0); // Kept from making the drive.

    session.clear();
    final fresh = DriveUnlocker(
      crypto: ArDriveCrypto(),
      arweave: arweave,
      driveDao: db.driveDao,
      session: session,
      argon2id: kdf,
    );
    await fresh.tryPassword(
        wallet: wallet, driveTx: drive.tx, data: drive.data, password: 'pw');
    expect(argon2.calls, 1);
  });

  test('the real Argon2id opens a drive the real Argon2id made', () async {
    final real = DriveKeyArgon2id();
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: _driveA, password: 'pw', kdf: real);
    DriveKeyArgon2id.clearCache();

    final realUnlocker = DriveUnlocker(
      crypto: ArDriveCrypto(),
      arweave: arweave,
      driveDao: db.driveDao,
      session: DriveUnlockSession(),
    );
    final result = await realUnlocker.tryPassword(
        wallet: wallet, driveTx: drive.tx, data: drive.data, password: 'pw');

    expect(result.opened, isTrue);
  });
}
