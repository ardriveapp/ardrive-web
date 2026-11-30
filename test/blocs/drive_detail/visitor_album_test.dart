import 'dart:async';

import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/blocs/drive_detail/utils/breadcrumb_builder.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/arfs/repository/drive_repository.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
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

/// A public drive opened without signing in opens as an album when its folder
/// is mostly photos, and a publication opens in the view its owner chose
/// (gallery PR 9). A view chosen on this device always wins.
void main() {
  setUpAll(() {
    registerFallbackValue(SyncTrigger.background);
    registerFallbackValue(getTestWallet());
    registerFallbackValue(ProfileType.json);
  });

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

  Future<void> insertDrive(String driveId,
      {String privacy = DrivePrivacyTag.public}) async {
    final root = 'root-$driveId';
    await db.into(db.drives).insert(
          DrivesCompanion.insert(
            id: driveId,
            name: driveId,
            ownerAddress: 'owner-address',
            rootFolderId: root,
            privacy: privacy,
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

  /// [count] files of [contentType] in the drive's root folder.
  Future<void> addFiles(String driveId, int count, String contentType) async {
    for (var i = 0; i < count; i++) {
      final id = '$driveId-$contentType-$i';
      final name = id.replaceAll('/', '-');
      final created = DateTime(2024, 1, 1);
      await db.into(db.fileEntries).insert(
            FileEntriesCompanion.insert(
              id: id,
              driveId: driveId,
              parentFolderId: 'root-$driveId',
              name: name,
              dataTxId: '$id-data',
              size: 1,
              lastModifiedDate: created,
              path: '',
              dataContentType: Value(contentType),
            ),
          );
      await driveDao.insertFileRevision(
        FileRevisionsCompanion.insert(
          fileId: id,
          driveId: driveId,
          parentFolderId: 'root-$driveId',
          name: name,
          size: 1,
          lastModifiedDate: created,
          metadataTxId: '$id-meta',
          dataTxId: '$id-data',
          action: RevisionAction.create,
          dateCreated: Value(created),
          dataContentType: Value(contentType),
        ),
      );
    }
  }

  DriveDetailCubit buildCubit(String driveId,
          {ExplorerViewMode? publicationDefaultView}) =>
      DriveDetailCubit(
        publicationDefaultView: publicationDefaultView,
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

  tearDown(() => PublicationMode.debugSet(null));

  void signedIn() => whenListen(
        profileCubit,
        const Stream<ProfileState>.empty(),
        initialState: ProfileLoggedIn(
          user: User(
            password: 'password',
            wallet: getTestWallet(),
            walletAddress: 'someone-else',
            walletBalance: BigInt.one,
            cipherKey: SecretKey(List.filled(32, 7)),
            profileType: ProfileType.json,
            errorFetchingIOTokens: false,
          ),
          useTurbo: false,
        ),
      );

  group('a visitor on a shared public drive', () {
    test('gets the gallery when the folder is mostly photos', () async {
      await insertDrive('album');
      await addFiles('album', 5, 'image/jpeg');

      final cubit = buildCubit('album');
      addTearDown(cubit.close);

      expect((await loaded(cubit)).viewMode, ExplorerViewMode.gallery);
    });

    test('counts videos with the photos', () async {
      await insertDrive('album');
      await addFiles('album', 3, 'image/png');
      await addFiles('album', 2, 'video/mp4');

      final cubit = buildCubit('album');
      addTearDown(cubit.close);

      expect((await loaded(cubit)).viewMode, ExplorerViewMode.gallery);
    });

    test('gets the list when the folder is mostly documents', () async {
      await insertDrive('docs');
      await addFiles('docs', 4, 'application/pdf');
      await addFiles('docs', 2, 'image/jpeg');

      final cubit = buildCubit('docs');
      addTearDown(cubit.close);

      expect((await loaded(cubit)).viewMode, ExplorerViewMode.list);
    });

    test('gets the list for fewer than five items (the folder counts as one)',
        () async {
      await insertDrive('few');
      await addFiles('few', 3, 'image/jpeg');

      final cubit = buildCubit('few');
      addTearDown(cubit.close);

      expect((await loaded(cubit)).viewMode, ExplorerViewMode.list);
    });

    test('keeps a gallery they chose, on a folder of documents', () async {
      await insertDrive('docs');
      await addFiles('docs', 6, 'application/pdf');

      final first = buildCubit('docs');
      addTearDown(first.close);
      await loaded(first);
      await first.setViewMode(ExplorerViewMode.gallery);

      final again = buildCubit('docs');
      addTearDown(again.close);
      expect((await loaded(again)).viewMode, ExplorerViewMode.gallery);
    });

    test('keeps a list they chose, on a folder of photos', () async {
      await insertDrive('album');
      await addFiles('album', 6, 'image/jpeg');

      final first = buildCubit('album');
      addTearDown(first.close);
      expect((await loaded(first)).viewMode, ExplorerViewMode.gallery);
      await first.setViewMode(ExplorerViewMode.list);
      expect((first.state as DriveDetailLoadSuccess).viewMode,
          ExplorerViewMode.list);

      final again = buildCubit('album');
      addTearDown(again.close);
      expect((await loaded(again)).viewMode, ExplorerViewMode.list);
    });

    test('can change a saved gallery back to the list, and it stays', () async {
      await insertDrive('album');
      await addFiles('album', 6, 'image/jpeg');

      final first = buildCubit('album');
      addTearDown(first.close);
      await loaded(first);
      await first.setViewMode(ExplorerViewMode.gallery);

      final second = buildCubit('album');
      addTearDown(second.close);
      expect((await loaded(second)).viewMode, ExplorerViewMode.gallery);
      await second.setViewMode(ExplorerViewMode.list);

      final third = buildCubit('album');
      addTearDown(third.close);
      expect((await loaded(third)).viewMode, ExplorerViewMode.list);
    });

    test('keeps the gallery when they pick the one they were given', () async {
      await insertDrive('album');
      await addFiles('album', 6, 'image/jpeg');

      final first = buildCubit('album');
      addTearDown(first.close);
      await loaded(first);
      await first.setViewMode(ExplorerViewMode.gallery);

      final store = await LocalKeyValueStore.getInstance();
      expect(store.getString(ExplorerViewModeStore.keyFor('album')), 'gallery');
    });

    test('makes no sign-in or wallet call', () async {
      await insertDrive('album');
      await addFiles('album', 6, 'image/jpeg');

      final cubit = buildCubit('album');
      addTearDown(cubit.close);
      await loaded(cubit);
      await cubit.setViewMode(ExplorerViewMode.list);

      verifyNever(() => auth.login(any(), any(), any()));
      verifyNever(() => auth.unlockUser(password: any(named: 'password')));
      verifyNever(() => auth.getWalletAddress());
      verifyNever(
          () => auth.logout(fromAnotherTab: any(named: 'fromAnotherTab')));
      verifyNever(() => profileCubit.logoutProfile());
    });

    test('gets the list on a private drive', () async {
      await insertDrive('secret', privacy: DrivePrivacyTag.private);
      await addFiles('secret', 6, 'image/jpeg');

      final cubit = buildCubit('secret');
      addTearDown(cubit.close);

      expect((await loaded(cubit)).viewMode, ExplorerViewMode.list);
    });
  });

  test('someone signed in keeps the list on a folder of photos', () async {
    signedIn();
    await insertDrive('album');
    await addFiles('album', 6, 'image/jpeg');

    final cubit = buildCubit('album');
    addTearDown(cubit.close);

    expect((await loaded(cubit)).viewMode, ExplorerViewMode.list);
  });

  group('a publication', () {
    setUp(() => PublicationMode.debugSet('publication.json'));

    test('opens as a gallery when its owner chose one', () async {
      await insertDrive('page');
      await addFiles('page', 6, 'application/pdf');

      final cubit =
          buildCubit('page', publicationDefaultView: ExplorerViewMode.gallery);
      addTearDown(cubit.close);

      expect((await loaded(cubit)).viewMode, ExplorerViewMode.gallery);
    });

    test('opens as a list with no choice, even for photos', () async {
      await insertDrive('page');
      await addFiles('page', 6, 'image/jpeg');

      final cubit = buildCubit('page');
      addTearDown(cubit.close);

      expect((await loaded(cubit)).viewMode, ExplorerViewMode.list);
    });

    test('opens in the view its visitor chose on this device', () async {
      await insertDrive('page');
      await addFiles('page', 6, 'image/jpeg');

      final first =
          buildCubit('page', publicationDefaultView: ExplorerViewMode.gallery);
      addTearDown(first.close);
      await loaded(first);
      await first.setViewMode(ExplorerViewMode.list);

      final again =
          buildCubit('page', publicationDefaultView: ExplorerViewMode.gallery);
      addTearDown(again.close);
      expect((await loaded(again)).viewMode, ExplorerViewMode.list);
    });
  });
}
