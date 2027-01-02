import 'dart:async';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:arweave/arweave.dart';
import 'package:bloc_concurrency/bloc_concurrency.dart';
import 'package:drift/drift.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_bloc/flutter_bloc.dart';
// ignore: depend_on_referenced_packages
import 'package:platform/platform.dart';

part 'fs_entry_move_event.dart';
part 'fs_entry_move_state.dart';

class FsEntryMoveBloc extends Bloc<FsEntryMoveEvent, FsEntryMoveState> {
  final String driveId;
  final List<ArDriveDataTableItem> _selectedItems;

  final ArweaveService _arweave;
  final TurboUploadService _turboUploadService;
  final DriveDao _driveDao;
  final ProfileCubit _profileCubit;
  final ArDriveCrypto _crypto;

  /// The folder last moved to in each drive, until the app is reloaded:
  /// filing many things into one deep folder starts there each time.
  static final _lastDestinations = <String, String>{};

  @visibleForTesting
  static void forgetDestinations() => _lastDestinations.clear();

  FsEntryMoveBloc({
    required this.driveId,
    required List<ArDriveDataTableItem> selectedItems,
    required ArweaveService arweave,
    required TurboUploadService turboUploadService,
    required DriveDao driveDao,
    required ProfileCubit profileCubit,
    required SyncCubit syncCubit,
    required ArDriveCrypto crypto,
    Platform platform = const LocalPlatform(),
  })  : _selectedItems = List.from(selectedItems, growable: false),
        _arweave = arweave,
        _turboUploadService = turboUploadService,
        _driveDao = driveDao,
        _profileCubit = profileCubit,
        _crypto = crypto,
        super(const FsEntryMoveLoadInProgress()) {
    if (_selectedItems.isEmpty) {
      addError(Exception('selectedItems cannot be empty'));
    }

    final profile = _profileCubit.state as ProfileLoggedIn;

    on<FsEntryMoveEvent>(
      (event, emit) async {
        // Only before moving: browsing folders is a read, and checking means
        // asking Wander, which a locked Wander answers with its unlock prompt.
        final writes =
            event is FsEntryMoveSubmit || event is FsEntryMoveSkipConflicts;
        try {
          if (writes && await _profileCubit.logoutIfWalletMismatch()) {
            emit(const FsEntryMoveWalletMismatch());
            return;
          }
        } on ArConnectUnavailableException catch (e) {
          // Wander couldn't be reached and the person chose Cancel. Nothing
          // moved: the folder stays in view, to try again or close.
          logger.w('Could not check the wallet before moving: $e');
          return;
        }

        if (event is FsEntryMoveInitial) {
          await loadFolder(folderId: await _startFolderId(), emit: emit);
        }

        if (event is FsEntryMoveSubmit) {
          final folderInView = event.folderInView;
          final conflictingItems = await checkForConflicts(
            parentFolder: folderInView,
            profile: profile,
          );

          if (conflictingItems.isEmpty) {
            emit(const FsEntryMoveLoadInProgress());

            try {
              await moveEntities(
                conflictingItems: conflictingItems,
                profile: profile,
                parentFolder: folderInView,
                showHiddenItems: event.showHiddenItems,
              );
              _lastDestinations[driveId] = folderInView.id;
              emit(const FsEntryMoveSuccess());
            } catch (err, stacktrace) {
              logger.e('Error moving items', err, stacktrace);
              emit(FsEntryMoveFailure(
                isPaymentError: err is TurboPaymentRequiredException,
                reason: DriveWriteFailure.of(err),
              ));
            }
          } else {
            final destinationName = folderInView.parentFolderId == null
                ? (await _driveDao.driveById(driveId: driveId).getSingle()).name
                : folderInView.name;

            emit(
              FsEntryMoveNameConflict(
                conflictingItems: conflictingItems,
                folderInView: folderInView,
                destinationName: destinationName,
                allItems: _selectedItems,
              ),
            );
          }
        }

        if (event is FsEntryMoveSkipConflicts) {
          emit(const FsEntryMoveLoadInProgress());
          final folderInView = event.folderInView;
          try {
            await moveEntities(
              parentFolder: folderInView,
              conflictingItems: event.conflictingItems,
              profile: profile,
              showHiddenItems: event.showHiddenItems,
            );
            _lastDestinations[driveId] = folderInView.id;
            emit(const FsEntryMoveSuccess());
          } catch (err, stacktrace) {
            logger.e('Error moving items', err, stacktrace);
            emit(FsEntryMoveFailure(
              isPaymentError: err is TurboPaymentRequiredException,
              reason: DriveWriteFailure.of(err),
            ));
          }
        }

        if (event is FsEntryMoveUpdateTargetFolder) {
          await loadFolder(folderId: event.folderId, emit: emit);
        }

        if (event is FsEntryMoveGoBackToParent) {
          await loadParentFolder(folder: event.folderInView, emit: emit);
        }
      },
      transformer: restartable(),
    );
  }

  /// Where the dialog opens: the folder last moved to in this drive, else the
  /// folder the items are in, else the drive's root.
  Future<String> _startFolderId() async {
    final drive = await _driveDao.driveById(driveId: driveId).getSingle();
    final candidates = [
      _lastDestinations[driveId],
      _parentOf(_selectedItems.firstOrNull),
    ];
    for (final folderId in candidates) {
      if (folderId != null && await _canStartIn(folderId, drive.rootFolderId)) {
        return folderId;
      }
    }
    return drive.rootFolderId;
  }

  static String? _parentOf(ArDriveDataTableItem? item) => switch (item) {
        FileDataTableItem(:final parentFolderId) => parentFolderId,
        FolderDataTableItem(:final parentFolderId) => parentFolderId,
        _ => null,
      };

  /// Whether Back leads from [folderId] up to the root, through no folder that
  /// is being moved (nothing moves into itself) and none whose own details
  /// were never found.
  Future<bool> _canStartIn(String folderId, String rootFolderId) async {
    final moving = {for (final item in _selectedItems) item.id};
    final seen = <String>{};
    String? id = folderId;
    while (id != null && seen.add(id)) {
      if (moving.contains(id)) return false;
      final folder = await _driveDao.folderById(folderId: id).getSingleOrNull();
      if (folder == null || folder.driveId != driveId || folder.isGhost) {
        return false;
      }
      if (id == rootFolderId) return true;
      id = folder.parentFolderId;
    }
    return false;
  }

  Future<void> loadParentFolder({
    required FolderEntry folder,
    required Emitter<FsEntryMoveState> emit,
  }) async {
    final parentFolder = folder.parentFolderId;
    if (parentFolder != null) {
      return loadFolder(folderId: parentFolder, emit: emit);
    }
  }

  Future<void> loadFolder({
    required String folderId,
    required Emitter<FsEntryMoveState> emit,
  }) async {
    final folderStream = _driveDao.watchFolderContents(
      driveId,
      folderId: folderId,
    );
    await emit.forEach(
      folderStream,
      onData: (FolderWithContents folderWithContents) => FsEntryMoveLoadSuccess(
        viewingRootFolder: folderWithContents.folder.parentFolderId == null,
        viewingFolder: folderWithContents,
        itemsToMove: _selectedItems,
      ),
    );
  }

  Future<List<ArDriveDataTableItem>> checkForConflicts({
    required final FolderEntry parentFolder,
    required ProfileLoggedIn profile,
  }) async {
    final conflictingItems = <ArDriveDataTableItem>[];
    try {
      for (var itemToMove in _selectedItems) {
        final entityWithSameNameExists =
            await _driveDao.doesEntityWithNameExist(
          name: itemToMove.name,
          driveId: driveId,
          parentFolderId: parentFolder.id,
        );

        if (entityWithSameNameExists) {
          conflictingItems.add(itemToMove);
        }
      }
    } catch (err) {
      addError(err);
    }
    return conflictingItems;
  }

  Future<void> moveEntities({
    required FolderEntry parentFolder,
    List<ArDriveDataTableItem> conflictingItems = const [],
    required ProfileLoggedIn profile,
    required bool showHiddenItems,
  }) async {
    final writeKey = await DriveWriteKeys(driveDao: _driveDao, crypto: _crypto)
        .forDrive(driveId, profileKey: profile.user.cipherKey);
    final moveTxDataItems = <DataItem>[];
    final files = _selectedItems.whereType<FileDataTableItem>().toList();

    if (!showHiddenItems) {
      files.removeWhere((element) => element.isHidden);
    }

    final filesToMove = files
        .where((file) => conflictingItems
            .where((conflictingFile) => conflictingFile.id == file.id)
            .isEmpty)
        .toList();

    files.clear();

    final folders = _selectedItems.whereType<FolderDataTableItem>().toList();

    if (!showHiddenItems) {
      folders.removeWhere((element) => element.isHidden);
    }

    final foldersToMove = folders
        .whereType<FolderDataTableItem>()
        .where((folder) => conflictingItems
            .where((conflictingFolder) => conflictingFolder.id == folder.id)
            .isEmpty)
        .toList();

    folders.clear();

    final folderMap = <String, FolderEntriesCompanion>{};

    // Prepare and sign everything first, WITHOUT touching the database: a
    // network rejection (e.g. payment required) must not leave the local
    // database claiming the move happened when the chain never saw it.
    final preparedFileMoves = <MapEntry<FileEntry, FileEntity>>[];
    final preparedFolderMoves = <MapEntry<FolderEntry, FolderEntity>>[];

    for (var fileToMove in filesToMove) {
      var file = await _driveDao.fileById(fileId: fileToMove.id).getSingle();
      file = file.copyWith(
          parentFolderId: parentFolder.id, lastUpdated: DateTime.now());
      final fileEntity = file.asEntity();
      final fileKey = await writeKey?.forFileEdit(
        fileEntity,
        ids: (driveKeyId: file.driveKeyId, dataDriveKeyId: file.dataDriveKeyId),
      );

      final fileDataItem = await _arweave.prepareEntityDataItem(
        fileEntity,
        profile.user.wallet,
        key: fileKey,
      );

      moveTxDataItems.add(fileDataItem);
      fileEntity.txId = fileDataItem.id;
      preparedFileMoves.add(MapEntry(file, fileEntity));
    }

    for (var folderToMove in foldersToMove) {
      var folder =
          await _driveDao.folderById(folderId: folderToMove.id).getSingle();
      folder = folder.copyWith(
        parentFolderId: Value(parentFolder.id),
        lastUpdated: DateTime.now(),
      );

      final folderEntity = folder.asEntity();

      final folderDataItem = await _arweave.prepareEntityDataItem(
        folderEntity,
        profile.user.wallet,
        key: writeKey?.forDriveOrFolder(folderEntity),
      );

      moveTxDataItems.add(folderDataItem);
      folderEntity.txId = folderDataItem.id;
      preparedFolderMoves.add(MapEntry(folder, folderEntity));
    }

    // Post to the network before committing locally.
    if (_turboUploadService.useTurboUpload) {
      for (var dataItem in moveTxDataItems) {
        await _turboUploadService.postDataItem(
          dataItem: dataItem,
          wallet: profile.user.wallet,
        );
      }
    } else {
      final moveTx = await _arweave.prepareDataBundleTx(
        await DataBundle.fromDataItems(
          items: moveTxDataItems,
        ),
        profile.user.wallet,
      );
      await _arweave.postTx(moveTx);
    }

    // Network accepted everything: commit the move locally.
    await _driveDao.transaction(() async {
      for (final prepared in preparedFileMoves) {
        await _driveDao
            .writeToFile(stampFileEntry(prepared.key, prepared.value));
        await _driveDao.insertFileRevision(prepared.value.toRevisionCompanion(
          performedAction: RevisionAction.move,
        ));
      }

      for (final prepared in preparedFolderMoves) {
        final folder = stampFolderEntry(prepared.key, prepared.value);
        await _driveDao.writeToFolder(folder);
        await _driveDao.insertFolderRevision(prepared.value.toRevisionCompanion(
          performedAction: RevisionAction.move,
        ));

        folderMap.addAll({folder.id: folder.toCompanion(false)});
      }
    });
  }
}
