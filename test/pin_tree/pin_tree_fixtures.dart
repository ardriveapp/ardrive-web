import 'dart:convert';

import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';

const sourceDriveId = 'source-drive';
const sourceOwner = 'source-owner-address';
const sourceRoot = 'source-root';

final _when = DateTime.utc(2024, 7, 14);

FolderEntry sourceFolder(
  String id,
  String? parent, {
  bool hidden = false,
  Map<String, dynamic>? custom,
}) =>
    FolderEntry(
      id: id,
      driveId: sourceDriveId,
      name: 'Folder $id',
      parentFolderId: parent,
      path: '',
      dateCreated: _when,
      lastUpdated: _when,
      isGhost: false,
      isHidden: hidden,
      customJsonMetadata: custom == null ? null : jsonEncode(custom),
    );

FileEntry sourceFile(
  String id,
  String parent, {
  bool hidden = false,
  String? pinnedDataOwner,
  String? thumbnail,
  String? licenseTxId,
  Map<String, dynamic>? custom,
  int size = 1000,
}) =>
    FileEntry(
      id: id,
      driveId: sourceDriveId,
      name: 'File $id.jpg',
      parentFolderId: parent,
      path: '',
      size: size,
      lastModifiedDate: _when,
      dataContentType: 'image/jpeg',
      dataTxId: 'data-$id'.padRight(43, 'x'),
      licenseTxId: licenseTxId,
      thumbnail: thumbnail,
      pinnedDataOwnerAddress: pinnedDataOwner,
      customJsonMetadata: custom == null ? null : jsonEncode(custom),
      isHidden: hidden,
      dateCreated: _when,
      lastUpdated: _when,
    );

/// root ─ a ─ a1 (hidden) ─ deep
///      │   └ fileA, fileA1 (in a1)
///      ├ b
///      └ fileRoot, fileHidden (hidden), fileB (in b)
PinTreeSource sampleSource({String rootFolderId = sourceRoot}) =>
    PinTreeSource.collect(
      driveId: sourceDriveId,
      ownerAddress: sourceOwner,
      rootFolderId: rootFolderId,
      rootName: 'Holiday photos',
      allFolders: [
        sourceFolder(sourceRoot, null),
        sourceFolder('a', sourceRoot),
        sourceFolder('a1', 'a', hidden: true),
        sourceFolder('deep', 'a1'),
        sourceFolder('b', sourceRoot),
        sourceFolder('orphan', 'nowhere'),
      ],
      allFiles: [
        sourceFile('fileRoot', sourceRoot),
        sourceFile('fileHidden', sourceRoot, hidden: true),
        sourceFile('fileA', 'a'),
        sourceFile('fileA1', 'a1'),
        sourceFile('fileDeep', 'deep'),
        sourceFile('fileB', 'b'),
        sourceFile('fileOrphan', 'orphan'),
      ],
    );
