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

  @override
  Future<String> postRecord(
      DriveKeyChangeInProgress change, Wallet wallet) async {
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
      DriveEntity entity, SecretKey key, Wallet wallet) async {
    if (failNextDrive) {
      failNextDrive = false;
      throw Exception('offline');
    }
    drives.add((entity: entity, key: await key.extractBytes()));
    return 'posted-drive-${_count++}';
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
      String txId, String keyId, Uint8List iv, Uint8List body) {
    final tx = FakeDriveTx(
      id: txId,
      ownerAddress: owner,
      tags: {
        EntityTag.entityType: EntityTypeTag.driveKey,
        EntityTag.driveId: _drive,
        driveKeyIdTag: keyId,
        EntityTag.cipher: 'AES256-GCM',
        EntityTag.cipherIv: utils.encodeBytesToBase64(iv),
      },
    );
    bodies[tx.id] = body;
    return tx;
  }

  DrivePasswordChange build() => DrivePasswordChange(
        driveDao: db.driveDao,
        unlocker: unlocker,
        records: reader,
        arweave: arweave,
        poster: poster,
        argon2id: kdf,
        isReadOnly: (_) => readOnly,
        readBackWaits: const [Duration.zero, Duration.zero],
        sleep: (_) async {},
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
    now = DateTime.utc(2026, 12, 7, 10);
    reader = DriveKeyRecordReader(
      page: (owner, {driveId, required after}) async {
        if (indexed) {
          listed.insertAll(0, notYetIndexed.reversed);
          notYetIndexed.clear();
        }
        return (transactions: [...listed], nextCursor: null);
      },
      body: (txId) async => bodies[txId]!,
    );
    unlocker = DriveUnlocker(
      crypto: ArDriveCrypto(),
      arweave: arweave,
      driveDao: db.driveDao,
      session: DriveUnlockSession(),
      argon2id: kdf,
      keyRecords: reader,
    );
    poster = _FakePoster((change, txId) => notYetIndexed.add(
        recordTx(txId, change.key.id, change.record.iv, change.record.data)));
    changer = build();
  });

  tearDown(() async {
    DriveKeyArgon2id.clearCache();
    await db.close();
  });

  /// A drive made with [password], on chain and on this device.
  Future<PrivateDriveFixture> driveWith(String password) async {
    final drive = await makeArgon2idPrivateDrive(
        wallet: wallet, driveId: _drive, password: password, kdf: kdf);
    when(() => arweave.getLatestDriveTx(_drive, owner,
            maxRetries: any(named: 'maxRetries')))
        .thenAnswer((_) async => drive.tx);
    when(() => arweave.getEarliestDriveTx(_drive, owner,
            maxRetries: any(named: 'maxRetries')))
        .thenAnswer((_) async => drive.tx);
    when(() => arweave.getEntityDataBytes(drive.tx.id,
            configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
        .thenAnswer((_) async => drive.data);
    await db.driveDao.writeDriveEntity(
      name: 'Drive',
      entity: DriveEntity(
        id: _drive,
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
    expect(await changer.resume(wallet: wallet, profileKey: deviceKey),
        {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(2));
    expect(poster.records[1].key.id, poster.records[0].key.id);
    expect(poster.records[1].record.iv, poster.records[0].record.iv);
    expect(poster.records[1].record.data, poster.records[0].record.data);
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

  test('a change already saved is continued, not started over', () async {
    await driveWith('old');
    indexed = false;
    await change('old', 'new');

    indexed = true;
    expect(await change('old', 'another'), {_drive: DriveKeyChangeResult.done});
    expect(poster.records, hasLength(1));
    expect(await anotherDevice('new'), isA<DriveKeyRecordsOpened>());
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
}
