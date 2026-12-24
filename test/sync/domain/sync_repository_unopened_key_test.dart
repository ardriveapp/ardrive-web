import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/data/drive_state_import.dart';
import 'package:ardrive/drive_state/data/drive_state_sync_source.dart';
import 'package:ardrive/drive_state/domain/drive_state_outcome.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/sync/data/snapshot_validation_service.dart';
import 'package:ardrive/sync/domain/models/drive_entity_history.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/domain/sync_progress.dart';
import 'package:ardrive/sync/utils/batch_processor.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/user/user_preferences.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';

class _MockSnapshotValidationService extends Mock
    implements SnapshotValidationService {}

class _MockWallet extends Mock implements Wallet {}

class _MockUserPreferencesRepository extends Mock
    implements UserPreferencesRepository {}

/// Counts the looks for a drive state artifact, and finds none.
class _CountingDiscovery implements DriveStateDiscovery {
  int calls = 0;

  @override
  Future<DriveStateDiscoveryResult> findCandidates({
    required String driveId,
    required String ownerAddress,
    int? minBlockHeight,
  }) async {
    calls++;
    return const DriveStateDiscoveryResult.none();
  }
}

/// After a private drive's password is changed, what is written carries a
/// `Drive-Key-Id`. A device holding only the earlier key can't open it, and
/// must not read past it for good: the drive's saved position stays where it
/// was, so the next sync reads the same history, and once the key is on the
/// device those entities open.
const _keyId = '11111111-1111-4111-8111-111111111111';

void main() {
  const driveId = 'drive-id';
  const rootFolderId = 'root-folder-id';
  const ownerAddress = 'owner-address';

  late Database db;
  late MockArweaveService arweave;
  late MockConfigService configService;
  late _MockSnapshotValidationService snapshotValidation;
  late _MockUserPreferencesRepository userPreferences;
  late SyncRepository syncRepository;

  /// The transactions the gateway hands back. Their contents do not matter:
  /// what they parse into is stubbed below, entity by entity.
  DriveEntityHistoryTransactionModel transactionAt(int height) {
    return DriveEntityHistoryTransactionModel(
      transactionCommonMixin:
          DriveEntityHistory$Query$TransactionConnection$TransactionEdge$Transaction
              .fromJson({
        'id': 'tx-$height',
        'owner': {'address': ownerAddress},
        'tags': <dynamic>[],
        'block': {'height': height, 'timestamp': height * 100},
      }),
      cursor: 'cursor-$height',
    );
  }

  FolderEntity folder(String id, {String? parentFolderId}) => FolderEntity(
        id: id,
        driveId: driveId,
        parentFolderId: parentFolderId,
        name: id,
      )
        ..txId = 'metadata-$id'
        ..ownerAddress = ownerAddress
        ..createdAt = DateTime(2026, 8, 29);

  FileEntity file(String id, {String parentFolderId = rootFolderId}) =>
      FileEntity(
        id: id,
        driveId: driveId,
        parentFolderId: parentFolderId,
        name: id,
        size: 1024,
        lastModifiedDate: DateTime(2026, 8, 29),
        dataTxId: 'data-$id',
        dataContentType: 'text/plain',
      )
        ..txId = 'metadata-$id'
        ..ownerAddress = ownerAddress
        ..createdAt = DateTime(2026, 8, 29);

  /// What the gateway returns for this drive: one transaction per entity, and
  /// those entities when the sync asks what the transactions were.
  void gatewayReturns(List<Entity> entities,
      {List<String> unopened = const [],
      List<String> unopenedPending = const [],
      List<String> skipped = const [],
      List<Entity> pendingEntities = const [],
      int? lowestUnopened,
      int? lowestSkipped,
      Future<void> Function()? duringHistory}) {
    var parses = 0;
    when(() => arweave.getSegmentedTransactionsFromDrive(
          any(),
          ownerAddress: any(named: 'ownerAddress'),
          minBlockHeight: any(named: 'minBlockHeight'),
          maxBlockHeight: any(named: 'maxBlockHeight'),
          strategy: any(named: 'strategy'),
        )).thenAnswer((_) => Stream.value([
          for (var i = 0; i < entities.length; i++) transactionAt(10 + i),
        ]));

    when(() => arweave.createDriveEntityHistoryFromTransactions(
          any(),
          any(),
          any(),
          driveId: any(named: 'driveId'),
          ring: any(named: 'ring'),
          ownerAddress: any(named: 'ownerAddress'),
          currentBlockHeight: any(named: 'currentBlockHeight'),
          onEntityFetched: any(named: 'onEntityFetched'),
          cancellationToken: any(named: 'cancellationToken'),
        )).thenAnswer((_) async {
      // The history pass parses first; any later parse is the pending pass.
      final pending = parses++ > 0;
      if (!pending) await duringHistory?.call();
      final block = BlockEntities(10)
        ..entities = pending ? [...pendingEntities] : [...entities];
      return DriveEntityHistory(10, [block],
          skippedTxIds: pending ? const [] : skipped,
          unopenedKeyed: {
            for (final t in pending ? unopenedPending : unopened) t: _keyId
          },
          lowestUnopenedKeyedHeight: pending ? null : lowestUnopened,
          lowestSkippedHeight: pending ? null : lowestSkipped);
    });
    when(() => arweave.getPendingTransactionsForDrive(
          any(),
          ownerAddress: any(named: 'ownerAddress'),
        )).thenAnswer((_) => Stream.value([transactionAt(150)]));
  }

  /// An upload of this device's that the gateway has not mined yet: what
  /// makes the sync read pending transactions.
  Future<void> uploadStillPending() async {
    await db.customStatement(
        "INSERT INTO network_transactions (id, status) VALUES ('pending-meta', 'pending')");
    await db.customStatement(
        'INSERT INTO file_revisions (fileId, driveId, name, parentFolderId, '
        'size, lastModifiedDate, metadataTxId, dataTxId, [action]) VALUES '
        "('pending-file', '$driveId', 'p', '$rootFolderId', 1, 0, "
        "'pending-meta', 'pending-data', 'create')");
  }

  Future<void> insertDrive({int? lastBlockHeight}) async {
    await db.into(db.drives).insert(
          DrivesCompanion.insert(
            id: driveId,
            name: 'Test Drive',
            ownerAddress: ownerAddress,
            rootFolderId: rootFolderId,
            privacy: DrivePrivacyTag.public,
            lastBlockHeight: Value(lastBlockHeight),
          ),
        );
  }

  /// Runs a real single-drive sync to exhaustion and hands back the last
  /// thing it reported - the progress the cubit turns into a result.
  Future<SyncProgress> syncToCompletion() async {
    final emitted = <SyncProgress>[];
    // The drive's owner: ghost folders are only made in one's own drives.
    final wallet = _MockWallet();
    when(() => wallet.getAddress()).thenAnswer((_) async => ownerAddress);
    await for (final progress in syncRepository.syncSingleDrive(
      driveId: driveId,
      wallet: wallet,
    )) {
      emitted.add(progress);
    }
    return emitted.last;
  }

  setUp(() {
    db = getTestDb();
    arweave = MockArweaveService();
    configService = MockConfigService();
    snapshotValidation = _MockSnapshotValidationService();
    userPreferences = _MockUserPreferencesRepository();

    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      enableSyncFromSnapshot: false,
      autoSync: true,
    ));

    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 100);
    when(() => arweave.clearUserDriveTxsCache()).thenReturn(null);
    when(() => arweave.snapshotMetadataHits).thenReturn(<String, int>{});
    when(() => arweave.snapshotMetadataMisses).thenReturn(<String, int>{});
    when(() => arweave.getTransactionConfirmations(
          any(),
          owner: any(named: 'owner'),
          ownersByTxId: any(named: 'ownersByTxId'),
          ownerOverrides: any(named: 'ownerOverrides'),
          verifiedSink: any(named: 'verifiedSink'),
        )).thenAnswer((_) async => <String?, int>{});
    when(() => userPreferences.load()).thenAnswer(
      (_) async => const UserPreferences(
        currentTheme: ArDriveThemes.light,
        lastSelectedDriveId: null,
      ),
    );
    when(() => userPreferences.saveUserHasHiddenItem(any()))
        .thenAnswer((_) async {});

    gatewayReturns([]);

    syncRepository = SyncRepository(
      arweave: arweave,
      driveDao: db.driveDao,
      configService: configService,
      batchProcessor: BatchProcessor(),
      snapshotValidationService: snapshotValidation,
      userPreferencesRepository: userPreferences,
    );
  });

  tearDown(() async {
    await db.close();
  });

  Future<int?> savedPosition() async =>
      (await db.driveDao.driveById(driveId: driveId).getSingle())
          .lastBlockHeight;

  Future<List<String>> folderIds() async => [
        for (final f in await db.select(db.folderEntries).get()) f.id,
      ];

  /// What [txId] gives once this device holds the key it needs.
  Entity opened(String txId) =>
      folder('opened-$txId', parentFolderId: rootFolderId)..txId = txId;

  /// A file in a folder the history didn't give: what calls for a ghost.
  List<Entity> historyWithAnOrphan() => [
        folder(rootFolderId),
        file('file-a', parentFolderId: 'missing-folder'),
      ];

  test('with nothing unopened the position moves and the ghost is made',
      () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan());

    await syncToCompletion();

    expect(await savedPosition(), 100);
    expect(await folderIds(), contains('missing-folder'));
    expect(syncRepository.drivesNeedingAnotherKey, isEmpty);
  });

  test('an entity under a key this device lacks holds the position', () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);

    await syncToCompletion();

    expect(await savedPosition(), 40);
    expect(syncRepository.drivesNeedingAnotherKey, {driveId});
    // The rest of the history is still read and stored.
    expect([for (final f in await db.select(db.fileEntries).get()) f.id],
        ['file-a']);
    // The folder that seems missing may be one of the unopened entities.
    expect(await folderIds(), isNot(contains('missing-folder')));
  });

  test(
      'a pending upload under a key this device lacks holds the position '
      'too', () async {
    await insertDrive(lastBlockHeight: 40);
    await uploadStillPending();
    gatewayReturns(historyWithAnOrphan(), unopenedPending: ['tx-150']);

    await syncToCompletion();

    expect(await savedPosition(), 40);
    expect(syncRepository.drivesNeedingAnotherKey, {driveId});
    expect(await folderIds(), isNot(contains('missing-folder')));
  });

  test('pending uploads that open move the position as before', () async {
    await insertDrive(lastBlockHeight: 40);
    await uploadStillPending();
    gatewayReturns(historyWithAnOrphan());

    await syncToCompletion();

    expect(await savedPosition(), 100);
    expect(await folderIds(), contains('missing-folder'));
  });

  test(
      'a held drive goes down to just below what held it, so a second '
      'sync in the same session reads it again', () async {
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 2000);
    await insertDrive(lastBlockHeight: 1000);
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-800'], lowestUnopened: 800);

    await syncToCompletion();
    expect(await savedPosition(), 799);

    // Later in the session: no look-back, so it starts at the saved
    // position itself.
    await syncToCompletion();
    final starts = verify(() => arweave.getSegmentedTransactionsFromDrive(
          any(),
          ownerAddress: any(named: 'ownerAddress'),
          minBlockHeight: captureAny(named: 'minBlockHeight'),
          maxBlockHeight: any(named: 'maxBlockHeight'),
          strategy: any(named: 'strategy'),
        )).captured;
    expect(starts.last as int, lessThanOrEqualTo(800));
  });

  test(
      'a held drive does not read a drive state artifact, which could start '
      'it above what held it, even after a restart', () async {
    final discovery = _CountingDiscovery();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      enableSyncFromSnapshot: false,
      enableSyncFromDriveState: true,
      autoSync: true,
    ));
    // A new repository is what an app restart starts with.
    void startApp() => syncRepository = SyncRepository(
          arweave: arweave,
          driveDao: db.driveDao,
          configService: configService,
          batchProcessor: BatchProcessor(),
          snapshotValidationService: snapshotValidation,
          userPreferencesRepository: userPreferences,
          driveStateSyncSource: DriveStateSyncSource(
            arweave: arweave,
            discovery: discovery,
            importer: DriveStateImporter(db.driveDao),
            reporter: DriveStateOutcomeReporter(sink: (_, __) {}),
          ),
        );
    startApp();
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 2000);
    await insertDrive(lastBlockHeight: 1000);
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-800'], lowestUnopened: 800);

    await syncToCompletion();
    expect(discovery.calls, 1);

    // The stub tells the history pass from the pending one by order.
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-800'], lowestUnopened: 800);
    await syncToCompletion();
    expect(discovery.calls, 1);

    startApp();
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-800'], lowestUnopened: 800);
    await syncToCompletion();
    expect(discovery.calls, 1);
    expect(await savedPosition(), 799);

    // Once nothing holds it, artifacts are read again.
    gatewayReturns([...historyWithAnOrphan(), opened('tx-800')]);
    await syncToCompletion();
    await syncToCompletion();
    expect(discovery.calls, 2);
  });

  test(
      'a drive with key versions reads drive state artifacts: their rows say '
      'which key each was written with', () async {
    final discovery = _CountingDiscovery();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      enableSyncFromSnapshot: false,
      enableSyncFromDriveState: true,
      autoSync: true,
    ));
    syncRepository = SyncRepository(
      arweave: arweave,
      driveDao: db.driveDao,
      configService: configService,
      batchProcessor: BatchProcessor(),
      snapshotValidationService: snapshotValidation,
      userPreferencesRepository: userPreferences,
      driveStateSyncSource: DriveStateSyncSource(
        arweave: arweave,
        discovery: discovery,
        importer: DriveStateImporter(db.driveDao),
        reporter: DriveStateOutcomeReporter(sink: (_, __) {}),
      ),
    );
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 2000);
    await insertDrive(lastBlockHeight: 1000);
    gatewayReturns([folder(rootFolderId)]);

    await db.driveDao.markKeyVersions(driveId);
    await syncToCompletion();
    expect(discovery.calls, 1);
  });

  test(
      'the position lowered is the one stored now, not the one the sync '
      'began with', () async {
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 3000);
    await insertDrive(lastBlockHeight: 100);
    // What a drive state import does before the walk: moves the stored
    // position on.
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-1800'],
        lowestUnopened: 1800,
        duringHistory: () => db.driveDao.writeToDrive(const DrivesCompanion(
              id: Value(driveId),
              lastBlockHeight: Value(2000),
            )));

    await syncToCompletion();

    expect(await savedPosition(), 1799);
  });

  test(
      'the position goes down before the hold is stored, so a stop between '
      'them leaves nothing above what held it', () async {
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 3000);
    await insertDrive(lastBlockHeight: 100);
    await db.customStatement('CREATE TRIGGER no_holds BEFORE INSERT ON '
        "drives_held_for_keys BEGIN SELECT RAISE(ABORT, 'stopped'); END");
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-1800'],
        lowestUnopened: 1800,
        duringHistory: () => db.driveDao.writeToDrive(const DrivesCompanion(
              id: Value(driveId),
              lastBlockHeight: Value(2000),
            )));

    await syncToCompletion();

    expect(await savedPosition(), 1799);
    expect(await db.driveDao.heldTxIds(driveId), isEmpty);
  });

  test(
      'a held drive does not read snapshots, which could leave out what held '
      'it', () async {
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      enableSyncFromSnapshot: true,
      autoSync: true,
    ));
    when(() => arweave.getAllSnapshotsOfDrive(any(), any(),
            ownerAddress: any(named: 'ownerAddress')))
        .thenAnswer((_) => const Stream.empty());
    when(() => snapshotValidation.validateSnapshotItems(any()))
        .thenAnswer((_) async => []);
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);

    await syncToCompletion();
    verify(() => arweave.getAllSnapshotsOfDrive(any(), any(),
        ownerAddress: any(named: 'ownerAddress'))).called(1);

    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);
    await syncToCompletion();
    verifyNever(() => arweave.getAllSnapshotsOfDrive(any(), any(),
        ownerAddress: any(named: 'ownerAddress')));
  });

  test(
      'an item under a key ID the person chose to ignore holds nothing: the '
      'drive is walked to the end', () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), isNotEmpty);

    await db.driveDao.ignoreUnreadKeys(driveId);
    expect(await db.driveDao.ignoredKeyIds(driveId), {_keyId});
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);
    await syncToCompletion();

    expect(await db.driveDao.heldTxIds(driveId), isEmpty);
    expect(await savedPosition(), 100);
  });

  test(
      'a hold kept from schema 34, with no key ID, takes the one the next '
      'walk reads', () async {
    await insertDrive(lastBlockHeight: 40);
    await db.driveDao.setHeldTxs(driveId, {'tx-newer': ''});

    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);
    await syncToCompletion();

    expect(await db.driveDao.heldTxs(driveId), {'tx-newer': _keyId});
  });

  // A read that fails for a moment (a gateway error) must not be read past:
  // an ordinary sync would then see nothing new in the drive and never try
  // that item again.
  group('an item that could not be read', () {
    test('keeps the position just below it, and the next sync reads it',
        () async {
      when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 2000);
      await insertDrive(lastBlockHeight: 1000);
      gatewayReturns(historyWithAnOrphan(),
          skipped: ['tx-1500'], lowestSkipped: 1500);

      await syncToCompletion();
      expect(await savedPosition(), 1499);

      gatewayReturns([...historyWithAnOrphan(), opened('tx-1500')]);
      await syncToCompletion();
      final starts = verify(() => arweave.getSegmentedTransactionsFromDrive(
            any(),
            ownerAddress: any(named: 'ownerAddress'),
            minBlockHeight: captureAny(named: 'minBlockHeight'),
            maxBlockHeight: any(named: 'maxBlockHeight'),
            strategy: any(named: 'strategy'),
          )).captured;
      expect(starts.last as int, lessThanOrEqualTo(1500));
      expect(await folderIds(), contains('opened-tx-1500'));
      expect(await savedPosition(), 2000);
    });

    test('above the old position: moves up to just below it', () async {
      await insertDrive(lastBlockHeight: 40);
      gatewayReturns(historyWithAnOrphan(),
          skipped: ['tx-60'], lowestSkipped: 60);

      await syncToCompletion();

      expect(await savedPosition(), 59);
    });

    test('with no block (not mined yet) lets the position move', () async {
      await insertDrive(lastBlockHeight: 40);
      gatewayReturns(historyWithAnOrphan(), skipped: ['tx-pending']);

      await syncToCompletion();

      expect(await savedPosition(), 100);
    });

    test('and an unopened one: the lower of the two wins', () async {
      when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 2000);
      await insertDrive(lastBlockHeight: 1000);
      gatewayReturns(historyWithAnOrphan(),
          skipped: ['tx-800'],
          lowestSkipped: 800,
          unopened: ['tx-900'],
          lowestUnopened: 900);

      await syncToCompletion();

      expect(await savedPosition(), 799);
    });
  });

  test('a held drive stays held while any of its entities could not be read',
      () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);
    await syncToCompletion();

    // The read of what held it fails this time: nothing unopened, one
    // skipped.
    gatewayReturns(historyWithAnOrphan(), skipped: ['tx-newer']);
    await syncToCompletion();

    expect(await savedPosition(), 40);
    expect(await db.driveDao.heldTxIds(driveId), isNotEmpty);
    expect(await folderIds(), isNot(contains('missing-folder')));

    gatewayReturns([...historyWithAnOrphan(), opened('tx-newer')]);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), isEmpty);
    expect(await savedPosition(), 100);
  });

  test(
      'when the hold lifts, the folders its stored files lack are made, '
      'though the walk began after those files', () async {
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 2000);
    await insertDrive(lastBlockHeight: 1000);
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-800'], lowestUnopened: 800);
    await syncToCompletion();
    expect(await folderIds(), isNot(contains('missing-folder')));

    // The next walk starts at 799 and meets what held it, now opened: not
    // the file.
    gatewayReturns([opened('tx-800')]);
    await syncToCompletion();

    expect(await db.driveDao.heldTxIds(driveId), isEmpty);
    expect(await folderIds(), contains('missing-folder'));
  });

  test(
      'a stop before the folders are written leaves the hold, so the next '
      'sync writes them', () async {
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 2000);
    await insertDrive(lastBlockHeight: 1000);
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-800'], lowestUnopened: 800);
    await syncToCompletion();

    // The ghost folder's write fails, as a stop or a crash there would.
    await db.customStatement('CREATE TRIGGER no_ghosts BEFORE INSERT ON '
        'folder_entries WHEN NEW.isGhost = 1 '
        "BEGIN SELECT RAISE(ABORT, 'stopped'); END");
    gatewayReturns([opened('tx-800')]);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), isNotEmpty);
    expect(await folderIds(), isNot(contains('missing-folder')));

    await db.customStatement('DROP TRIGGER no_ghosts');
    gatewayReturns([opened('tx-800')]);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), isEmpty);
    expect(await folderIds(), contains('missing-folder'));
  });

  test(
      'a held transaction opened in a batch that did not commit still holds '
      'the drive', () async {
    await insertDrive(lastBlockHeight: 40);
    await uploadStillPending();
    gatewayReturns(historyWithAnOrphan(), unopenedPending: ['tx-p']);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), {'tx-p'});

    // The pending pass opens it, and its batch's write fails: the pass is
    // best effort, so the sync goes on.
    await db.customStatement('CREATE TRIGGER no_write BEFORE INSERT ON '
        "folder_revisions WHEN NEW.folderId = 'opened-tx-p' "
        "BEGIN SELECT RAISE(ABORT, 'stopped'); END");
    gatewayReturns(historyWithAnOrphan(), pendingEntities: [opened('tx-p')]);
    await syncToCompletion();

    expect(await db.driveDao.heldTxIds(driveId), {'tx-p'});
    expect(await savedPosition(), 40);
  });

  test('a held drive whose pending transactions cannot be read stays held',
      () async {
    await insertDrive(lastBlockHeight: 40);
    await uploadStillPending();
    gatewayReturns(historyWithAnOrphan(), unopenedPending: ['tx-150']);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), isNotEmpty);

    gatewayReturns(historyWithAnOrphan());
    when(() => arweave.getPendingTransactionsForDrive(
          any(),
          ownerAddress: any(named: 'ownerAddress'),
        )).thenAnswer((_) => Stream.error(Exception('gateway down')));
    await syncToCompletion();

    expect(await db.driveDao.heldTxIds(driveId), isNotEmpty);
    expect(await savedPosition(), 40);
    expect(await folderIds(), isNot(contains('missing-folder')));
  });

  test(
      'a held drive reads its pending transactions even with none of this '
      'device\'s own pending', () async {
    await insertDrive(lastBlockHeight: 40);
    await uploadStillPending();
    gatewayReturns(historyWithAnOrphan(), unopenedPending: ['tx-150']);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), isNotEmpty);

    // This device's upload is mined; what held the drive, another
    // device's, is still pending.
    await db.customStatement('DELETE FROM file_revisions');
    await db.customStatement('DELETE FROM network_transactions');
    gatewayReturns(historyWithAnOrphan(), unopenedPending: ['tx-150']);
    await syncToCompletion();

    expect(await db.driveDao.heldTxIds(driveId), isNotEmpty);
    expect(await savedPosition(), 40);
  });

  test('a held drive already below what held it is not moved', () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(),
        unopened: ['tx-800'], lowestUnopened: 800);

    await syncToCompletion();

    expect(await savedPosition(), 40);
  });

  test('a drive never synced stays never synced', () async {
    await insertDrive();
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);

    await syncToCompletion();

    expect(await savedPosition(), isNull);
  });

  test(
      'a held drive stays held when a sync does not read what held it, '
      'whatever the reason', () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);
    await syncToCompletion();

    // No failure anywhere: the gateway just doesn't hand it back.
    gatewayReturns(historyWithAnOrphan());
    await syncToCompletion();

    expect(await db.driveDao.heldTxIds(driveId), {'tx-newer'});
    expect(await savedPosition(), 40);
    expect(await folderIds(), isNot(contains('missing-folder')));
    expect(syncRepository.drivesNeedingAnotherKey, {driveId});
  });

  test('a deep sync starts a held drive over, holds included', () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-gone']);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId), {'tx-gone'});

    // A transaction no gateway serves any more: the way out.
    gatewayReturns(historyWithAnOrphan());
    final wallet = _MockWallet();
    when(() => wallet.getAddress()).thenAnswer((_) async => ownerAddress);
    await syncRepository
        .syncSingleDrive(driveId: driveId, wallet: wallet, syncDeep: true)
        .drain<void>();

    expect(await db.driveDao.heldTxIds(driveId), isEmpty);
    expect(await savedPosition(), 100);
  });

  test('once they open, the next sync moves the position and repairs',
      () async {
    await insertDrive(lastBlockHeight: 40);
    gatewayReturns(historyWithAnOrphan(), unopened: ['tx-newer']);
    await syncToCompletion();

    gatewayReturns([...historyWithAnOrphan(), opened('tx-newer')]);
    await syncToCompletion();

    expect(await savedPosition(), 100);
    expect(syncRepository.drivesNeedingAnotherKey, isEmpty);
    expect(await folderIds(), contains('missing-folder'));
  });

  // An older revision held for a key, then a newer one stored meanwhile
  // (an older client, or two password changes at once): once the key
  // arrives the older one joins the history, and the newer stays current.
  test('a held revision older than the stored one is history, not current',
      () async {
    await insertDrive(lastBlockHeight: 40);
    final newerFolder = folder('folder-x', parentFolderId: rootFolderId)
      ..name = 'renamed'
      ..txId = 'folder-newer'
      ..createdAt = DateTime(2026, 9, 1);
    final newerFile = file('file-x')
      ..name = 'renamed.txt'
      ..txId = 'file-newer'
      ..createdAt = DateTime(2026, 9, 1);
    gatewayReturns([folder(rootFolderId), newerFolder, newerFile],
        unopened: ['folder-older', 'file-older']);
    await syncToCompletion();
    expect(await db.driveDao.heldTxIds(driveId),
        containsAll(['folder-older', 'file-older']));

    final olderFolder = folder('folder-x', parentFolderId: rootFolderId)
      ..name = 'first'
      ..txId = 'folder-older';
    final olderFile = file('file-x')
      ..name = 'first.txt'
      ..txId = 'file-older';
    gatewayReturns([olderFolder, olderFile]);
    await syncToCompletion();

    final folderEntry = await (db.select(db.folderEntries)
          ..where((f) => f.id.equals('folder-x')))
        .getSingle();
    expect(folderEntry.name, 'renamed');
    final fileEntry = await (db.select(db.fileEntries)
          ..where((f) => f.id.equals('file-x')))
        .getSingle();
    expect(fileEntry.name, 'renamed.txt');

    final folderRevisions = await (db.select(db.folderRevisions)
          ..where((r) => r.folderId.equals('folder-x')))
        .get();
    expect(folderRevisions.map((r) => r.metadataTxId),
        unorderedEquals(['folder-newer', 'folder-older']));
    final fileRevisions = await (db.select(db.fileRevisions)
          ..where((r) => r.fileId.equals('file-x')))
        .get();
    expect(fileRevisions.map((r) => r.metadataTxId),
        unorderedEquals(['file-newer', 'file-older']));
    expect(await db.driveDao.heldTxIds(driveId), isEmpty);
  });

  // A file whose contents' key no ring key matched is stored as unmatched.
  // Once that key joins the ring the drive is read again
  // (DriveDao.putDriveKeyRing), and the same revisions read again carry
  // the key found.
  group('a revision read again with its contents\' key found', () {
    FileEntity fileUnder(String dataDriveKeyId,
            {String txId = 'metadata-file-a', DateTime? at}) =>
        file('file-a')
          ..txId = txId
          ..createdAt = at ?? DateTime(2026, 8, 29)
          ..dataDriveKeyId = dataDriveKeyId;

    Future<List<String?>> revisionKeys() async => [
          for (final r in await (db.select(db.fileRevisions)
                ..orderBy([(r) => OrderingTerm(expression: r.dateCreated)]))
              .get())
            r.dataDriveKeyId,
        ];
    Future<String?> entryKey() async =>
        (await db.select(db.fileEntries).getSingle()).dataDriveKeyId;

    test('records it on the revision and the file', () async {
      await insertDrive();
      gatewayReturns([folder(rootFolderId), fileUnder('unmatched')]);
      await syncToCompletion();
      expect(await entryKey(), 'unmatched');

      gatewayReturns([folder(rootFolderId), fileUnder(_keyId)]);
      await syncToCompletion();

      expect(await revisionKeys(), [_keyId]);
      expect(await entryKey(), _keyId);
    });

    test('a key joining while a sync runs still has the history read again',
        () async {
      await insertDrive();
      gatewayReturns([folder(rootFolderId), fileUnder('unmatched')]);
      await syncToCompletion();

      gatewayReturns([folder(rootFolderId), fileUnder('unmatched')],
          duringHistory: () => db.driveDao.putDriveKeyRing(
                driveId: driveId,
                ring: DriveKeyRing.stored(
                  current: DriveKeyVersion(_keyId, List.filled(32, 2)),
                  earlier: [
                    DriveKeyVersion(originalDriveKeyId, List.filled(32, 1))
                  ],
                ),
              ));
      await syncToCompletion();

      final drive = await db.driveDao.driveById(driveId: driveId).getSingle();
      expect(drive.lastBlockHeight, 0,
          reason: 'the sync that was running must not write over the rewind');
    });

    test('records it on an earlier revision, the file keeping its own',
        () async {
      await insertDrive();
      final later = DateTime(2026, 9, 1);
      gatewayReturns([
        folder(rootFolderId),
        fileUnder('unmatched'),
        fileUnder('original', txId: 'metadata-later', at: later)
          ..name = 'renamed',
      ]);
      await syncToCompletion();

      gatewayReturns([
        folder(rootFolderId),
        fileUnder(_keyId),
        fileUnder('original', txId: 'metadata-later', at: later)
          ..name = 'renamed',
      ]);
      await syncToCompletion();

      expect(await revisionKeys(), [_keyId, 'original']);
      expect(await entryKey(), 'original');
    });

    test('never changes a key already recorded', () async {
      await insertDrive();
      gatewayReturns([folder(rootFolderId), fileUnder('original')]);
      await syncToCompletion();

      gatewayReturns([folder(rootFolderId), fileUnder(_keyId)]);
      await syncToCompletion();

      expect(await revisionKeys(), ['original']);
      expect(await entryKey(), 'original');
    });
  });
}
