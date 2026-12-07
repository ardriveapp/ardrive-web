import 'dart:async';

import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_bloc.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_event.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_state.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/daos/daos.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/user/repositories/user_repository.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:ardrive/utils/local_key_value_store.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Selectable;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test_utils/utils.dart';

/// The bloc's own wait before it prompts. The tests below wait
/// `durationAfterPrompting` for it to fire, and that margin has to be a
/// margin: at 200 against 250 it was 50ms, which a loaded machine running the
/// whole suite misses - one failure in roughly two full runs, always here.
const durationBeforePrompting = Duration(milliseconds: 200);
const numberOfTxsBeforeSnapshot = 3;
const driveId = 'test-drive-id';

void main() {
  late PromptToSnapshotBloc promptToSnapshotBloc;
  late KeyValueStore store;
  late UserRepository userRepository;
  late ProfileCubit profileCubit;
  late Database db;
  late DriveDao driveDao;
  late Wallet testWallet;
  late String walletAddress;
  late DriveID driveId;

  WidgetsFlutterBinding.ensureInitialized();

  group('PromptToSnapshotBloc class', () {
    setUpAll(() async {
      SharedPreferences.setMockInitialValues({});
      final fakePrefs = await SharedPreferences.getInstance();
      store = await LocalKeyValueStore.getInstance(prefs: fakePrefs);

      userRepository = MockUserRepository();
      when(() => userRepository.getOwnerOfDefaultProfile())
          .thenAnswer((_) => Future.value('test-owner'));

      testWallet = getTestWallet();
      walletAddress = await testWallet.getAddress();

      profileCubit = MockProfileCubit();
      when(() => profileCubit.state).thenReturn(ProfileLoggedIn(
        user: User(
          password: 'test-password',
          wallet: testWallet,
          walletAddress: walletAddress,
          walletBalance: BigInt.one,
          cipherKey: SecretKey(List.generate(32, (index) => index)),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        ),
        useTurbo: false,
      ));

      db = getTestDb();
      driveDao = db.driveDao;

      final drive = await driveDao.createDrive(
        name: "Mati's drive",
        ownerAddress: walletAddress,
        privacy: 'public',
        wallet: testWallet,
        password: '123',
        profileKey: SecretKey([1, 2, 3, 4, 5]),
        signatureType: '1',
      );
      driveId = drive.driveId;
    });

    setUp(() {
      promptToSnapshotBloc = PromptToSnapshotBloc(
        store: store,
        durationBeforePrompting: durationBeforePrompting,
        numberOfTxsBeforeSnapshot: numberOfTxsBeforeSnapshot,
        userRepository: userRepository,
        profileCubit: profileCubit,
        driveDao: driveDao,
      );
    });

    blocTest(
      'can count through txs',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(CountSyncedTxs(
          driveId: driveId,
          txsSyncedWithGqlCount: 1,
          wasDeepSync: false,
        ));
        bloc.add(CountSyncedTxs(
          driveId: driveId,
          txsSyncedWithGqlCount: 2,
          wasDeepSync: false,
        ));
        bloc.add(CountSyncedTxs(
          driveId: driveId,
          txsSyncedWithGqlCount: 3,
          wasDeepSync: false,
        ));
      },
      expect: () => [
        // By this point we've counted 6 TXs
      ],
    );

    blocTest(
      'will prompt to snapshot after enough txs',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(SelectedDrive(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [
        PromptToSnapshotPrompting(driveId: driveId),
      ],
    );

    test(
        'will not prompt for a drive the person moved off while its last '
        'check ran', () async {
      final row = await driveDao.driveById(driveId: driveId).getSingle();
      final secondRead = Completer<Drive?>();
      var reads = 0;
      final heldDao = MockDriveDao();
      when(() => heldDao.driveById(driveId: any(named: 'driveId'))).thenAnswer(
          (_) => _HeldRead(
              () => ++reads == 1 ? Future.value(row) : secondRead.future));
      final bloc = PromptToSnapshotBloc(
        store: store,
        durationBeforePrompting: durationBeforePrompting,
        numberOfTxsBeforeSnapshot: numberOfTxsBeforeSnapshot,
        userRepository: userRepository,
        profileCubit: profileCubit,
        driveDao: heldDao,
      );
      addTearDown(bloc.close);
      final states = <PromptToSnapshotState>[];
      final sub = bloc.stream.listen(states.add);
      addTearDown(sub.cancel);

      bloc.add(SelectedDrive(driveId: driveId));
      // The wait is over and the drive is being checked again.
      while (reads < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      bloc.add(const SelectedDrive(driveId: null));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      secondRead.complete(row);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(states.whereType<PromptToSnapshotPrompting>(), isEmpty);
    });

    blocTest(
      'will not prompt for a read-only drive, a snapshot being a write',
      setUp: () async {
        await driveDao.setUnopenedKeyRecords(driveId, {'record': 'key-2'});
      },
      tearDown: () async {
        await driveDao.setUnopenedKeyRecords(driveId, {});
      },
      build: () {
        final readOnlyDrives = ReadOnlyDrives(driveDao);
        addTearDown(readOnlyDrives.dispose);
        return PromptToSnapshotBloc(
          store: store,
          durationBeforePrompting: durationBeforePrompting,
          numberOfTxsBeforeSnapshot: numberOfTxsBeforeSnapshot,
          userRepository: userRepository,
          profileCubit: profileCubit,
          driveDao: driveDao,
          readOnlyDrives: readOnlyDrives,
        );
      },
      act: (PromptToSnapshotBloc bloc) async {
        // ReadOnlyDrives has read the database.
        await bloc.readOnlyDrives!.driveIds
            .firstWhere((ids) => ids.contains(driveId));
        bloc.add(SelectedDrive(driveId: driveId));
        await Future<void>.delayed(const Duration(milliseconds: 1000));
      },
      expect: () => const <PromptToSnapshotState>[],
    );

    blocTest(
      'will not prompt for a drive that turned read-only while it waited',
      tearDown: () async {
        await driveDao.setUnopenedKeyRecords(driveId, {});
      },
      build: () {
        final readOnlyDrives = ReadOnlyDrives(driveDao);
        addTearDown(readOnlyDrives.dispose);
        return PromptToSnapshotBloc(
          store: store,
          durationBeforePrompting: durationBeforePrompting,
          numberOfTxsBeforeSnapshot: numberOfTxsBeforeSnapshot,
          userRepository: userRepository,
          profileCubit: profileCubit,
          driveDao: driveDao,
          readOnlyDrives: readOnlyDrives,
        );
      },
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(SelectedDrive(driveId: driveId));
        // Writable when selected; read-only before the wait is over.
        await Future<void>.delayed(const Duration(milliseconds: 1));
        await driveDao.setUnopenedKeyRecords(driveId, {'record': 'key-2'});
        await bloc.readOnlyDrives!.driveIds
            .firstWhere((ids) => ids.contains(driveId));
        await Future<void>.delayed(const Duration(milliseconds: 1000));
      },
      expect: () => const <PromptToSnapshotState>[],
    );

    blocTest(
      'will not prompt to snapshot if drive is deselected',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(SelectedDrive(driveId: driveId));

        // This delay sumulates the user moving the cursor to a different drive.
        /// Without this delay, the test will fail because the bloc will
        /// first handle the event for nulling the driveId, and then handle
        /// the event for selecting the driveId.
        await Future<void>.delayed(const Duration(milliseconds: 1));

        bloc.add(const SelectedDrive(driveId: null));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [
        const PromptToSnapshotIdle(),
      ],
    );

    blocTest(
      'selecting an already snapshotted drive does nothing',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(DriveSnapshotted(driveId: driveId));
        bloc.add(SelectedDrive(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [
        const PromptToSnapshotIdle(),
      ],
    );

    blocTest(
      'selecting a drive after choosing not to be asked again does nothing',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(const DismissDontAskAgain(dontAskAgain: false));
        bloc.add(SelectedDrive(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [
        const PromptToSnapshotIdle(),
      ],
    );

    blocTest(
      'selecting a drive after choosing to be asked again does prompt',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(const DismissDontAskAgain(dontAskAgain: true));
        bloc.add(SelectedDrive(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [
        const PromptToSnapshotIdle(),
      ],
    );

    blocTest(
      'selecting a drive while not logged in does nothing',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        when(() => userRepository.getOwnerOfDefaultProfile())
            .thenAnswer((_) => Future.value(null));
        bloc.add(SelectedDrive(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [],
    );

    blocTest(
      'selecting a drive while sync is running does nothing',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(SelectedDrive(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [],
    );

    blocTest(
      'won\'t prompt to snapshot if drive is already snapshotting',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        bloc.add(SelectedDrive(driveId: driveId));
        await Future<void>.delayed(const Duration(milliseconds: 1));
        bloc.add(DriveSnapshotting(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [
        PromptToSnapshotSnapshotting(driveId: driveId),
      ],
    );

    blocTest(
      'selecting a drive whith no write permissions does nothing',
      build: () => promptToSnapshotBloc,
      act: (PromptToSnapshotBloc bloc) async {
        when(() => profileCubit.state).thenReturn(ProfileLoggedIn(
          user: User(
            password: 'test-password',
            wallet: testWallet,
            walletAddress: walletAddress,
            walletBalance: BigInt.one,
            cipherKey: SecretKey(List.generate(32, (index) => index)),
            profileType: ProfileType.json,
            errorFetchingIOTokens: false,
          ),
          useTurbo: false,
        ));
        bloc.add(SelectedDrive(driveId: driveId));
        const durationAfterPrompting = Duration(milliseconds: 1000);
        await Future<void>.delayed(durationAfterPrompting);
      },
      expect: () => [],
    );
  });
}

/// A read whose result the test hands over when it chooses.
class _HeldRead extends Fake implements Selectable<Drive> {
  _HeldRead(this._read);
  final Future<Drive?> Function() _read;

  @override
  Future<Drive?> getSingleOrNull() => _read();
}
