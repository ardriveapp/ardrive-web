/// What pinning a tree writes: one folder per source folder and one pin per
/// source file, with new IDs (docs/ArweaveFS.md, "Pinned trees").
library;

import 'dart:convert';

import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:equatable/equatable.dart';
import 'package:uuid/uuid.dart';

/// The provenance fields a copy carries: the drive and the entity it was
/// read from.
const pinnedFromDriveIdKey = 'pinnedFromDriveId';
const pinnedFromEntityIdKey = 'pinnedFromEntityId';

/// A public drive or folder read whole, hidden items left out: what a pin
/// copies.
class PinTreeSource extends Equatable {
  const PinTreeSource({
    required this.driveId,
    required this.ownerAddress,
    required this.rootFolderId,
    required this.rootName,
    this.rootCustomJsonMetadata,
    required this.folders,
    required this.files,
  });

  final String driveId;

  /// The drive's owner, who wrote its files' data.
  final String ownerAddress;

  /// The folder pinned: the drive's root folder when the drive is.
  final String rootFolderId;

  /// The name the copy's top folder takes: the drive's name when the drive
  /// is pinned, otherwise the folder's.
  final String rootName;

  /// The pinned folder's own custom metadata, as stored.
  final String? rootCustomJsonMetadata;

  /// The folders under [rootFolderId], not counting it.
  final List<FolderEntry> folders;

  /// Every file under [rootFolderId].
  final List<FileEntry> files;

  /// The bytes of data the copy points at.
  int get totalSize => files.fold(0, (sum, f) => sum + f.size);

  /// Collects the visible tree under [rootFolderId] from a drive's rows.
  ///
  /// A hidden folder is left out with everything in it, and a hidden file is
  /// left out. A folder whose parent isn't in the tree is not under the root,
  /// so it's left out too.
  factory PinTreeSource.collect({
    required String driveId,
    required String ownerAddress,
    required String rootFolderId,
    required String rootName,
    String? rootCustomJsonMetadata,
    required List<FolderEntry> allFolders,
    required List<FileEntry> allFiles,
  }) {
    final childrenOf = <String, List<FolderEntry>>{};
    for (final folder in allFolders) {
      final parent = folder.parentFolderId;
      if (parent == null || folder.isHidden) continue;
      (childrenOf[parent] ??= []).add(folder);
    }

    final folders = <FolderEntry>[];
    final inTree = <String>{rootFolderId};
    // Parents before children, which is the order they are written in.
    final queue = <String>[rootFolderId];
    while (queue.isNotEmpty) {
      final parent = queue.removeAt(0);
      for (final child in childrenOf[parent] ?? const <FolderEntry>[]) {
        // A cycle in a source's folders would otherwise loop for ever.
        if (!inTree.add(child.id)) continue;
        folders.add(child);
        queue.add(child.id);
      }
    }

    final files = [
      for (final file in allFiles)
        if (!file.isHidden && inTree.contains(file.parentFolderId)) file,
    ];

    return PinTreeSource(
      driveId: driveId,
      ownerAddress: ownerAddress,
      rootFolderId: rootFolderId,
      rootName: rootName,
      rootCustomJsonMetadata: rootCustomJsonMetadata,
      folders: folders,
      files: files,
    );
  }

  @override
  List<Object?> get props => [
        driveId,
        ownerAddress,
        rootFolderId,
        rootName,
        rootCustomJsonMetadata,
        folders,
        files,
      ];
}

/// Where the copy goes.
class PinTreeDestination extends Equatable {
  const PinTreeDestination({
    required this.driveId,
    required this.parentFolderId,
    required this.isPrivate,
  });

  final String driveId;
  final String parentFolderId;
  final bool isPrivate;

  @override
  List<Object?> get props => [driveId, parentFolderId, isPrivate];
}

/// The entities a pin writes, folders first and each parent before its
/// children, so no entity is written before the folder it's in.
class PinTreePlan {
  PinTreePlan({required this.folders, required this.files});

  /// The new top folder first.
  final List<FolderEntity> folders;
  final List<FileEntity> files;

  FolderEntity get root => folders.first;

  int get entityCount => folders.length + files.length;

  List<Entity> get entities => [...folders, ...files];
}

/// Keys of a source file's metadata a copy never carries as they are: set
/// again from the source's own fields ([pinnedFromDriveIdKey] and the pin
/// fields), or left out on purpose (ArNS names, keys).
const _notCopiedKeys = {
  'thumbnail',
  'pinnedDataOwner',
  'assignedNames',
  'licenseTxId',
  'dataKey',
  'fallbackTxId',
  pinnedFromDriveIdKey,
  pinnedFromEntityIdKey,
};

/// The entities that copy [source] into [destination], under a new folder
/// named [rootName] (the source's name, made unique among the destination
/// folder's children by the caller).
///
/// A copy into a private drive leaves out thumbnails and licences: both are
/// public transactions, and a private drive's readers decrypt every
/// thumbnail. The files' data is public there all the same, as for any pin.
PinTreePlan planPinTree({
  required PinTreeSource source,
  required PinTreeDestination destination,
  required String rootName,
  Uuid uuid = const Uuid(),
}) {
  final newIdOf = <String, String>{source.rootFolderId: uuid.v4()};
  for (final folder in source.folders) {
    newIdOf[folder.id] = uuid.v4();
  }

  Map<String, dynamic> provenance(String entityId) => {
        pinnedFromDriveIdKey: source.driveId,
        pinnedFromEntityIdKey: entityId,
      };

  final root = FolderEntity(
    id: newIdOf[source.rootFolderId],
    driveId: destination.driveId,
    parentFolderId: destination.parentFolderId,
    name: rootName,
  )..customJsonMetadata = {
      ..._copiedCustom(source.rootCustomJsonMetadata),
      ...provenance(source.rootFolderId),
    };

  final folders = <FolderEntity>[root];
  for (final folder in source.folders) {
    folders.add(FolderEntity(
      id: newIdOf[folder.id],
      driveId: destination.driveId,
      parentFolderId: newIdOf[folder.parentFolderId],
      name: folder.name,
    )..customJsonMetadata = {
        ..._copiedCustom(folder.customJsonMetadata),
        ...provenance(folder.id),
      });
  }

  final files = <FileEntity>[
    for (final file in source.files)
      FileEntity(
        id: uuid.v4(),
        driveId: destination.driveId,
        parentFolderId: newIdOf[file.parentFolderId],
        name: file.name,
        size: file.size,
        lastModifiedDate: file.lastModifiedDate,
        dataTxId: file.dataTxId,
        dataContentType: file.dataContentType,
        // The data's owner: the original's when the source is itself a pin.
        // Otherwise the drive's owner, who wrote the file and its data.
        pinnedDataOwnerAddress:
            file.pinnedDataOwnerAddress ?? source.ownerAddress,
        licenseTxId: destination.isPrivate ? null : file.licenseTxId,
        thumbnail: destination.isPrivate ? null : _thumbnail(file.thumbnail),
      )..customJsonMetadata = {
          ..._copiedCustom(file.customJsonMetadata),
          ...provenance(file.id),
        },
  ];

  return PinTreePlan(folders: folders, files: files);
}

Map<String, dynamic> _copiedCustom(String? stored) {
  if (stored == null || stored.isEmpty) return const {};
  final Object? decoded;
  try {
    decoded = jsonDecode(stored);
  } on FormatException {
    return const {};
  }
  if (decoded is! Map<String, dynamic>) return const {};
  return {
    for (final entry in decoded.entries)
      if (!_notCopiedKeys.contains(entry.key)) entry.key: entry.value,
  };
}

Thumbnail? _thumbnail(String? stored) {
  if (stored == null || stored.isEmpty) return null;
  try {
    return Thumbnail.fromJson(jsonDecode(stored) as Map<String, dynamic>);
  } catch (_) {
    // A thumbnail is a nicety: a copy without one still opens.
    return null;
  }
}

/// [name], or the first of "name (2)", "name (3)" and so on that isn't in
/// [taken].
String uniquePinTreeName(String name, Set<String> taken) {
  if (!taken.contains(name)) return name;
  for (var n = 2;; n++) {
    final candidate = '$name ($n)';
    if (!taken.contains(candidate)) return candidate;
  }
}
