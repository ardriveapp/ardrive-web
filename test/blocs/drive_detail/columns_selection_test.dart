import 'dart:async';

import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/blocs/drive_detail/utils/breadcrumb_builder.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/arfs/repository/drive_repository.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/services/config/selected_gateway.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/utils/local_key_value_store.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/utils.dart';

class _MockDriveRepository extends Mock implements DriveRepository {}

class _MockActivityTracker extends Mock implements ActivityTracker {}

class _MockBreadcrumbBuilder extends Mock implements BreadcrumbBuilder {}

/// Columns: choosing in an earlier column while a deeper folder is open.
/// The List and Gallery choice lives in the explorer's state and is kept per
/// drive on this device, so a photo drive opens as a gallery and a work drive
/// as a list.
void main() {
  setUpAll(() => registerFallbackValue(SyncTrigger.background));

  late Database db;
  late DriveDao driveDao;
  late _MockDriveRepository driveRepository;
  late MockSyncBloc syncCubit;
  late MockProfileCubit profileCubit;
  late _MockActivityTracker activityTracker;
  late _MockBreadcrumbBuilder breadcrumbBuilder;
  late MockArDriveAuth auth;
  late MockConfigService configService;
  late StreamController<SyncState> syncStates;

  Future<void> insertDrive() async {
    await addTestFilesToDb(
      db,
      driveId: 'drive',
      rootFolderId: 'root',
      nestedFolderId: 'nested',
      emptyNestedFolderCount: 1,
      emptyNestedFolderIdPrefix: 'empty',
      rootFolderFileCount: 3,
      nestedFolderFileCount: 2,
    );
    await (db.update(db.drives)..where((d) => d.id.equals('drive')))
        .write(const DrivesCompanion(lastBlockHeight: Value(10)));
    await driveDao.insertFolderRevision(
      FolderRevisionsCompanion.insert(
        folderId: 'root',
        driveId: 'drive',
        name: 'drive',
        metadataTxId: 'metadata-drive',
        action: RevisionAction.create,
      ),
    );
  }

  DriveDetailCubit buildCubit(String driveId) => DriveDetailCubit(
        driveId: driveId,
        profileCubit: profileCubit,
        driveDao: driveDao,
        configService: configService,
        activityTracker: activityTracker,
        auth: auth,
        breadcrumbBuilder: breadcrumbBuilder,
        syncCubit: syncCubit,
        driveRepository: driveRepository,
      );

  Future<DriveDetailLoadSuccess> loaded(DriveDetailCubit cubit) async {
    for (var i = 0; i < 50; i++) {
      final state = cubit.state;
      if (state is DriveDetailLoadSuccess) return state;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('the drive did not load: ${cubit.state}');
  }

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    // The store keeps the first preferences it was ever given, which may be
    // another test's; empty that one, through the store.
    final store = await LocalKeyValueStore.getInstance(
        prefs: await SharedPreferences.getInstance());
    for (final key in store.getKeys().toList()) {
      await store.remove(key);
    }

    db = getTestDb();
    driveDao = db.driveDao;
    driveRepository = _MockDriveRepository();
    syncCubit = MockSyncBloc();
    profileCubit = MockProfileCubit();
    activityTracker = _MockActivityTracker();
    breadcrumbBuilder = _MockBreadcrumbBuilder();
    auth = MockArDriveAuth();
    configService = MockConfigService();
    syncStates = StreamController<SyncState>.broadcast();

    when(() => driveRepository.watchDrive(driveId: any(named: 'driveId')))
        .thenAnswer((invocation) => driveDao
            .driveById(
              driveId: invocation.namedArguments[#driveId] as String,
            )
            .watchSingleOrNull());
    when(() => syncCubit.completedDriveIds).thenReturn(const []);
    when(() => syncCubit.waitCurrentSync()).thenAnswer((_) async {});
    whenListen(syncCubit, syncStates.stream, initialState: SyncIdle());
    whenListen(
      profileCubit,
      const Stream<ProfileState>.empty(),
      initialState: ProfileCheckingAvailability(),
    );
    when(() => activityTracker.isUploading).thenReturn(false);
    when(() => breadcrumbBuilder.buildForFolder(
          folderId: any(named: 'folderId'),
          rootFolderId: any(named: 'rootFolderId'),
          driveId: any(named: 'driveId'),
        )).thenAnswer((_) async => []);
  });

  tearDown(() async {
    await syncStates.close();
    await db.close();
  });

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 300));

  test('choosing a file of an earlier column keeps it chosen with the panel',
      () async {
    when(() => configService.config).thenReturn(
      AppConfig(
        allowedDataItemSizeForTurbo: 1,
        stripePublishableKey: 'stripePublishableKey',
        arweaveGatewayForDataRequest: const SelectedGateway(
          label: 'Gateway',
          url: 'https://gateway.example',
        ),
      ),
    );
    await insertDrive();
    final cubit = DriveDetailCubit(
      driveId: 'drive',
      profileCubit: profileCubit,
      driveDao: driveDao,
      configService: configService,
      activityTracker: activityTracker,
      auth: auth,
      breadcrumbBuilder: breadcrumbBuilder,
      syncCubit: syncCubit,
      driveRepository: driveRepository,
    );
    addTearDown(cubit.close);
    await loaded(cubit);

    // A deeper folder is open, as in the second column.
    unawaited(cubit.openFolder(folderId: 'nested'));
    await settle();
    expect((cubit.state as DriveDetailLoadSuccess).folderInView.folder.id,
        'nested');

    // What the columns do on a press of a file in the first column.
    // Its future holds the folder's subscription, so it is not awaited.
    var returned = false;
    unawaited(cubit.openFolder(folderId: 'root').then((_) => returned = true));
    final root =
        await db.driveDao.watchFolderContents('drive', folderId: 'root').first;
    final item =
        DriveDataTableItemMapper.toFileDataTableItem(root.files.first, 0, true);
    await cubit.selectDataItem(item, openDetails: true);
    await settle();

    final state = cubit.state as DriveDetailLoadSuccess;
    expect(state.folderInView.folder.id, 'root');
    expect(state.selectedItem?.id, item.id);
    expect(state.showSelectedItemDetails, isTrue);
    expect(returned, isFalse);
  });
}
