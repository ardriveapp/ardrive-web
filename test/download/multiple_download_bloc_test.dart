import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/blocs/file_download/file_download_cubit.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart';
import 'package:ardrive/core/arfs/repository/arfs_repository.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/download_service.dart';
import 'package:ardrive/download/download_utils.dart';
import 'package:ardrive/download/multiple_download_bloc.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive_http/ardrive_http.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
// ignore: depend_on_referenced_packages
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/mocks.dart';
import '../test_utils/drive_key_stubs.dart';

void main() async {
  TestWidgetsFlutterBinding.ensureInitialized();

  DriveDao mockDriveDao = MockDriveDao();
  ArweaveService mockArweaveService = MockArweaveService();
  late ArDriveCrypto mockCrypto;
  DownloadService mockDownloadService = MockDownloadService();
  ARFSRepository mockARFSRepository = MockARFSRepository();
  ARFSRepository mockARFSRepositoryPrivate = MockARFSRepository();

  final testFile = createMockFileDataTableItem(size: const MiB(1).size);

  MockARFSDrive mockDrivePrivate =
      createMockDrive(drivePrivacy: DrivePrivacy.private);

  MockARFSDrive mockDrivePublic =
      createMockDrive(drivePrivacy: DrivePrivacy.public);

  MockTransactionCommonMixin decryptionFailureTransaction =
      MockTransactionCommonMixin();

  MultipleDownloadBloc createMultipleDownloadBloc(
      {downloadService,
      arfsRepository,
      arweave,
      crypto,
      driveDao,
      cipherKey,
      deviceInfo}) {
    return MultipleDownloadBloc(
        downloadService: downloadService ?? mockDownloadService,
        arfsRepository: arfsRepository ?? mockARFSRepository,
        arweave: arweave ?? mockArweaveService,
        crypto: crypto ?? mockCrypto,
        driveDao: driveDao ?? mockDriveDao,
        fileKeys: FileKeys(driveDao: driveDao ?? mockDriveDao),
        cipherKey: cipherKey ?? SecretKey([]),
        deviceInfo: deviceInfo);
  }

  setUpAll(() {
    registerFallbackValue(SecretKey([]));
    registerFallbackValue(MockTransactionCommonMixin());
    registerFallbackValue(Uint8List(100));
    registerFallbackValue(mockDrivePrivate);
    registerFallbackValue(mockDrivePublic);
    registerFallbackValue(testFile);
  });

  setUp(() {
    /// Using a private drive
    when(() => mockARFSRepository.getDriveById(any()))
        .thenAnswer((_) async => mockDrivePublic);
    when(() => mockARFSRepositoryPrivate.getDriveById(any()))
        .thenAnswer((_) async => mockDrivePrivate);
    stubDriveKeys(mockDriveDao,
        driveKey: DriveKey(SecretKey(List.filled(32, 0)), true),
        anyProfile: true);
    when(() => mockDriveDao.getFileKey(any(), any()))
        .thenAnswer((_) async => SecretKey([]));
    when(() => mockDownloadService.download(any(), any()))
        .thenAnswer((_) async => Uint8List(0));
    when(() => mockArweaveService.getTransactionDetails(any()))
        .thenAnswer((invocation) async => MockTransactionCommonMixin());
    when(() => mockArweaveService.getTransactionDetails('decryptionFailure'))
        .thenAnswer((invocation) async => decryptionFailureTransaction);
    when(() => mockArweaveService.getTransactionDetails(''))
        .thenAnswer((invocation) async => null);
  });

  void performTestsForDrive(String groupLabel, ARFSRepository arfsRepository) {
    late MultipleDownloadBloc multipleDownloadBloc;
    group('[$groupLabel] -', () {
      setUp(() {
        mockCrypto = MockArDriveCrypto();
        when(() => mockCrypto.decryptDataFromTransaction(any(), any(), any()))
            .thenAnswer((_) async => Uint8List(0));
        when(() => mockCrypto.decryptDataFromTransaction(
            decryptionFailureTransaction, any(), any())).thenThrow(Exception());
        multipleDownloadBloc = createMultipleDownloadBloc(
          arfsRepository: arfsRepository,
        );
      });

      group('Test file limits', () {
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should succeed with files below limits',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([testFile])),
          expect: () => [
            isA<MultipleDownloadInProgress>().having(
              (s) => s.files.length,
              'files.length',
              1,
            ),
            isA<MultipleDownloadFinishedWithSuccess>()
                .having((s) => s.skippedFiles.length, 'skippedFiles.length', 0),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit failure when files above limits (Android)',
          build: createMultipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            createMockFileDataTableItem(size: const MiB(2001).size),
          ])),
          expect: () => [
            isA<MultipleDownloadFailure>().having(
              (s) => s.reason,
              'reason',
              FileDownloadFailureReason.fileAboveLimit,
            ),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit failure when files above limits (Chrome)',
          build: () {
            final MockDeviceInfoPlugin deviceInfo = MockDeviceInfoPlugin();

            when(() => deviceInfo.deviceInfo).thenAnswer((invokation) async =>
                WebBrowserInfo.fromMap({'userAgent': 'Chrome'}));

            return createMultipleDownloadBloc(deviceInfo: deviceInfo);
          },
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Web);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            createMockFileDataTableItem(size: const MiB(501).size),
          ])),
          expect: () => [
            isA<MultipleDownloadFailure>().having(
              (s) => s.reason,
              'reason',
              FileDownloadFailureReason.fileAboveLimit,
            ),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit failure when files above limits (Firefox)',
          build: () {
            final MockDeviceInfoPlugin deviceInfo = MockDeviceInfoPlugin();

            when(() => deviceInfo.deviceInfo).thenAnswer((invocation) async =>
                WebBrowserInfo.fromMap({'userAgent': 'Firefox'}));

            return createMultipleDownloadBloc(deviceInfo: deviceInfo);
          },
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Web);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            createMockFileDataTableItem(size: const GiB(2).size),
          ])),
          expect: () => [
            isA<MultipleDownloadFailure>().having(
              (s) => s.reason,
              'reason',
              FileDownloadFailureReason.fileAboveLimit,
            ),
          ],
        );
      });
      group('Test successful download path', () {
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit one MultipleDownloadInProgress event per file',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) =>
              bloc.add(StartDownload([testFile, testFile, testFile])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 2),
            isA<MultipleDownloadFinishedWithSuccess>()
                .having((s) => s.skippedFiles.length, 'skippedFiles.length', 0),
          ],
        );
      });

      group('Test the step before a publication downloads', () {
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'says what the zip will hold and fetches nothing yet',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
            // The mock is shared: forget what earlier tests fetched.
            clearInteractions(mockDownloadService);
          },
          act: (bloc) => bloc.add(StartDownload(
            [testFile, testFile],
            zipName: 'Publication',
            confirmFirst: true,
          )),
          expect: () => [
            isA<MultipleDownloadReady>()
                .having((s) => s.fileCount, 'fileCount', 2)
                .having((s) => s.totalSize, 'totalSize', testFile.size! * 2)
                .having((s) => s.fileName, 'fileName', 'Publication.zip'),
          ],
          verify: (_) =>
              verifyNever(() => mockDownloadService.download(any(), any())),
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'and downloads once confirmed',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) async {
            bloc.add(StartDownload(
              [testFile],
              zipName: 'Publication',
              confirmFirst: true,
            ));
            await Future<void>.delayed(Duration.zero);
            bloc.add(const ConfirmDownload());
          },
          expect: () => [
            isA<MultipleDownloadReady>(),
            isA<MultipleDownloadInProgress>(),
            isA<MultipleDownloadFinishedWithSuccess>()
                .having((s) => s.fileName, 'fileName', 'Publication.zip'),
          ],
        );
      });

      group('Test confirming more than once', () {
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'downloads once however often it is confirmed',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) async {
            bloc.add(StartDownload(
              [testFile],
              zipName: 'Publication',
              confirmFirst: true,
            ));
            await Future<void>.delayed(Duration.zero);
            bloc
              ..add(const ConfirmDownload())
              ..add(const ConfirmDownload());
          },
          expect: () => [
            isA<MultipleDownloadReady>(),
            isA<MultipleDownloadInProgress>(),
            isA<MultipleDownloadFinishedWithSuccess>(),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'and not at all before it has asked',
          build: () => multipleDownloadBloc,
          act: (bloc) => bloc.add(const ConfirmDownload()),
          expect: () => const <MultipleDownloadState>[],
        );
      });

      group('Test counting a drive with folders', () {
        final date = DateTime(2026);
        FolderEntry folder(String id, String name) => FolderEntry(
              id: id,
              dateCreated: date,
              driveId: 'driveId',
              isGhost: false,
              parentFolderId: id == 'rootFolderId' ? null : 'rootFolderId',
              name: name,
              lastUpdated: date,
              isHidden: false,
              path: '',
            );
        FileEntry file(String id) => FileEntry(
              id: id,
              dataTxId: 'tx-$id',
              dateCreated: date,
              size: 10,
              name: id,
              parentFolderId: 'rootFolderId',
              lastUpdated: date,
              lastModifiedDate: date,
              driveId: 'driveId',
              isHidden: false,
              path: '',
            );
        Map<String, FileEntry> files(List<String> ids) =>
            {for (final id in ids) id: file(id)};

        // Three files in two subfolders plus two in the root: four folder
        // entries go into the zip alongside the five files.
        final tree = FolderNode(
          folder: folder('rootFolderId', 'Drive'),
          subfolders: [
            FolderNode(
              folder: folder('a', 'a'),
              subfolders: [
                FolderNode(
                  folder: folder('a1', 'a1'),
                  subfolders: [],
                  files: files(['3.txt']),
                ),
              ],
              files: files(['1.txt', '2.txt']),
            ),
            FolderNode(folder: folder('b', 'b'), subfolders: [], files: {}),
          ],
          files: files(['4.txt', '5.txt']),
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'counts the same files while downloading as it asked about',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
            when(() => mockDriveDao.getFolderTree('driveId', 'rootFolderId'))
                .thenAnswer((_) async => tree);
          },
          act: (bloc) async {
            bloc.add(StartDownload(
              [createMockDriveDataItem()],
              zipName: 'Drive',
              confirmFirst: true,
            ));
            await Future<void>.delayed(Duration.zero);
            bloc.add(const ConfirmDownload());
          },
          expect: () => [
            isA<MultipleDownloadReady>()
                .having((s) => s.fileCount, 'fileCount', 5),
            for (var i = 0; i < 9; i++)
              isA<MultipleDownloadInProgress>()
                  .having((s) => s.files.length, 'files.length', 9)
                  .having((s) => s.fileCount, 'fileCount', 5)
                  .having(
                    (s) => s.currentFileNumber,
                    'currentFileNumber',
                    // Root, a, a1 (folders), then 3.txt, 1.txt, 2.txt, b
                    // (a folder), then 4.txt and 5.txt.
                    const [1, 1, 1, 1, 2, 3, 4, 4, 5][i],
                  ),
            isA<MultipleDownloadFinishedWithSuccess>(),
          ],
        );
      });

      group('Test networking', () {
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit Failure with fileNotFound when file is not available',
          build: () {
            final secondFileFailureService = MockDownloadService();
            when(() => secondFileFailureService.download(any(), any()))
                .thenAnswer((_) async => Uint8List(0));
            when(() => secondFileFailureService.download('fail', any()))
                .thenThrow(ArDriveHTTPException(
                    exception: Exception(),
                    retryAttempts: 8,
                    statusCode: 400,
                    statusMessage: 'File not found'));
            return createMultipleDownloadBloc(
                downloadService: secondFileFailureService);
          },
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            createMockFileDataTableItem(dataTxId: 'fail'),
            testFile
          ])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadFailure>().having((s) => s.reason, 'reason',
                FileDownloadFailureReason.fileNotFound),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit Failure with networkConnectionError when status code is not 400',
          build: () {
            final secondFileFailureService = MockDownloadService();
            when(() => secondFileFailureService.download(any(), any()))
                .thenAnswer((_) async => Uint8List(0));
            when(() => secondFileFailureService.download('fail', any()))
                .thenThrow(ArDriveHTTPException(
                    exception: Exception(),
                    retryAttempts: 8,
                    statusCode: 404,
                    statusMessage: 'File not found'));
            return createMultipleDownloadBloc(
                downloadService: secondFileFailureService);
          },
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            createMockFileDataTableItem(dataTxId: 'fail'),
            testFile
          ])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadFailure>().having((s) => s.reason, 'reason',
                FileDownloadFailureReason.networkConnectionError),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit Failure with networkConnectionError when status code is not 400 and resumes correctly',
          build: () {
            var failedOnce = false;
            final secondFileFailureService = MockDownloadService();
            when(() => secondFileFailureService.download(any(), any()))
                .thenAnswer((_) async => Uint8List(0));
            when(() => secondFileFailureService.download('fail', any()))
                .thenAnswer((_) async {
              if (!failedOnce) {
                failedOnce = true;
                throw ArDriveHTTPException(
                    exception: Exception(),
                    retryAttempts: 8,
                    statusCode: 404,
                    statusMessage: 'File not found');
              }
              return Uint8List(0);
            });

            return createMultipleDownloadBloc(
                downloadService: secondFileFailureService);
          },
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) async {
            bloc.add(StartDownload([
              testFile,
              createMockFileDataTableItem(dataTxId: 'fail'),
              testFile
            ]));

            // TODO: Replace this polling with a better solution!
            while (bloc.state is! MultipleDownloadFailure) {
              await Future.delayed(const Duration(milliseconds: 100));
            }

            bloc.add(const ResumeDownload());
          },
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadFailure>().having((s) => s.reason, 'reason',
                FileDownloadFailureReason.networkConnectionError),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 2),
            isA<MultipleDownloadFinishedWithSuccess>()
                .having((s) => s.skippedFiles.length, 'skippedFiles.length', 0),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should emit Failure with networkConnectionError when status code is not 400 and skips files correctly',
          build: () {
            var failedOnce = false;
            final secondFileFailureService = MockDownloadService();
            when(() => secondFileFailureService.download(any(), any()))
                .thenAnswer((_) async => Uint8List(0));
            when(() => secondFileFailureService.download('fail', any()))
                .thenAnswer((_) async {
              if (!failedOnce) {
                failedOnce = true;
                throw ArDriveHTTPException(
                    exception: Exception(),
                    retryAttempts: 8,
                    statusCode: 404,
                    statusMessage: 'File not found');
              }
              return Uint8List(0);
            });

            return createMultipleDownloadBloc(
                downloadService: secondFileFailureService);
          },
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) async {
            bloc.add(StartDownload([
              testFile,
              createMockFileDataTableItem(dataTxId: 'fail'),
              testFile
            ]));

            // TODO: Replace this polling with a better solution!
            while (bloc.state is! MultipleDownloadFailure) {
              await Future.delayed(const Duration(milliseconds: 100));
            }

            bloc.add(const SkipFileAndResumeDownload());
          },
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadFailure>().having((s) => s.reason, 'reason',
                FileDownloadFailureReason.networkConnectionError),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 2),
            isA<MultipleDownloadFinishedWithSuccess>()
                .having((s) => s.skippedFiles.length, 'skippedFiles.length', 1)
                .having((s) {
              if (s.skippedFiles.isNotEmpty) {
                final f = s.skippedFiles[0] as MultiDownloadFile;
                return f.txId;
              }
              return '';
            }, 'skippedFile txid', 'fail'),
          ],
        );
      });
      group('Test cancelation path', () {
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'should end Bloc after cancellation',
          build: () {
            final secondFileCancelService = MockDownloadService();
            when(() => secondFileCancelService.download(any(), any()))
                .thenAnswer((_) async => Uint8List(0));

            final bloc = createMultipleDownloadBloc(
                downloadService: secondFileCancelService);

            when(() => secondFileCancelService.download('cancel', any()))
                .thenAnswer((_) async {
              bloc.add(const CancelDownload());
              return Uint8List(0);
            });

            return bloc;
          },
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            createMockFileDataTableItem(dataTxId: 'cancel'),
            testFile
          ])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  3,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
          ],
        );
      });

      if (arfsRepository == mockARFSRepositoryPrivate) {
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'Test missing transactionDetails should emit failure',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            testFile,
            createMockFileDataTableItem(dataTxId: ''),
            testFile
          ])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  4,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  4,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  4,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 2),
            isA<MultipleDownloadFailure>().having((s) => s.reason, 'reason',
                FileDownloadFailureReason.unknownError),
          ],
        );
        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'Test decryption failure should emit failure',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            testFile,
            testFile,
            createMockFileDataTableItem(dataTxId: 'decryptionFailure'),
            testFile
          ])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  4,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  4,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  4,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 2),
            isA<MultipleDownloadFailure>().having((s) => s.reason, 'reason',
                FileDownloadFailureReason.unknownError),
          ],
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'Test should work with only pins',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            createMockFileDataTableItem(pinnedDataOwnerAddress: 'test1'),
          ])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  1,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadFinishedWithSuccess>()
                .having((s) => s.skippedFiles.length, 'skippedFiles.length', 0),
          ],
          verify: (bloc) {
            verifyZeroInteractions(mockCrypto);
          },
        );

        blocTest<MultipleDownloadBloc, MultipleDownloadState>(
          'Test should work with a mix of private files and pins',
          build: () => multipleDownloadBloc,
          setUp: () {
            AppPlatform.setMockPlatform(platform: SystemPlatform.Android);
          },
          act: (bloc) => bloc.add(StartDownload([
            createMockFileDataTableItem(pinnedDataOwnerAddress: 'test1'),
            createMockFileDataTableItem(),
          ])),
          expect: () => [
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  2,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 0),
            isA<MultipleDownloadInProgress>()
                .having(
                  (s) => s.files.length,
                  'files.length',
                  2,
                )
                .having((s) => s.currentFileIndex, 'currentFileIndex', 1),
            isA<MultipleDownloadFinishedWithSuccess>()
                .having((s) => s.skippedFiles.length, 'skippedFiles.length', 0),
          ],
          verify: (bloc) {
            verify(() =>
                    mockCrypto.decryptDataFromTransaction(any(), any(), any()))
                .called(1);
          },
        );
      }
    });
  }

  performTestsForDrive('Public Drive', mockARFSRepository);
  performTestsForDrive('Private Drive', mockARFSRepositoryPrivate);
}
