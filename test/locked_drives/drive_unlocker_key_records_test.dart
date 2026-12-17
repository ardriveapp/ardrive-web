import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Selectable;
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/locked_drives/domain/drive_key_records.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/locked_drives/domain/user_drive_discovery.dart';
import 'package:ardrive/locked_drives/domain/locked_drive.dart';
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
const _keyId1 = '11111111-1111-4111-8111-111111111111';
const _keyId2 = '22222222-2222-4222-8222-222222222222';
const _junkKeyId = '99999999-9999-4999-8999-999999999999';

/// Opening a drive whose password was changed (docs/ArweaveFS.md, "Drive
/// key versions"). Records decide which key is current, never the drive's
/// own entry, and a failure to read them is never a wrong password.
/// Holds an Unlock part way through storing its key, until [release].
class _PausedDriveDao extends DriveDao {
  _PausedDriveDao(super.db);

  final paused = Completer<void>();
  final release = Completer<void>();

  /// When set, the first key put in memory waits for [memoryRelease].
  bool pauseMemory = false;
  final memoryPaused = Completer<void>();
  final memoryRelease = Completer<void>();
  bool rowWritten = false;

  /// Completes when a second key is put in memory: with the first one
  /// paused, that is another writer's first write.
  final secondMemoryPut = Completer<void>();
  var _memoryPuts = 0;

  @override
  Future<void> putDriveKeyInMemory({
    required String driveID,
    required DriveKey driveKey,
  }) async {
    if (++_memoryPuts == 2) secondMemoryPut.complete();
    if (pauseMemory && !memoryPaused.isCompleted) {
      memoryPaused.complete();
      await memoryRelease.future;
    }
    return super.putDriveKeyInMemory(driveID: driveID, driveKey: driveKey);
  }

  @override
  Future<void> writeDriveEntity({
    required String name,
    required DriveEntity entity,
    DriveKey? driveKey,
    SecretKey? profileKey,
  }) async {
    rowWritten = true;
    if (!paused.isCompleted) paused.complete();
    await release.future;
    return super.writeDriveEntity(
        name: name, entity: entity, driveKey: driveKey, profileKey: profileKey);
  }
}

/// Runs [onRing] when a key ring is read.
class _RingHookDriveDao extends DriveDao {
  _RingHookDriveDao(super.db);

  Future<void> Function()? onRing;
  Future<void> Function()? onDrop;
  void Function()? onDriveRead;

  @override
  Selectable<Drive> driveById({required String driveId}) {
    final hook = onDriveRead;
    onDriveRead = null;
    hook?.call();
    return super.driveById(driveId: driveId);
  }

  @override
  Future<void> dropDriveKeyFromMemory(DriveID driveId) async {
    await super.dropDriveKeyFromMemory(driveId);
    final hook = onDrop;
    onDrop = null;
    await hook?.call();
  }

  @override
  Future<DriveKeyRing?> getDriveKeyRing(
    DriveID driveId, {
    SecretKey? profileKey,
  }) async {
    final hook = onRing;
    onRing = null;
    await hook?.call();
    return super.getDriveKeyRing(driveId, profileKey: profileKey);
  }
}

void main() {
  late SignatureCounter signer;
  late Wallet wallet;
  late String owner;
  late MockArweaveService arweave;
  late Database db;
  late DriveUnlockSession session;
  late CountingArgon2id argon2;
  late DriveKeyArgon2id kdf;
  late DriveUnlocker unlocker;
  late DriveKeyRecordReader reader;
  final deviceKey = SecretKey(List.filled(32, 7));

  late List<TransactionCommonMixin> posted;
  late Map<String, Uint8List> bodies;
  late bool listingFails;
  late Set<String> unreadableBodies;
  // Bodies a gateway hands back empty, with a success status.
  late Set<String> cutShortBodies;
  // Data sizes as indexed, for bodies too big to be records.
  late Map<String, int> declaredSizes;

  /// Runs while a listing is read: what lands meanwhile.
  Future<void> Function()? onListed;
  // The key ids a drive entry names on chain, and whether asking fails.
  late Set<String> namedOnChain;
  late bool namedFails;
  late int namedAsked;
  // Listing pages read.
  late int pagesRead;
  var txCount = 0;

  setUpAll(() => registerFallbackValue(getTestWallet()));

  setUp(() async {
    DriveKeyArgon2id.clearCache();
    signer = SignatureCounter(json.decode(getWalletString));
    wallet = signer.wallet;
    owner = await wallet.getAddress();
    arweave = MockArweaveService();
    db = getTestDb();
    session = DriveUnlockSession();
    argon2 = CountingArgon2id();
    kdf = DriveKeyArgon2id(sealing: Sealing(argon2id: argon2));
    posted = [];
    bodies = {};
    listingFails = false;
    unreadableBodies = {};
    cutShortBodies = {};
    declaredSizes = {};
    onListed = null;
    namedOnChain = {};
    namedFails = false;
    namedAsked = 0;
    pagesRead = 0;
    reader = DriveKeyRecordReader(
      keyIdsNamedOnChain: (owner, driveId, keyIds) async {
        namedAsked++;
        if (namedFails) throw Exception('offline');
        return keyIds.toSet().intersection(namedOnChain);
      },
      page: (owner, {driveId, required after}) async {
        pagesRead++;
        if (listingFails) throw Exception('offline');
        await onListed?.call();
        return (transactions: posted, nextCursor: null);
      },
      body: (txId) async {
        if (unreadableBodies.contains(txId)) throw Exception('offline');
        if (cutShortBodies.contains(txId)) return Uint8List(0);
        return bodies[txId]!;
      },
      declaredSize: (txId) async => declaredSizes[txId],
    );
    unlocker = DriveUnlocker(
      crypto: ArDriveCrypto(),
      arweave: arweave,
      driveDao: db.driveDao,
      session: session,
      argon2id: kdf,
      keyRecords: reader,
    );
  });

  tearDown(() async {
    DriveKeyArgon2id.clearCache();
    await db.close();
  });

  Future<Uint8List> signature() => ArDriveCrypto()
      .walletSignatureForDrive(wallet, _drive, DriveSignatureType.v2);

  /// The key a change to [password] introduces under [keyId].
  Future<DriveKeyVersion> changedKey(String password, String keyId) async =>
      DriveKeyVersions.key(
        stretched: await kdf.stretch(password, owner),
        walletSignature: await signature(),
        driveId: _drive,
        keyId: keyId,
      );

  TransactionCommonMixin recordTx(String keyId, Uint8List iv, Uint8List body) {
    final tx = FakeDriveTx(
      id: 'record-${txCount++}',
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

  /// Posts the record of a change to [password]. Newest first, as listed.
  Future<DriveKeyVersion> change(
    String password,
    String keyId,
    List<DriveKeyVersion> earlier,
  ) async {
    final key = await changedKey(password, keyId);
    final sealed = await DriveKeyVersions.seal(
        driveId: _drive, key: key, earlier: earlier);
    posted.insert(0, recordTx(keyId, sealed.iv, sealed.data));
    return key;
  }

  void postJunkRecord() => posted.insert(
      0,
      recordTx(
          _junkKeyId, Uint8List(12), Uint8List.fromList(List.filled(64, 9))));

  /// The drive's entry written under [key]: what a change rewrites.
  Future<PrivateDriveFixture> entryUnder(
    SecretKey key, {
    String name = 'Renamed',
    String? keyId,
  }) async {
    final box = await ArDriveCrypto().encrypt(
      Uint8List.fromList(utf8.encode(json.encode({
        'name': name,
        'rootFolderId': '11111111-1111-4111-8111-111111111111',
      }))),
      key,
    );
    return PrivateDriveFixture(
      driveId: _drive,
      tx: FakeDriveTx(
        id: 'drive-tx-new-${txCount++}',
        ownerAddress: owner,
        tags: {
          EntityTag.arFs: '0.15',
          EntityTag.entityType: EntityTypeTag.drive,
          EntityTag.driveId: _drive,
          EntityTag.drivePrivacy: DrivePrivacyTag.private,
          EntityTag.driveAuthMode: DriveAuthModeTag.password,
          EntityTag.signatureType: DriveSignatureType.v2.value,
          if (keyId != null) driveKeyIdTag: keyId,
          EntityTag.cipher: 'AES256-GCM',
          EntityTag.cipherIv: utils.encodeBytesToBase64(box.nonce),
          EntityTag.unixTime: '1790000500',
        },
      ),
      data: Uint8List.fromList(box.concatenation(nonce: false)),
      key: DriveKey(key, true),
    );
  }

  /// The drive's history is [entries], oldest first: each read returns the
  /// ones the keys it is given open, as the gateway read does.
  void historyOf(List<PrivateDriveFixture> entries) {
    when(() => arweave.getDriveEntityRevisions(_drive,
            ownerAddress: owner,
            driveKey: any(named: 'driveKey'),
            moreDriveKeys: any(named: 'moreDriveKeys')))
        .thenAnswer((invocation) async {
      final keys = [
        invocation.namedArguments[#driveKey] as SecretKey,
        ...invocation.namedArguments[#moreDriveKeys] as List<SecretKey>,
      ];
      final revisions = <DriveEntity>[];
      for (final entry in entries) {
        for (final key in keys) {
          try {
            revisions.add(await DriveEntity.fromTransaction(
                entry.tx, ArDriveCrypto(), entry.data, key));
            break;
          } on EntityTransactionParseException {
            // Not this key.
          }
        }
      }
      return revisions;
    });
  }

  Future<PrivateDriveFixture> createdWith(String password) =>
      makeArgon2idPrivateDrive(
          wallet: wallet,
          driveId: _drive,
          password: password,
          kdf: kdf,
          name: 'Created');

  /// What a gateway answers: [first] is the drive as created, [latest] its
  /// newest entry.
  void onChain({
    required PrivateDriveFixture first,
    required PrivateDriveFixture latest,
  }) {
    when(() => arweave.getEarliestDriveTx(_drive, owner,
            maxRetries: any(named: 'maxRetries')))
        .thenAnswer((_) async => first.tx);
    when(() => arweave.getLatestDriveTx(_drive, owner,
            maxRetries: any(named: 'maxRetries')))
        .thenAnswer((_) async => latest.tx);
    for (final entry in [first, latest]) {
      when(() => arweave.getEntityDataBytes(entry.tx.id,
              configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
          .thenAnswer((_) async => entry.data);
    }
  }

  Future<DriveKeyVersion> originalOf(PrivateDriveFixture drive) async =>
      DriveKeyVersion(originalDriveKeyId, await drive.key.key.extractBytes());

  Future<DriveKeyAttempt> attempt(
          PrivateDriveFixture latest, String password) =>
      unlocker.tryPassword(
          wallet: wallet,
          driveTx: latest.tx,
          data: latest.data,
          password: password);

  /// A drive made with "old", changed once to "new", its entry rewritten.
  Future<
      ({
        PrivateDriveFixture first,
        PrivateDriveFixture latest,
        DriveKeyVersion key
      })> changedOnce() async {
    final first = await createdWith('old');
    final key = await change('new', _keyId1, [await originalOf(first)]);
    final latest = await entryUnder(key.key, keyId: _keyId1);
    onChain(first: first, latest: latest);
    return (first: first, latest: latest, key: key);
  }

  test('a drive with no record opens exactly as before', () async {
    final drive = await createdWith('old');

    final result = await attempt(drive, 'old');

    expect(result.opened, isTrue);
    expect(result.ring, isNull);
  });

  test(
      'a drive this session saw named under a key it lacks is not put back '
      'on its original key by an empty listing', () async {
    final drive = await createdWith('old');
    session.setKeyStale(_drive, true);

    final result = await attempt(drive, 'old');

    expect(result.opened, isFalse);
  });

  test(
      'a key marked stale only by a record later found to be junk: the '
      'original password opens the drive', () async {
    final drive = await createdWith('old');
    postJunkRecord();
    const tooBig = DriveKeyRecordReader.maxRecordLength + 1;
    bodies[posted.first.id] = Uint8List(tooBig);
    declaredSizes[posted.first.id] = tooBig;
    session.setKeyStale(_drive, true, evidence: [posted.first.id]);

    final result = await attempt(drive, 'old');

    expect(result.opened, isTrue);
    expect(session.keyIsStale(_drive), isFalse);
  });

  test(
      'junk in a listing that no longer names the record that made the key '
      'stale proves nothing: the original password still opens nothing',
      () async {
    final drive = await createdWith('old');
    postJunkRecord();
    const tooBig = DriveKeyRecordReader.maxRecordLength + 1;
    bodies[posted.first.id] = Uint8List(tooBig);
    declaredSizes[posted.first.id] = tooBig;
    // Made stale by a record this listing no longer has.
    session.setKeyStale(_drive, true, evidence: ['record-gone-from-listing']);

    final result = await attempt(drive, 'old');

    expect(result.opened, isFalse);
    expect(session.keyIsStale(_drive), isTrue);
  });

  test('a stale mark with no evidence is never cleared by junk', () async {
    final drive = await createdWith('old');
    postJunkRecord();
    const tooBig = DriveKeyRecordReader.maxRecordLength + 1;
    bodies[posted.first.id] = Uint8List(tooBig);
    declaredSizes[posted.first.id] = tooBig;
    session.setKeyStale(_drive, true);

    expect((await attempt(drive, 'old')).opened, isFalse);
  });

  test('the new password opens it with the new key and the whole ring',
      () async {
    final drive = await changedOnce();

    final result = await attempt(drive.latest, 'new');

    expect(result.opened, isTrue);
    expect(await result.key!.key.extractBytes(), drive.key.bytes);
    expect(result.entity!.name, 'Renamed');
    expect({for (final k in result.ring!.keys) k.id},
        {originalDriveKeyId, _keyId1});
    expect(result.unopenedRecordTxIds, isEmpty);
  });

  test('the old password is told the password was changed', () async {
    final drive = await changedOnce();

    final result = await attempt(drive.latest, 'old');

    // Known changed from now on, and no proof of the old password is kept.
    expect(await db.driveDao.hasKeyVersions(_drive), isTrue);
    expect(session.provenPasswordInfo(_drive), isNull);

    expect(result.failure, DriveUnlockFailure.passwordChanged);
    expect(result.opened, isFalse);
    expect(await result.originalKey!.key.extractBytes(),
        await drive.first.key.key.extractBytes());
    expect(result.originalEntity!.name, 'Created');
  });

  test(
      'the old password of a drive made before Argon2id is told the '
      'password was changed, and leaves no proof of it', () async {
    final first = await makePrivateDrive(
        wallet: wallet,
        driveId: _drive,
        passwordInfo: utf8.encode('old'),
        name: 'Created');
    final key = await change('new', _keyId1, [await originalOf(first)]);
    final latest = await entryUnder(key.key, keyId: _keyId1);
    onChain(first: first, latest: latest);

    final result = await attempt(latest, 'old');

    expect(result.failure, DriveUnlockFailure.passwordChanged);
    expect(session.provenPasswordInfo(_drive), isNull);
  });

  test('any other password is a wrong password', () async {
    final drive = await changedOnce();

    expect((await attempt(drive.latest, 'nope')).failure,
        DriveUnlockFailure.wrongPassword);
  });

  test('records that cannot be listed: unavailable, never wrong, never open',
      () async {
    final drive = await changedOnce();
    listingFails = true;

    for (final password in ['new', 'old', 'nope']) {
      expect((await attempt(drive.latest, password)).failure,
          DriveUnlockFailure.unavailable,
          reason: password);
    }
  });

  test(
      'a gateway that lists no record for a drive this device knows was '
      'changed does not get the original key back', () async {
    final first = await createdWith('old');
    await db.driveDao.markKeyVersions(_drive);

    expect(
        (await attempt(first, 'old')).failure, DriveUnlockFailure.unavailable);
  });

  test('hashing that cannot run is unavailable', () async {
    final drive = await changedOnce();
    DriveKeyArgon2id.clearCache();
    argon2.fail = true;

    expect((await attempt(drive.latest, 'new')).failure,
        DriveUnlockFailure.unavailable);
  });

  test(
      'an entry an older app wrote under the original key does not make '
      'that key current', () async {
    final first = await createdWith('old');
    final key = await change('new', _keyId1, [await originalOf(first)]);
    final latest = await entryUnder(first.key.key, name: 'By an older app');
    onChain(first: first, latest: latest);

    final withNew = await attempt(latest, 'new');
    expect(await withNew.key!.key.extractBytes(), key.bytes);
    expect(withNew.entity!.name, 'By an older app');

    // And the old password still doesn't open the drive.
    expect((await attempt(latest, 'old')).failure,
        DriveUnlockFailure.passwordChanged);
  });

  test('a junk newest entry: the newest entry any key opens is used', () async {
    final drive = await changedOnce();
    final junk = await entryUnder(SecretKey(List.filled(32, 99)));
    historyOf([drive.latest, junk]);

    final result = await attempt(junk, 'new');

    expect(result.opened, isTrue);
    expect(result.entity!.name, 'Renamed');
    expect(await result.key!.key.extractBytes(), drive.key.bytes);
  });

  test(
      'a junk record beside the real one: open, and marked as needing '
      'another password', () async {
    final drive = await changedOnce();
    postJunkRecord();

    final result = await attempt(drive.latest, 'new');

    expect(result.opened, isTrue);
    expect(result.unopenedRecordTxIds, [posted.first.id]);
  });

  test(
      'the newest record coming back larger than posted: an older password '
      'is not let in, the read failed', () async {
    final first = await createdWith('old');
    final original = await originalOf(first);
    final k1 = await change('second', _keyId1, [original]);
    await change('third', _keyId2, [original, k1]);
    final latest = await entryUnder(k1.key, keyId: _keyId1);
    onChain(first: first, latest: latest);
    // A gateway hands back more than the newest record holds.
    bodies[posted.first.id] =
        Uint8List(DriveKeyRecordReader.maxRecordLength + 1);

    expect((await attempt(latest, 'second')).failure,
        DriveUnlockFailure.unavailable);
    expect(
        (await attempt(latest, 'old')).failure, DriveUnlockFailure.unavailable);
  });

  test('two changes: the newest password opens everything', () async {
    final first = await createdWith('old');
    final original = await originalOf(first);
    final k1 = await change('second', _keyId1, [original]);
    final k2 = await change('third', _keyId2, [original, k1]);
    final bySecond =
        await entryUnder(k1.key, keyId: _keyId1, name: 'By the second');
    final latest = await entryUnder(k2.key, keyId: _keyId2);
    onChain(first: first, latest: latest);

    final result = await attempt(latest, 'third');

    expect(result.ring!.current.id, _keyId2);
    expect(result.ring!.keys, hasLength(3));
    // The middle password opens its record but not the newest one, nor
    // the newest entry: it gets the newest entry its keys do open.
    historyOf([first, bySecond, latest]);
    final middle = await attempt(latest, 'second');
    expect(middle.opened, isTrue);
    expect(middle.entity!.name, 'By the second');
    expect(middle.ring!.current.id, _keyId1);
    expect(middle.unopenedRecordTxIds, hasLength(1));
  });

  group('the unlock dialog', () {
    setUp(() {
      session.setLockedDrives(owner, [
        LockedDrive(
          driveId: _drive,
          ownerAddress: owner,
          signatureType: DriveSignatureType.v2,
          lastUpdated: DateTime(2026),
        ),
      ]);
    });

    test(
        'a discovery pass under way while Unlock stores its key leaves that '
        'key alone', () async {
      final first = await createdWith('old');
      final original = await originalOf(first);
      final key = await change('new', _keyId1, [original]);
      final latest = await entryUnder(key.key, keyId: _keyId1);
      onChain(first: first, latest: latest);
      final dao = _PausedDriveDao(db);
      final both = DriveUnlocker(
        crypto: ArDriveCrypto(),
        arweave: arweave,
        driveDao: dao,
        session: session,
        argon2id: kdf,
        keyRecords: reader,
      );

      // Discovery has read memory (nothing there) and is reading the stored
      // key, the original one, no longer current, when the user unlocks
      // with the new password. Unlock stops just before writing the row;
      // discovery waits for it to finish before it writes or drops anything.
      late Future<DriveUnlockResult> unlocking;
      final discovering = both.resolveForDiscovery(
        wallet: wallet,
        driveTx: latest.tx,
        data: latest.data,
        password: 'old',
        storedKey: (_) async {
          unlocking = both.unlock(
              wallet: wallet,
              profileKey: deviceKey,
              driveId: _drive,
              password: 'new',
              tryOthers: false);
          await dao.paused.future;
          return first.key;
        },
        storedRing: (_) async =>
            DriveKeyRing.stored(current: original, earlier: const []),
      );
      await dao.paused.future;
      dao.release.complete();
      await unlocking;
      final found = await discovering;

      expect(found.opened, isTrue);
      expect(
          await (await dao.getDriveKeyFromMemory(_drive))!.key.extractBytes(),
          key.bytes);
      expect(session.keyIsStale(_drive), isFalse);
    });

    test(
        'an Unlock waits while a discovery pass writes the key: their writes '
        'never interleave, and the Unlock\'s are the ones kept', () async {
      final first = await createdWith('old');
      final original = await originalOf(first);
      final key = await change('new', _keyId1, [original]);
      final latest = await entryUnder(key.key, keyId: _keyId1);
      onChain(first: first, latest: latest);
      final dao = _PausedDriveDao(db)
        ..pauseMemory = true
        ..release.complete();
      final both = DriveUnlocker(
        crypto: ArDriveCrypto(),
        arweave: arweave,
        driveDao: dao,
        session: session,
        argon2id: kdf,
        keyRecords: reader,
      );

      // Discovery opens the drive with the stored key and stops inside its
      // first write.
      final discovering = both.resolveForDiscovery(
        wallet: wallet,
        driveTx: latest.tx,
        data: latest.data,
        password: 'old',
        storedKey: (_) async => DriveKey(key.key, true),
        storedRing: (_) async =>
            DriveKeyRing.stored(current: key, earlier: [original]),
      );
      await dao.memoryPaused.future;
      final waiting = Completer<void>();
      both.debugWaitingForDriveLock = (_) => waiting.complete();
      final unlocking = both.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);
      // Unlock has read and opened the records and waits for the lock. Were
      // it let through, its first write would follow at once: give it the
      // chance.
      await waiting.future;
      await Future.any([
        dao.secondMemoryPut.future,
        Future<void>.delayed(const Duration(milliseconds: 300)),
      ]);
      final unlockWroteDuringDiscovery = dao.secondMemoryPut.isCompleted;
      final rowWrittenDuringDiscovery = dao.rowWritten;
      dao.memoryRelease.complete();
      final found = await discovering;
      final result = await unlocking;

      expect(unlockWroteDuringDiscovery, isFalse);
      expect(rowWrittenDuringDiscovery, isFalse);
      expect(found.opened, isTrue);
      expect(result.openedDriveIds, [_drive]);
      final row = await db.driveDao.driveById(driveId: _drive).getSingle();
      expect(row.currentKeyId, _keyId1);
    });

    test('a record that came back cut short is read again on the next Unlock',
        () async {
      await changedOnce();
      cutShortBodies = {posted.first.id};

      final failed = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);
      expect(failed.openedDriveIds, isEmpty);

      cutShortBodies = {};
      final result = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);

      expect(result.openedDriveIds, [_drive]);
    });

    test(
        'a record cut short beside an opened one under the same key id is '
        'read again on the next Unlock, where it contradicts', () async {
      final drive = await changedOnce();
      final other = await changedKey('new', _keyId2);
      await change('new', _keyId1, [await originalOf(drive.first), other]);
      cutShortBodies = {posted.first.id};

      final first = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);
      expect(first.openedDriveIds, [_drive]);

      cutShortBodies = {};
      final again = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);

      expect(again.openedDriveIds, isEmpty,
          reason: 'read whole, the two records for one key id disagree');
    });

    test('keeps the whole ring with the key, on the row and beside it',
        () async {
      final drive = await changedOnce();

      final result = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);

      expect(result.openedDriveIds, [_drive]);
      final row = await db.driveDao.driveById(driveId: _drive).getSingle();
      expect(row.currentKeyId, _keyId1);
      expect(await db.driveDao.hasKeyVersions(_drive), isTrue);
      // As a new session reads it back from disk.
      final stored = await db.select(db.driveKeys).get();
      expect([for (final k in stored) k.keyId], [originalDriveKeyId]);
      expect(
          await (await db.driveDao.getDriveKey(_drive, deviceKey))!
              .key
              .extractBytes(),
          drive.key.bytes);
      expect(await db.driveDao.unopenedKeyRecords(_drive), isEmpty);
    });

    test('with "Remember on this device" off nothing of the ring is on disk',
        () async {
      await changedOnce();

      await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false,
          remember: false);

      expect(await db.select(db.driveKeys).get(), isEmpty);
      final row = await db.driveDao.driveById(driveId: _drive).getSingle();
      expect(row.encryptedKey, isNull);
      expect({
        for (final k in (await db.driveDao.getDriveKeyRing(_drive))!.keys) k.id
      }, {
        originalDriveKeyId,
        _keyId1
      });
    });

    test('the old password opens nothing and keeps nothing', () async {
      await changedOnce();

      final result = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'old',
          tryOthers: false);

      expect(result.failure, DriveUnlockFailure.passwordChanged);
      expect(await db.driveDao.allDrives().get(), isEmpty);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
      expect(session.isLocked(_drive), isTrue);
    });

    test('a junk record leaves the opened drive needing another password',
        () async {
      await changedOnce();
      postJunkRecord();

      await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);

      expect((await db.driveDao.unopenedKeyRecords(_drive)).keys,
          [posted.first.id]);
    });

    test(
        'after a restart, a record the last Unlock did not open does not '
        'lock the drive again', () async {
      final drive = await changedOnce();
      postJunkRecord();
      await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);
      final key = (await db.driveDao.getDriveKeyFromMemory(_drive))!;
      final ring = (await db.driveDao.getDriveKeyRing(_drive))!;

      // A restart: an empty session, a listing read afresh, nothing in
      // memory; the remembered key and ring are on disk.
      await db.driveDao.dropDriveKeyFromMemory(_drive);
      reader.clear();
      final restarted = DriveUnlocker(
        crypto: ArDriveCrypto(),
        arweave: arweave,
        driveDao: db.driveDao,
        session: DriveUnlockSession(),
        argon2id: kdf,
        keyRecords: reader,
      );
      final result = await restarted.resolveForDiscovery(
        wallet: wallet,
        driveTx: drive.latest.tx,
        data: drive.latest.data,
        password: 'nope',
        storedKey: (_) async => key,
        storedRing: (_) async => ring,
      );

      expect(result.opened, isTrue);
      expect((await db.driveDao.unopenedKeyRecords(_drive)).keys,
          [posted.first.id]);
    });

    test(
        'Ignore these: the drive is no longer read-only, and stays so '
        'after the password is entered again', () async {
      await changedOnce();
      postJunkRecord();
      Future<Set<String>> readOnly() =>
          db.driveDao.watchDriveIdsNeedingAnotherPassword().first;
      Future<void> unlockNew() => unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);

      await unlockNew();
      expect(await readOnly(), {_drive});

      await db.driveDao.ignoreUnreadKeys(_drive);
      expect(await readOnly(), isEmpty);

      await unlockNew();
      expect(await readOnly(), isEmpty);
      expect(await db.driveDao.unopenedKeyRecords(_drive), isEmpty);
    });
  });

  group('two changes at once, to two passwords', () {
    /// Made with "old"; two devices then changed it at once, one to "a" and
    /// one to "b". The latest entry is under a's key.
    Future<void> changedTwice() async {
      final first = await createdWith('old');
      final original = await originalOf(first);
      final a = await change('a', _keyId1, [original]);
      await change('b', _keyId2, [original]);
      final latest = await entryUnder(a.key, keyId: _keyId1);
      onChain(first: first, latest: latest);
    }

    Future<DriveUnlockResult> unlockWith(String password) => unlocker.unlock(
        wallet: wallet,
        profileKey: deviceKey,
        driveId: _drive,
        password: password,
        tryOthers: false);
    Future<Set<String>> readOnly() =>
        db.driveDao.watchDriveIdsNeedingAnotherPassword().first;

    test(
        'one password leaves the drive read-only; Unlock with the other '
        'adds its key, and the drive is writable again', () async {
      await changedTwice();

      expect((await unlockWith('a')).openedDriveIds, [_drive]);
      expect(await readOnly(), {_drive});

      expect((await unlockWith('b')).openedDriveIds, [_drive]);
      expect(await readOnly(), isEmpty);
      expect(await db.driveDao.unopenedKeyRecords(_drive), isEmpty);
      final ring = (await db.driveDao.getDriveKeyRing(_drive))!;
      expect({for (final k in ring.keys) k.id},
          {originalDriveKeyId, _keyId1, _keyId2});
      // Both records list the same keys: the greater id is current.
      expect(ring.current.id, _keyId2);
    });

    test(
        'after a restart, the sign-in password opens the other record and '
        'the key kept on this device still opens its own', () async {
      final first = await createdWith('old');
      final original = await originalOf(first);
      final a = await change('a', _keyId1, [original]);
      await change('b', _keyId2, [original]);
      final latest = await entryUnder(a.key, keyId: _keyId1);
      onChain(first: first, latest: latest);
      // What this device kept from an Unlock with "a": nothing in memory
      // after the restart, the key and ring on disk.
      final keptRing = DriveKeyRing.stored(current: a, earlier: [original]);

      final result = await unlocker.resolveForDiscovery(
        wallet: wallet,
        driveTx: latest.tx,
        data: latest.data,
        password: 'b',
        storedKey: (_) async => DriveKey(a.key, true),
        storedRing: (_) async => keptRing,
      );

      expect(result.opened, isTrue);
      expect(result.unopenedRecords, isEmpty);
      expect({for (final k in result.ring!.keys) k.id},
          {originalDriveKeyId, _keyId1, _keyId2});
    });

    test('a wrong password opens nothing, though held keys open records',
        () async {
      await changedTwice();
      await unlockWith('a');

      final wrong = await unlockWith('neither');

      expect(wrong.openedDriveIds, isEmpty);
      expect(await readOnly(), {_drive});
    });
  });

  group('a key already on this device', () {
    Future<DriveKeyAttempt> discover(
      PrivateDriveFixture latest, {
      required String signInPassword,
      DriveKey? stored,
      DriveKeyRing? storedRing,
    }) =>
        unlocker.resolveForDiscovery(
          wallet: wallet,
          driveTx: latest.tx,
          data: latest.data,
          password: signInPassword,
          storedKey: (_) async => stored,
          storedRing: (_) async => storedRing,
        );

    test('opens a drive that was never changed, with no hash and no prompt',
        () async {
      final drive = await createdWith('old');
      DriveKeyArgon2id.clearCache();
      argon2.calls = 0;
      final signed = signer.signatures;

      final result =
          await discover(drive, signInPassword: 'old', stored: drive.key);

      expect(result.opened, isTrue);
      expect(argon2.calls, 0);
      expect(signer.signatures, signed);
    });

    test(
        'is not the current key once a record it has never seen is posted, '
        'even when the entry still opens with it', () async {
      final first = await createdWith('old');
      await change('new', _keyId1, [await originalOf(first)]);
      // The change stopped before the entry was rewritten, or an older app
      // rewrote it: the entry opens with the original key.
      onChain(first: first, latest: first);

      final result =
          await discover(first, signInPassword: 'old', stored: first.key);

      expect(result.failure, DriveUnlockFailure.passwordChanged);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
    });

    test(
        'a key in memory that is no longer current is dropped, and the '
        'drive marked so it is listed as locked', () async {
      final first = await createdWith('old');
      await change('new', _keyId1, [await originalOf(first)]);
      onChain(first: first, latest: first);
      await db.driveDao
          .putDriveKeyInMemory(driveID: _drive, driveKey: first.key);

      final result = await discover(first, signInPassword: 'old');

      expect(result.opened, isFalse);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
      expect(session.keyIsStale(_drive), isTrue);
      // The record that showed it: only that record found to be junk can
      // clear the mark.
      expect(session.staleEvidence(_drive), {posted.single.id});
    });

    test(
        'a new record whose body could not be read still makes a held key '
        'stale: dropped, and the drive listed as locked so Unlock can be '
        'reached', () async {
      final first = await createdWith('old');
      await change('new', _keyId1, [await originalOf(first)]);
      onChain(first: first, latest: first);
      await db.driveDao
          .putDriveKeyInMemory(driveID: _drive, driveKey: first.key);
      // The new record is listed, but its body can't be read: the password
      // can't be tried.
      unreadableBodies = {posted.first.id};

      final result = await discover(first, signInPassword: 'old');

      expect(PrivateDriveVerdict.of(result), PrivateDriveVerdict.locked);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
      expect(session.keyIsStale(_drive), isTrue);
    });

    test('a listing that fails is no evidence: a key in memory stays in use',
        () async {
      final first = await createdWith('old');
      onChain(first: first, latest: first);
      await db.driveDao
          .putDriveKeyInMemory(driveID: _drive, driveKey: first.key);
      listingFails = true;

      final result = await discover(first, signInPassword: 'nope');

      expect(result.opened, isTrue);
      expect(session.keyIsStale(_drive), isFalse);
    });

    test(
        'a key found no longer current is not taken back when the next '
        'listing fails', () async {
      final first = await createdWith('old');
      await change('new', _keyId1, [await originalOf(first)]);
      onChain(first: first, latest: first);
      await discover(first, signInPassword: 'old', stored: first.key);
      expect(session.keyIsStale(_drive), isTrue);

      listingFails = true;
      unlocker.refreshKeyRecords();
      final result =
          await discover(first, signInPassword: 'old', stored: first.key);

      expect(result.opened, isFalse);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
      expect(session.keyIsStale(_drive), isTrue);
    });

    test(
        'a remembered key opens nothing when the listing fails: the password '
        'may have changed elsewhere, so the drive is skipped this pass',
        () async {
      final drive = await createdWith('old');
      onChain(first: drive, latest: drive);
      listingFails = true;

      final result =
          await discover(drive, signInPassword: 'nope', stored: drive.key);

      expect(result.opened, isFalse);
      expect(PrivateDriveVerdict.of(result), PrivateDriveVerdict.skipped);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
    });

    test('an empty listing does not bring back a key found no longer current',
        () async {
      final first = await createdWith('old');
      await change('new', _keyId1, [await originalOf(first)]);
      onChain(first: first, latest: first);
      await discover(first, signInPassword: 'old', stored: first.key);
      expect(session.keyIsStale(_drive), isTrue);

      // An index behind: the record is not listed this time.
      posted = [];
      unlocker.refreshKeyRecords();
      final result =
          await discover(first, signInPassword: 'old', stored: first.key);

      expect(result.opened, isFalse);
      expect(session.keyIsStale(_drive), isTrue);
    });

    test(
        'a record posted after the listing was read is seen once the listing '
        'is refreshed', () async {
      final first = await createdWith('old');
      onChain(first: first, latest: first);
      expect(
          (await discover(first, signInPassword: 'old', stored: first.key))
              .opened,
          isTrue);

      await change('new', _keyId1, [await originalOf(first)]);
      onChain(first: first, latest: first);
      unlocker.refreshKeyRecords();
      final result =
          await discover(first, signInPassword: 'old', stored: first.key);

      expect(result.failure, DriveUnlockFailure.passwordChanged);
      expect(session.keyIsStale(_drive), isTrue);
    });

    test('a record whose body cannot be read still makes a held key stale',
        () async {
      final first = await createdWith('old');
      await change('new', _keyId1, [await originalOf(first)]);
      onChain(first: first, latest: first);
      unreadableBodies = {posted.first.id};

      final result =
          await discover(first, signInPassword: 'old', stored: first.key);

      expect(result.opened, isFalse);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
    });

    test(
        'an Unlock that lands while discovery waits keeps its key: the pass '
        'starts again from it', () async {
      final first = await createdWith('old');
      final original = await originalOf(first);
      final key = await change('new', _keyId1, [original]);
      final latest = await entryUnder(key.key, keyId: _keyId1);
      onChain(first: first, latest: latest);
      final newRing = DriveKeyRing.stored(current: key, earlier: [original]);

      // Discovery holds the original key, no longer current, and the user
      // unlocks with the new password while it reads that key.
      final result = await unlocker.resolveForDiscovery(
        wallet: wallet,
        driveTx: latest.tx,
        data: latest.data,
        password: 'old',
        storedKey: (_) async {
          await db.driveDao.putDriveKeyInMemory(
              driveID: _drive, driveKey: DriveKey(key.key, true));
          await db.driveDao.putDriveKeyRing(driveId: _drive, ring: newRing);
          session.markUnlocked(_drive);
          return first.key;
        },
        storedRing: (_) async =>
            DriveKeyRing.stored(current: original, earlier: const []),
      );

      expect(result.opened, isTrue);
      expect(await result.key!.key.extractBytes(), key.bytes);
      expect(
          await (await db.driveDao.getDriveKeyFromMemory(_drive))!
              .key
              .extractBytes(),
          key.bytes);
      expect(session.keyIsStale(_drive), isFalse);
    });

    test('and the new sign-in password then opens it with the new key',
        () async {
      final first = await createdWith('old');
      final key = await change('new', _keyId1, [await originalOf(first)]);
      onChain(first: first, latest: first);

      final result =
          await discover(first, signInPassword: 'new', stored: first.key);

      expect(await result.key!.key.extractBytes(), key.bytes);
      expect((await db.driveDao.getDriveKeyRing(_drive))!.current.id, _keyId1);
    });

    test('a stored ring that knows every posted record opens with no hash',
        () async {
      final drive = await changedOnce();
      final ring = DriveKeyRing.stored(
          current: drive.key, earlier: [await originalOf(drive.first)]);
      DriveKeyArgon2id.clearCache();
      argon2.calls = 0;

      final result = await discover(drive.latest,
          signInPassword: 'new',
          stored: DriveKey(drive.key.key, true),
          storedRing: ring);

      expect(result.opened, isTrue);
      expect(argon2.calls, 0);
      expect((await db.driveDao.getDriveKeyRing(_drive))!.current.id, _keyId1);
    });
  });

  group('before a write', () {
    late List<String> asked;
    late StreamSubscription<String> sub;

    setUp(() {
      asked = [];
      sub = unlocker.changedElsewhere.listen(asked.add);
    });
    tearDown(() => sub.cancel());

    /// The drive unlocked and remembered here with "old".
    Future<PrivateDriveFixture> attached() async {
      final created = await createdWith('old');
      onChain(first: created, latest: created);
      final result = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'old',
          tryOthers: false);
      expect(result.openedDriveIds, [_drive]);
      return created;
    }

    Future<bool> check() =>
        unlocker.keyIsCurrentForWrite(_drive, profileKey: deviceKey);

    test('a drive whose password never changed may be written', () async {
      await attached();

      expect(await check(), isTrue);
      expect(asked, isEmpty);
    });

    test(
        'a password changed on another device refuses the write, drops the '
        'key and asks for the new password', () async {
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);

      expect(await check(), isFalse);
      await pumpEventQueue();

      expect(asked, [_drive]);
      expect(session.keyIsStale(_drive), isTrue);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
    });

    test(
        'and stays refused though the old key is still stored, until the new '
        'password is entered', () async {
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);
      await check();
      // The listing says nothing now: what was seen still holds.
      listingFails = true;
      expect(await check(), isFalse);
      listingFails = false;

      final result = await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);

      expect(result.openedDriveIds, [_drive]);
      expect(await check(), isTrue);
    });

    test('records that cannot be listed do not stop a write', () async {
      await attached();
      listingFails = true;

      expect(await check(), isTrue);
      expect(session.keyIsStale(_drive), isFalse);
    });

    test('a listing that never answers does not hold a write', () async {
      await attached();
      onListed = () => Completer<void>().future;

      expect(
          await unlocker.keyIsCurrentForWrite(_drive,
              profileKey: deviceKey, timeout: const Duration(milliseconds: 50)),
          isTrue);
    });

    test('this device\'s own change on its way is not a change elsewhere',
        () async {
      final created = await attached();
      final key = await change('new', _keyId1, [await originalOf(created)]);
      await db.driveDao.saveKeyChange(
        DriveKeyChangeInProgress(
          driveId: _drive,
          key: key,
          record: SealedDriveKeyRecord(_keyId1, Uint8List(12), Uint8List(40)),
          step: DriveKeyChangeStep.saved,
          createdAt: DateTime(2026),
        ),
        profileKey: deviceKey,
      );

      expect(await check(), isTrue);
    });

    test('an Unlock that lands meanwhile with the new key lets it through',
        () async {
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);
      onListed = () async {
        onListed = null;
        await unlocker.unlock(
            wallet: wallet,
            profileKey: deviceKey,
            driveId: _drive,
            password: 'new',
            tryOthers: false);
      };

      expect(await check(), isTrue);
      expect(session.keyIsStale(_drive), isFalse);
    });

    test('an Unlock that lands meanwhile without the new key does not',
        () async {
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);
      onListed = () async {
        onListed = null;
        session.markUnlocked(_drive);
      };

      expect(await check(), isFalse);
      expect(session.keyIsStale(_drive), isTrue);
    });

    test('a listing that fails after the change was seen refuses the write',
        () async {
      await attached();
      onListed = () async {
        session.setKeyStale(_drive, true);
        throw Exception('offline');
      };

      expect(await check(), isFalse);
      await pumpEventQueue();
      expect(asked, [_drive]);
    });

    test('a sync that began before a write saw the change does not undo it',
        () async {
      // Changed before, so the sync's older listing isn't empty.
      final drive = await changedOnce();
      await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);
      final ring =
          (await db.driveDao.getDriveKeyRing(_drive, profileKey: deviceKey))!;
      expect(await check(), isTrue);
      await db.driveDao.dropDriveKeyFromMemory(_drive);
      const later = DriveUnlocker.writeCheckLasts;
      bool? written;

      await unlocker.resolveForDiscovery(
        wallet: wallet,
        driveTx: drive.latest.tx,
        data: drive.latest.data,
        password: 'not it',
        mayAskWallet: false,
        // Read after the sync listed the records.
        storedKey: (_) async {
          if (written == null) {
            await change('third', _keyId2, ring.keys.toList());
            written = await unlocker.keyIsCurrentForWrite(_drive,
                profileKey: deviceKey, now: DateTime.now().add(later * 2));
          }
          return DriveKey(drive.key.key, true);
        },
        storedRing: (_) async => ring,
      );

      expect(written, isFalse);
      expect(session.keyIsStale(_drive), isTrue);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
    });

    test(
        'a sync whose listing lacks the record that showed the change does '
        'not reopen the drive with the old key', () async {
      final drive = await changedOnce();
      await unlocker.unlock(
          wallet: wallet,
          profileKey: deviceKey,
          driveId: _drive,
          password: 'new',
          tryOthers: false);
      final ring =
          (await db.driveDao.getDriveKeyRing(_drive, profileKey: deviceKey))!;
      await change('third', _keyId2, ring.keys.toList());
      expect(await check(), isFalse);
      // A gateway behind: the new record is missing from its listing.
      posted.removeAt(0);
      unlocker.refreshKeyRecords();

      final result = await unlocker.resolveForDiscovery(
        wallet: wallet,
        driveTx: drive.latest.tx,
        data: drive.latest.data,
        password: 'new',
        mayAskWallet: false,
        storedKey: (_) async => DriveKey(drive.key.key, true),
        storedRing: (_) async => ring,
      );

      expect(result.opened, isFalse);
      expect(session.keyIsStale(_drive), isTrue);
      expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
    });

    test('a failed listing answers for its own window only', () async {
      final created = await attached();
      listingFails = true;
      expect(await check(), isTrue);
      listingFails = false;
      await change('new', _keyId1, [await originalOf(created)]);

      // Within the window the failure still answers; past it, a listing does.
      expect(await check(), isTrue);
      expect(
          await unlocker.keyIsCurrentForWrite(_drive,
              profileKey: deviceKey,
              now: DateTime.now().add(DriveUnlocker.writeCheckLasts * 2)),
          isFalse);
    });

    test('a check begun before a sign-out leaves nothing for the next session',
        () async {
      final created = await attached();
      onListed = () async {
        onListed = null;
        unlocker.clear();
        throw Exception('offline');
      };
      expect(await check(), isFalse);

      await change('new', _keyId1, [await originalOf(created)]);
      // Listed afresh: the failure before the sign-out isn't remembered.
      expect(await check(), isFalse);
      await pumpEventQueue();
      expect(asked, [_drive]);
    });

    test('a sign-out while the check reads the key ring changes nothing',
        () async {
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);
      final dao = _RingHookDriveDao(db);
      final hooked = DriveUnlocker(
        crypto: ArDriveCrypto(),
        arweave: arweave,
        driveDao: dao,
        session: session,
        argon2id: kdf,
        keyRecords: reader,
      );
      final events = <String>[];
      final subs = [
        hooked.changedElsewhere.listen(events.add),
        hooked.lockedByWrite.listen(events.add),
      ];
      addTearDown(() => Future.wait(subs.map((s) => s.cancel())));
      dao.onRing = () async => hooked.clear();

      expect(await hooked.keyIsCurrentForWrite(_drive, profileKey: deviceKey),
          isFalse);
      await pumpEventQueue();

      expect(session.keyIsStale(_drive), isFalse);
      expect(events, isEmpty);
    });
    test('a sign-out while the check drops the old key marks nothing stale',
        () async {
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);
      final dao = _RingHookDriveDao(db);
      final hooked = DriveUnlocker(
        crypto: ArDriveCrypto(),
        arweave: arweave,
        driveDao: dao,
        session: session,
        argon2id: kdf,
        keyRecords: reader,
      );
      final events = <String>[];
      final subs = [
        hooked.changedElsewhere.listen(events.add),
        hooked.lockedByWrite.listen(events.add),
      ];
      addTearDown(() => Future.wait(subs.map((s) => s.cancel())));
      dao.onDrop = () async => hooked.clear();

      expect(await hooked.keyIsCurrentForWrite(_drive, profileKey: deviceKey),
          isFalse);
      await pumpEventQueue();

      expect(session.keyIsStale(_drive), isFalse);
      expect(events, isEmpty);
    });
    test('a sign-out while the check reads the drive leaves nothing behind',
        () async {
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);
      final dao = _RingHookDriveDao(db);
      final hooked = DriveUnlocker(
        crypto: ArDriveCrypto(),
        arweave: arweave,
        driveDao: dao,
        session: session,
        argon2id: kdf,
        keyRecords: reader,
      );
      final events = <String>[];
      final subs = [
        hooked.changedElsewhere.listen(events.add),
        hooked.lockedByWrite.listen(events.add),
      ];
      addTearDown(() => Future.wait(subs.map((s) => s.cancel())));
      dao.onDriveRead = hooked.clear;
      final pagesBefore = pagesRead;

      expect(await hooked.keyIsCurrentForWrite(_drive, profileKey: deviceKey),
          isFalse);
      await pumpEventQueue();

      expect(session.keyIsStale(_drive), isFalse);
      expect(events, isEmpty);
      // Nothing was listed for the old session, and the next one lists
      // afresh.
      expect(pagesRead, pagesBefore);
      expect(await hooked.keyIsCurrentForWrite(_drive, profileKey: deviceKey),
          isFalse);
      expect(pagesRead, greaterThan(pagesBefore));
    });

    test('a listing older than a change found meanwhile refuses the write',
        () async {
      await attached();
      onListed = () async {
        onListed = null;
        // Another check, or a sync, found the password changed.
        session.setKeyStale(_drive, true);
      };

      expect(await check(), isFalse);
    });

    group('after Ignore these', () {
      /// Changed once to "new" and unlocked with it here; then changed to
      /// "newer" on another device, which this device ignored.
      Future<PrivateDriveFixture> ignoredChange() async {
        final drive = await changedOnce();
        await change('newer', _keyId2, [
          await originalOf(drive.first),
          drive.key,
        ]);
        await unlocker.unlock(
            wallet: wallet,
            profileKey: deviceKey,
            driveId: _drive,
            password: 'new',
            tryOthers: false);
        expect(await db.driveDao.watchDriveIdsNeedingAnotherPassword().first,
            {_drive});
        await db.driveDao.ignoreUnreadKeys(_drive);
        return drive.latest;
      }

      // Past the time one check answers for.
      Future<bool> checkLater() => unlocker.keyIsCurrentForWrite(_drive,
          profileKey: deviceKey,
          now: DateTime.now().add(DriveUnlocker.writeCheckLasts * 2));

      test('a change never finished is still ignored', () async {
        await ignoredChange();

        expect(await check(), isTrue);
        expect(await db.driveDao.ignoredKeyIds(_drive), {_keyId2});
      });

      test(
          'a change finished since is not: the write is refused, the new '
          'password asked for, and it stays so', () async {
        await ignoredChange();
        expect(await check(), isTrue);

        namedOnChain = {_keyId2};
        expect(await checkLater(), isFalse);
        await pumpEventQueue();

        expect(asked, [_drive]);
        expect(session.keyIsStale(_drive), isTrue);
        expect(await db.driveDao.getDriveKeyFromMemory(_drive), isNull);
        expect(await db.driveDao.ignoredKeyIds(_drive), isEmpty);
      });

      test(
          'a change finished since, after the old password was entered again '
          'while it was ignored, still refuses the write', () async {
        await ignoredChange();
        // Entered again while ignored: its record is stored as unopened.
        await unlocker.unlock(
            wallet: wallet,
            profileKey: deviceKey,
            driveId: _drive,
            password: 'new',
            tryOthers: false);
        expect(await check(), isTrue);

        namedOnChain = {_keyId2};
        expect(await checkLater(), isFalse);
        await pumpEventQueue();

        expect(asked, [_drive]);
        expect(session.keyIsStale(_drive), isTrue);
        expect(await db.driveDao.unopenedKeyRecords(_drive), isEmpty);
      });

      test('it is still ignored when the chain cannot be asked', () async {
        await ignoredChange();
        namedOnChain = {_keyId2};
        namedFails = true;

        expect(await check(), isTrue);
        expect(await db.driveDao.ignoredKeyIds(_drive), {_keyId2});
      });

      test('a write of many items asks a chain that is down once', () async {
        await ignoredChange();
        namedFails = true;

        for (var i = 0; i < 3; i++) {
          expect(await check(), isTrue);
        }

        expect(namedAsked, 1);
      });

      test('a sign-out while the chain is asked leaves nothing behind',
          () async {
        await ignoredChange();
        namedOnChain = {_keyId2};
        reader = DriveKeyRecordReader(
          page: (owner, {driveId, required after}) async =>
              (transactions: posted, nextCursor: null),
          body: (txId) async => bodies[txId]!,
          keyIdsNamedOnChain: (owner, driveId, keyIds) async {
            namedAsked++;
            unlocker.clear();
            return keyIds.toSet().intersection(namedOnChain);
          },
        );
        unlocker = DriveUnlocker(
          crypto: ArDriveCrypto(),
          arweave: arweave,
          driveDao: db.driveDao,
          session: session,
          argon2id: kdf,
          keyRecords: reader,
        );

        expect(await check(), isFalse);
        expect(await db.driveDao.ignoredKeyIds(_drive), {_keyId2});
        expect(session.keyIsStale(_drive), isFalse);
      });

      test('a write of many items asks the chain once', () async {
        await ignoredChange();

        for (var i = 0; i < 3; i++) {
          expect(await check(), isTrue);
        }

        expect(namedAsked, 1);
      });

      test('a sync no longer opens the drive with the old key', () async {
        final latest = await ignoredChange();
        namedOnChain = {_keyId2};
        unlocker.refreshKeyRecords();

        final result = await unlocker.resolveForDiscovery(
          wallet: wallet,
          driveTx: latest.tx,
          data: latest.data,
          password: 'not it',
          mayAskWallet: false,
        );

        expect(result.opened, isFalse);
        expect(session.keyIsStale(_drive), isTrue);
        expect(await db.driveDao.ignoredKeyIds(_drive), isEmpty);
      });

      test('a sync still opens it while the change is unfinished', () async {
        final latest = await ignoredChange();
        unlocker.refreshKeyRecords();

        final result = await unlocker.resolveForDiscovery(
          wallet: wallet,
          driveTx: latest.tx,
          data: latest.data,
          password: 'not it',
          mayAskWallet: false,
        );

        expect(result.opened, isTrue);
        expect(session.keyIsStale(_drive), isFalse);
      });
    });

    group('Ignore these is offered', () {
      /// Read-only here: a change to "newer" that "new" doesn't open.
      Future<void> readOnly() async {
        final drive = await changedOnce();
        await change('newer', _keyId2, [
          await originalOf(drive.first),
          drive.key,
        ]);
        await unlocker.unlock(
            wallet: wallet,
            profileKey: deviceKey,
            driveId: _drive,
            password: 'new',
            tryOthers: false);
      }

      test('for a change never finished', () async {
        await readOnly();

        expect(await unlocker.mayIgnore(_drive), isTrue);
      });

      test('not for a finished change', () async {
        await readOnly();
        namedOnChain = {_keyId2};

        expect(await unlocker.mayIgnore(_drive), isFalse);
      });

      test('when the chain cannot be asked', () async {
        await readOnly();
        namedOnChain = {_keyId2};
        namedFails = true;

        expect(await unlocker.mayIgnore(_drive), isTrue);
      });
    });

    test('only the first refusal asks for a sync, every one for the password',
        () async {
      final locked = <String>[];
      final lockedSub = unlocker.lockedByWrite.listen(locked.add);
      addTearDown(lockedSub.cancel);
      final created = await attached();
      await change('new', _keyId1, [await originalOf(created)]);

      for (var i = 0; i < 3; i++) {
        expect(await check(), isFalse);
      }
      await pumpEventQueue();

      expect(locked, [_drive]);
      expect(asked, [_drive, _drive, _drive]);
    });

    test('a listing that failed is not waited for again by the next write',
        () async {
      await attached();
      var listings = 0;
      onListed = () async {
        listings++;
        throw Exception('offline');
      };

      for (var i = 0; i < 3; i++) {
        expect(await check(), isTrue);
      }

      expect(listings, 1);
    });

    test('many writes at once list the records once', () async {
      await attached();
      var listings = 0;
      onListed = () async => listings++;

      for (var i = 0; i < 5; i++) {
        await check();
      }

      expect(listings, 1);
    });
  });
}
