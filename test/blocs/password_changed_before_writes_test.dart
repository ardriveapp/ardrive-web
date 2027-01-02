import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/drive_rename/drive_rename_cubit.dart';
import 'package:ardrive/blocs/ghost_fixer/ghost_fixer_cubit.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/utils.dart';

/// A write refused because the drive's password was changed on another device
/// writes nothing and says so, rather than blaming the connection.
void main() {
  const driveId = 'drive-id';
  const rootFolderId = 'root-folder-id';
  const nestedFolderId = 'nested-folder-id';
  const reason = DriveWriteFailure.passwordChanged;

  late Database db;
  late MockArweaveService arweave;
  late MockProfileCubit profile;

  setUp(() async {
    db = getTestDb();
    await addTestFilesToDb(
      db,
      driveId: driveId,
      rootFolderId: rootFolderId,
      nestedFolderId: nestedFolderId,
      emptyNestedFolderCount: 0,
      emptyNestedFolderIdPrefix: 'empty-',
      rootFolderFileCount: 1,
      nestedFolderFileCount: 1,
    );
    await (db.update(db.drives)..where((d) => d.id.equals(driveId)))
        .write(const DrivesCompanion(privacy: Value(DrivePrivacyTag.private)));
    arweave = MockArweaveService();
    profile = MockProfileCubit();
    final wallet = getTestWallet();
    when(() => profile.logoutIfWalletMismatch()).thenAnswer((_) async => false);
    when(() => profile.state).thenReturn(
      ProfileLoggedIn(
        user: User(
          password: '123',
          wallet: wallet,
          walletAddress: await wallet.getAddress(),
          walletBalance: BigInt.zero,
          cipherKey: SecretKey(List.filled(32, 1)),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        ),
        useTurbo: false,
      ),
    );
    DriveWriteKeys.keyCheck = (_, {required profileKey}) async => false;
  });

  tearDown(() async {
    DriveWriteKeys.keyCheck = null;
    await db.close();
  });

  Future<List<S>> statesOf<S>(
    BlocBase<S> bloc,
    Future<void> Function() act,
  ) async {
    final states = <S>[];
    final sub = bloc.stream.listen(states.add);
    await act();
    await pumpEventQueue();
    await sub.cancel();
    await bloc.close();
    verifyZeroInteractions(arweave);
    return states;
  }

  test('new folder', () async {
    final cubit = FolderCreateCubit(
      driveId: driveId,
      parentFolderId: rootFolderId,
      profileCubit: profile,
      arweave: arweave,
      turboUploadService: DontUseUploadService(),
      driveDao: db.driveDao,
    );

    final states =
        await statesOf(cubit, () => cubit.submit(folderName: 'new folder'));

    expect(states.last, FolderCreateFailure(reason: reason));
  });

  test('rename a drive, said again when tried again', () async {
    final cubit = DriveRenameCubit(
      driveId: driveId,
      arweave: arweave,
      turboUploadService: DontUseUploadService(),
      driveDao: db.driveDao,
      profileCubit: profile,
      syncCubit: MockSyncBloc(),
    );

    final states = await statesOf(cubit, () async {
      await cubit.submit(newName: 'renamed');
      await cubit.submit(newName: 'renamed');
    });

    expect(
      states.whereType<DriveRenameFailure>(),
      List.filled(2, const DriveRenameFailure(reason: reason)),
    );
  });

  for (final (what, folderId, fileId, failure) in [
    (
      'folder',
      nestedFolderId,
      null,
      const FolderEntryRenameFailure(reason: reason)
    ),
    (
      'file',
      null,
      '${rootFolderId}0',
      const FileEntryRenameFailure(reason: reason)
    ),
  ]) {
    test('rename a $what', () async {
      final cubit = FsEntryRenameCubit(
        driveId: driveId,
        folderId: folderId,
        fileId: fileId,
        arweave: arweave,
        turboUploadService: DontUseUploadService(),
        driveDao: db.driveDao,
        profileCubit: profile,
        crypto: ArDriveCrypto(),
      );

      final states =
          await statesOf(cubit, () => cubit.submit(newName: 'renamed'));

      expect(states.last, failure);
    });
  }

  test('recreate a folder', () async {
    final cubit = GhostFixerCubit(
      ghostFolder: DriveDataTableItemMapper.fromFolderEntry(
        await db.driveDao.folderById(folderId: nestedFolderId).getSingle(),
        0,
        true,
      ),
      profileCubit: profile,
      arweave: arweave,
      turboUploadService: DontUseUploadService(),
      driveDao: db.driveDao,
    );
    await cubit.stream.firstWhere((s) => s is GhostFixerFolderLoadSuccess);

    final states = await statesOf(cubit, () => cubit.submit('repaired'));

    expect(states, contains(GhostFixerFailure(reason: reason)));
  });

  for (final skip in [false, true]) {
    test('move${skip ? ', skipping conflicts' : ''}', () async {
      final folder =
          await db.driveDao.folderById(folderId: nestedFolderId).getSingle();
      final root =
          await db.driveDao.folderById(folderId: rootFolderId).getSingle();
      final bloc = FsEntryMoveBloc(
        driveId: driveId,
        selectedItems: [
          DriveDataTableItemMapper.fromFolderEntry(
              folder.copyWith(name: 'no conflict'), 0, true),
        ],
        arweave: arweave,
        turboUploadService: DontUseUploadService(),
        syncCubit: MockSyncBloc(),
        driveDao: db.driveDao,
        profileCubit: profile,
        crypto: ArDriveCrypto(),
      );

      final states = await statesOf(bloc, () async {
        bloc.add(skip
            ? FsEntryMoveSkipConflicts(
                folderInView: root,
                conflictingItems: const [],
                showHiddenItems: false,
              )
            : FsEntryMoveSubmit(folderInView: root, showHiddenItems: false));
        await bloc.stream.firstWhere((s) => s is FsEntryMoveFailure);
      });

      expect(states.last, const FsEntryMoveFailure(reason: reason));
    });
  }
}
