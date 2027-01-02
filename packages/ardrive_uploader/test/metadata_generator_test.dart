import 'dart:async';
import 'dart:typed_data';

import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arfs/arfs.dart';
import 'package:arweave/arweave.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class MockAppInfoServices extends Mock implements AppInfoServices {}

class MockARFSTagsGenerator extends Mock implements ARFSTagsGenerator {}

void main() {
  late MockAppInfoServices mockAppInfoServices;
  late MockARFSTagsGenerator mockARFSTagsGenerator;
  late ARFSTagsGenerator tagsGenerator;
  late ARFSUploadMetadataGenerator metadataGenerator;
  late AppInfo appInfo; // Assuming AppInfo is a class you have defined

  setUpAll(() {
    registerFallbackValue(ARFSTagsArgs(
      isPrivate: false,
      contentType: 'text/plain',
      entity: EntityType.file,
      entityId: 'entity123',
      driveId: 'driveId',
      parentFolderId: 'parentFolderId',
    ));
  });

  setUp(() {
    mockAppInfoServices = MockAppInfoServices();
    tagsGenerator = ARFSTagsGenerator(appInfoServices: mockAppInfoServices);
    mockARFSTagsGenerator = MockARFSTagsGenerator();
    metadataGenerator = ARFSUploadMetadataGenerator(
      tagsGenerator: mockARFSTagsGenerator,
    );

    // Mock AppInfo
    appInfo = AppInfo(
      version: '2.22.0',
      platform: 'FlutterTest',
      arfsVersion: '0.15',
      appName: 'ardrive',
    );

    // Mocking the appInfoServices response
    when(() => mockAppInfoServices.appInfo).thenReturn(appInfo);
    when(() => mockAppInfoServices.loadAppInfo()).thenAnswer((_) async {});
    when(() => mockARFSTagsGenerator.loadAppInfo()).thenAnswer((_) async {});
  });

  group('ARFSUploadMetadataGenerator', () {
    group('generateMetadata for IOFile', () {
      test('throws if entity type is null', () {
        expect(
            () => metadataGenerator.generateMetadata(DumbIOFile(),
                arguments: ARFSUploadMetadataArgs(
                  isPrivate: false,
                  type: UploadType.d2n,
                  entityId: null,
                )),
            throwsA(isA<ArgumentError>()));
      });

      test('throws if drive id is null', () {
        expect(
            () => metadataGenerator.generateMetadata(DumbIOFile(),
                arguments: ARFSUploadMetadataArgs(
                  isPrivate: false,
                  type: UploadType.d2n,
                  entityId: 'entity123',
                  driveId: null,
                )),
            throwsA(isA<ArgumentError>()));
      });

      test('throws if parentFolderId is null', () {
        expect(
            () => metadataGenerator.generateMetadata(DumbIOFile(),
                arguments: ARFSUploadMetadataArgs(
                  isPrivate: false,
                  type: UploadType.d2n,
                  entityId: 'entity123',
                  driveId: 'driveId',
                  parentFolderId: null,
                )),
            throwsA(isA<ArgumentError>()));
      });
      test('generates metadata for standard public file input for D2N',
          () async {
        final argsForD2NWithUTags = ARFSTagsArgs(
          isPrivate: false,
          contentType: 'text/plain',
          entity: EntityType.file,
          entityId: 'entity123',
          driveId: 'driveId',
          parentFolderId: 'parentFolderId',
        );

        when(() => mockARFSTagsGenerator.generateTags(argsForD2NWithUTags))
            .thenReturn({
          'data-item': [
            Tag('data-item-tag-name', 'data-item-tag-value'),
          ],
          'bundle-data-item': [
            Tag('bundle-data-item-tag-name', 'bundle-data-item-tag-value'),
          ],
          'entity': [
            Tag('entity-tag-name', 'entity-tag-value'),
          ],
        });

        final metadata = await metadataGenerator.generateMetadata(
          DumbIOFile(),
          arguments: ARFSUploadMetadataArgs(
            isPrivate: false,
            type: UploadType.d2n,
            entityId: 'entity123',
            driveId: 'driveId',
            parentFolderId: 'parentFolderId',
          ),
        );

        expect(metadata, isA<ARFSFileUploadMetadata>());

        metadata as ARFSFileUploadMetadata;

        /// validate tags
        expect(metadata.getDataTags(), [
          Tag('data-item-tag-name', 'data-item-tag-value'),
        ]);
        expect(metadata.getEntityMetadataTags(), [
          Tag('entity-tag-name', 'entity-tag-value'),
        ]);

        /// validate metadata
        expect(metadata.name, 'name');
        expect(metadata.id, isNotNull);
        expect(metadata.isPrivate, false);

        /// validate metadataTxId
        metadata.setMetadataTxId = 'metadataTxId';

        expect(metadata.metadataTxId, 'metadataTxId');

        /// We are verifying if the $U tags are being passed when using the
        /// ARFSTagsGenerator uploading to D2N
        verify(() => mockARFSTagsGenerator.generateTags(argsForD2NWithUTags));
      });

      test('generates metadata for standard private file input for D2N',
          () async {
        final argsForD2NWithUTagsPrivate = ARFSTagsArgs(
          isPrivate: true,
          contentType: 'application/octet-stream',
          entity: EntityType.file,
          entityId: 'entity123',
          driveId: 'driveId',
          parentFolderId: 'parentFolderId',
        );

        when(() => mockARFSTagsGenerator.generateTags(any())).thenReturn({
          'data-item': [
            Tag('data-item-tag-name', 'data-item-tag-value'),
          ],
          'bundle-data-item': [
            Tag('bundle-data-item-tag-name', 'bundle-data-item-tag-value'),
          ],
          'entity': [
            Tag('entity-tag-name', 'entity-tag-value'),
          ],
        });

        final metadata = await metadataGenerator.generateMetadata(
          DumbIOFile(),
          arguments: ARFSUploadMetadataArgs(
            isPrivate: true, // private file
            type: UploadType.d2n,
            entityId: 'entity123',
            driveId: 'driveId',
            parentFolderId: 'parentFolderId',
          ),
        );

        expect(metadata, isA<ARFSFileUploadMetadata>());

        metadata as ARFSFileUploadMetadata;

        /// validate tags
        expect(metadata.getDataTags(), [
          Tag('data-item-tag-name', 'data-item-tag-value'),
        ]);
        expect(metadata.getEntityMetadataTags(), [
          Tag('entity-tag-name', 'entity-tag-value'),
        ]);

        /// validate metadata
        expect(metadata.name, 'name');
        expect(metadata.id, isNotNull);
        expect(metadata.isPrivate, true);

        /// validate metadataTxId
        metadata.setMetadataTxId = 'metadataTxId';

        expect(metadata.metadataTxId, 'metadataTxId');

        /// We are verifying if the $U tags are being passed when using the
        /// ARFSTagsGenerator uploading to D2N
        verify(() =>
            mockARFSTagsGenerator.generateTags(argsForD2NWithUTagsPrivate));
      });

      test('generates metadata for standard public file input for Turbo',
          () async {
        final argsForTurboPublic = ARFSTagsArgs(
          isPrivate: false,
          contentType: 'text/plain',
          entity: EntityType.file,
          entityId: 'entity123',
          driveId: 'driveId',
          parentFolderId: 'parentFolderId',
        );

        when(() => mockARFSTagsGenerator.generateTags(any())).thenReturn({
          'data-item': [
            Tag('data-item-tag-name', 'data-item-tag-value'),
          ],
          'bundle-data-item': [
            Tag('bundle-data-item-tag-name', 'bundle-data-item-tag-value'),
          ],
          'entity': [
            Tag('entity-tag-name', 'entity-tag-value'),
          ],
        });

        final metadata = await metadataGenerator.generateMetadata(
          DumbIOFile(),
          arguments: ARFSUploadMetadataArgs(
            isPrivate: false,
            type: UploadType.turbo,
            entityId: 'entity123',
            driveId: 'driveId',
            parentFolderId: 'parentFolderId',
          ),
        );

        expect(metadata, isA<ARFSFileUploadMetadata>());

        metadata as ARFSFileUploadMetadata;

        /// validate tags
        expect(metadata.getDataTags(), [
          Tag('data-item-tag-name', 'data-item-tag-value'),
        ]);
        expect(metadata.getEntityMetadataTags(), [
          Tag('entity-tag-name', 'entity-tag-value'),
        ]);

        /// validate metadata
        expect(metadata.name, 'name');
        expect(metadata.id, isNotNull);
        expect(metadata.isPrivate, false);

        /// validate metadataTxId
        metadata.setMetadataTxId = 'metadataTxId';

        expect(metadata.metadataTxId, 'metadataTxId');

        verify(() => mockARFSTagsGenerator.generateTags(argsForTurboPublic));
      });
      test('generates metadata for standard private file input for Turbo',
          () async {
        final argsForTurboPrivate = ARFSTagsArgs(
          isPrivate: true,
          contentType: 'application/octet-stream',
          entity: EntityType.file,
          entityId: 'entity123',
          driveId: 'driveId',
          parentFolderId: 'parentFolderId',
        );

        when(() => mockARFSTagsGenerator.generateTags(any())).thenReturn({
          'data-item': [
            Tag('data-item-tag-name', 'data-item-tag-value'),
          ],
          'bundle-data-item': [
            Tag('bundle-data-item-tag-name', 'bundle-data-item-tag-value'),
          ],
          'entity': [
            Tag('entity-tag-name', 'entity-tag-value'),
          ],
        });

        final metadata = await metadataGenerator.generateMetadata(
          DumbIOFile(),
          arguments: ARFSUploadMetadataArgs(
            isPrivate: true, // private file
            type: UploadType.turbo,
            entityId: 'entity123',
            driveId: 'driveId',
            parentFolderId: 'parentFolderId',
          ),
        );

        expect(metadata, isA<ARFSFileUploadMetadata>());

        metadata as ARFSFileUploadMetadata;

        /// validate tags
        expect(metadata.getDataTags(), [
          Tag('data-item-tag-name', 'data-item-tag-value'),
        ]);
        expect(metadata.getEntityMetadataTags(), [
          Tag('entity-tag-name', 'entity-tag-value'),
        ]);

        /// validate metadata
        expect(metadata.name, 'name');
        expect(metadata.id, isNotNull);
        expect(metadata.isPrivate, true);

        /// validate metadataTxId
        metadata.setMetadataTxId = 'metadataTxId';

        expect(metadata.metadataTxId, 'metadataTxId');

        verify(() => mockARFSTagsGenerator.generateTags(argsForTurboPrivate));
      });
    });
  });

  // The start does not wait for the version, and a failed read there used to
  // leave every upload throwing a StateError until a reload. The generator
  // loads it first.
  test('metadata is generated when the start could not read the version',
      () async {
    final generator = ARFSUploadMetadataGenerator(
      tagsGenerator: ARFSTagsGenerator(appInfoServices: _NotYetLoadedAppInfo()),
    );

    final metadata = await generator.generateMetadata(
      DumbIOFile(),
      arguments: ARFSUploadMetadataArgs(
        isPrivate: false,
        type: UploadType.turbo,
        entityId: 'entity123',
        driveId: 'driveId',
        parentFolderId: 'parentFolderId',
      ),
    );

    expect(
      metadata.getEntityMetadataTags(),
      contains(isA<Tag>()
          .having((t) => t.name, 'name', EntityTag.appVersion)
          .having((t) => t.value, 'value', '2.90.0')),
    );
  });

  group('Drive-Key-Id (docs/ArweaveFS.md, "Drive key versions")', () {
    const keyId = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';

    List<String?> keyIdTags(List<Tag> tags) => [
          for (final tag in tags)
            if (tag.name == EntityTag.driveKeyId) tag.value
        ];

    Future<ARFSUploadMetadata> generate(
      IOEntity entity, {
      required bool isPrivate,
      String? driveKeyId,
    }) =>
        ARFSUploadMetadataGenerator(tagsGenerator: tagsGenerator)
            .generateMetadata(
          entity,
          arguments: ARFSUploadMetadataArgs(
            isPrivate: isPrivate,
            type: UploadType.turbo,
            driveId: 'driveId',
            parentFolderId: 'parentFolderId',
            driveKeyId: driveKeyId,
          ),
        );

    test('a private file under a newer key names it on its metadata and data',
        () async {
      final metadata =
          await generate(DumbIOFile(), isPrivate: true, driveKeyId: keyId)
              as ARFSFileUploadMetadata;

      expect(keyIdTags(metadata.getEntityMetadataTags()), [keyId]);
      expect(keyIdTags(metadata.getDataTags()), [keyId]);
    });

    test('a private folder under a newer key names it', () async {
      final metadata = await generate(
        _Folder(),
        isPrivate: true,
        driveKeyId: keyId,
      );

      expect(keyIdTags(metadata.getEntityMetadataTags()), [keyId]);
    });

    test('the original key, or a public drive, writes no tag', () async {
      for (final (isPrivate, driveKeyId) in [(true, null), (false, keyId)]) {
        final metadata = await generate(DumbIOFile(),
            isPrivate: isPrivate,
            driveKeyId: driveKeyId) as ARFSFileUploadMetadata;

        expect(keyIdTags(metadata.getEntityMetadataTags()), isEmpty);
        expect(keyIdTags(metadata.getDataTags()), isEmpty);
      }
    });
  });

  group('ARFSTagsGenerator', () {
    test('Throws if driveId is null when creating a file', () {
      // Define standard ARFSTagsArgs
      var args = ARFSTagsArgs(
        driveId: null,
        entityId: 'entity123',
        contentType: 'text/plain',
        entity: EntityType.file,
        isPrivate: false,
      );

      // Call generateTags
      expect(() => tagsGenerator.generateTags(args),
          throwsA(isA<ArgumentError>()));
    });

    test('Throws if parentFolderId is null when creating a file', () {
      // Define standard ARFSTagsArgs
      var args = ARFSTagsArgs(
        driveId: 'driveId',
        parentFolderId: null,
        entityId: 'entity123',
        contentType: 'text/plain',
        entity: EntityType.file,
        isPrivate: false,
      );

      // Call generateTags
      expect(() => tagsGenerator.generateTags(args),
          throwsA(isA<ArgumentError>()));
    });

    test('Throws if entityId is null when creating a file', () {
      // Define standard ARFSTagsArgs
      var args = ARFSTagsArgs(
        driveId: 'driveId',
        parentFolderId: 'parentFolderId',
        entityId: null,
        contentType: 'text/plain',
        entity: EntityType.file,
        isPrivate: false,
      );

      // Call generateTags
      expect(() => tagsGenerator.generateTags(args),
          throwsA(isA<ArgumentError>()));
    });

    test('Throws if entityId is null when creating a folder', () {
      // Define standard ARFSTagsArgs
      var args = ARFSTagsArgs(
        driveId: 'driveId',
        parentFolderId: 'parentFolderId',
        entityId: null,
        contentType: 'text/plain',
        entity: EntityType.folder,
        isPrivate: false,
      );

      // Call generateTags
      expect(() => tagsGenerator.generateTags(args),
          throwsA(isA<ArgumentError>()));
    });

    test('Throws if driveId is null when creating a folder', () {
      // Define standard ARFSTagsArgs
      var args = ARFSTagsArgs(
        driveId: null,
        entityId: 'entity123',
        contentType: 'text/plain',
        entity: EntityType.folder,
        isPrivate: false,
      );

      // Call generateTags
      expect(() => tagsGenerator.generateTags(args),
          throwsA(isA<ArgumentError>()));
    });

    test('Throws if driveId is null when creating a drive', () {
      // Define standard ARFSTagsArgs
      var args = ARFSTagsArgs(
        driveId: null,
        entityId: 'entity123',
        contentType: 'text/plain',
        entity: EntityType.drive,
        isPrivate: false,
      );

      // Call generateTags
      expect(() => tagsGenerator.generateTags(args),
          throwsA(isA<ArgumentError>()));
    });

    group('generating tags for files', () {
      test('Generates tags for standard public file input', () {
        // Define standard ARFSTagsArgs
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'text/plain',
          entity: EntityType.file,
          isPrivate: false,
          parentFolderId: 'parentFolder123',
        );

        final result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');
        expect(
            entityDataItemTagsMap[EntityTag.contentType], 'application/json');
        expect(entityDataItemTagsMap[EntityTag.fileId], 'entity123');
        expect(
            entityDataItemTagsMap[EntityTag.parentFolderId], 'parentFolder123');
        expect(entityDataItemTagsMap[EntityTag.entityType], EntityTypeTag.file);
        _validateAppTags(entityDataItemTagsMap, appInfo);
      });

      test('Generates tags for standard private file input', () {
        // Define standard ARFSTagsArgs
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'text/plain',
          entity: EntityType.file,
          isPrivate: true, // private file
          parentFolderId: 'parentFolder123',
        );

        var result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');

        /// For private files the content type is application/octet-stream
        expect(entityDataItemTagsMap[EntityTag.contentType],
            'application/octet-stream');
        expect(entityDataItemTagsMap[EntityTag.fileId], 'entity123');
        expect(
            entityDataItemTagsMap[EntityTag.parentFolderId], 'parentFolder123');
        expect(entityDataItemTagsMap[EntityTag.entityType], EntityTypeTag.file);

        _validateAppTags(entityDataItemTagsMap, appInfo);
      });
    });

    group('generating tags for folders', () {
      test('Generates tags for standard a public folder input', () {
        // Define standard ARFSTagsArgs
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'application/json',
          entity: EntityType.folder,
          isPrivate: false,
          parentFolderId: 'parentFolder123',
        );

        var result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');
        expect(
            entityDataItemTagsMap[EntityTag.contentType], 'application/json');
        // folder id
        expect(entityDataItemTagsMap[EntityTag.folderId], 'entity123');
        expect(
            entityDataItemTagsMap[EntityTag.parentFolderId], 'parentFolder123');
        expect(
            entityDataItemTagsMap[EntityTag.entityType], EntityTypeTag.folder);
        _validateAppTags(entityDataItemTagsMap, appInfo);
      });

      test('Generates tags for standard a private folder input', () {
        // Define standard ARFSTagsArgs
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'application/json',
          entity: EntityType.folder,
          isPrivate: true,
          parentFolderId: 'parentFolder123',
        );

        var result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');
        expect(entityDataItemTagsMap[EntityTag.contentType],
            'application/octet-stream');
        // folder id
        expect(entityDataItemTagsMap[EntityTag.folderId], 'entity123');
        expect(
            entityDataItemTagsMap[EntityTag.parentFolderId], 'parentFolder123');
        expect(
            entityDataItemTagsMap[EntityTag.entityType], EntityTypeTag.folder);
        _validateAppTags(entityDataItemTagsMap, appInfo);
      });

      test(
          'Generates tags for standard a public folder input with no parent folder',
          () {
        // Define standard ARFSTagsArgs
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'application/json',
          entity: EntityType.folder,
          isPrivate: false,
          parentFolderId: null,
        );

        var result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.parentFolderId], isNull);
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');
        expect(
            entityDataItemTagsMap[EntityTag.contentType], 'application/json');
        expect(entityDataItemTagsMap[EntityTag.folderId], 'entity123');
        expect(
            entityDataItemTagsMap[EntityTag.entityType], EntityTypeTag.folder);
      });
      test(
          'Generates tags for standard a private folder input with no parent folder',
          () {
        // Define standard ARFSTagsArgs
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'application/json',
          entity: EntityType.folder,
          isPrivate: true,
          parentFolderId: null,
        );

        var result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.parentFolderId], isNull);
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');
        expect(entityDataItemTagsMap[EntityTag.contentType],
            'application/octet-stream');
        expect(entityDataItemTagsMap[EntityTag.folderId], 'entity123');
        expect(
            entityDataItemTagsMap[EntityTag.entityType], EntityTypeTag.folder);
      });
    });

    group('generating for drives', () {
      test('generate a public drive', () {
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'application/json',
          entity: EntityType.drive,
          isPrivate: false,
        );

        var result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');
        expect(
            entityDataItemTagsMap[EntityTag.contentType], 'application/json');
        expect(entityDataItemTagsMap[EntityTag.drivePrivacy], 'public');
      });

      test('generate a private drive', () {
        var args = ARFSTagsArgs(
          driveId: 'drive123',
          entityId: 'entity123',
          contentType: 'application/json',
          entity: EntityType.drive,
          isPrivate: true,
        );

        var result = tagsGenerator.generateTags(args);

        final entityTags = result['entity'];

        final entityDataItemTagsMap = <String, dynamic>{};

        for (var tag in entityTags!) {
          entityDataItemTagsMap[tag.name] = tag.value;
        }

        // Assert
        expect(entityDataItemTagsMap[EntityTag.driveId], 'drive123');
        expect(entityDataItemTagsMap[EntityTag.contentType],
            'application/octet-stream');
        expect(entityDataItemTagsMap[EntityTag.drivePrivacy], 'private');
      });
    });
  });
}

void _validateAppTags(
    Map<String, dynamic> entityDataItemTagsMap, AppInfo appInfo) {
  expect(entityDataItemTagsMap[EntityTag.appVersion], appInfo.version);
  expect(entityDataItemTagsMap[EntityTag.appName], appInfo.appName);
  expect(entityDataItemTagsMap[EntityTag.appPlatform], appInfo.platform);
}

class DumbIOFile implements IOFile {
  @override
  String get contentType => 'text/plain';

  @override
  DateTime get lastModifiedDate => DateTime.now();

  @override
  FutureOr<int> get length => 128;

  @override
  String get name => 'name';

  @override
  Stream<Uint8List> openReadStream([int start = 0, int? end]) {
    // TODO: implement openReadStream
    throw UnimplementedError();
  }

  @override
  String get path => 'path';

  @override
  Future<Uint8List> readAsBytes() {
    return Future.value(Uint8List(128));
  }

  @override
  Future<String> readAsString() {
    return Future.value('readAsString');
  }
}

/// [AppInfoServices] as it is after the start failed to read version.json:
/// nothing loaded, and the next load works.
class _NotYetLoadedAppInfo extends Fake implements AppInfoServices {
  AppInfo? _info;

  @override
  AppInfo get appInfo =>
      _info ?? (throw StateError('AppInfoServices has not been initialized'));

  @override
  Future<void> loadAppInfo() async {
    _info = AppInfo(
      version: '2.90.0',
      appName: 'ArDrive-App',
      platform: 'Web',
      arfsVersion: '0.15',
    );
  }

  @override
  Future<AppInfo> getAppInfo() async {
    await loadAppInfo();
    return appInfo;
  }
}

class _Folder extends IOFolder {
  @override
  final String name = 'folder';

  @override
  final String path = '';

  @override
  final DateTime lastModifiedDate = DateTime(2026);

  @override
  Future<List<IOEntity>> listContent() => throw UnimplementedError();

  @override
  Future<List<IOFile>> listFiles() => throw UnimplementedError();

  @override
  Future<List<IOFolder>> listSubfolders() => throw UnimplementedError();

  @override
  List<Object?> get props => [name];
}
