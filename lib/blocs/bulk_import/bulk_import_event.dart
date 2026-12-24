import 'package:ardrive/core/arfs/use_cases/bulk_import_files.dart';
import 'package:ardrive/manifests/domain/entities/manifest.dart';
import 'package:equatable/equatable.dart';

/// Events for the bulk import process.
abstract class BulkImportEvent extends Equatable {
  const BulkImportEvent();

  @override
  List<Object?> get props => [];
}

/// Event to start a bulk import using a manifest transaction ID
class StartManifestBulkImport extends BulkImportEvent {
  final String manifestTxId;
  final String driveId;
  final String parentFolderId;

  const StartManifestBulkImport({
    required this.manifestTxId,
    required this.driveId,
    required this.parentFolderId,
  });

  @override
  List<Object?> get props => [manifestTxId, driveId, parentFolderId];
}

/// Event to start a bulk import from a manifest file the person chose.
///
/// A file has no transaction and no owner, so [source] stands where the
/// transaction id does (it is recorded as the files' `Import-Source`), and
/// the importing wallet is their original owner.
class StartManifestFileBulkImport extends BulkImportEvent {
  final Manifest manifest;
  final String source;
  final String driveId;
  final String parentFolderId;

  const StartManifestFileBulkImport({
    required this.manifest,
    required this.source,
    required this.driveId,
    required this.parentFolderId,
  });

  @override
  List<Object?> get props => [manifest, source, driveId, parentFolderId];
}

class ConfirmManifestBulkImport extends BulkImportEvent {
  final String manifestTxId;
  final String driveId;
  final String parentFolderId;
  final List<ManifestFileEntry> files;

  const ConfirmManifestBulkImport({
    required this.manifestTxId,
    required this.driveId,
    required this.parentFolderId,
    required this.files,
  });

  @override
  List<Object?> get props => [manifestTxId, driveId, parentFolderId, files];
}

/// Event to replace conflicting files
class ReplaceConflictingFiles extends BulkImportEvent {
  final String manifestTxId;
  final String driveId;
  final String parentFolderId;

  const ReplaceConflictingFiles({
    required this.manifestTxId,
    required this.driveId,
    required this.parentFolderId,
  });

  @override
  List<Object?> get props => [manifestTxId, driveId, parentFolderId];
}

/// Event to cancel the bulk import process
class CancelBulkImport extends BulkImportEvent {
  const CancelBulkImport();
}

/// Event to reset the bulk import state to initial.
class ResetBulkImport extends BulkImportEvent {
  const ResetBulkImport();
}
