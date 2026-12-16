import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/locked_drives/domain/drive_key_records.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/locked_drive_fixtures.dart';
import '../test_utils/utils.dart';

const _drive = '6939b9e0-cc98-42cb-bae0-5888eca78885';

/// What the poster sent, and an Arweave that may be slow to show it.
class _FakePoster implements DriveKeyChangePoster {
  _FakePoster(this.onRecord);

  final void Function(DriveKeyChangeInProgress change, String txId) onRecord;
  final records = <DriveKeyChangeInProgress>[];
  final drives = <({DriveEntity entity, List<int> key})>[];

  /// The next record post throws, after it arrived ([arrives]) or not.
  bool failNextRecord = false;
  bool arrives = true;
  bool failNextDrive = false;
  var _count = 0;

  /// The payment headers each post was given.
  final headers = <Map<String, String>>[];

  /// Every record post tried, arrived or not.
  var recordAttempts = 0;

  /// Record posts wait for this, when set.
  Completer<void>? holdRecord;

  /// Called as a drive entry is posted, before it is accepted.
  Future<void> Function()? duringDrive;

  /// Called once a drive entry is accepted: it is the drive's newest.
  Future<void> Function(DriveEntity entity, List<int> key, String txId)?
      onDrive;

  @override
  Future<String> postRecord(
    DriveKeyChangeInProgress change,
    Wallet wallet, {
    Map<String, String> headers = const {},
  }) async {
    this.headers.add(headers);
    recordAttempts++;
    await holdRecord?.future;
    final txId = 'posted-record-${_count++}';
    final fail = failNextRecord;
    failNextRecord = false;
    if (!fail || arrives) {
      records.add(change);
      onRecord(change, txId);
    }
    if (fail) throw Exception('the answer was lost');
    return txId;
  }

  @override
  Future<String> postDrive(
    DriveEntity entity,
    SecretKey key,
    Wallet wallet, {
    Map<String, String> headers = const {},
  }) async {
    this.headers.add(headers);
    await duringDrive?.call();
    if (failNextDrive) {
      failNextDrive = false;
      throw Exception('offline');
    }
    drives.add((entity: entity, key: await key.extractBytes()));
    final txId = 'posted-drive-${_count++}';
    await onDrive?.call(entity, await key.extractBytes(), txId);
    return txId;
  }
}

void main() {
  late Wallet wallet;
  late String owner;
  late MockArweaveService arweave;
  late Database db;
  late DriveKeyArgon2id kdf;
  late DriveUnlocker unlocker;
  late DriveKeyRecordReader reader;

  /// Called as records are listed.
  Future<void> Function()? onPage;
  late _FakePoster poster;
  late DrivePasswordChange changer;
  late DateTime now;
  final deviceKey = SecretKey(List.filled(32, 7));

  // The chain: listed records, newest first, and those not indexed yet.
  late List<TransactionCommonMixin> listed;
  late Map<String, Uint8List> bodies;
  late bool indexed;
  late List<TransactionCommonMixin> notYetIndexed;
  late bool readOnly;

  setUpAll(() => registerFallbackValue(getTestWallet()));

  TransactionCommonMixin recordTx(
      String txId, String keyId, Uint8List iv, Uint8List body,
      {String driveId = _drive}) {
    final tx = FakeDriveTx(
      id: txId,
      ownerAddress: owner,
      tags: {
        EntityTag.entityType: EntityTypeTag.driveKey,
        EntityTag.driveId: driveId,
        driveKeyIdTag: keyId,
        EntityTag.cipher: 'AES256-GCM',
        EntityTag.cipherIv: utils.encodeBytesToBase64(iv),
      },
    );
    bodies[tx.id] = body;
    return tx;
  }

  var sleeps = 0;

  DrivePasswordChange build({bool Function(String)? isReadOnly}) =>
      DrivePasswordChange(
        driveDao: db.driveDao,
        unlocker: unlocker,
        records: reader,
        arweave: arweave,
        poster: poster,
        argon2id: kdf,
        isReadOnly: isReadOnly ?? (_) => readOnly,
        ownsDatabase: () => true,
        readBackWaits: const [Duration.zero, Duration.zero],
        sleep: (_) async => sleeps++,
        now: () => now,
      );

  setUp(() async {
    DriveKeyArgon2id.clearCache();
    final signer = SignatureCounter(json.decode(getWalletString));
    wallet = signer.wallet;
    owner = await wallet.getAddress();
    arweave = MockArweaveService();
    db = getTestDb();
    kdf = DriveKeyArgon2id(sealing: Sealing(argon2id: CountingArgon2id()));
    listed = [];
    bodies = {};
    indexed = true;
    notYetIndexed = [];
    readOnly = false;
    sleeps = 0;
    onPage = null;
    now = DateTime.utc(2026, 12, 7, 10);
    reader = DriveKeyRecordReader(
      page: (owner, {driveId, required after}) async {
        await onPage?.call();
        if (indexed) {
          listed.insertAll(0, notYetIndexed.reversed);
          notYetIndexed.clear();
        }
        return (transactions: [...listed], nextCursor: null);
      },
      body: (txId) async => bodies[txId]!,
      keyIdsInUse: db.driveDao.keyIdsInUse,
      // No other device's drive entry on chain: an old record no one uses
      // is an orphan.
      keyIdsNamedOnChain: (owner, driveId, ids) async => const {},
      now: () => now,
    );
    unlocker = DriveUnlocker(
      crypto: ArDriveCrypto(),
      arweave: arweave,
      driveDao: db.driveDao,
      session: DriveUnlockSession(),
      argon2id: kdf,
      keyRecords: reader,
    );
    poster = _FakePoster((change, txId) => notYetIndexed.add(recordTx(
        txId, change.key.id, change.record.iv, change.record.data,
        driveId: change.driveId)));
    // As on Arweave: an entry posted is the drive's newest from then on.
    poster.onDrive = (entity, key, txId) async {
      final base = await arweave.getLatestDriveTx(entity.id!, owner);
      if (base == null) return;
      final box = await ArDriveCrypto().encrypt(
        Uint8List.fromList(utf8.encode(json.encode({
          'name': entity.name,
          'rootFolderId': entity.rootFolderId,
        }))),
        SecretKey(key),
      );
      final entry = FakeDriveTx(
        id: txId,
        ownerAddress: owner,
        tags: {
          for (final t in base.tags) t.name: t.value,
          EntityTag.cipherIv: utils.encodeBytesToBase64(box.nonce),
          if (entity.driveKeyId != null) driveKeyIdTag: entity.driveKeyId!,
        },
      );
      when(() => arweave.getLatestDriveTx(entity.id!, owner,
          maxRetries: any(named: 'maxRetries'))).thenAnswer((_) async => entry);
      when(() => arweave.getEntityDataBytes(entry.id,
              configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
          .thenAnswer(
              (_) async => Uint8List.fromList(box.concatenation(nonce: false)));
    };
    changer = build();
  });

  tearDown(() async {
    DriveKeyArgon2id.clearCache();
    await db.close();
  });

  /// A drive made with [password], on chain and on this device.
  Future<PrivateDriveFixture> driveWith(String password,
      {String id = _drive}) async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: id, password: password, kdf: kdf);
    when(() => arweave.getLatestDriveTx(id, owner,
            maxRetries: any(named: 'maxRetries')))
        .thenAnswer((_) async => drive.tx);
    when(() => arweave.getEarliestDriveTx(id, owner,
            maxRetries: any(named: 'maxRetries')))
        .thenAnswer((_) async => drive.tx);
    when(() => arweave.getEntityDataBytes(drive.tx.id,
            configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
        .thenAnswer((_) async => drive.data);
    await db.driveDao.writeDriveEntity(
      name: 'Drive',
      entity: DriveEntity(
        id: id,
        name: 'Drive',
        rootFolderId: '11111111-1111-4111-8111-111111111111',
        privacy: DrivePrivacyTag.private,
        authMode: DriveAuthModeTag.password,
      )
        ..ownerAddress = owner
        ..signatureType = DriveSignatureType.v2,
      driveKey: drive.key,
      profileKey: deviceKey,
    );
    return drive;
  }

  Future<Map<String, DriveKeyChangeResult>> change(
          String current, String next) =>
      changer.change(
        wallet: wallet,
        profileKey: deviceKey,
        currentPassword: current,
        newPassword: next,
        driveIds: [_drive],
      );

  /// What another device, signing in with [password] alone, makes of the
  /// drive's records.
  Future<DriveKeyRecordsOutcome> anotherDevice(String password) async {
    final records = await DriveKeyRecordReader(
      page: (owner, {driveId, required after}) async =>
          (transactions: [...listed], nextCursor: null),
      body: (txId) async => bodies[txId]!,
    ).recordsOf(owner, _drive);
    return openDriveKeyRecords(
      driveId: _drive,
      records: records,
      stretched: await kdf.stretch(password, owner),
      signature: await ArDriveCrypto()
          .walletSignatureForDrive(wallet, _drive, DriveSignatureType.v2),
    );
  }

  /// A record another device posted in [txId], changing the drive's
  /// [drive] password to [password]; mined at [minedAt], or pending.
  Future<TransactionCommonMixin> otherDeviceRecord(
    PrivateDriveFixture drive,
    String password,
    String txId, {
    DateTime? minedAt,
    String keyId = '7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d',
  }) async {
    final key = await DriveKeyVersions.key(
      stretched: await kdf.stretch(password, owner),
      walletSignature: await ArDriveCrypto()
          .walletSignatureForDrive(wallet, _drive, DriveSignatureType.v2),
      driveId: _drive,
      keyId: keyId,
    );
    final sealed = await DriveKeyVersions.seal(
      driveId: _drive,
      key: key,
      earlier: [
        DriveKeyVersion(originalDriveKeyId, await drive.key.key.extractBytes())
      ],
    );
    final tx = recordTx(txId, keyId, sealed.iv, sealed.data);
    if (minedAt != null) {
      tx.block = TransactionCommonMixin$Block()
        ..height = 1
        ..timestamp = minedAt.millisecondsSinceEpoch ~/ 1000;
    }
    return tx;
  }

  Future<List<int>> currentKeyOnDevice() async =>
      (await db.driveDao.getDriveKey(_drive, deviceKey))!.key.extractBytes();

  test(
      'changes the password: the record goes first and is read back, then '
      'the drive entry is written under the new key', () async {
    final drive = await driveWith('old');

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});

    expect(poster.records, hasLength(1));
    final newKey = poster.records.single.key;
    expect(poster.drives, hasLength(1));
    expect(poster.drives.single.key, newKey.bytes);
    expect(poster.drives.single.entity.driveKeyId, newKey.id);

    // This device writes with the new key and keeps the old one.
    expect(await currentKeyOnDevice(), newKey.bytes);
    final ring =
        await db.driveDao.getDriveKeyRing(_drive, profileKey: deviceKey);
    expect(ring!.current.id, newKey.id);
    expect(ring.byId(originalDriveKeyId)!.bytes,
        await drive.key.key.extractBytes());
    expect(await db.driveDao.hasKeyChange(_drive), isFalse);

    // Another device: the new password opens every key, the old one none.
    final opened = await anotherDevice('new') as DriveKeyRecordsOpened;
    expect(opened.ring.current.id, newKey.id);
    expect(opened.ring.holds(await drive.key.key.extractBytes()), isTrue);
    expect(await anotherDevice('old'), isNot(isA<DriveKeyRecordsOpened>()));
  });

  test('a second change lists every key the drive had', () async {
    final drive = await driveWith('old');
    await change('old', 'new');
    final first = poster.records.single.key;
    now = now.add(const Duration(minutes: 1));

    expect(await change('new', 'newer'), {_drive: DriveKeyChangeResult.done});

    final opened = await anotherDevice('newer') as DriveKeyRecordsOpened;
    expect(opened.ring.current.id, poster.records.last.key.id);
    expect(opened.ring.byId(first.id)!.bytes, first.bytes);
    expect(opened.ring.holds(await drive.key.key.extractBytes()), isTrue);
  });

  test('a password that does not open the drive leaves it alone', () async {
    await driveWith('old');

    expect(await change('wrong', 'new'),
        {_drive: DriveKeyChangeResult.otherPassword});
    expect(poster.records, isEmpty);
    expect(await db.driveDao.hasKeyChange(_drive), isFalse);
  });

  test(
      'a drive already on the new password, as after a sync finished it, '
      'is done with nothing sent', () async {
    await driveWith('old');
    await change('old', 'new');
    now = now.add(const Duration(minutes: 1));

    // Try again, still typing the old password as the current one.
    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(1));
    expect(poster.drives, hasLength(1));
  });

  test(
      'changing to the password the drive already has after two changes, '
      'from an earlier one, is done with nothing sent', () async {
    await driveWith('old');
    await change('old', 'new');
    now = now.add(const Duration(minutes: 1));
    await change('new', 'third');
    now = now.add(const Duration(minutes: 1));
    final records = poster.records.length;

    // The sign-in password stayed on 'new' while the drive went on.
    expect(await change('new', 'third'), {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(records));
    // And 'old', which it had before, is still refused.
    expect(await change('new', 'old'),
        {_drive: DriveKeyChangeResult.reusedPassword});
  });

  test('the same password, or one the drive had before, is refused', () async {
    await driveWith('old');
    expect(await change('old', 'old'),
        {_drive: DriveKeyChangeResult.reusedPassword});

    await change('old', 'new');
    now = now.add(const Duration(minutes: 1));
    expect(await change('new', 'old'),
        {_drive: DriveKeyChangeResult.reusedPassword});
    expect(poster.records, hasLength(1));
  });

  test('a read-only drive is refused before anything is read or sent',
      () async {
    await driveWith('old');
    readOnly = true;

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.readOnly});
    expect(poster.records, isEmpty);
    verifyNever(() => arweave.getLatestDriveTx(any(), any(),
        maxRetries: any(named: 'maxRetries')));
  });

  test(
      'a record not readable yet writes nothing under the new key; it '
      'finishes once it is', () async {
    final drive = await driveWith('old');
    indexed = false;

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.waiting});
    expect(poster.drives, isEmpty);
    expect(await currentKeyOnDevice(), await drive.key.key.extractBytes());
    final saved = await db.driveDao.keyChange(_drive, profileKey: deviceKey);
    expect(saved!.step, DriveKeyChangeStep.posted);

    indexed = true;
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(1), reason: 'not posted again');
    expect(await currentKeyOnDevice(), poster.records.single.key.bytes);
  });

  test(
      'a sync while the record is on its way keeps the drive open on its '
      'old key: the record is this device\'s own', () async {
    final drive = await driveWith('old');
    indexed = false;
    await change('old', 'new');
    // Indexed now, but not read back yet: a sync finds it first.
    indexed = true;
    reader.refresh();

    final attempt = await unlocker.resolveForDiscovery(
      wallet: wallet,
      driveTx: drive.tx,
      data: drive.data,
      password: 'old',
      storedKey: (id) => db.driveDao.getStoredDriveKey(id, deviceKey),
      storedRing: (id) =>
          db.driveDao.getDriveKeyRing(id, profileKey: deviceKey),
      mayAskWallet: false,
    );

    expect(attempt.opened, isTrue);
    expect(await attempt.key!.key.extractBytes(),
        await drive.key.key.extractBytes());
    expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNotNull);
  });

  test('a record still missing an hour on is posted again, the same bytes',
      () async {
    await driveWith('old');
    indexed = false;
    await change('old', 'new');

    now = now.add(const Duration(minutes: 30));
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.waiting});
    expect(poster.records, hasLength(1));

    // Dropped: it never arrives.
    notYetIndexed.clear();
    now = now.add(const Duration(hours: 1));
    indexed = true;
    // Posted again; a sync doesn't wait to read it back, the next one does.
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.waiting});
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(2));
    expect(poster.records[1].key.id, poster.records[0].key.id);
    expect(poster.records[1].record.iv, poster.records[0].record.iv);
    expect(poster.records[1].record.data, poster.records[0].record.data);
  });

  test(
      'a change saved to one password holds back a change to another, '
      'never the same one', () async {
    await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = false;
    await change('old', 'new');

    Future<bool?> allows(String next) => changer.savedChangesAllow(
          wallet: wallet,
          profileKey: deviceKey,
          newPassword: next,
          driveIds: [_drive],
        );
    expect(await allows('other'), isFalse);
    expect(await allows('new'), isTrue);
  });

  test('signed out while resume reads the saved changes: nothing is sent',
      () async {
    await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = false;
    expect(
        await change('old', 'new'), {_drive: DriveKeyChangeResult.notPosted});
    now = now.add(const Duration(hours: 2));
    final attempts = poster.recordAttempts;

    // The sign-out lands while the saved changes are read.
    final resuming = changer.resume(wallet: wallet, profileKey: deviceKey);
    DriveKeyArgon2id.clearCache();
    await resuming;

    expect(poster.recordAttempts, attempts);
  });

  test(
      'an old change asked again after two more is not done: the current '
      'key is not the asked-for password\'s', () async {
    await driveWith('p0');
    expect(await change('p0', 'p1'), {_drive: DriveKeyChangeResult.done});
    now = now.add(const Duration(minutes: 1));
    expect(await change('p1', 'p2'), {_drive: DriveKeyChangeResult.done});
    now = now.add(const Duration(minutes: 1));
    final current = await currentKeyOnDevice();

    expect(
        await change('p0', 'p1'), isNot({_drive: DriveKeyChangeResult.done}));
    expect(await currentKeyOnDevice(), current);
  });

  test('opensLocked tells the drive\'s password from another', () async {
    await driveWith('old');

    expect(
        await changer
            .opensLocked(wallet: wallet, password: 'old', driveIds: [_drive]),
        {_drive: true});
    expect(
        await changer
            .opensLocked(wallet: wallet, password: 'other', driveIds: [_drive]),
        {_drive: false});
  });

  test(
      'opensLocked reads the records again: a drive changed since they were '
      'listed opens with its new password', () async {
    await driveWith('old');
    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});

    // This device listed the records before that change (as if another
    // device made it): its listing has none.
    final onChain = [...listed];
    listed.clear();
    reader.refresh();
    expect(await reader.recordsOf(owner, _drive), isEmpty);
    listed.addAll(onChain);

    expect(
        await changer
            .opensLocked(wallet: wallet, password: 'new', driveIds: [_drive]),
        {_drive: true});
  });

  test(
      'changed to the same password on another device first: done, and '
      'this device writes with the new key from now on, nothing posted',
      () async {
    final drive = await driveWith('old');
    const keyId = '7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
    // Their record (pending), and their entry under the new key.
    listed.add(await otherDeviceRecord(drive, 'new', 'theirs', keyId: keyId));
    final theirKey = await DriveKeyVersions.key(
      stretched: await kdf.stretch('new', owner),
      walletSignature: await ArDriveCrypto()
          .walletSignatureForDrive(wallet, _drive, DriveSignatureType.v2),
      driveId: _drive,
      keyId: keyId,
    );
    final box = await ArDriveCrypto().encrypt(
      Uint8List.fromList(utf8.encode(json.encode({
        'name': 'Drive',
        'rootFolderId': '11111111-1111-4111-8111-111111111111',
      }))),
      SecretKey(theirKey.bytes),
    );
    final entry = FakeDriveTx(
      id: 'their-entry',
      ownerAddress: owner,
      tags: {
        for (final t in drive.tx.tags) t.name: t.value,
        EntityTag.cipherIv: utils.encodeBytesToBase64(box.nonce),
        driveKeyIdTag: keyId,
      },
    );
    when(() => arweave.getLatestDriveTx(_drive, owner,
        maxRetries: any(named: 'maxRetries'))).thenAnswer((_) async => entry);
    when(() => arweave.getEntityDataBytes(entry.id,
            configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
        .thenAnswer(
            (_) async => Uint8List.fromList(box.concatenation(nonce: false)));
    expect(await currentKeyOnDevice(), await drive.key.key.extractBytes());

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});
    expect(poster.records, isEmpty);
    expect(poster.drives, isEmpty);
    expect(await currentKeyOnDevice(), theirKey.bytes);
  });

  test(
      'another device posted its record to the same password but not its '
      'entry yet: not done, nothing posted, the old key stays', () async {
    final drive = await driveWith('old');
    listed.add(await otherDeviceRecord(drive, 'new', 'theirs'));

    final result = await change('old', 'new');
    expect(result[_drive], isNot(DriveKeyChangeResult.done));
    expect(poster.records, isEmpty);
    expect(poster.drives, isEmpty);
    expect(await currentKeyOnDevice(), await drive.key.key.extractBytes());
  });

  test('a post that failed is saved and tried again', () async {
    final drive = await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = false;

    expect(
        await change('old', 'new'), {_drive: DriveKeyChangeResult.notPosted});
    expect(await currentKeyOnDevice(), await drive.key.key.extractBytes());
    expect((await db.driveDao.keyChange(_drive, profileKey: deviceKey))!.step,
        DriveKeyChangeStep.saved);

    // Its answer may only have been lost: a sync leaves it for the hour.
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.waiting});
    expect(poster.records, isEmpty);

    // The person asking again posts it now.
    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(1));
  });

  test(
      'Finish, asked for, posts a failed record again now; a sync would '
      'wait the hour', () async {
    await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = false;
    await change('old', 'new');
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.waiting});
    expect(poster.records, isEmpty);

    // Posted now; read back on the next pass, as any resume is.
    await changer.resume(wallet: wallet, profileKey: deviceKey, askedFor: true);
    expect(poster.records, hasLength(1));
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
  });

  test('a sync posts a failed record again once the hour is up', () async {
    await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = false;
    await change('old', 'new');

    now = now.add(const Duration(hours: 1));
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.waiting});
    expect(poster.records, hasLength(1));
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
  });

  test('a post that arrived though its answer was lost is not posted again',
      () async {
    await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = true;

    expect(
        await change('old', 'new'), {_drive: DriveKeyChangeResult.notPosted});
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(1));
  });

  test(
      'read back but the entry not written: the next visit writes it '
      'without looking for the record again', () async {
    await driveWith('old');
    poster.failNextDrive = true;

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.waiting});
    expect((await db.driveDao.keyChange(_drive, profileKey: deviceKey))!.step,
        DriveKeyChangeStep.confirmed);

    listed.clear();
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(1));
    expect(poster.drives, hasLength(1));
  });

  test('a sync resuming the change posts with the payer the person reviewed',
      () async {
    await driveWith('old');
    poster.failNextDrive = true;
    const paid = {'x-paid-by': 'someone-who-shares-credits'};

    expect(
        await changer.change(
          wallet: wallet,
          profileKey: deviceKey,
          currentPassword: 'old',
          newPassword: 'new',
          driveIds: [_drive],
          headers: paid,
        ),
        {_drive: DriveKeyChangeResult.waiting});
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
    expect(poster.drives, hasLength(1));
    expect(poster.headers.last, paid);
  });

  test(
      'a change already saved is continued for the same new password; '
      'another new password waits for it to finish', () async {
    await driveWith('old');
    indexed = false;
    await change('old', 'new');
    indexed = true;

    expect(await change('old', 'another'),
        {_drive: DriveKeyChangeResult.inProgress});
    expect(poster.records, hasLength(1));
    expect(await db.driveDao.hasKeyChange(_drive), isTrue);

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(1));
    expect(await anotherDevice('new'), isA<DriveKeyRecordsOpened>());
  });

  test(
      'a saved change is given up, unposted, once the password was changed '
      'elsewhere', () async {
    final drive = await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = false;
    await change('old', 'new');

    // Another device changes it meanwhile, not knowing this change.
    final elsewhere = await DriveKeyVersions.key(
      stretched: await kdf.stretch('elsewhere', owner),
      walletSignature: await ArDriveCrypto()
          .walletSignatureForDrive(wallet, _drive, DriveSignatureType.v2),
      driveId: _drive,
      keyId: '33333333-3333-4333-8333-333333333333',
    );
    final sealed = await DriveKeyVersions.seal(
      driveId: _drive,
      key: elsewhere,
      earlier: [
        DriveKeyVersion(originalDriveKeyId, await drive.key.key.extractBytes()),
      ],
    );
    listed.insert(
        0, recordTx('elsewhere-record', elsewhere.id, sealed.iv, sealed.data));

    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.superseded});
    expect(poster.records, isEmpty);
    expect(poster.drives, isEmpty);
    expect(await db.driveDao.hasKeyChange(_drive), isFalse);
  });

  test('the entry written carries a rename made elsewhere', () async {
    final drive = await driveWith('old');
    // Renamed on another device; this device hasn't synced it.
    final box = await ArDriveCrypto().encrypt(
      Uint8List.fromList(utf8.encode(json.encode({
        'name': 'Renamed elsewhere',
        'rootFolderId': '11111111-1111-4111-8111-111111111111',
      }))),
      drive.key.key,
    );
    final renamed = FakeDriveTx(
      id: 'renamed-entry',
      ownerAddress: owner,
      tags: {
        for (final t in drive.tx.tags) t.name: t.value,
        EntityTag.cipherIv: utils.encodeBytesToBase64(box.nonce),
      },
    );
    var latest = drive.tx;
    when(() => arweave.getLatestDriveTx(_drive, owner,
        maxRetries: any(named: 'maxRetries'))).thenAnswer((_) async => latest);
    when(() => arweave.getEntityDataBytes(renamed.id,
            configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
        .thenAnswer(
            (_) async => Uint8List.fromList(box.concatenation(nonce: false)));
    latest = renamed;

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});
    expect(poster.drives.single.entity.name, 'Renamed elsewhere');
    expect((await db.driveDao.driveById(driveId: _drive).getSingle()).name,
        'Renamed elsewhere');
  });

  test('only the tab that owns the database changes a password', () async {
    await driveWith('old');
    changer = DrivePasswordChange(
      driveDao: db.driveDao,
      unlocker: unlocker,
      records: reader,
      arweave: arweave,
      poster: poster,
      argon2id: kdf,
      ownsDatabase: () => false,
    );

    expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.otherTab});
    expect(poster.records, isEmpty);
  });

  test(
      'a sync nobody started never asks a browser wallet to sign; the '
      'change goes on when the person acts', () async {
    await driveWith('old');
    poster
      ..failNextRecord = true
      ..arrives = false;
    await change('old', 'new');
    final wander = FakeWander(wallet).wallet;

    expect(
        await changer.resume(
            wallet: wander, profileKey: deviceKey, mayAskWallet: false),
        {_drive: DriveKeyChangeResult.waiting});
    expect(poster.records, isEmpty);

    // The person acts: Finish enters the same new password.
    expect(
        await changer.change(
          wallet: wander,
          profileKey: deviceKey,
          currentPassword: 'old',
          newPassword: 'new',
          driveIds: [_drive],
        ),
        {_drive: DriveKeyChangeResult.done});
  });

  test('one drive that fails does not hide the others', () async {
    await driveWith('old');
    // A failure nothing else catches.
    changer = build(
        isReadOnly: (id) =>
            id == 'other-drive' ? throw StateError('boom') : false);

    final results = await changer.change(
      wallet: wallet,
      profileKey: deviceKey,
      currentPassword: 'old',
      newPassword: 'new',
      driveIds: ['other-drive', _drive],
    );
    expect(results, {
      'other-drive': DriveKeyChangeResult.unavailable,
      _drive: DriveKeyChangeResult.done,
    });
  });

  test('with nothing saved, resuming does nothing', () async {
    expect(
        await changer.resume(wallet: wallet, profileKey: deviceKey), isEmpty);
  });

  test('the record tags name the drive, the key and the cipher', () async {
    final change = DriveKeyChangeInProgress(
      driveId: _drive,
      key: DriveKeyVersion(
          '11111111-1111-4111-8111-111111111111', List.filled(32, 1)),
      record: SealedDriveKeyRecord('11111111-1111-4111-8111-111111111111',
          Uint8List(12), Uint8List(1040)),
      step: DriveKeyChangeStep.saved,
      createdAt: DateTime.utc(2026, 12, 7),
    );
    final item = DataItem.withBlobData(data: change.record.data);
    addDriveKeyRecordTags(item, change, appVersion: '3.0.0');
    final tags = {
      for (final t in item.tags)
        utf8.decode(utils.decodeBase64ToBytes(t.name)):
            utf8.decode(utils.decodeBase64ToBytes(t.value)),
    };

    expect(tags, containsPair('ArFS', '0.15'));
    expect(tags, containsPair('Entity-Type', 'drive-key'));
    expect(tags, containsPair('Drive-Id', _drive));
    expect(tags,
        containsPair('Drive-Key-Id', '11111111-1111-4111-8111-111111111111'));
    expect(tags, containsPair('Drive-Key-Derivation', 'argon2id-v1'));
    expect(tags, containsPair('Signature-Type', '2'));
    expect(tags, containsPair('Cipher', 'AES256-GCM'));
    expect(tags, containsPair('Cipher-IV', 'AAAAAAAAAAAAAAAA'));
    expect(tags, containsPair('Content-Type', 'application/octet-stream'));
    expect(tags, containsPair('Unix-Time', '1796601600'));
  });

  test('the reviewed payment headers go with both posts', () async {
    await driveWith('old');
    final results = await changer.change(
      wallet: wallet,
      profileKey: deviceKey,
      currentPassword: 'old',
      newPassword: 'new',
      driveIds: [_drive],
      headers: const {'x-paid-by': 'sharer'},
    );
    expect(results, {_drive: DriveKeyChangeResult.done});
    expect(poster.headers, [
      {'x-paid-by': 'sharer'},
      {'x-paid-by': 'sharer'},
    ]);
  });

  group('review fixes', () {
    test(
        'a failed switch is read with the new key again on the next try: '
        'an unmatched file is walked again', () async {
      await driveWith('old');
      await db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
            fileId: 'unmatched-file',
            driveId: _drive,
            name: 'file',
            parentFolderId: 'root',
            size: 1,
            lastModifiedDate: DateTime(2026),
            metadataTxId: 'meta-unmatched',
            dataTxId: 'data-unmatched',
            action: 'create',
            dataDriveKeyId: const Value(FileEntity.dataKeyUnmatched),
          ));
      await db.driveDao.writeToDrive(const DrivesCompanion(
          id: Value(_drive), lastBlockHeight: Value(100)));
      Future<int?> position() async =>
          (await db.driveDao.driveById(driveId: _drive).getSingle())
              .lastBlockHeight;
      var fail = true;
      changer.debugInSwitch = (_) async {
        if (fail) {
          fail = false;
          throw StateError('disk full');
        }
      };

      expect(
          await change('old', 'new'), {_drive: DriveKeyChangeResult.waiting});
      expect(await position(), 100);

      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.done});
      expect(await position(), 0);
    });

    test(
        'signed out as a switch fails: nothing of the account goes back into '
        'memory', () async {
      await driveWith('old');
      // Kept for the session: its key lives in memory.
      await db.driveDao.forgetDriveKey(_drive, deviceKey);
      changer.debugInSwitch = (_) async {
        DriveKeyArgon2id.clearCache();
        await db.driveDao.clearSessionMemory();
        throw StateError('disk full');
      };

      await change('old', 'new');
      final held = await db.driveDao.driveKeyMemory(_drive);
      expect(held.key, isNull);
      expect(held.ring, isNull);
    });

    test('detached as a change is prepared: nothing is saved or sent',
        () async {
      await driveWith('old');
      var calls = 0;
      changer = build(isReadOnly: (_) {
        if (calls++ == 0) unawaited(db.driveDao.detachDrive(_drive));
        return false;
      });

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.unavailable});
      expect(poster.recordAttempts, 0);
    });

    test('detached once its change is saved: the record is never sent',
        () async {
      await driveWith('old');
      onPage = () async {
        if (await db.driveDao.hasKeyChange(_drive)) {
          await db.driveDao.detachDrive(_drive);
        }
      };

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.unavailable});
      expect(poster.recordAttempts, 0);
    });

    test(
        'local writes that fail leave the old key in use, and the next try '
        'finishes', () async {
      final drive = await driveWith('old');
      var fail = true;
      changer.debugInSwitch = (_) async {
        if (fail) {
          fail = false;
          throw StateError('disk full');
        }
      };

      expect(
          await change('old', 'new'), {_drive: DriveKeyChangeResult.waiting});
      final old = await drive.key.key.extractBytes();
      expect(await currentKeyOnDevice(), old);
      final inMemory = await db.driveDao.getDriveKeyFromMemory(_drive);
      if (inMemory != null) expect(await inMemory.key.extractBytes(), old);
      final ring =
          await db.driveDao.getDriveKeyRing(_drive, profileKey: deviceKey);
      expect(ring!.current.bytes, old);

      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.done});
      expect(await currentKeyOnDevice(), isNot(old));
    });

    test('a sync never waits on a change the person is making', () async {
      await driveWith('old');
      poster.holdRecord = Completer<void>();
      final asked = change('old', 'new');
      await pumpEventQueue();

      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.waiting});
      poster.holdRecord!.complete();
      expect(await asked, {_drive: DriveKeyChangeResult.done});
    });

    test('signed out as a change is prepared: nothing is saved or sent',
        () async {
      await driveWith('old');
      var calls = 0;
      changer = build(isReadOnly: (_) {
        if (calls++ == 0) DriveKeyArgon2id.clearCache();
        return false;
      });

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.unavailable});
      expect(await db.driveDao.hasKeyChange(_drive), isFalse);
      expect(poster.recordAttempts, 0);
    });

    test('a change replaced while its entry is posted is not written back',
        () async {
      final drive = await driveWith('old');
      poster.duringDrive = () async {
        final mine =
            (await db.driveDao.keyChange(_drive, profileKey: deviceKey))!;
        await db.driveDao.saveKeyChange(
          DriveKeyChangeInProgress(
            driveId: _drive,
            key: DriveKeyVersion(
                '9f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b19', List.filled(32, 7)),
            record: mine.record,
            step: DriveKeyChangeStep.saved,
            createdAt: mine.createdAt,
          ),
          profileKey: deviceKey,
        );
      };

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.unavailable});
      expect(await currentKeyOnDevice(), await drive.key.key.extractBytes());
    });
    test('a sync never waits to read back a record it just posted', () async {
      await driveWith('old');
      poster
        ..failNextRecord = true
        ..arrives = false;
      await change('old', 'new');
      now = now.add(const Duration(hours: 1));
      sleeps = 0;

      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.waiting});
      expect(poster.recordAttempts, 2);
      expect(sleeps, 0);
    });

    test('a post whose answer was lost is not sent again by a sync', () async {
      await driveWith('old');
      indexed = false;
      poster.failNextRecord = true;

      expect(
          await change('old', 'new'), {_drive: DriveKeyChangeResult.notPosted});
      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.waiting});
      expect(poster.recordAttempts, 1);
    });

    test('resuming reads the change again: one finished meanwhile is left',
        () async {
      await driveWith('old');
      indexed = false;
      await change('old', 'new');
      indexed = true;
      changer.debugInResumeSlot = (id) => db.driveDao.deleteKeyChange(id);

      // Given up elsewhere: its key isn't the drive's, so not done.
      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.unavailable});
      expect(poster.drives, isEmpty);
    });

    test('a change asked for never takes the result of another one', () async {
      await driveWith('old');
      poster.holdRecord = Completer<void>();
      final first = change('old', 'new');
      await pumpEventQueue();
      final second = change('old', 'other');
      await pumpEventQueue();
      poster.holdRecord!.complete();

      expect(await first, {_drive: DriveKeyChangeResult.done});
      expect(await second, isNot({_drive: DriveKeyChangeResult.done}));
      expect(poster.records, hasLength(1));
    });

    test(
        'an earlier password is not the current one, even on a device '
        'holding the current key', () async {
      await driveWith('old');
      await change('old', 'new');
      now = now.add(const Duration(minutes: 1));
      await change('new', 'newer');
      now = now.add(const Duration(minutes: 1));

      expect(await change('new', 'newest'),
          {_drive: DriveKeyChangeResult.otherPassword});
      expect(poster.records, hasLength(2));
    });

    test('the new key is not used for writes until its entry is posted',
        () async {
      final drive = await driveWith('old');
      poster.failNextDrive = true;

      expect(
          await change('old', 'new'), {_drive: DriveKeyChangeResult.waiting});
      final old = await drive.key.key.extractBytes();
      final inMemory = await db.driveDao.getDriveKeyFromMemory(_drive);
      if (inMemory != null) {
        expect(await inMemory.key.extractBytes(), old);
      }
      final ring =
          await db.driveDao.getDriveKeyRing(_drive, profileKey: deviceKey);
      expect(ring!.current.bytes, old);
    });

    test(
        'detached while its record is posted: unavailable, not waiting on a '
        'change that is gone', () async {
      await driveWith('old');
      indexed = false; // the record isn't listed yet
      final hold = poster.holdRecord = Completer<void>();
      final changing = change('old', 'new');
      while (poster.recordAttempts == 0) {
        await pumpEventQueue();
      }
      await db.driveDao.detachDrive(_drive);
      hold.complete();

      expect(await changing, {_drive: DriveKeyChangeResult.unavailable});
      expect(poster.drives, isEmpty);
    });

    test('a drive detached while its entry is posted is not written back',
        () async {
      await driveWith('old');
      poster.duringDrive = () => db.driveDao.detachDrive(_drive);

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.unavailable});
      expect(await db.driveDao.driveById(driveId: _drive).getSingleOrNull(),
          isNull);
    });

    test(
        'signed out while the entry is posted: nothing is written, and the '
        'entry already posted is not posted again', () async {
      final drive = await driveWith('old');
      poster.duringDrive = () async => DriveKeyArgon2id.clearCache();

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.unavailable});
      expect(await currentKeyOnDevice(), await drive.key.key.extractBytes());
      expect(poster.drives, hasLength(1));

      // Arweave now shows that entry, under the new key.
      final posted = poster.drives.single;
      final box = await ArDriveCrypto().encrypt(
        Uint8List.fromList(utf8.encode(json.encode({
          'name': posted.entity.name,
          'rootFolderId': posted.entity.rootFolderId,
        }))),
        SecretKey(posted.key),
      );
      final entry = FakeDriveTx(
        id: 'posted-entry',
        ownerAddress: owner,
        tags: {
          for (final t in drive.tx.tags) t.name: t.value,
          EntityTag.cipherIv: utils.encodeBytesToBase64(box.nonce),
          driveKeyIdTag: posted.entity.driveKeyId!,
        },
      );
      when(() => arweave.getLatestDriveTx(_drive, owner,
          maxRetries: any(named: 'maxRetries'))).thenAnswer((_) async => entry);
      when(() => arweave.getEntityDataBytes(entry.id,
              configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
          .thenAnswer(
              (_) async => Uint8List.fromList(box.concatenation(nonce: false)));
      poster.duringDrive = null;

      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.done});
      expect(poster.drives, hasLength(1));
      expect(await currentKeyOnDevice(), posted.key);
    });
  });

  // Two devices that change one password at once.
  group('changed on two devices at once', () {
    test('the greater key id wins, as for the current key: this one finishes',
        () async {
      final drive = await driveWith('old');
      final theirs = await otherDeviceRecord(drive, 'theirs', 'theirs',
          keyId: '00000000-0000-4000-8000-000000000001');
      onPage = () async {
        if (poster.records.isNotEmpty && !listed.contains(theirs)) {
          listed.add(theirs);
        }
      };

      expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});
      expect(poster.drives, hasLength(1));
    });

    test(
        'the tie-break holds when this post\'s answer was lost: its record, '
        'found by its bytes, wins', () async {
      final drive = await driveWith('old');
      final theirs = await otherDeviceRecord(drive, 'theirs', 'theirs',
          keyId: '00000000-0000-4000-8000-000000000001');
      poster.failNextRecord = true;
      onPage = () async {
        if (poster.records.isNotEmpty && !listed.contains(theirs)) {
          listed.add(theirs);
        }
      };

      expect(
          await change('old', 'new'), {_drive: DriveKeyChangeResult.notPosted});
      expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
          {_drive: DriveKeyChangeResult.done});
      expect(poster.drives, hasLength(1));
    });

    test('a greater one elsewhere wins: this one gives up, nothing written',
        () async {
      final drive = await driveWith('old');
      final theirs = await otherDeviceRecord(drive, 'theirs', 'theirs',
          keyId: 'ffffffff-ffff-4fff-bfff-ffffffffffff');
      onPage = () async {
        if (poster.records.isNotEmpty && !listed.contains(theirs)) {
          listed.add(theirs);
        }
      };

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.superseded});
      expect(poster.drives, isEmpty);
      expect(await db.driveDao.hasKeyChange(_drive), isFalse);
    });

    test(
        'a drive already switched to a key this change does not know: it '
        'gives up rather than fork', () async {
      final drive = await driveWith('old');
      final switched = FakeDriveTx(
        id: 'switched-elsewhere',
        ownerAddress: owner,
        tags: {
          for (final t in drive.tx.tags) t.name: t.value,
          driveKeyIdTag: '5b6c7d8e-9f0a-4b1c-8d2e-3f4a5b6c7d8e',
        },
      );
      onPage = () async {
        if (poster.records.isNotEmpty) {
          when(() => arweave.getLatestDriveTx(_drive, owner,
                  maxRetries: any(named: 'maxRetries')))
              .thenAnswer((_) async => switched);
        }
      };

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.superseded});
      expect(poster.drives, isEmpty);
    });

    test(
        'a first change under way elsewhere: this password may be the old '
        'one, and nothing is sent', () async {
      final drive = await driveWith('old');
      listed.add(await otherDeviceRecord(drive, 'theirs', 'other-pending'));

      expect(await change('old', 'new'),
          {_drive: DriveKeyChangeResult.otherPassword});
      expect(poster.records, isEmpty);
    });

    test(
        'a later change under way elsewhere: changed on another device, not '
        '"Unlock it first"', () async {
      final drive = await driveWith('old');
      await change('old', 'mid');
      now = now.add(const Duration(minutes: 1));
      listed.add(await otherDeviceRecord(drive, 'theirs', 'other-pending'));

      expect(await change('mid', 'new'),
          {_drive: DriveKeyChangeResult.superseded});
      expect(poster.records, hasLength(1));
    });

    test('the loser\'s record left behind no longer blocks a change', () async {
      final drive = await driveWith('old');
      listed.add(await otherDeviceRecord(drive, 'theirs', 'orphan',
          minedAt: now.subtract(const Duration(hours: 2))));

      expect(await change('old', 'new'), {_drive: DriveKeyChangeResult.done});
      expect(await anotherDevice('new'), isA<DriveKeyRecordsOpened>());
    });
  });

  group('a change of several drives cut short', () {
    const second = '7a39b9e0-cc98-42cb-bae0-5888eca78886';

    Future<Map<String, DriveKeyChangeResult>> changeBoth({
      Future<void> Function(Map<String, DriveKeyChangeResult>, Set<String>)?
          onSaved,
    }) =>
        changer.change(
          wallet: wallet,
          profileKey: deviceKey,
          currentPassword: 'old',
          newPassword: 'new',
          driveIds: [_drive, second],
          onSaved: onSaved,
        );

    Future<Set<String>> savedIds() async => {
          for (final c in await db.driveDao.keyChanges(profileKey: deviceKey))
            c.driveId
        };

    test('every change is saved before the first is sent', () async {
      await driveWith('old');
      await driveWith('old', id: second);
      Set<String>? savedThen;
      Set<String>? told;
      int? sentThen;

      final results = await changeBoth(onSaved: (settled, saved) async {
        savedThen = await savedIds();
        told = saved;
        sentThen = poster.recordAttempts;
        expect(settled, isEmpty);
      });

      expect(savedThen, {_drive, second});
      expect(told, {_drive, second});
      expect(sentThen, 0);
      expect(results, {
        _drive: DriveKeyChangeResult.done,
        second: DriveKeyChangeResult.done,
      });
    });

    test(
        'closed while the first drive is sent: the next session finishes '
        'every drive, without either password', () async {
      await driveWith('old');
      await driveWith('old', id: second);
      poster.holdRecord = Completer<void>();
      unawaited(changeBoth());
      while (poster.recordAttempts == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      // The tab is gone: a new one, with what is on disk.
      poster.holdRecord = null;
      now = now.add(const Duration(hours: 2));
      final next = build();
      for (var pass = 0; pass < 2; pass++) {
        await next.resume(wallet: wallet, profileKey: deviceKey);
      }

      expect(await savedIds(), isEmpty);
      for (final id in [_drive, second]) {
        final ring =
            await db.driveDao.getDriveKeyRing(id, profileKey: deviceKey);
        expect(ring!.keys, hasLength(2), reason: id);
      }
      expect({for (final d in poster.drives) d.entity.id}, {_drive, second});
    });

    test('a refused drive is told, and the other is saved and changed',
        () async {
      await driveWith('old');
      await driveWith('another', id: second);
      Map<String, DriveKeyChangeResult>? settledThen;

      final results = await changeBoth(onSaved: (settled, saved) async {
        settledThen = settled;
        expect(saved, {_drive});
      });

      expect(settledThen, {second: DriveKeyChangeResult.otherPassword});
      expect(results, {
        _drive: DriveKeyChangeResult.done,
        second: DriveKeyChangeResult.otherPassword,
      });
    });

    test('what runs once they are saved failing stops nothing', () async {
      await driveWith('old');
      await driveWith('old', id: second);
      final results =
          await changeBoth(onSaved: (_, __) async => throw StateError('no'));
      expect(results.values, everyElement(DriveKeyChangeResult.done));
    });

    test('a sync that finishes one first: it is done, and sent once', () async {
      await driveWith('old');
      await driveWith('old', id: second);
      final results = await changeBoth(onSaved: (_, __) async {
        for (var pass = 0; pass < 2; pass++) {
          await changer.resume(wallet: wallet, profileKey: deviceKey);
        }
      });
      expect(results.values, everyElement(DriveKeyChangeResult.done));
      expect(poster.recordAttempts, 2);
    });

    test('a save that fails keeps none of them', () async {
      await driveWith('old');
      await driveWith('old', id: second);
      DriveKeyChangeInProgress changeOf(String id) => DriveKeyChangeInProgress(
            driveId: id,
            key: DriveKeyVersion(
                '9f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b19', List.filled(32, 7)),
            record: SealedDriveKeyRecord('9f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b19',
                Uint8List(12), Uint8List(40)),
            step: DriveKeyChangeStep.saved,
            createdAt: now,
          );
      for (final key in [deviceKey, null]) {
        // On disk, then in memory: the second drive's write fails.
        var checks = 0;
        await expectLater(
          db.driveDao.saveKeyChanges(
            [changeOf(_drive), changeOf(second)],
            profileKey: key,
            onlyIf: () => ++checks > 3 || (key != null && checks > 1)
                ? throw StateError('disk full')
                : true,
          ),
          throwsStateError,
        );
        expect(await savedIds(), isEmpty);
      }
    });

    test('a change saved first by another call is never replaced', () async {
      await driveWith('old');
      DriveKeyChangeInProgress changeTo(String keyId) =>
          DriveKeyChangeInProgress(
            driveId: _drive,
            key: DriveKeyVersion(keyId, List.filled(32, 7)),
            record: SealedDriveKeyRecord(keyId, Uint8List(12), Uint8List(40)),
            step: DriveKeyChangeStep.saved,
            createdAt: now,
          );
      const first = '9f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b19';
      await db.driveDao.saveKeyChange(changeTo(first), profileKey: deviceKey);
      expect(
          await db.driveDao.saveKeyChanges(
              [changeTo('8f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b18')],
              profileKey: deviceKey),
          isEmpty);
      expect(await db.driveDao.keyChangeKeyId(_drive), first);
    });
  });
}
