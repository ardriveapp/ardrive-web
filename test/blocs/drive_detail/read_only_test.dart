import 'dart:async';

import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/blocs/drive_detail/utils/breadcrumb_builder.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/arfs/repository/drive_repository.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/local_key_value_store.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/utils.dart';

class _MockDriveRepository extends Mock implements DriveRepository {}

class _MockActivityTracker extends Mock implements ActivityTracker {}

class _MockBreadcrumbBuilder extends Mock implements BreadcrumbBuilder {}

/// A drive with records no password here opens is read-only
/// (ReadOnlyDrives): the explorer offers its owner no writes while it is.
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
  late ReadOnlyDrives readOnlyDrives;

  Future<void> insertDrive(String driveId) async {
    final root = 'root-$driveId';
    await db.into(db.drives).insert(
          DrivesCompanion.insert(
            id: driveId,
            name: driveId,
            ownerAddress: 'owner-address',
            rootFolderId: root,
            privacy: DrivePrivacyTag.public,
            lastBlockHeight: const Value(10),
          ),
        );
    await db.into(db.folderEntries).insert(
          FolderEntriesCompanion.insert(
            id: root,
            driveId: driveId,
            name: driveId,
            path: '',
          ),
        );
    await driveDao.insertFolderRevision(
      FolderRevisionsCompanion.insert(
        folderId: root,
        driveId: driveId,
        name: driveId,
        metadataTxId: 'metadata-$driveId',
        action: RevisionAction.create,
      ),
    );
    await db.into(db.folderEntries).insert(
          FolderEntriesCompanion.insert(
            id: 'child-$driveId',
            driveId: driveId,
            parentFolderId: Value(root),
            name: 'child',
            path: '',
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
        readOnlyDrives: readOnlyDrives,
      );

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
    final owner = ProfileLoggedIn(
      user: User(
        password: 'password',
        wallet: getTestWallet(),
        walletAddress: 'owner-address',
        walletBalance: BigInt.zero,
        cipherKey: SecretKey(List.filled(32, 1)),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      ),
      useTurbo: false,
    );
    whenListen(
      profileCubit,
      Stream<ProfileState>.value(owner),
      initialState: owner,
    );
    when(() => auth.currentUser).thenReturn(owner.user);
    readOnlyDrives = ReadOnlyDrives(driveDao);
    when(() => activityTracker.isUploading).thenReturn(false);
    when(() => breadcrumbBuilder.buildForFolder(
          folderId: any(named: 'folderId'),
          rootFolderId: any(named: 'rootFolderId'),
          driveId: any(named: 'driveId'),
        )).thenAnswer((_) async => []);
  });

  tearDown(() async {
    await syncStates.close();
    await readOnlyDrives.dispose();
    await db.close();
  });

  Future<DriveDetailLoadSuccess> settled(
    DriveDetailCubit cubit,
    bool Function(DriveDetailLoadSuccess) done,
  ) async {
    for (var i = 0; i < 100; i++) {
      final state = cubit.state;
      if (state is DriveDetailLoadSuccess && done(state)) return state;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('never settled: ${cubit.state}');
  }

  test(
      'the owner may write until the drive turns read-only, and again once '
      'the files are ignored', () async {
    await insertDrive('photos');
    final cubit = buildCubit('photos');
    addTearDown(cubit.close);

    var state = await settled(cubit, (s) => s.hasWritePermissions);
    expect(state.currentFolderContents.every((i) => i.isOwner), isTrue);

    await driveDao.setUnopenedKeyRecords('photos', {'record': 'key-2'});
    state = await settled(cubit, (s) => !s.hasWritePermissions);
    expect(state.currentFolderContents.any((i) => i.isOwner), isFalse,
        reason: 'no item offers a write');

    await driveDao.ignoreUnreadKeys('photos');
    state = await settled(cubit, (s) => s.hasWritePermissions);
    expect(state.currentFolderContents.every((i) => i.isOwner), isTrue);
  });

  test(
      'a selected item takes the write permission its row is given, both '
      'ways', () async {
    await insertDrive('photos');
    final cubit = buildCubit('photos');
    addTearDown(cubit.close);

    var state = await settled(cubit, (s) => s.hasWritePermissions);
    final item = state.currentFolderContents.first;
    await cubit.selectDataItem(item);
    expect(cubit.selectedItem?.isOwner, isTrue);

    await driveDao.setUnopenedKeyRecords('photos', {'record': 'key-2'});
    state = await settled(cubit, (s) => !s.hasWritePermissions);
    expect(state.selectedItem?.id, item.id);
    expect(state.selectedItem?.isOwner, isFalse,
        reason: 'the details panel offers no write either');

    await driveDao.ignoreUnreadKeys('photos');
    state = await settled(cubit, (s) => s.hasWritePermissions);
    expect(state.selectedItem?.id, item.id);
    expect(state.selectedItem?.isOwner, isTrue);
  });

  test('another drive being read-only changes nothing here', () async {
    await insertDrive('photos');
    await driveDao.setUnopenedKeyRecords('work', {'record': 'key-2'});
    final cubit = buildCubit('photos');
    addTearDown(cubit.close);

    final state = await settled(cubit, (s) => s.hasWritePermissions);
    expect(state.hasWritePermissions, isTrue);
  });

  test(
      'a redraw that started before the drive turned read-only does not draw '
      'it writable when it finishes last', () async {
    await insertDrive('photos');
    final cubit = buildCubit('photos');
    addTearDown(cubit.close);
    await settled(cubit, (s) => s.hasWritePermissions);

    // The next redraw stalls at its breadcrumb; the one after doesn't.
    final stalled = Completer<void>();
    var calls = 0;
    when(() => breadcrumbBuilder.buildForFolder(
          folderId: any(named: 'folderId'),
          rootFolderId: any(named: 'rootFolderId'),
          driveId: any(named: 'driveId'),
        )).thenAnswer((_) async {
      if (calls++ == 0) await stalled.future;
      return [];
    });

    await db.into(db.folderEntries).insert(FolderEntriesCompanion.insert(
          id: 'new-folder',
          driveId: 'photos',
          parentFolderId: const Value('root-photos'),
          name: 'new',
          path: '',
        ));
    for (var i = 0; i < 50 && calls == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(calls, 1, reason: 'the first redraw is waiting');

    await driveDao.setUnopenedKeyRecords('photos', {'record': 'key-2'});
    await settled(cubit, (s) => !s.hasWritePermissions);

    stalled.complete();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final state = cubit.state as DriveDetailLoadSuccess;
    expect(state.hasWritePermissions, isFalse);
    expect(state.currentFolderContents.any((i) => i.isOwner), isFalse);
  });
}
