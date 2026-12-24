part of 'fs_entry_move_bloc.dart';

abstract class FsEntryMoveState extends Equatable {
  const FsEntryMoveState();

  @override
  List<Object> get props => [];
}

class FsEntryMoveLoadInProgress extends FsEntryMoveState {
  const FsEntryMoveLoadInProgress() : super();
}

class FsEntryMoveLoadSuccess extends FsEntryMoveState {
  final bool viewingRootFolder;
  final FolderWithContents viewingFolder;

  /// The id of the folder/file entry being moved.
  final List<ArDriveDataTableItem> itemsToMove;

  const FsEntryMoveLoadSuccess({
    required this.viewingRootFolder,
    required this.viewingFolder,
    required this.itemsToMove,
  }) : super();
  @override
  List<Object> get props => [viewingRootFolder, viewingFolder, itemsToMove];
}

class FsEntryMoveWalletMismatch extends FsEntryMoveState {
  const FsEntryMoveWalletMismatch() : super();
}

class FsEntryMoveSuccess extends FsEntryMoveState {
  const FsEntryMoveSuccess() : super();
}

class FsEntryMoveFailure extends FsEntryMoveState {
  /// True when the network rejected the move for payment reasons
  /// (free allowance exhausted / insufficient credits).
  final bool isPaymentError;
  final DriveWriteFailure reason;

  const FsEntryMoveFailure({
    this.isPaymentError = false,
    this.reason = DriveWriteFailure.other,
  }) : super();

  @override
  List<Object> get props => [isPaymentError, reason];
}

class FsEntryMoveNameConflict extends FsEntryMoveState {
  final List<ArDriveDataTableItem> conflictingItems;
  final FolderEntry folderInView;

  /// The name to show for [folderInView]. For a drive's root folder this is
  /// the drive's name: Rename Drive leaves the root folder's own name as it
  /// was, so after a rename that name is the drive's old one.
  final String destinationName;

  final List<ArDriveDataTableItem> allItems;

  const FsEntryMoveNameConflict({
    required this.conflictingItems,
    required this.folderInView,
    required this.destinationName,
    required this.allItems,
  }) : super();

  bool areAllItemsConflicting() => conflictingItems.length == allItems.length;

  List<String> conflictingFileNames() => conflictingItems
      .whereType<FileDataTableItem>()
      .map((e) => e.name)
      .toList();

  List<String> conflictingFolderNames() => conflictingItems
      .whereType<FolderDataTableItem>()
      .map((e) => e.name)
      .toList();

  @override
  List<Object> get props => [conflictingItems, folderInView, destinationName];
}
