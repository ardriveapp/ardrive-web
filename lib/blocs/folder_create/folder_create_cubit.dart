import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

part 'folder_create_state.dart';

class FolderCreateCubit extends Cubit<FolderCreateState> {
  final String driveId;
  final String parentFolderId;

  final ProfileCubit _profileCubit;

  final ArweaveService _arweave;
  final TurboUploadService _turboUploadService;
  final DriveDao _driveDao;

  FolderCreateCubit({
    required this.driveId,
    required this.parentFolderId,
    required ProfileCubit profileCubit,
    required ArweaveService arweave,
    required TurboUploadService turboUploadService,
    required DriveDao driveDao,
  })  : _profileCubit = profileCubit,
        _arweave = arweave,
        _turboUploadService = turboUploadService,
        _driveDao = driveDao,
        super(FolderCreateInitial());

  /// Whether [submit] is running.
  bool _submitting = false;

  Future<void> submit({required String folderName}) async {
    // The button stays enabled while the wallet and the name are checked, so
    // a second click lands here before the first has left the form: it would
    // make a second folder.
    if (_submitting ||
        state is FolderCreateInProgress ||
        state is FolderCreateSuccess) {
      return;
    }
    _submitting = true;
    try {
      await _submit(folderName);
    } finally {
      _submitting = false;
    }
  }

  Future<void> _submit(String folderName) async {
    try {
      final profile = _profileCubit.state as ProfileLoggedIn;

      if (await _profileCubit.logoutIfWalletMismatch()) {
        emit(FolderCreateWalletMismatch());
        return;
      }

      if (await _nameAlreadyExists(folderName)) {
        emit(FolderCreateNameAlreadyExists(folderName: folderName));
        // Back to the start, so the next conflict is a change of state: the
        // conflict state has no props, and an equal state is dropped.
        emit(FolderCreateInitial());

        return;
      }

      emit(FolderCreateInProgress());

      // Outside the transaction: see DriveWriteKeys.forDrive.
      final targetDrive =
          await _driveDao.driveById(driveId: driveId).getSingle();
      final writeKey = targetDrive.isPrivate
          ? await DriveWriteKeys(driveDao: _driveDao)
              .forDrive(driveId, profileKey: profile.user.cipherKey)
          : null;

      await _driveDao.transaction(() async {
        final targetFolder =
            await _driveDao.folderById(folderId: parentFolderId).getSingle();

        final newFolderId = await _driveDao.createFolder(
          driveId: targetFolder.driveId,
          parentFolderId: targetFolder.id,
          folderName: folderName,
          driveKeyId: writeKey?.keyId,
        );

        final folderEntity = FolderEntity(
          id: newFolderId,
          driveId: targetFolder.driveId,
          parentFolderId: targetFolder.id,
          name: folderName,
        );
        final folderKey = writeKey?.forDriveOrFolder(folderEntity);
        if (_turboUploadService.useTurboUpload) {
          final folderDataItem = await _arweave.prepareEntityDataItem(
            folderEntity,
            profile.user.wallet,
            key: folderKey,
          );

          await _turboUploadService.postDataItem(
            dataItem: folderDataItem,
            wallet: profile.user.wallet,
          );
          folderEntity.txId = folderDataItem.id;
        } else {
          final folderTx = await _arweave.prepareEntityTx(
            folderEntity,
            profile.user.wallet,
            folderKey,
          );

          await _arweave.postTx(folderTx);
          folderEntity.txId = folderTx.id;
        }

        await _driveDao.insertFolderRevision(folderEntity.toRevisionCompanion(
          performedAction: RevisionAction.create,
        ));
      });
    } catch (err) {
      addError(err);
      return;
    }

    emit(FolderCreateSuccess());
  }

  Future<bool> _nameAlreadyExists(String folderName) async {
    final nameAlreadyExists = await _driveDao.doesEntityWithNameExist(
      name: folderName,
      driveId: driveId,
      parentFolderId: parentFolderId,
    );

    return nameAlreadyExists;
  }

  @override
  void onError(Object error, StackTrace stackTrace) {
    // Emitting after close throws, and that throw comes back here.
    if (!isClosed) {
      emit(FolderCreateFailure(
        isPaymentError: isTurboPaymentError(error),
        reason: DriveWriteFailure.of(error),
      ));
    }
    super.onError(error, stackTrace);

    logger.e('Failed to create folder', error, stackTrace);
  }
}
