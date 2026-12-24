import 'dart:async';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_event.dart';
import 'package:ardrive/manifests/domain/entities/manifest.dart';
import 'package:ardrive/manifests/domain/models/manifest_result.dart';
import 'package:ardrive/blocs/bulk_import/bulk_import_state.dart';
import 'package:ardrive/core/arfs/use_cases/bulk_import_files.dart';
import 'package:ardrive/core/arfs/use_cases/check_folder_conflicts.dart';
import 'package:ardrive/manifests/domain/repositories/manifest_repository.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:uuid/uuid.dart';

/// BLoC for managing the bulk import process.
class BulkImportBloc extends Bloc<BulkImportEvent, BulkImportState> {
  final BulkImportFiles _bulkImportFiles;
  final ManifestRepository _manifestRepository;
  final ArDriveAuth _ardriveAuth;
  final CheckFolderConflicts _checkFolderConflicts;

  // Store files in memory when conflicts are detected
  List<ManifestFileEntry>? _pendingFiles;

  BulkImportBloc({
    required BulkImportFiles bulkImportFiles,
    required ManifestRepository manifestRepository,
    required ArDriveAuth ardriveAuth,
    required CheckFolderConflicts checkFolderConflicts,
  })  : _bulkImportFiles = bulkImportFiles,
        _manifestRepository = manifestRepository,
        _ardriveAuth = ardriveAuth,
        _checkFolderConflicts = checkFolderConflicts,
        super(const BulkImportInitial()) {
    on<StartManifestBulkImport>(_onStartManifestBulkImport);
    on<StartManifestFileBulkImport>(_onStartManifestFileBulkImport);
    on<CancelBulkImport>(_onCancelBulkImport);
    on<ResetBulkImport>(_onResetBulkImport);
    on<ReplaceConflictingFiles>(_onReplaceConflictingFiles);
    on<ConfirmManifestBulkImport>(_onConfirmManifestBulkImport);
  }

  String? _manifestOriginalOwnerAddress;

  Future<void> _onStartManifestBulkImport(
    StartManifestBulkImport event,
    Emitter<BulkImportState> emit,
  ) async {
    // Events run at once: a second press in the same frame as the first
    // would start a second import.
    if (_starting) return;
    _starting = true;
    try {
      await _startManifestBulkImport(event, emit);
    } finally {
      _starting = false;
    }
  }

  bool _starting = false;
  bool _importingFiles = false;

  Future<void> _onStartManifestFileBulkImport(
    StartManifestFileBulkImport event,
    Emitter<BulkImportState> emit,
  ) async {
    if (_starting) return;
    _starting = true;
    try {
      // The wallet importing is the one who brought the file.
      _manifestOriginalOwnerAddress = _ardriveAuth.currentUser.walletAddress;
      await _reviewManifest(
        manifest: event.manifest,
        manifestId: event.source,
        driveId: event.driveId,
        parentFolderId: event.parentFolderId,
        emit: emit,
      );
    } catch (e) {
      logger.e('Error during bulk import', e);
      emit(const BulkImportError(
        'An unexpected error occurred during the import process. '
        'Please try again.',
        null,
        false,
        BulkImportErrorReason.unexpected,
      ));
    } finally {
      _starting = false;
    }
  }

  Future<void> _startManifestBulkImport(
    StartManifestBulkImport event,
    Emitter<BulkImportState> emit,
  ) async {
    try {
      emit(BulkImportLoadingManifest(event.manifestTxId));

      // Get manifest data
      final manifestResult =
          await _manifestRepository.getManifest(event.manifestTxId);

      _manifestOriginalOwnerAddress = manifestResult.ownerAddress;
      if (manifestResult.failure != null) {
        // The failure's message is written for the user; the error itself
        // is in the log.
        final failure = manifestResult.failure!;
        emit(BulkImportError(
          failure.message,
          null,
          false,
          failure is NotFoundFailure
              ? BulkImportErrorReason.notFound
              : failure is NetworkFailure
                  ? BulkImportErrorReason.network
                  : BulkImportErrorReason.unreadable,
        ));
        return;
      }

      await _reviewManifest(
        manifest: manifestResult.manifest!,
        manifestId: event.manifestTxId,
        driveId: event.driveId,
        parentFolderId: event.parentFolderId,
        emit: emit,
      );
    } catch (e) {
      logger.e('Error during bulk import', e);
      final paymentError = _isBulkImportPaymentError(e);
      emit(BulkImportError(
        paymentError
            ? 'Your free upload allowance has been used up. Add credits to '
                'continue importing.'
            : 'An unexpected error occurred during the import process. '
                'Please try again.',
        e,
        paymentError,
        BulkImportErrorReason.unexpected,
      ));
    }
  }

  /// Lists a manifest's files, checks them against the folder, and moves to
  /// the review (or the conflicts). Shared by an ID and a file.
  Future<void> _reviewManifest({
    required Manifest manifest,
    required String manifestId,
    required String driveId,
    required String parentFolderId,
    required Emitter<BulkImportState> emit,
  }) async {
    // Convert manifest paths to ManifestFileEntry objects
    final files = manifest.paths.entries.map((entry) {
      final path = entry.key;
      final data = entry.value;
      return ManifestFileEntry(
        id: const Uuid().v4(),
        path: path,
        name: path.split('/').last,
        dataTxId: data['id'] as String,
        contentType:
            data['contentType'] as String? ?? 'application/octet-stream',
        size: data['size'] as int? ?? 0,
      );
    }).toList();

    // Check for folder conflicts
    final folderConflicts = await _checkFolderConflicts(
      driveId: driveId,
      targetFolderId: parentFolderId,
      files: files
          .map((e) => FileConflictCheck(
                name: e.name,
                path: e.path,
                parentFolderId: parentFolderId,
                id: e.id,
              ))
          .toList(),
    );

    final Map<String, FileTreeConflict> conflictsMap = {};

    for (var conflict in folderConflicts.conflicts) {
      conflictsMap[conflict.newFileId] = conflict;
    }

    if (folderConflicts.hasConflicts) {
      final conflicts = folderConflicts.conflicts;
      logger.d('Found ${conflicts.length} conflicts');

      for (var conflict in conflicts) {
        logger.d('Conflict: ${conflict.newFileId}');
        logger.d('Existing file id: ${conflict.existingFileId}');

        final index = files.indexWhere((file) => file.id == conflict.newFileId);
        files[index] = files[index].copyWith(
          existingFileId: conflict.existingFileId,
        );
      }

      // Store files in memory for later use
      _pendingFiles = files;

      emit(BulkImportFileConflicts(
        manifestTxId: manifestId,
        conflicts: conflicts,
      ));
      return;
    }

    emit(BulkImportReviewingManifest(
      manifestTxId: manifestId,
      files: files,
    ));

    return;
  }

  Future<void> _onConfirmManifestBulkImport(
    ConfirmManifestBulkImport event,
    Emitter<BulkImportState> emit,
  ) async {
    // The same as the start: one import at a time.
    if (_importingFiles) return;
    _importingFiles = true;
    try {
      await _importFiles(
        files: event.files,
        driveId: event.driveId,
        parentFolderId: event.parentFolderId,
        manifestTxId: event.manifestTxId,
        emit: emit,
      );
    } finally {
      _importingFiles = false;
    }
  }

  Future<void> _onReplaceConflictingFiles(
    ReplaceConflictingFiles event,
    Emitter<BulkImportState> emit,
  ) async {
    try {
      if (_pendingFiles == null) {
        emit(const BulkImportError(
          'No files to replace. Please start the import process again.',
          null,
          false,
          BulkImportErrorReason.noFilesToReplace,
        ));
        return;
      }

      emit(BulkImportReviewingManifest(
        manifestTxId: event.manifestTxId,
        files: _pendingFiles!,
      ));
    } catch (e) {
      logger.e('Error during file replacement', e);
      emit(BulkImportError(
        'An unexpected error occurred while replacing files. Please try again.',
        e,
        false,
        BulkImportErrorReason.replaceFailed,
      ));
    }
  }

  Future<void> _importFiles({
    required List<ManifestFileEntry> files,
    required String driveId,
    required String parentFolderId,
    required String manifestTxId,
    required Emitter<BulkImportState> emit,
  }) async {
    var processedFiles = 0;
    final failedPaths = <String>[];
    Object? lastImportError;
    BulkImportResult? importResult;

    try {
      emit(BulkImportInProgress(
        manifestTxId: manifestTxId,
        fileIds: files.map((f) => f.id).toList(),
        processedFiles: processedFiles,
        // Each state gets its own copy of the failures, never this list,
        // which grows: a state whose list grew with it would equal the next
        // one and the bloc would drop the update.
        failedFiles: const [],
        currentFileName: files.first.name,
        failedPaths: const [],
        isCreatingFolderHierarchy: true,
      ));

      if (_manifestOriginalOwnerAddress == null) {
        emit(const BulkImportError(
          'Failed to import files. Please try again.',
          null,
          false,
          BulkImportErrorReason.importFailed,
        ));
        return;
      }

      importResult = await _bulkImportFiles(
        driveId: driveId,
        parentFolderId: parentFolderId,
        files: files,
        manifestTxId: manifestTxId,
        originalOwnerAddress: _manifestOriginalOwnerAddress!,
        onCreateFolderHierarchyStart: () {
          final state = this.state;
          if (state is BulkImportInProgress) {
            emit(state.copyWith(isCreatingFolderHierarchy: true));
          }
        },
        onFileProgress: (fileName) {
          final state = this.state;
          if (state is BulkImportInProgress) {
            emit(state.copyWith(
              currentFileName: fileName,
              processedFiles: processedFiles,
            ));
          }
        },
        onFileUploadSuccess: (fileName) {
          final state = this.state;
          processedFiles++;
          if (state is BulkImportInProgress) {
            emit(state.copyWith(
              currentFileName: fileName,
              processedFiles: processedFiles,
            ));
          }
        },
        onFileFailure: (path) {
          failedPaths.add(path);
          final state = this.state;
          if (state is BulkImportInProgress) {
            emit(state.copyWith(failedPaths: List.of(failedPaths)));
          }
        },
        onCreateFolderHierarchyEnd: () {
          final state = this.state;
          if (state is BulkImportInProgress) {
            emit(state.copyWith(isCreatingFolderHierarchy: false));
          }
        },
        wallet: _ardriveAuth.currentUser.wallet,
        userCipherKey: _ardriveAuth.currentUser.cipherKey,
      );
    } catch (e) {
      logger.e('Bulk import failed', e);
      lastImportError = e;
    }

    // Cancelled: the import stopped by throwing, and the dialog already
    // says how many files came in. Neither a failure nor a success.
    if (state is BulkImportCancelled) return;

    final totalFiles = files.length;
    // The result names every file imported and every file that failed. When
    // the call threw instead, the files reported imported before it did are
    // on the drive and none of the rest are.
    final successfulFiles =
        importResult?.importedFiles.length ?? processedFiles;
    final failedFiles =
        importResult?.failures.length ?? totalFiles - processedFiles;

    if (successfulFiles == 0) {
      final paymentError = _isBulkImportPaymentError(lastImportError) ||
          (importResult?.failures
                  .any((f) => _isBulkImportPaymentError(f.originalError)) ??
              false);
      emit(BulkImportError(
        paymentError
            ? 'Your free upload allowance has been used up. Add credits to '
                'continue importing.'
            : 'Failed to import any files. Please check the manifest and '
                'try again.',
        lastImportError,
        paymentError,
        BulkImportErrorReason.nothingImported,
      ));
    } else {
      emit(BulkImportSuccess(
        manifestTxId: manifestTxId,
        totalFiles: totalFiles,
        successfulFiles: successfulFiles,
        failedFiles: failedFiles,
      ));
    }
  }

  void _onCancelBulkImport(
    CancelBulkImport event,
    Emitter<BulkImportState> emit,
  ) {
    _bulkImportFiles.cancel();
    _pendingFiles = null;

    int numberOfFilesImported = 0;

    if (state is BulkImportInProgress) {
      numberOfFilesImported = (state as BulkImportInProgress).processedFiles;
    }

    emit(BulkImportCancelled(numberOfFilesImported: numberOfFilesImported));
  }

  void _onResetBulkImport(
    ResetBulkImport event,
    Emitter<BulkImportState> emit,
  ) {
    _pendingFiles = null;
    _bulkImportFiles.reset();
    emit(const BulkImportInitial());
  }
}

/// Detects a Turbo payment rejection inside bulk-import failures. Metadata
/// upload use-cases wrap the original exception in
/// FileMetadataUploadException/FolderMetadataUploadException.
bool _isBulkImportPaymentError(Object? error) {
  if (isTurboPaymentError(error)) return true;
  try {
    final dynamic e = error;
    return isTurboPaymentError(e.originalError);
  } catch (_) {
    return false;
  }
}
