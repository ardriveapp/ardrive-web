import 'dart:convert';

import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pin_tree_fixtures.dart';

const _destination = PinTreeDestination(
  driveId: 'my-drive',
  parentFolderId: 'my-folder',
  isPrivate: false,
);

const _privateDestination = PinTreeDestination(
  driveId: 'my-drive',
  parentFolderId: 'my-folder',
  isPrivate: true,
);

final _thumbnail = jsonEncode({
  'variants': [
    {
      'name': 'thumbnail',
      'txId': 'thumb'.padRight(43, 'x'),
      'size': 2048,
      'width': 256,
      'height': 256,
    }
  ],
});

void main() {
  group('PinTreeSource.collect', () {
    test('takes the visible tree under the root, parents first', () {
      final source = sampleSource();

      expect(source.folders.map((f) => f.id), ['a', 'b']);
      expect(source.files.map((f) => f.id), ['fileRoot', 'fileA', 'fileB']);
    });

    test('leaves out a hidden folder with everything in it', () {
      final source = sampleSource();

      expect(source.folders.map((f) => f.id), isNot(contains('a1')));
      expect(source.folders.map((f) => f.id), isNot(contains('deep')));
      expect(source.files.map((f) => f.id),
          isNot(anyOf(contains('fileA1'), contains('fileDeep'))));
    });

    test('takes only the subtree of a pinned folder', () {
      final source = sampleSource(rootFolderId: 'a');

      expect(source.folders, isEmpty);
      expect(source.files.map((f) => f.id), ['fileA']);
    });

    test('ends on a cycle in the source folders', () {
      final source = PinTreeSource.collect(
        driveId: sourceDriveId,
        ownerAddress: sourceOwner,
        rootFolderId: 'x',
        rootName: 'x',
        allFolders: [
          sourceFolder('x', 'y'),
          sourceFolder('y', 'x'),
        ],
        allFiles: const [],
      );

      expect(source.folders.map((f) => f.id), ['y']);
    });
  });

  group('planPinTree', () {
    test('writes a new top folder, then each folder, then the files', () {
      final plan = planPinTree(
        source: sampleSource(),
        destination: _destination,
        rootName: 'Holiday photos (2)',
      );

      expect(plan.root.name, 'Holiday photos (2)');
      expect(plan.root.parentFolderId, 'my-folder');
      expect(plan.root.driveId, 'my-drive');
      expect(plan.folders.map((f) => f.name),
          ['Holiday photos (2)', 'Folder a', 'Folder b']);
      expect(plan.files.map((f) => f.name),
          ['File fileRoot.jpg', 'File fileA.jpg', 'File fileB.jpg']);
      expect(plan.entityCount, 6);
    });

    test('gives every entity a new ID and keeps the structure', () {
      final plan = planPinTree(
        source: sampleSource(),
        destination: _destination,
        rootName: 'Holiday photos',
      );
      final ids = [
        ...plan.folders.map((f) => f.id),
        ...plan.files.map((f) => f.id),
      ];
      expect(ids.toSet().length, ids.length);
      expect(ids, isNot(anyOf(contains(sourceRoot), contains('a'))));

      final folderA = plan.folders[1];
      expect(folderA.parentFolderId, plan.root.id);
      final fileA = plan.files.firstWhere((f) => f.name == 'File fileA.jpg');
      expect(fileA.parentFolderId, folderA.id);
      expect(plan.files.first.parentFolderId, plan.root.id);
    });

    test('names its source in each entity', () {
      final plan = planPinTree(
        source: sampleSource(),
        destination: _destination,
        rootName: 'Holiday photos',
      );

      expect(plan.root.customJsonMetadata, {
        pinnedFromDriveIdKey: sourceDriveId,
        pinnedFromEntityIdKey: sourceRoot,
      });
      expect(plan.folders[1].customJsonMetadata![pinnedFromEntityIdKey], 'a');
      final fileB = plan.files.last;
      expect(fileB.customJsonMetadata, {
        pinnedFromDriveIdKey: sourceDriveId,
        pinnedFromEntityIdKey: 'fileB',
      });
    });

    test('copies the file fields and points at the same data', () {
      final source = PinTreeSource.collect(
        driveId: sourceDriveId,
        ownerAddress: sourceOwner,
        rootFolderId: sourceRoot,
        rootName: 'r',
        allFolders: [sourceFolder(sourceRoot, null)],
        allFiles: [
          sourceFile('f', sourceRoot,
              size: 3482113, thumbnail: _thumbnail, licenseTxId: 'license-tx'),
        ],
      );
      final file = planPinTree(
        source: source,
        destination: _destination,
        rootName: 'r',
      ).files.single;
      final original = source.files.single;

      expect(file.dataTxId, original.dataTxId);
      expect(file.size, 3482113);
      expect(file.lastModifiedDate, original.lastModifiedDate);
      expect(file.dataContentType, 'image/jpeg');
      expect(file.licenseTxId, 'license-tx');
      expect(file.thumbnail!.variants.single.txId, 'thumb'.padRight(43, 'x'));
    });

    test("names the drive's owner as the data's owner", () {
      final file = planPinTree(
        source: sampleSource(),
        destination: _destination,
        rootName: 'r',
      ).files.first;

      expect(file.pinnedDataOwnerAddress, sourceOwner);
    });

    test('a pin of a pin names the owner of the data, not of the pin', () {
      final source = PinTreeSource.collect(
        driveId: sourceDriveId,
        ownerAddress: sourceOwner,
        rootFolderId: sourceRoot,
        rootName: 'r',
        allFolders: [sourceFolder(sourceRoot, null)],
        allFiles: [
          sourceFile('pin', sourceRoot,
              pinnedDataOwner: 'original-owner',
              custom: {
                'pinnedFromDriveId': 'older-drive',
                'pinnedFromEntityId': 'older-file',
              }),
        ],
      );
      final file = planPinTree(
        source: source,
        destination: _destination,
        rootName: 'r',
      ).files.single;

      expect(file.pinnedDataOwnerAddress, 'original-owner');
      // The provenance names what was read, not where it came from before.
      expect(file.customJsonMetadata, {
        pinnedFromDriveIdKey: sourceDriveId,
        pinnedFromEntityIdKey: 'pin',
      });
    });

    test('keeps custom metadata and the data encoding, drops the rest', () {
      final source = PinTreeSource.collect(
        driveId: sourceDriveId,
        ownerAddress: sourceOwner,
        rootFolderId: sourceRoot,
        rootName: 'r',
        allFolders: [
          sourceFolder(sourceRoot, null),
          sourceFolder('f', sourceRoot, custom: {'colour': 'blue'}),
        ],
        allFiles: [
          sourceFile('gz', 'f', custom: {
            'dataContentEncoding': 'gzip',
            'camera': 'X100V',
            'thumbnail': {'variants': []},
            'pinnedDataOwner': 'someone',
            'assignedNames': ['name'],
            'dataKey': 'secret',
          }),
        ],
      );
      final plan = planPinTree(
        source: source,
        destination: _destination,
        rootName: 'r',
      );

      expect(plan.folders[1].customJsonMetadata!['colour'], 'blue');
      final custom = plan.files.single.customJsonMetadata!;
      expect(custom['dataContentEncoding'], 'gzip');
      expect(plan.files.single.dataContentEncoding, 'gzip');
      expect(custom['camera'], 'X100V');
      expect(
          custom.keys,
          isNot(anyOf(
            contains('thumbnail'),
            contains('pinnedDataOwner'),
            contains('assignedNames'),
            contains('dataKey'),
          )));
    });

    test('a private destination drops thumbnails and licences', () {
      final source = PinTreeSource.collect(
        driveId: sourceDriveId,
        ownerAddress: sourceOwner,
        rootFolderId: sourceRoot,
        rootName: 'r',
        allFolders: [sourceFolder(sourceRoot, null)],
        allFiles: [
          sourceFile('f', sourceRoot,
              thumbnail: _thumbnail, licenseTxId: 'license-tx'),
        ],
      );
      final file = planPinTree(
        source: source,
        destination: _privateDestination,
        rootName: 'r',
      ).files.single;

      expect(file.thumbnail, isNull);
      expect(file.licenseTxId, isNull);
      expect(file.pinnedDataOwnerAddress, sourceOwner);
      expect(jsonEncode(file.toJson()), isNot(contains('thumbxxx')));
    });

    test('an unreadable stored thumbnail is left out, not fatal', () {
      final source = PinTreeSource.collect(
        driveId: sourceDriveId,
        ownerAddress: sourceOwner,
        rootFolderId: sourceRoot,
        rootName: 'r',
        allFolders: [sourceFolder(sourceRoot, null)],
        allFiles: [sourceFile('f', sourceRoot, thumbnail: '{"nope": 1}')],
      );

      expect(
        planPinTree(source: source, destination: _destination, rootName: 'r')
            .files
            .single
            .thumbnail,
        isNull,
      );
    });
  });

  test('uniquePinTreeName numbers a name that is taken', () {
    expect(uniquePinTreeName('Photos', {}), 'Photos');
    expect(uniquePinTreeName('Photos', {'Photos'}), 'Photos (2)');
    expect(uniquePinTreeName('Photos', {'Photos', 'Photos (2)'}), 'Photos (3)');
  });
}
