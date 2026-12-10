import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'dart:async';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/upload/models/upload_file.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/upload/domain/repository/upload_repository.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../../test_utils/utils.dart';
import '../../../../utils/io_utils_test.dart';
import '../../../../test_utils/drive_key_stubs.dart';

class MockArDriveUploader extends Mock implements ArDriveUploader {}

class MockDriveDao extends Mock implements DriveDao {}

class MockArDriveAuth extends Mock implements ArDriveAuth {}

class MockLicenseService extends Mock implements LicenseService {}

class MockDrive extends Mock implements Drive {}

class MockFolderEntry extends Mock implements FolderEntry {}

class MockUploadController extends Mock implements UploadController {}

void main() {
  group('UploadRepository', () {
    late UploadRepository uploadRepository;
    late MockArDriveUploader mockArDriveUploader;
    late MockDriveDao mockDriveDao;
    late MockArDriveAuth mockArDriveAuth;
    late MockLicenseService mockLicenseService;

    setUp(() {
      mockArDriveUploader = MockArDriveUploader();
      mockDriveDao = MockDriveDao();
      // Writes go only to an attached drive, with the ring each test stubs.
      when(() =>
          mockDriveDao.attachedDriveKeyRing(any(),
              profileKey: any(named: 'profileKey'))).thenAnswer((i) async => (
            privacy: DrivePrivacyTag.private,
            ring: await mockDriveDao.getDriveKeyRing(
                i.positionalArguments.first as String,
                profileKey: i.namedArguments[#profileKey] as SecretKey?),
          ));
      mockArDriveAuth = MockArDriveAuth();
      mockLicenseService = MockLicenseService();

      uploadRepository = UploadRepository(
        ardriveUploader: mockArDriveUploader,
        driveDao: mockDriveDao,
        auth: mockArDriveAuth,
        licenseService: mockLicenseService,
        ardriveIO: MockArDriveIO(),
      );

      registerFallbackValue(getTestWallet());
      registerFallbackValue(UploadType.d2n);
      registerFallbackValue(SecretKey(List.filled(32, 7)));
    });

    test(
        'on a drive whose password changed, an uploaded folder\'s revision '
        'names the key it was written under', () async {
      const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
      final mockDrive = MockDrive();
      final mockFolderEntry = MockFolderEntry();
      final mockUploadController = MockUploadController();

      when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());
      when(() => mockDrive.privacy).thenReturn('private');
      when(() => mockDrive.id).thenReturn('drive-id');
      when(() => mockFolderEntry.id).thenReturn('folder-id');
      when(() => mockDriveDao.getDriveKeyRing(any(),
              profileKey: any(named: 'profileKey')))
          .thenAnswer((_) async => DriveKeyRing.stored(
                current: DriveKeyVersion(keyId1, List.filled(32, 9)),
                earlier: [
                  DriveKeyVersion(originalDriveKeyId, List.filled(32, 7)),
                ],
              ));
      when(() => mockArDriveUploader.uploadEntities(
            entities: any(named: 'entities'),
            wallet: any(named: 'wallet'),
            driveKey: any(named: 'driveKey'),
            uploadThumbnail: false,
            type: UploadType.d2n,
          )).thenAnswer((_) async => mockUploadController);
      when(() => mockUploadController.onCompleteTask(any()))
          .thenAnswer((_) async => {});
      // ignore: prefer_void_to_null
      when(() => mockDriveDao.transaction<Null>(any())).thenAnswer(
          // ignore: prefer_void_to_null
          (i) => (i.positionalArguments[0] as Future<Null> Function())());
      when(() => mockDriveDao.createFolder(
            driveId: any(named: 'driveId'),
            parentFolderId: any(named: 'parentFolderId'),
            folderName: any(named: 'folderName'),
            folderId: any(named: 'folderId'),
            driveKeyId: any(named: 'driveKeyId'),
          )).thenAnswer((_) async => 'new-folder');
      registerFallbackValue(const FolderRevisionsCompanion());
      when(() => mockDriveDao.insertFolderRevision(any()))
          .thenAnswer((_) async {});

      await uploadRepository.uploadFolders(
        files: const [],
        targetDrive: mockDrive,
        conflictingFiles: const {},
        conflictingFolders: const [],
        targetFolder: mockFolderEntry,
        uploadMethod: UploadMethod.ar,
        foldersByPath: const {},
        uploadThumbnail: false,
      );

      final onComplete =
          verify(() => mockUploadController.onCompleteTask(captureAny()))
              .captured
              .single as void Function(UploadTask);
      final folder = ARFSFolderUploadMetatadata(
        driveId: 'drive-id',
        parentFolderId: 'folder-id',
        name: 'Photos',
        id: 'new-folder',
        isPrivate: true,
      )..setMetadataTxId = 'metadata-tx';
      onComplete(FolderUploadTask(
          folders: const [], content: [folder], type: UploadType.d2n));
      await pumpEventQueue();

      final revision =
          verify(() => mockDriveDao.insertFolderRevision(captureAny()))
              .captured
              .single as FolderRevisionsCompanion;
      expect(revision.driveKeyId.value, keyId1);
    });

    group('uploadFiles', () {
      test('should upload files successfully without names and license',
          () async {
        // Arrange
        final file = MockIOFile(contentType: 'text/plain');
        final metadataArgs = ARFSUploadMetadataArgs.file(
            driveId: 'drive-id',
            parentFolderId: 'folder-id',
            isPrivate: false,
            type: UploadType.d2n);

        final mockDrive = MockDrive();
        final mockFolderEntry = MockFolderEntry();
        final mockUploadController = MockUploadController();

        when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());

        when(() => mockDrive.privacy).thenReturn(DrivePrivacyTag.public);

        when(() => mockDrive.privacy).thenReturn('public');
        when(() => mockDrive.id).thenReturn('drive-id');
        when(() => mockFolderEntry.id).thenReturn('folder-id');
        when(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              driveKey: null,
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).thenAnswer((_) async => mockUploadController);
        when(() => mockUploadController.onCompleteTask(any()))
            .thenAnswer((_) async => {});

        // Act
        final result = await uploadRepository.uploadFiles(
          files: [UploadFile(ioFile: file, parentFolderId: 'folder-id')],
          targetDrive: mockDrive,
          conflictingFiles: {},
          targetFolder: mockFolderEntry,
          uploadMethod: UploadMethod.ar,
          uploadThumbnail: false,
          assignedName: null,
          licenseStateConfigured: null,
        );

        // Assert
        expect(result, equals(mockUploadController));
        verify(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              driveKey: null,
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).called(1);
      });

      test('should upload private files successfully without names and license',
          () async {
        // Arrange
        final file = await IOFile.fromData(Uint8List(0),
            name: 'dummy_file.txt', lastModifiedDate: DateTime.now());
        final metadataArgs = ARFSUploadMetadataArgs.file(
          driveId: 'drive-id',
          parentFolderId: 'folder-id',
          isPrivate: true,
          type: UploadType.d2n,
        );

        final mockDrive = MockDrive();
        final mockFolderEntry = MockFolderEntry();
        final mockUploadController = MockUploadController();

        when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());

        when(() => mockDrive.privacy).thenReturn(DrivePrivacyTag.public);

        /// PRIVATE DRIVE
        when(() => mockDrive.privacy).thenReturn('private');
        when(() => mockDrive.id).thenReturn('drive-id');
        when(() => mockFolderEntry.id).thenReturn('folder-id');
        stubDriveKeys(mockDriveDao,
            driveKey: DriveKey(SecretKey(List.filled(32, 7)), true),
            anyProfile: true);
        when(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              driveKey: SecretKey(List.filled(32, 7)),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).thenAnswer((_) async => mockUploadController);
        when(() => mockUploadController.onCompleteTask(any()))
            .thenAnswer((_) async => {});

        // Act
        final result = await uploadRepository.uploadFiles(
          files: [UploadFile(ioFile: file, parentFolderId: 'folder-id')],
          targetDrive: mockDrive,
          conflictingFiles: {},
          targetFolder: mockFolderEntry,
          uploadMethod: UploadMethod.ar,
          uploadThumbnail: false,
          assignedName: null,
          licenseStateConfigured: null,
        );

        // Assert
        expect(result, equals(mockUploadController));
        verify(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              driveKey: SecretKey(List.filled(32, 7)),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).called(1);
      });

      test(
          'on a drive whose password changed, uploads use the newest key and '
          'name it', () async {
        const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
        final file = await IOFile.fromData(Uint8List(0),
            name: 'dummy_file.txt', lastModifiedDate: DateTime.now());
        final mockDrive = MockDrive();
        final mockFolderEntry = MockFolderEntry();
        final mockUploadController = MockUploadController();

        when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());
        when(() => mockDrive.privacy).thenReturn('private');
        when(() => mockDrive.id).thenReturn('drive-id');
        when(() => mockFolderEntry.id).thenReturn('folder-id');
        when(() => mockDriveDao.getDriveKeyRing(any(),
                profileKey: any(named: 'profileKey')))
            .thenAnswer((_) async => DriveKeyRing.stored(
                  current: DriveKeyVersion(keyId1, List.filled(32, 9)),
                  earlier: [
                    DriveKeyVersion(originalDriveKeyId, List.filled(32, 7)),
                  ],
                ));
        when(() => mockArDriveUploader.uploadFiles(
              files: any(named: 'files'),
              wallet: any(named: 'wallet'),
              driveKey: any(named: 'driveKey'),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).thenAnswer((_) async => mockUploadController);
        when(() => mockUploadController.onCompleteTask(any()))
            .thenAnswer((_) async => {});

        await uploadRepository.uploadFiles(
          files: [UploadFile(ioFile: file, parentFolderId: 'folder-id')],
          targetDrive: mockDrive,
          conflictingFiles: {},
          targetFolder: mockFolderEntry,
          uploadMethod: UploadMethod.ar,
          uploadThumbnail: false,
        );

        final captured = verify(() => mockArDriveUploader.uploadFiles(
              files: captureAny(named: 'files'),
              wallet: any(named: 'wallet'),
              driveKey: captureAny(named: 'driveKey'),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).captured;
        final files = captured[0] as List<(ARFSUploadMetadataArgs, IOFile)>;
        expect(files.single.$1.driveKeyId, keyId1);
        expect(await (captured[1] as SecretKey).extractBytes(),
            List.filled(32, 9));
      });

      test('should upload public files successfully with names and no license',
          () async {
        // Arrange
        final file = MockIOFile(contentType: 'text/plain');
        final metadataArgs = ARFSUploadMetadataArgs.file(
          driveId: 'drive-id',
          parentFolderId: 'folder-id',
          isPrivate: false,
          type: UploadType.d2n,
          assignedName: 'assigned-name',
        );

        final mockDrive = MockDrive();
        final mockFolderEntry = MockFolderEntry();
        final mockUploadController = MockUploadController();

        when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());

        when(() => mockDrive.privacy).thenReturn(DrivePrivacyTag.public);

        /// PUBLIC DRIVE
        when(() => mockDrive.privacy).thenReturn('public');
        when(() => mockDrive.id).thenReturn('drive-id');
        when(() => mockFolderEntry.id).thenReturn('folder-id');
        when(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).thenAnswer((_) async => mockUploadController);
        when(() => mockUploadController.onCompleteTask(any()))
            .thenAnswer((_) async => {});

        // Act
        final result = await uploadRepository.uploadFiles(
          files: [UploadFile(ioFile: file, parentFolderId: 'folder-id')],
          targetDrive: mockDrive,
          conflictingFiles: {},
          targetFolder: mockFolderEntry,
          uploadMethod: UploadMethod.ar,
          uploadThumbnail: false,
          assignedName: 'assigned-name',
          licenseStateConfigured: null,
        );

        // Assert
        expect(result, equals(mockUploadController));
        verify(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).called(1);
      });

      test('should upload private files successfully with names and no license',
          () async {
        // Arrange
        final file = MockIOFile(contentType: 'text/plain');
        final metadataArgs = ARFSUploadMetadataArgs.file(
          driveId: 'drive-id',
          parentFolderId: 'folder-id',
          isPrivate: true,
          type: UploadType.d2n,
          assignedName: 'assigned-name',
        );

        final mockDrive = MockDrive();
        final mockFolderEntry = MockFolderEntry();
        final mockUploadController = MockUploadController();

        when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());

        when(() => mockDrive.privacy).thenReturn(DrivePrivacyTag.public);

        /// PRIVATE DRIVE
        when(() => mockDrive.privacy).thenReturn('private');
        when(() => mockDrive.id).thenReturn('drive-id');
        when(() => mockFolderEntry.id).thenReturn('folder-id');
        stubDriveKeys(mockDriveDao,
            driveKey: DriveKey(SecretKey(List.filled(32, 7)), true),
            anyProfile: true);
        when(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              uploadThumbnail: false,
              driveKey: SecretKey(List.filled(32, 7)),
              type: UploadType.d2n,
            )).thenAnswer((_) async => mockUploadController);
        when(() => mockUploadController.onCompleteTask(any()))
            .thenAnswer((_) async => {});

        // Act
        final result = await uploadRepository.uploadFiles(
          files: [UploadFile(ioFile: file, parentFolderId: 'folder-id')],
          targetDrive: mockDrive,
          conflictingFiles: {},
          targetFolder: mockFolderEntry,
          uploadMethod: UploadMethod.ar,
          uploadThumbnail: false,
          assignedName: 'assigned-name',
          licenseStateConfigured: null,
        );

        // Assert
        expect(result, equals(mockUploadController));
        verify(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              driveKey: SecretKey(List.filled(32, 7)),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).called(1);
      });

      test('should upload public files successfully with names and license',
          () async {
        final licenseState = LicenseState(
          meta: const LicenseMeta(
            licenseType: LicenseType.udl,
            licenseDefinitionTxId: 'license-definition-tx-id',
            name: 'license-name',
            shortName: 'license-short-name',
          ),
          params: UdlLicenseParams(
            commercialUse: UdlCommercialUse.allowed,
            derivations: UdlDerivation.unspecified,
            licenseFeeCurrency: UdlCurrency.ar,
            licenseFeeAmount: 100,
          ),
        );

        // Arrange
        final file = MockIOFile(contentType: 'text/plain');
        final metadataArgs = ARFSUploadMetadataArgs(
          driveId: 'drive-id',
          parentFolderId: 'folder-id',
          isPrivate: false,
          type: UploadType.d2n,
          assignedName: 'assigned-name',
          licenseAdditionalTags: licenseState.params?.toAdditionalTags(),
          licenseDefinitionTxId: 'license-definition-tx-id',
        );

        final mockDrive = MockDrive();
        final mockFolderEntry = MockFolderEntry();
        final mockUploadController = MockUploadController();

        when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());

        when(() => mockDrive.privacy).thenReturn(DrivePrivacyTag.public);

        /// PUBLIC DRIVE
        when(() => mockDrive.privacy).thenReturn('public');
        when(() => mockDrive.id).thenReturn('drive-id');
        when(() => mockFolderEntry.id).thenReturn('folder-id');
        when(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).thenAnswer((_) async => mockUploadController);
        when(() => mockUploadController.onCompleteTask(any()))
            .thenAnswer((_) async => {});

        // Act
        final result = await uploadRepository.uploadFiles(
          files: [UploadFile(ioFile: file, parentFolderId: 'folder-id')],
          targetDrive: mockDrive,
          conflictingFiles: {},
          targetFolder: mockFolderEntry,
          uploadMethod: UploadMethod.ar,
          uploadThumbnail: false,
          assignedName: 'assigned-name',
          licenseStateConfigured: licenseState,
        );

        // Assert
        expect(result, equals(mockUploadController));
        // here we ensure that the license tags are added to the metadata args
        verify(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).called(1);
      });

      test('should upload private files successfully with names and license',
          () async {
        final licenseState = LicenseState(
          meta: const LicenseMeta(
            licenseType: LicenseType.udl,
            licenseDefinitionTxId: 'license-definition-tx-id',
            name: 'license-name',
            shortName: 'license-short-name',
          ),
          params: UdlLicenseParams(
            commercialUse: UdlCommercialUse.allowed,
            derivations: UdlDerivation.unspecified,
            licenseFeeCurrency: UdlCurrency.ar,
            licenseFeeAmount: 100,
          ),
        );

        // Arrange
        final file = MockIOFile(contentType: 'text/plain');
        final metadataArgs = ARFSUploadMetadataArgs(
          driveId: 'drive-id',
          parentFolderId: 'folder-id',
          isPrivate: true,
          type: UploadType.d2n,
          assignedName: 'assigned-name',
          licenseAdditionalTags: licenseState.params?.toAdditionalTags(),
          licenseDefinitionTxId: 'license-definition-tx-id',
        );

        final mockDrive = MockDrive();
        final mockFolderEntry = MockFolderEntry();
        final mockUploadController = MockUploadController();

        when(() => mockArDriveAuth.currentUser).thenReturn(getTestUser());

        when(() => mockDrive.privacy).thenReturn(DrivePrivacyTag.public);

        /// PUBLIC DRIVE
        when(() => mockDrive.privacy).thenReturn('private');
        when(() => mockDrive.id).thenReturn('drive-id');
        when(() => mockFolderEntry.id).thenReturn('folder-id');
        stubDriveKeys(mockDriveDao,
            driveKey: DriveKey(SecretKey(List.filled(32, 7)), true),
            anyProfile: true);
        when(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              uploadThumbnail: false,
              type: UploadType.d2n,
              driveKey: SecretKey(List.filled(32, 7)),
            )).thenAnswer((_) async => mockUploadController);
        when(() => mockUploadController.onCompleteTask(any()))
            .thenAnswer((_) async => {});

        // Act
        final result = await uploadRepository.uploadFiles(
          files: [UploadFile(ioFile: file, parentFolderId: 'folder-id')],
          targetDrive: mockDrive,
          conflictingFiles: {},
          targetFolder: mockFolderEntry,
          uploadMethod: UploadMethod.ar,
          uploadThumbnail: false,
          assignedName: 'assigned-name',
          licenseStateConfigured: licenseState,
        );

        // Assert
        expect(result, equals(mockUploadController));
        // here we ensure that the license tags are added to the metadata args
        verify(() => mockArDriveUploader.uploadFiles(
              files: [(metadataArgs, file)],
              wallet: any(named: 'wallet'),
              driveKey: SecretKey(List.filled(32, 7)),
              uploadThumbnail: false,
              type: UploadType.d2n,
            )).called(1);
      });
    });
  });
}

class MockIOFile extends IOFile with EquatableMixin {
  MockIOFile({required super.contentType});

  @override
  DateTime get lastModifiedDate => DateTime(2010, 1, 1);

  @override
  FutureOr<int> get length => 1;

  @override
  String get name => 'dummy_file.txt';
  @override
  Stream<Uint8List> openReadStream([int start = 0, int? end]) async* {
    yield Uint8List(0);
  }

  @override
  String get path => 'path';

  @override
  Future<Uint8List> readAsBytes() async => Uint8List(0);

  @override
  Future<String> readAsString() async => 'dummy_file.txt';

  @override
  List<Object?> get props => [
        name,
        lastModifiedDate,
        contentType,
      ];
}
