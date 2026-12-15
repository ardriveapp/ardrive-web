// The sync that follows a password change made in another tab, on the
// harness of sync_after_unlock_test.dart: the drives it locked here are
// shown as they now are (read only, with Unlock) without waiting for the
// next automatic sync.
import 'dart:async';

import 'package:ardrive/blocs/activity/activity_cubit.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/domain/sync_progress.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/user/user_preferences.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:arweave/arweave.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../test_utils/utils.dart';

class MockSyncRepository extends Mock implements SyncRepository {}

class MockUserPreferencesRepository extends Mock
    implements UserPreferencesRepository {}

class MockActivityCubit extends MockCubit<ActivityState>
    implements ActivityCubit {}

class MockActivityTracker extends Mock implements ActivityTracker {}

class _FakeWallet extends Fake implements Wallet {}

class _FakeSecretKey extends Fake implements SecretKey {}

void main() {
  var synced = 0;
  int syncs() => synced;
  late MockProfileCubit profileCubit;
  late MockActivityCubit activityCubit;
  late MockPromptToSnapshotBloc promptToSnapshotBloc;
  late MockTabVisibilitySingleton tabVisibility;
  late MockConfigService configService;
  late MockConfig config;
  late MockActivityTracker activityTracker;
  late MockSyncRepository syncRepository;
  late MockUserPreferencesRepository userPreferencesRepository;

  setUpAll(() {
    registerFallbackValue(false);
    registerFallbackValue(_FakeWallet());
    registerFallbackValue(_FakeSecretKey());
  });

  setUp(() {
    synced = 0;
    profileCubit = MockProfileCubit();
    activityCubit = MockActivityCubit();
    promptToSnapshotBloc = MockPromptToSnapshotBloc();
    tabVisibility = MockTabVisibilitySingleton();
    configService = MockConfigService();
    config = MockConfig();
    activityTracker = MockActivityTracker();
    syncRepository = MockSyncRepository();
    userPreferencesRepository = MockUserPreferencesRepository();

    when(() => profileCubit.state).thenReturn(
      ProfileLoggedIn(user: getTestUser(), useTurbo: false),
    );
    when(() => profileCubit.isCurrentProfileArConnect())
        .thenAnswer((_) async => false);
    when(() => profileCubit.refreshBalance()).thenAnswer((_) async {});
    when(() => activityCubit.state).thenReturn(ActivityNotRunning());
    when(() => syncRepository.updateUserDrives(
          wallet: any(named: 'wallet'),
          password: any(named: 'password'),
          cipherKey: any(named: 'cipherKey'),
          askWalletAgain: any(named: 'askWalletAgain'),
          askWalletAgainFor: any(named: 'askWalletAgainFor'),
        )).thenAnswer((_) async {});
    when(() => tabVisibility.isTabFocused()).thenReturn(true);
    when(() => tabVisibility.onTabGetsFocused(any()))
        .thenAnswer((_) => const Stream<void>.empty().listen((_) {}));
    when(() => configService.config).thenReturn(config);
    // Nothing here may fire a sync of its own.
    when(() => config.autoSync).thenReturn(false);
    when(() => config.autoSyncIntervalInSeconds).thenReturn(3600);
    when(() => syncRepository.numberOfFilesInWallet())
        .thenAnswer((_) async => 0);
    when(() => syncRepository.numberOfFoldersInWallet())
        .thenAnswer((_) async => 0);
    when(() => syncRepository.hasPendingTransactions())
        .thenAnswer((_) async => false);
    // The returning-reader probe fires on the same "nothing owed" branch these
    // tests exercise. It answers nothing here, which is the honest default:
    // none of these tests is about what the network says changed.
    when(() => syncRepository.probeDrivesWithChanges())
        .thenAnswer((_) async => const <String>{});
    when(() => userPreferencesRepository.saveDrivesLastSynced(any()))
        .thenAnswer((_) async {});
  });

  SyncCubit buildCubit({Stream<List<String>>? lockedForChangedKey}) {
    when(() => userPreferencesRepository.load()).thenAnswer(
      (_) async => const UserPreferences(
        currentTheme: ArDriveThemes.dark,
        lastSelectedDriveId: null,
        syncAllDrivesOnLogin: false,
      ),
    );

    return SyncCubit(
      profileCubit: profileCubit,
      activityCubit: activityCubit,
      promptToSnapshotBloc: promptToSnapshotBloc,
      tabVisibility: tabVisibility,
      configService: configService,
      activityTracker: activityTracker,
      syncRepository: syncRepository,
      userPreferencesRepository: userPreferencesRepository,
      lockedForChangedKey: lockedForChangedKey,
    );
  }

  /// Lets the cubit's own login path - `syncMetadataOnly`, which every
  /// constructor runs - finish before a test starts a sync of its own.
  /// Without this it is the login path's `SyncIdle` that lands last.
  Future<void> settled() async {
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  void stubSyncAllDrives() => when(() => syncRepository.syncAllDrives(
            syncDeep: any(named: 'syncDeep'),
            wallet: any(named: 'wallet'),
            password: any(named: 'password'),
            cipherKey: any(named: 'cipherKey'),
            cancellationToken: any(named: 'cancellationToken'),
            onlyDriveIds: any(named: 'onlyDriveIds'),
            txFechedCallback: any(named: 'txFechedCallback'),
          )).thenAnswer((_) {
        synced++;
        return Stream.value(SyncProgress.emptySyncCompleted());
      });

  test('drives locked for a password changed in another tab: a sync runs',
      () async {
    stubSyncAllDrives();
    final locked = StreamController<List<String>>.broadcast();
    final cubit = buildCubit(lockedForChangedKey: locked.stream);
    await settled();
    expect(syncs(), 0);

    // The tab without focus: the other tab is the one in front.
    when(() => tabVisibility.isTabFocused()).thenReturn(false);
    locked.add(['changed-elsewhere']);
    await settled();

    expect(syncs(), 1);
    await cubit.close();
    await locked.close();
  });

  test('an upload running: the sync waits for it to end, then runs', () async {
    stubSyncAllDrives();
    final locked = StreamController<List<String>>.broadcast();
    final cubit = buildCubit(lockedForChangedKey: locked.stream);
    await settled();

    final activity = StreamController<ActivityState>.broadcast();
    when(() => activityCubit.state).thenReturn(ActivityInProgress());
    when(() => activityCubit.stream).thenAnswer((_) => activity.stream);

    locked.add(['changed-elsewhere']);
    await settled();
    expect(syncs(), 0, reason: 'a sync ran during the upload');

    when(() => activityCubit.state).thenReturn(ActivityNotRunning());
    activity.add(ActivityNotRunning());
    await settled();

    expect(syncs(), 1, reason: 'it gave up instead of waiting');
    await activity.close();
    await cubit.close();
    await locked.close();
  });

  test('nothing locked: no sync of its own', () async {
    stubSyncAllDrives();
    final cubit =
        buildCubit(lockedForChangedKey: const Stream<List<String>>.empty());
    await settled();

    expect(syncs(), 0);
    await cubit.close();
  });
}
