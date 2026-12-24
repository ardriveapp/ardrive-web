import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/sync/data/snapshot_validation_service.dart';
import 'package:ardrive/sync/domain/models/drive_entity_history.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/utils/batch_processor.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/user/user_preferences.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';

class _MockSnapshotValidationService extends Mock
    implements SnapshotValidationService {}

class _MockUserPreferencesRepository extends Mock
    implements UserPreferencesRepository {}

class _MockWallet extends Mock implements Wallet {}

/// A drive held for its key whose sync fails part way never decided whether
/// its hold lifts, so the ghost folders its committed files call for are not
/// made, even when another drive in the same sync finishes.
const _keyId = '11111111-1111-4111-8111-111111111111';

void main() {
  const owner = 'owner-address';
  const held = 'drive-held';
  const fine = 'drive-fine';
  const ghostParent = 'folder-maybe-held';

  late Database db;
  late MockArweaveService arweave;
  late _MockWallet wallet;
  late SyncRepository syncRepository;
  late List<String> firstBatchUnopened;

  DriveEntityHistoryTransactionModel transaction(String driveId, int i) =>
      DriveEntityHistoryTransactionModel(
        transactionCommonMixin:
            DriveEntityHistory$Query$TransactionConnection$TransactionEdge$Transaction
                .fromJson({
          'id': '$driveId-tx-$i',
          'owner': {'address': owner},
          'tags': <dynamic>[],
          'block': {'height': 60, 'timestamp': 6000},
        }),
        cursor: 'cursor-$i',
      );

  FolderEntity root(String driveId) => FolderEntity(
        id: '$driveId-root',
        driveId: driveId,
        name: driveId,
      )
        ..txId = 'metadata-$driveId-root'
        ..ownerAddress = owner
        ..createdAt = DateTime(2026, 12, 5);

  FileEntity file(String driveId, String id, {required String parent}) =>
      FileEntity(
        id: id,
        driveId: driveId,
        parentFolderId: parent,
        name: id,
        size: 1,
        lastModifiedDate: DateTime(2026, 12, 5),
        dataTxId: 'data-$id',
        dataContentType: 'text/plain',
      )
        ..txId = 'metadata-$id'
        ..ownerAddress = owner
        ..createdAt = DateTime(2026, 12, 5);

  Future<void> insertDrive(String id) => db.into(db.drives).insert(
        DrivesCompanion.insert(
          id: id,
          name: id,
          ownerAddress: owner,
          rootFolderId: '$id-root',
          privacy: DrivePrivacyTag.public,
          lastBlockHeight: const Value(50),
        ),
      );

  setUp(() async {
    db = getTestDb();
    firstBatchUnopened = [];
    arweave = MockArweaveService();
    wallet = _MockWallet();
    final configService = MockConfigService();
    final userPreferences = _MockUserPreferencesRepository();

    when(() => wallet.getAddress()).thenAnswer((_) async => owner);
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      enableSyncFromSnapshot: false,
    ));
    when(() => arweave.getCurrentBlockHeight()).thenAnswer((_) async => 100);
    when(() => arweave.clearUserDriveTxsCache()).thenReturn(null);
    when(() => arweave.snapshotMetadataHits).thenReturn(<String, int>{});
    when(() => arweave.snapshotMetadataMisses).thenReturn(<String, int>{});
    when(() => arweave.probeActiveDriveIds(
          driveIds: any(named: 'driveIds'),
          minBlockHeight: any(named: 'minBlockHeight'),
          ownerAddress: any(named: 'ownerAddress'),
        )).thenAnswer((_) async => (
          activeDriveIds: {held, fine},
          isComplete: true,
        ));
    when(() => arweave.getPendingTransactionsForDrive(
          any(),
          ownerAddress: any(named: 'ownerAddress'),
        )).thenAnswer((_) => const Stream.empty());
    // Enough transactions for more than one batch at any batch size.
    when(() => arweave.getSegmentedTransactionsFromDrive(
          any(),
          ownerAddress: any(named: 'ownerAddress'),
          minBlockHeight: any(named: 'minBlockHeight'),
          maxBlockHeight: any(named: 'maxBlockHeight'),
          strategy: any(named: 'strategy'),
        )).thenAnswer((invocation) {
      final driveId = invocation.positionalArguments.first as String;
      return Stream.value(
          [for (var i = 0; i < 500; i++) transaction(driveId, i)]);
    });
    var heldBatches = 0;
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
        )).thenAnswer((invocation) async {
      final driveId = invocation.namedArguments[#driveId] as String;
      if (driveId == fine) {
        return DriveEntityHistory(60, [BlockEntities(60)..entities = []]);
      }
      // The held drive: its first batch commits a file in a folder it
      // seems to lack, and its second fails.
      if (heldBatches++ == 0) {
        return DriveEntityHistory(60, [
          BlockEntities(60)
            ..entities = [
              root(held),
              file(held, 'orphan', parent: ghostParent),
            ],
        ], unopenedKeyed: {
          for (final t in firstBatchUnopened) t: _keyId
        });
      }
      throw Exception('gateway down');
    });
    when(() => userPreferences.saveUserHasHiddenItem(any()))
        .thenAnswer((_) async {});
    when(() => userPreferences.load()).thenAnswer(
      (_) async => const UserPreferences(
        currentTheme: ArDriveThemes.light,
        lastSelectedDriveId: null,
      ),
    );

    await insertDrive(held);
    await insertDrive(fine);
    await db.driveDao.setHeldTxs(held, {'tx-held': _keyId});

    syncRepository = SyncRepository(
      arweave: arweave,
      driveDao: db.driveDao,
      configService: configService,
      batchProcessor: BatchProcessor(),
      snapshotValidationService: _MockSnapshotValidationService(),
      userPreferencesRepository: userPreferences,
    );
  });

  tearDown(() => db.close());

  test('no ghost folder for a held drive whose sync failed part way', () async {
    await syncRepository.syncAllDrives(wallet: wallet).drain<void>();

    final files = await db.select(db.fileEntries).get();
    expect([for (final f in files) f.id], contains('orphan'));
    final folders = await db.select(db.folderEntries).get();
    expect([for (final f in folders) f.id], isNot(contains(ghostParent)));
    expect(await db.driveDao.heldTxIds(held), {'tx-held'});
  });

  test(
      'what an early batch could not open holds the drive even when a later '
      'batch fails', () async {
    await db.driveDao.setHeldTxs(held, const {});
    firstBatchUnopened = ['tx-new-key'];

    await syncRepository.syncAllDrives(wallet: wallet).drain<void>();

    expect(await db.driveDao.heldTxIds(held), {'tx-new-key'});
  });
}
