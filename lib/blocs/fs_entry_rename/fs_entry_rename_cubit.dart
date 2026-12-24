import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:drift/drift.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:reactive_forms/reactive_forms.dart';

part 'fs_entry_rename_state.dart';

class FsEntryRenameCubit extends Cubit<FsEntryRenameState> {
  late FormGroup form;

  final String driveId;
  final String? folderId;
  final String? fileId;

  final ArweaveService _arweave;
  final TurboUploadService _turboUploadService;
  final DriveDao _driveDao;
  final ProfileCubit _profileCubit;
  final ArDriveCrypto _crypto;

  bool get _isRenamingFolder => folderId != null;

  bool _dontVerifyExtension = false;

  FsEntryRenameCubit({
    required this.driveId,
    this.folderId,
    this.fileId,
    required ArweaveService arweave,
    required TurboUploadService turboUploadService,
    required DriveDao driveDao,
    required ProfileCubit profileCubit,
    required ArDriveCrypto crypto,
  })  : _arweave = arweave,
        _turboUploadService = turboUploadService,
        _driveDao = driveDao,
        _profileCubit = profileCubit,
        _crypto = crypto,
        assert(folderId != null || fileId != null),
        super(FsEntryRenameInitializing(isRenamingFolder: folderId != null)) {
    emit(FsEntryRenameInitialized(isRenamingFolder: _isRenamingFolder));
  }

  Future<void> reset() async {
    emit(FsEntryRenameInitialized(isRenamingFolder: _isRenamingFolder));
  }

  Future<void> submit({
    required String newName,
    bool updateExtension = false,
  }) async {
    try {
      final bool hasEntityWithSameName;

      if (_isRenamingFolder) {
        hasEntityWithSameName = await _folderWithSameNameExists(newName);
      } else {
        hasEntityWithSameName = await _fileWithSameNameExistis(newName);
      }

      if (hasEntityWithSameName) {
        final previousState = state;
        emit(EntityAlreadyExists(newName, isRenamingFolder: _isRenamingFolder));
        emit(previousState);
        return;
      }

      final profile = _profileCubit.state as ProfileLoggedIn;
      final writeKey =
          await DriveWriteKeys(driveDao: _driveDao, crypto: _crypto)
              .forDrive(driveId, profileKey: profile.user.cipherKey);

      if (await _profileCubit.logoutIfWalletMismatch()) {
        emit(_isRenamingFolder
            ? const FolderEntryRenameWalletMismatch()
            : const FileEntryRenameWalletMismatch());
        return;
      }

      if (_isRenamingFolder) {
        emit(const FolderEntryRenameInProgress());
        var folder =
            await _driveDao.folderById(folderId: folderId!).getSingle();
        folder = folder.copyWith(name: newName, lastUpdated: DateTime.now());

        await _driveDao.transaction(() async {
          final folderEntity = folder.asEntity();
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
                folderEntity, profile.user.wallet, folderKey);

            await _arweave.postTx(folderTx);
            folderEntity.txId = folderTx.id;
          }

          await _driveDao.writeToFolder(stampFolderEntry(folder, folderEntity));

          await _driveDao.insertFolderRevision(folderEntity.toRevisionCompanion(
              performedAction: RevisionAction.rename));
        });

        emit(const FolderEntryRenameSuccess());
      } else {
        var file = await _driveDao.fileById(fileId: fileId!).getSingle();

        if (!updateExtension && !_dontVerifyExtension) {
          final newFileExtension =
              getFileExtensionFromFileName(fileName: newName);

          if (newFileExtension.isNotEmpty) {
            bool hasExtensionChanged;

            final currentExtension = getFileExtension(
                name: file.name, contentType: file.dataContentType!);

            hasExtensionChanged = currentExtension != newFileExtension;

            if (hasExtensionChanged) {
              emit(
                UpdatingEntityExtension(
                  previousExtension: currentExtension,
                  entityName: newName,
                  newExtension: newFileExtension,
                ),
              );

              return;
            }
          }
        }

        emit(const FileEntryRenameInProgress());

        await _driveDao.transaction(() async {
          file = file.copyWith(
            name: newName,
            lastUpdated: DateTime.now(),
          );

          if (updateExtension) {
            file =
                file.copyWith(dataContentType: Value(lookupMimeType(newName)));
          }

          final fileEntity = file.asEntity();
          final fileKey = await writeKey?.forFileEdit(
            fileEntity,
            ids: (
              driveKeyId: file.driveKeyId,
              dataDriveKeyId: file.dataDriveKeyId,
            ),
          );

          if (_turboUploadService.useTurboUpload) {
            final fileDataItem = await _arweave.prepareEntityDataItem(
              fileEntity,
              profile.user.wallet,
              key: fileKey,
            );

            await _turboUploadService.postDataItem(
              dataItem: fileDataItem,
              wallet: profile.user.wallet,
            );
            fileEntity.txId = fileDataItem.id;
          } else {
            final fileTx = await _arweave.prepareEntityTx(
                fileEntity, profile.user.wallet, fileKey);

            await _arweave.postTx(fileTx);
            fileEntity.txId = fileTx.id;
          }

          logger.i(
              'Updating file ${file.id} with txId ${fileEntity.txId}. Data content type: ${fileEntity.dataContentType}');

          await _driveDao.writeToFile(stampFileEntry(file, fileEntity));

          await _driveDao.insertFileRevision(fileEntity.toRevisionCompanion(
              performedAction: RevisionAction.rename));
        });

        emit(const FileEntryRenameSuccess());
      }
    } catch (err) {
      addError(err);
    }
  }

  Future<bool> _folderWithSameNameExists(String newFolderName) async {
    final folder = await _driveDao.folderById(folderId: folderId!).getSingle();
    final entityWithSameNameExists = await _driveDao.doesEntityWithNameExist(
      name: newFolderName,
      driveId: driveId,
      // Will never be null since you can't rename root folder
      parentFolderId: folder.parentFolderId!,
    );

    return entityWithSameNameExists;
  }

  Future<bool> _fileWithSameNameExistis(String newFileName) async {
    final file = await _driveDao.fileById(fileId: fileId!).getSingle();

    final entityWithSameNameExists = await _driveDao.doesEntityWithNameExist(
      name: newFileName,
      driveId: driveId,
      parentFolderId: file.parentFolderId,
    );

    return entityWithSameNameExists;
  }

  void dontVerifyExtension() {
    _dontVerifyExtension = true;
  }

  @override
  void onError(Object error, StackTrace stackTrace) {
    // Emitting after close throws, and that throw comes back here.
    if (_isRenamingFolder) {
      if (!isClosed) {
        emit(FolderEntryRenameFailure(
          isPaymentError: error is TurboPaymentRequiredException,
          reason: DriveWriteFailure.of(error),
        ));
      }
      logger.e('Failed to rename folder', error, stackTrace);
    } else {
      if (!isClosed) {
        emit(FileEntryRenameFailure(
          isPaymentError: error is TurboPaymentRequiredException,
          reason: DriveWriteFailure.of(error),
        ));
      }
      logger.e('Failed to rename file', error, stackTrace);
    }

    super.onError(error, stackTrace);
  }
}
