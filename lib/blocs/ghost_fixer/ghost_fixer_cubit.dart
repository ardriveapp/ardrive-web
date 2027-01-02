import 'dart:async';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

part 'ghost_fixer_state.dart';

class GhostFixerCubit extends Cubit<GhostFixerState> {
  final FolderDataTableItem ghostFolder;
  final ProfileCubit _profileCubit;

  final ArweaveService _arweave;
  final TurboUploadService _turboUploadService;
  final DriveDao _driveDao;

  StreamSubscription? _selectedFolderSubscription;

  /// The folder in view, kept past a failure or a name conflict so the
  /// dialog goes on showing it and a retry still knows the target.
  GhostFixerFolderLoadSuccess? _viewing;

  GhostFixerCubit({
    required this.ghostFolder,
    required ProfileCubit profileCubit,
    required ArweaveService arweave,
    required TurboUploadService turboUploadService,
    required DriveDao driveDao,
  })  : _profileCubit = profileCubit,
        _arweave = arweave,
        _turboUploadService = turboUploadService,
        _driveDao = driveDao,
        super(GhostFixerInitial()) {
    _driveDao
        .driveById(driveId: ghostFolder.driveId)
        .getSingle()
        .then((d) => loadFolder(d.rootFolderId));
  }
  Future<void> loadParentFolder() async {
    final state = _viewing;
    if (state == null) return;
    if (state.viewingFolder.folder.parentFolderId != null) {
      return loadFolder(state.viewingFolder.folder.parentFolderId!);
    }
  }

  Future<void> loadFolder(String folderId) async {
    await _selectedFolderSubscription?.cancel();

    _selectedFolderSubscription = _driveDao
        .watchFolderContents(
          ghostFolder.driveId,
          folderId: folderId,
        )
        .listen(
          (f) => emit(
            _viewing = GhostFixerFolderLoadSuccess(
              viewingRootFolder: f.folder.parentFolderId == null,
              viewingFolder: f,
              movingEntryId: ghostFolder.id,
            ),
          ),
        );
  }

  Future<bool> entityNameExists({
    required String name,
    required String parentFolderId,
  }) async {
    final foldersWithName = await _driveDao
        .foldersInFolderWithName(
            driveId: ghostFolder.driveId,
            parentFolderId: parentFolderId,
            name: name)
        .get();
    final filesWithName = await _driveDao
        .filesInFolderWithName(
            driveId: ghostFolder.driveId,
            parentFolderId: parentFolderId,
            name: name)
        .get();
    return foldersWithName.isNotEmpty || filesWithName.isNotEmpty;
  }

  Future<void> submit(String folderName) async {
    try {
      final profile = _profileCubit.state as ProfileLoggedIn;
      final state = _viewing!;

      final parentFolder = state.viewingFolder.folder;

      if (await _profileCubit.logoutIfWalletMismatch()) {
        emit(GhostFixerWalletMismatch());
        return;
      }

      if (await entityNameExists(
          name: folderName, parentFolderId: parentFolder.id)) {
        emit(GhostFixerNameConflict(name: folderName));
        emit(state);
        return;
      }

      emit(GhostFixerRepairInProgress());

      // Outside the transaction: see DriveWriteKeys.forDrive.
      final targetDrive =
          await _driveDao.driveById(driveId: ghostFolder.driveId).getSingle();
      final writeKey = targetDrive.isPrivate
          ? await DriveWriteKeys(driveDao: _driveDao)
              .forDrive(ghostFolder.driveId, profileKey: profile.user.cipherKey)
          : null;

      await _driveDao.transaction(() async {
        final folder = FolderEntry(
          id: ghostFolder.id,
          driveId: ghostFolder.driveId,
          name: folderName,
          parentFolderId: parentFolder.id,
          isGhost: false,
          lastUpdated: ghostFolder.lastUpdated,
          dateCreated: ghostFolder.dateCreated,
          isHidden: ghostFolder.isHidden,
          // TODO: path is not used in the app, so it's not necessary to set it
          path: '',
        );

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
            folderEntity,
            profile.user.wallet,
            folderKey,
          );

          await _arweave.postTx(folderTx);
          folderEntity.txId = folderTx.id;
        }

        await _driveDao.writeToFolder(stampFolderEntry(folder, folderEntity));

        await _driveDao.insertFolderRevision(folderEntity.toRevisionCompanion(
            performedAction: RevisionAction.create));
      });
      emit(GhostFixerSuccess());
    } catch (err) {
      addError(err);
    }
  }

  @override
  Future<void> close() async {
    await _selectedFolderSubscription?.cancel();
    await super.close();
  }

  @override
  void onError(Object error, StackTrace stackTrace) {
    // Emitting after close throws, and that throw comes back here.
    if (!isClosed) {
      emit(GhostFixerFailure(
        isPaymentError: isTurboPaymentError(error),
        reason: DriveWriteFailure.of(error),
      ));
    }
    super.onError(error, stackTrace);

    logger.e('Failed to create folder', error, stackTrace);
  }
}
