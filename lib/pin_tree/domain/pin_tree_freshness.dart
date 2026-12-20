/// Which of a source drive's newest items a pin would miss.
library;

/// A file or folder of a source drive that a read may not have seen: still
/// pending, or mined after the read began.
class RecentDriveEntity {
  const RecentDriveEntity({
    required this.txId,
    required this.entityType,
    required this.entityId,
    required this.parentFolderId,
    required this.pending,
  });

  final String txId;

  /// `file` or `folder`, as in its `Entity-Type`.
  final String entityType;

  /// Its `File-Id` or `Folder-Id`.
  final String? entityId;

  /// Its `Parent-Folder-Id`: null for a drive's root folder.
  final String? parentFolderId;

  /// Not in a block yet: no read can see it.
  final bool pending;

  bool get isFolder => entityType == 'folder';

  @override
  String toString() => 'RecentDriveEntity($entityType $entityId in '
      '$parentFolderId${pending ? ', pending' : ''})';
}

/// The items of [recent] that change the tree being pinned: the folders
/// [folderIds] (its root included) and the files [fileIds], hidden ones too.
///
/// An item counts when it lands in the tree, when it is a later revision of
/// something already in it (a rename, a move out, a hide), or when it lands
/// in a new folder that itself lands in the tree, however deep. Anything
/// else in the drive can't make the copy incomplete, so it doesn't hold the
/// pin up: a drive someone is still adding to can be pinned from.
List<RecentDriveEntity> recentInTree({
  required Iterable<RecentDriveEntity> recent,
  required Set<String> folderIds,
  required Set<String> fileIds,
}) {
  final tree = {...folderIds};
  // New folders inside the tree, followed down: a new folder's own new
  // folder may come first in [recent].
  for (var grew = true; grew;) {
    grew = false;
    for (final item in recent) {
      final id = item.entityId;
      if (item.isFolder &&
          id != null &&
          tree.contains(item.parentFolderId) &&
          tree.add(id)) {
        grew = true;
      }
    }
  }
  return [
    for (final item in recent)
      if (tree.contains(item.parentFolderId) ||
          (item.isFolder && tree.contains(item.entityId)) ||
          (!item.isFolder && fileIds.contains(item.entityId)))
        item,
  ];
}

/// [rootFolderId] and every folder under it among [folders].
Set<String> folderTreeIds({
  required String rootFolderId,
  required Iterable<({String id, String? parentFolderId})> folders,
}) {
  final childrenOf = <String, List<String>>{};
  for (final folder in folders) {
    final parent = folder.parentFolderId;
    if (parent != null) (childrenOf[parent] ??= []).add(folder.id);
  }
  final tree = <String>{rootFolderId};
  final queue = <String>[rootFolderId];
  while (queue.isNotEmpty) {
    for (final child in childrenOf[queue.removeLast()] ?? const <String>[]) {
      // A cycle in a source's folders would otherwise loop for ever.
      if (tree.add(child)) queue.add(child);
    }
  }
  return tree;
}

/// What a read does about the new items [missed] it found in the tree after
/// read number [pass] of at most [maxPasses].
enum PinTreeFreshness {
  /// Nothing new: the read is complete.
  complete,

  /// New items, all mined since the read began: read again, from where sync
  /// stopped.
  readAgain,

  /// An item still pending, which no read can see yet, or new items after
  /// the last read allowed.
  notYet;

  static PinTreeFreshness of(
    List<RecentDriveEntity> missed, {
    required int pass,
    required int maxPasses,
  }) {
    if (missed.isEmpty) return complete;
    if (missed.any((e) => e.pending) || pass >= maxPasses) return notYet;
    return readAgain;
  }
}
