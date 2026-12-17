import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

part 'drive_rename_state.dart';

class DriveRenameCubit extends Cubit<DriveRenameState> {
  final String driveId;

  final ArweaveService _arweave;
  final TurboUploadService _turboUploadService;
  final DriveDao _driveDao;
  final ProfileCubit _profileCubit;

  DriveRenameCubit({
    required this.driveId,
    required ArweaveService arweave,
    required TurboUploadService turboUploadService,
    required DriveDao driveDao,
    required ProfileCubit profileCubit,
    required SyncCubit syncCubit,
  })  : _arweave = arweave,
        _turboUploadService = turboUploadService,
        _driveDao = driveDao,
        _profileCubit = profileCubit,
        super(DriveRenameInitial()) {
    () async {
      emit(DriveRenameInitial());
    }();
  }

  /// Whether [submit] is running: the checks before the rename is posted
  /// are awaited, so a second press lands here before the first shows
  /// progress and must not post a second rename.
  bool _submitting = false;

  Future<void> submit({
    required String newName,
    bool proceedIfHasConflicts = false,
  }) async {
    if (_submitting) return;
    _submitting = true;
    try {
      await _submit(newName, proceedIfHasConflicts);
    } finally {
      _submitting = false;
    }
  }

  Future<void> _submit(String newName, bool proceedIfHasConflicts) async {
    // The same failure twice would otherwise be one state, and not said again.
    if (state is DriveRenameFailure) emit(DriveRenameInitial());
    try {
      final profile = _profileCubit.state as ProfileLoggedIn;

      final writeKey = await DriveWriteKeys(driveDao: _driveDao)
          .forDrive(driveId, profileKey: profile.user.cipherKey);

      if (await _profileCubit.logoutIfWalletMismatch()) {
        emit(DriveRenameWalletMismatch());
        return;
      }

      if (await _fileWithSameNameExistis(newName) && !proceedIfHasConflicts) {
        // Not a failure or a clash said before: the dialog would say it
        // again beside the clash it is showing now.
        final previousState =
            state is DriveRenameFailure || state is DriveNameAlreadyExists
                ? DriveRenameInitial()
                : state;
        emit(DriveNameAlreadyExists(newName));
        emit(previousState);
        return;
      }

      emit(DriveRenameInProgress());

      await _driveDao.transaction(() async {
        var drive = await _driveDao.driveById(driveId: driveId).getSingle();
        drive = drive.copyWith(name: newName, lastUpdated: DateTime.now());
        final driveEntity = drive.asEntity();
        final driveKey = writeKey?.forDriveOrFolder(driveEntity);

        if (_turboUploadService.useTurboUpload) {
          final driveDataItem = await _arweave.prepareEntityDataItem(
            driveEntity,
            profile.user.wallet,
            key: driveKey,
          );
          await _turboUploadService.postDataItem(
            dataItem: driveDataItem,
            wallet: profile.user.wallet,
          );
          driveEntity.txId = driveDataItem.id;
        } else {
          final driveTx = await _arweave.prepareEntityTx(
            driveEntity,
            profile.user.wallet,
            driveKey,
          );
          await _arweave.postTx(driveTx);
          driveEntity.txId = driveTx.id;
        }

        driveEntity.ownerAddress = profile.user.walletAddress;
        await _driveDao.writeToDrive(drive);
        await _driveDao.insertDriveRevision(driveEntity.toRevisionCompanion(
          performedAction: RevisionAction.rename,
        ));
      });

      emit(DriveRenameSuccess());
    } catch (err) {
      addError(err);
    }
  }

  Future<bool> _fileWithSameNameExistis(String newName) async {
    final drivesWithName = (await _driveDao.allDrives().get())
        .where((element) => element.name == newName);

    final nameAlreadyExists = drivesWithName.isNotEmpty;

    return nameAlreadyExists;
  }

  @override
  void onError(Object error, StackTrace stackTrace) {
    // Emitting after close throws, and that throw comes back here.
    if (!isClosed) {
      emit(DriveRenameFailure(
        isPaymentError: isTurboPaymentError(error),
        reason: DriveWriteFailure.of(error),
      ));
    }

    super.onError(error, stackTrace);
  }
}
