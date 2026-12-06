import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/sync/data/snapshot_validation_service.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/utils/batch_processor.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';

class _MockSnapshotValidationService extends Mock
    implements SnapshotValidationService {}

class _MockUserPreferencesRepository extends Mock
    implements UserPreferencesRepository {}

class _MockWallet extends Mock implements Wallet {}

class _MockDriveUnlocker extends Mock implements DriveUnlocker {}

/// Every sync starts with a fresh listing of the account's drive key
/// records, even one that ends at once: a listing kept from an earlier sync,
/// or from Unlock, could miss a record posted since.
void main() {
  late Database db;
  late MockArweaveService arweave;
  late _MockDriveUnlocker unlocker;
  late SyncRepository syncRepository;
  late _MockWallet wallet;

  setUpAll(() => registerFallbackValue(_MockWallet()));

  setUp(() {
    db = getTestDb();
    arweave = MockArweaveService();
    unlocker = _MockDriveUnlocker();
    when(() => unlocker.session).thenReturn(DriveUnlockSession());
    wallet = _MockWallet();
    final configService = MockConfigService();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      enableSyncFromSnapshot: false,
    ));
    // The sync fails at its first network read.
    when(() => wallet.getAddress()).thenAnswer((_) async => 'owner');
    when(() => arweave.getCurrentBlockHeight())
        .thenThrow(Exception('gateway down'));
    syncRepository = SyncRepository(
      arweave: arweave,
      driveDao: db.driveDao,
      configService: configService,
      batchProcessor: BatchProcessor(),
      snapshotValidationService: _MockSnapshotValidationService(),
      userPreferencesRepository: _MockUserPreferencesRepository(),
      driveUnlocker: unlocker,
    );
  });

  tearDown(() => db.close());

  Future<void> run(Stream<Object?> sync) async {
    try {
      await sync.drain<void>();
    } catch (_) {
      // A failed sync is the point.
    }
  }

  test('drive discovery starts with a fresh listing, before it reads drives',
      () async {
    when(() => arweave.getUniqueUserDriveEntities(
          any(),
          any(),
          resolvePrivateDriveKey: any(named: 'resolvePrivateDriveKey'),
          onDriveRead: any(named: 'onDriveRead'),
        )).thenThrow(Exception('gateway down'));

    try {
      await syncRepository.updateUserDrives(
          wallet: wallet,
          password: 'pw',
          cipherKey: SecretKey(List.filled(32, 1)));
    } catch (_) {
      // A failed discovery is fine here.
    }

    verifyInOrder([
      () => unlocker.refreshKeyRecords(),
      () => arweave.getUniqueUserDriveEntities(
            any(),
            any(),
            resolvePrivateDriveKey: any(named: 'resolvePrivateDriveKey'),
            onDriveRead: any(named: 'onDriveRead'),
          ),
    ]);
  });

  test('a sync of every drive that fails still started with a fresh listing',
      () async {
    await run(syncRepository.syncAllDrives(wallet: wallet));

    verify(() => unlocker.refreshKeyRecords()).called(1);
  });

  test('a sync of one drive that fails still started with a fresh listing',
      () async {
    await run(syncRepository.syncSingleDrive(driveId: 'drive', wallet: wallet));

    verify(() => unlocker.refreshKeyRecords()).called(1);
  });
}
