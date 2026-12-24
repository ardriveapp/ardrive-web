part of 'fs_entry_rename_cubit.dart';

abstract class FsEntryRenameState extends Equatable {
  final bool isRenamingFolder;

  const FsEntryRenameState({required this.isRenamingFolder});

  @override
  List<Object> get props => [isRenamingFolder];
}

class FsEntryRenameInitializing extends FsEntryRenameState {
  const FsEntryRenameInitializing({required super.isRenamingFolder});
}

class FsEntryRenameInitialized extends FsEntryRenameState {
  const FsEntryRenameInitialized({required super.isRenamingFolder});
}

class FolderEntryRenameInProgress extends FsEntryRenameState {
  const FolderEntryRenameInProgress() : super(isRenamingFolder: true);
}

class FolderEntryRenameSuccess extends FsEntryRenameState {
  const FolderEntryRenameSuccess() : super(isRenamingFolder: true);
}

class FolderEntryRenameFailure extends FsEntryRenameState {
  final bool isPaymentError;
  final DriveWriteFailure reason;

  const FolderEntryRenameFailure({
    this.isPaymentError = false,
    this.reason = DriveWriteFailure.other,
  }) : super(isRenamingFolder: true);

  @override
  List<Object> get props => [isRenamingFolder, isPaymentError, reason];
}

class EntityAlreadyExists extends FsEntryRenameState {
  const EntityAlreadyExists(
    this.entityName, {
    required super.isRenamingFolder,
  });

  final String entityName;
}

class UpdatingEntityExtension extends FsEntryRenameState {
  const UpdatingEntityExtension({
    required this.entityName,
    required this.newExtension,
    required this.previousExtension,
  }) : super(isRenamingFolder: false);

  final String entityName;
  final String newExtension;
  final String previousExtension;
}

class FolderEntryRenameWalletMismatch extends FsEntryRenameState {
  const FolderEntryRenameWalletMismatch() : super(isRenamingFolder: true);
}

class FileEntryRenameInProgress extends FsEntryRenameState {
  const FileEntryRenameInProgress() : super(isRenamingFolder: false);
}

class FileEntryRenameSuccess extends FsEntryRenameState {
  const FileEntryRenameSuccess() : super(isRenamingFolder: false);
}

class FileEntryRenameFailure extends FsEntryRenameState {
  final bool isPaymentError;
  final DriveWriteFailure reason;

  const FileEntryRenameFailure({
    this.isPaymentError = false,
    this.reason = DriveWriteFailure.other,
  }) : super(isRenamingFolder: false);

  @override
  List<Object> get props => [isRenamingFolder, isPaymentError, reason];
}

class FileEntryRenameWalletMismatch extends FsEntryRenameState {
  const FileEntryRenameWalletMismatch() : super(isRenamingFolder: false);
}
