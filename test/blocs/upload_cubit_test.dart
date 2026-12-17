import 'dart:async';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/turbo/models/free_upload_status.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/create_manifest/create_manifest_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/upload/enums/conflicting_files_actions.dart';
import 'package:ardrive/blocs/upload/models/upload_file.dart';
import 'package:ardrive/blocs/upload/models/upload_plan.dart';
import 'package:ardrive/blocs/upload/models/payment_method_info.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart';
import 'package:ardrive/core/upload/view/blocs/upload_manifest_options_bloc.dart';
import 'package:ardrive/blocs/upload/upload_file_checker.dart';
import 'package:ardrive/core/upload/cost_calculator.dart';
import 'package:ardrive/core/upload/domain/repository/upload_repository.dart';
import 'package:ardrive/turbo/models/turbo_free_allowance.dart';
import 'package:ardrive/core/upload/uploader.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/manifest/domain/manifest_repository.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/models/forms/cc.dart';
import 'package:ardrive/models/forms/udl.dart';
import 'package:drift/drift.dart' show Value;
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/config/selected_gateway.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/payment_service.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/turbo/turbo.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/upload_plan_utils.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/helpers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pst/pst.dart';

import '../core/upload/uploader_test.dart';
import '../test_utils/utils.dart';
import 'drives_cubit_test.dart';

class MockPstService extends Mock implements PstService {}

class MockUploadPlanUtils extends Mock implements UploadPlanUtils {}

class MockUploadFileSizeChecker extends Mock implements UploadFileSizeChecker {}

class MockTurboUploadService extends Mock implements TurboUploadService {}

class MockArDriveAuth extends Mock implements ArDriveAuth {}

class MockUploadCostEstimateCalculatorForAR extends Mock
    implements UploadCostEstimateCalculatorForAR {}

class MockTurboBalanceRetriever extends Mock implements TurboBalanceRetriever {}

class MockTurboUploadCostCalculator extends Mock
    implements TurboUploadCostCalculator {}

class MockUploadRepository extends Mock implements UploadRepository {}

class MockArDriveUploadPreparationManager extends Mock
    implements ArDriveUploadPreparationManager {}

class MockManifestRepository extends Mock implements ManifestRepository {}

class MockCreateManifestCubit extends Mock implements CreateManifestCubit {}

// TODO(thiagocarvalhodev): Test the case of remove files before download when pass ConflictingFileActions.SKIP.
// TODO: Test startUpload
void main() {
  // Mocks
  late DriveDao mockDriveDao;
  late MockArweaveService mockArweave;
  late MockPstService mockPst;
  late MockUploadPlanUtils mockUploadPlanUtils;
  MockProfileCubit? mockProfileCubit;
  late MockUploadFileSizeChecker mockUploadFileSizeChecker;
  late MockArDriveAuth mockArDriveAuth;
  late MockUploadCostEstimateCalculatorForAR
      mockUploadCostEstimateCalculatorForAR;
  late MockTurboBalanceRetriever mockTurboBalanceRetriever;
  late MockTurboUploadCostCalculator mockTurboUploadCostCalculator;
  late MockArDriveUploadPreparationManager mockArDriveUploadPreparationManager;
  late MockConfigService mockConfigService;
  late MockUploadRepository mockUploadRepository;
  late MockManifestRepository mockManifestRepository;
  late MockCreateManifestCubit mockCreateManifestCubit;

  const tDriveId = 'drive_id';
  const tRootFolderId = 'root-folder-id';
  const tRootFolderFileCount = 5;
  final tDefaultDate = DateTime.parse('2022-09-06');

  const tNestedFolderId = 'nested-folder-id';
  const tNestedFolderFileCount = 5;

  const tEmptyNestedFolderIdPrefix = 'empty-nested-folder-id';
  const tEmptyNestedFolderCount = 5;

  late Database db;
  late List<UploadFile> tAllConflictingFiles;
  late List<UploadFile> tSomeConflictingFiles;
  late List<UploadFile> tNoConflictingFiles;

  // limits
  const tPrivateFileSizeLimit = 100;

  final tWallet = getTestWallet();
  String? tWalletAddress;

  final tKeyBytes = Uint8List(32);
  fillBytesWithSecureRandom(tKeyBytes);
  mockConfigService = MockConfigService();
  mockManifestRepository = MockManifestRepository();
  mockCreateManifestCubit = MockCreateManifestCubit();

  setUpAll(() async {
    when(() => mockConfigService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 1,
      stripePublishableKey: 'stripePublishableKey',
      defaultTurboUploadUrl: 'defaultTurboUploadUrl',
      arweaveGatewayForDataRequest: const SelectedGateway(
        label: 'Turbo Gateway',
        url: 'https://turbo-gateway.com',
      ),
    ));
    when(() => mockManifestRepository.getManifestFilesInFolder(
            driveId: any(named: 'driveId'), folderId: any(named: 'folderId')))
        .thenAnswer((invocation) => Future.value([]));

    registerFallbackValue(SecretKey([]));
    registerFallbackValue(UploadMethod.turbo);
    registerFallbackValue(Wallet());
    registerFallbackValue(getFakeUser());
    registerFallbackValue(FolderEntry(
      id: '',
      dateCreated: tDefaultDate,
      driveId: '',
      isGhost: false,
      lastUpdated: tDefaultDate,
      name: '',
      parentFolderId: '',
      isHidden: false,
      path: '',
    ));

    registerFallbackValue(Drive(
        id: '',
        rootFolderId: '',
        name: '',
        ownerAddress: '',
        dateCreated: tDefaultDate,
        lastUpdated: tDefaultDate,
        privacy: '',
        isHidden: false));

    registerFallbackValue(UploadParams(
      user: getFakeUser(),
      files: [],
      targetFolder: getFakeFolder(),
      targetDrive: getFakeDrive(),
      conflictingFiles: {},
      foldersByPath: {},
      containsSupportedImageTypeForThumbnailGeneration: false,
    ));

    tWalletAddress = await tWallet.getAddress();

    db = getTestDb();

    // We need a real file path because in the UploadCubit we needs the size of the file
    // to know if the file is `tooLargeFiles`.
    final tRealPathFile = await IOFile.fromData(
        File('assets/config/dev.json').readAsBytesSync(),
        lastModifiedDate: tDefaultDate,
        name: 'file');

    // The `addTestFilesToDb` will generate files with this path and name, so it
    // will be a confliting file.
    final tConflictingFile = await IOFile.fromData(Uint8List.fromList([1]),
        lastModifiedDate: tDefaultDate, name: '${tRootFolderId}1');

    // Contains only conflicting files.
    tAllConflictingFiles = <UploadFile>[
      UploadFile(ioFile: tConflictingFile, parentFolderId: tRootFolderId)
    ];

    final tDumbTestFile = await IOFile.fromData(Uint8List.fromList([1]),
        name: 'dumb_test_path', lastModifiedDate: tDefaultDate);

    /// This list contains conflicting and non conflicting files.
    tSomeConflictingFiles = <UploadFile>[
      UploadFile(ioFile: tConflictingFile, parentFolderId: tRootFolderId),
      UploadFile(ioFile: tDumbTestFile, parentFolderId: tRootFolderId)
    ];

    tNoConflictingFiles = <UploadFile>[
      UploadFile(ioFile: tRealPathFile, parentFolderId: tRootFolderId)
    ];

    mockArweave = MockArweaveService();
    mockPst = MockPstService();
    mockDriveDao = db.driveDao;
    mockProfileCubit = MockProfileCubit();
    mockUploadPlanUtils = MockUploadPlanUtils();
    mockUploadFileSizeChecker = MockUploadFileSizeChecker();
    mockArDriveAuth = MockArDriveAuth();
    mockUploadCostEstimateCalculatorForAR =
        MockUploadCostEstimateCalculatorForAR();
    mockTurboBalanceRetriever = MockTurboBalanceRetriever();
    mockTurboUploadCostCalculator = MockTurboUploadCostCalculator();
    mockArDriveUploadPreparationManager = MockArDriveUploadPreparationManager();

    // Free allowance covers everything unless a test overrides it, so these
    // cases exercise the size-based free logic in isolation.
    when(() => mockArDriveUploadPreparationManager.getFreeAllowance())
        .thenAnswer((_) async => const TurboFreeAllowance.unlimited());

    // Matches allowedDataItemSizeForTurbo in the mocked AppConfig, so the
    // size rule behaves exactly as it did when it read the config directly.
    when(() => mockArDriveUploadPreparationManager.getMaxFreeItemBytes())
        .thenReturn(1);
    late MockUploadPlan uploadPlan;
    mockUploadRepository = MockUploadRepository();

    // Setup mock drive.
    await addTestFilesToDb(
      db,
      driveId: tDriveId,
      emptyNestedFolderCount: tEmptyNestedFolderCount,
      emptyNestedFolderIdPrefix: tEmptyNestedFolderIdPrefix,
      rootFolderId: tRootFolderId,
      rootFolderFileCount: tRootFolderFileCount,
      nestedFolderId: tNestedFolderId,
      nestedFolderFileCount: tNestedFolderFileCount,
    );

    final mockUploadCostEstimateAR = UploadCostEstimate(
      totalCost: BigInt.from(100),
      pstFee: BigInt.from(10),
      totalSize: 200,
      usdUploadCost: 25,
    );

    /// total cost 400
    final mockUploadCostEstimateTurbo = UploadCostEstimate(
      totalCost: BigInt.from(400),
      pstFee: BigInt.from(40),
      totalSize: 1000,
      usdUploadCost: 100,
    );

    // mock limit for UploadFileChecker
    when(() => mockUploadFileSizeChecker.hasFileAboveSizeLimit(
        files: any(named: 'files'))).thenAnswer((invocation) async => false);
    const double stubArToUsdFactor = 10;
    when(() => mockArweave.getArUsdConversionRateOrNull()).thenAnswer(
      (_) => Future.value(stubArToUsdFactor),
    );
    uploadPlan = MockUploadPlan();

    when(() => mockArDriveUploadPreparationManager.prepareUpload(
          params: any(named: 'params'),
        )).thenAnswer(
      (invocation) => Future.value(
        UploadPreparation(
          uploadPlansPreparation: UploadPlansPreparation(
            uploadPlanForAr: uploadPlan,
            uploadPlanForTurbo: uploadPlan,
          ),
          uploadPaymentInfo: UploadPaymentInfo(
            defaultPaymentMethod: UploadMethod.ar,
            isUploadEligibleToTurbo: false,
            arCostEstimate: mockUploadCostEstimateAR,
            turboCostEstimate: mockUploadCostEstimateTurbo,
            freeStatus: FreeUploadStatus.notEligible,
            totalSize: 100,
            isTurboAvailable: true,
            turboBalance:
                TurboBalanceInterface(balance: BigInt.from(100), paidBy: []),
          ),
        ),
      ),
    );
  });

  final costEstimate = UploadCostEstimate(
      pstFee: BigInt.one,
      totalCost: BigInt.one,
      totalSize: 100,
      usdUploadCost: 100);

  UploadCubit getUploadCubitInstanceWith(
    List<UploadFile> files, {
    ActivityTracker? activityTracker,
    bool Function(String driveId)? isReadOnly,
  }) {
    final cubit = UploadCubit(
      isReadOnly: isReadOnly,
      activityTracker: activityTracker ?? MockActivityTracker(),
      arDriveUploadManager: mockArDriveUploadPreparationManager,
      uploadFileSizeChecker: mockUploadFileSizeChecker,
      driveId: tDriveId,
      parentFolderId: tRootFolderId,
      profileCubit: mockProfileCubit!,
      driveDao: mockDriveDao,
      auth: mockArDriveAuth,
      configService: mockConfigService,
      uploadRepository: mockUploadRepository,
      manifestRepository: mockManifestRepository,
      createManifestCubit: mockCreateManifestCubit,
    );

    cubit.selectFiles(files.map((e) => e.ioFile).toList(), tRootFolderId);
    cubit.isTest = true;
    return cubit;
  }

  void setDumbUploadPlan() => when(() => mockUploadPlanUtils.filesToUploadPlan(
          files: any(named: 'files'),
          cipherKey: any(named: 'cipherKey'),
          wallet: any(named: 'wallet'),
          conflictingFiles: any(named: 'conflictingFiles'),
          targetDrive: any(named: 'targetDrive'),
          targetFolder: any<FolderEntry>(named: 'targetFolder')))
      .thenAnswer((invocation) => Future.value(
            UploadPlan.create(
              useTurbo: false,
              maxDataItemCount: 10,
              fileV2UploadHandles: {},
              fileDataItemUploadHandles: {},
              folderDataItemUploadHandles: {},
              turboUploadService: DontUseUploadService(),
            ),
          ));

  group('canceling an upload', () {
    late _MockUploadController controller;

    setUp(() {
      controller = _MockUploadController();
    });

    blocTest<UploadCubit, UploadState>(
      'says so when the cancel fails, instead of ending with no result',
      build: () {
        when(() => controller.cancel()).thenThrow(Exception('cancel failed'));
        final cubit = getUploadCubitInstanceWith([]);
        cubit.uploadFromReview(method: UploadMethod.turbo);
        return cubit;
      },
      seed: () => UploadInProgress(
        progress: UploadProgress.notStarted(),
        totalProgress: 0.05,
        controller: controller,
        uploadMethod: UploadMethod.turbo,
      ),
      act: (cubit) => cubit.cancelUpload(),
      expect: () => [
        isA<UploadInProgress>()
            .having((s) => s.isCanceling, 'isCanceling', true),
        isA<UploadFailure>()
            .having((s) => s.error, 'error', UploadErrors.cancelFailed),
      ],
    );

    // The cancel button reads Canceling while the upload stops, which can
    // take a while: it used to emit a state equal to the last one, so the
    // button never changed.
    blocTest<UploadCubit, UploadState>(
      'says it is canceling, then that it canceled',
      build: () {
        when(() => controller.cancel()).thenAnswer((_) async {});
        final cubit = getUploadCubitInstanceWith([]);
        cubit.uploadFromReview(method: UploadMethod.turbo);
        return cubit;
      },
      seed: () => UploadInProgress(
        progress: UploadProgress.notStarted(),
        totalProgress: 0.05,
        controller: controller,
        uploadMethod: UploadMethod.turbo,
      ),
      act: (cubit) => cubit.cancelUpload(),
      expect: () => [
        isA<UploadInProgress>()
            .having((s) => s.isCanceling, 'isCanceling', true),
        isA<UploadCanceled>(),
      ],
    );

    blocTest<UploadCubit, UploadState>(
      'a second cancel while canceling does nothing more',
      build: () {
        final stopped = Completer<void>();
        when(() => controller.cancel()).thenAnswer((_) => stopped.future);
        final cubit = getUploadCubitInstanceWith([]);
        cubit.uploadFromReview(method: UploadMethod.turbo);
        addTearDown(() => stopped.isCompleted ? null : stopped.complete());
        return cubit;
      },
      seed: () => UploadInProgress(
        progress: UploadProgress.notStarted(),
        totalProgress: 0.05,
        controller: controller,
        uploadMethod: UploadMethod.turbo,
      ),
      // The first cancel is still stopping the upload.
      act: (cubit) async {
        unawaited(cubit.cancelUpload());
        await cubit.cancelUpload();
      },
      expect: () => [
        isA<UploadInProgress>()
            .having((s) => s.isCanceling, 'isCanceling', true),
      ],
      verify: (_) => verify(() => controller.cancel()).called(1),
    );
  });

  /// The manifest re-upload path marks each manifest free/paid itself rather
  /// than going through UploadPaymentEvaluator, so it needs its own coverage:
  /// if every manifest is marked free, payment selection is skipped entirely.
  group('retrying after Turbo refused payment', () {
    late _MockUploadController controller;

    setUp(() {
      controller = _MockUploadController();
      when(() => mockArDriveAuth.currentUser).thenReturn(getFakeUser());
    });

    blocTest<UploadCubit, UploadState>(
      'while the try before is still finishing, sends nothing and comes back '
      'to the review saying so, with Upload still there',
      build: () {
        when(() => controller.retryFailedTasks(any(),
            mayProceed: any(named: 'mayProceed'),
            only: any(named: 'only'))).thenThrow(PreviousAttemptStillRunning());
        return getUploadCubitInstanceWith([]);
      },
      seed: () => UploadFailure(
        error: UploadErrors.turboPaymentRequired,
        controller: controller,
      ),
      act: (cubit) => cubit.retryUploads(),
      expect: () => [
        isA<UploadPreparationInProgress>(),
        isA<UploadFailure>()
            .having((s) => s.lastTryStillFinishing, 'still finishing', isTrue)
            .having((s) => s.error, 'error', UploadErrors.turboPaymentRequired)
            .having((s) => s.controller, 'controller', controller),
      ],
    );

    test(
        'on a drive that turned read-only, sends nothing and keeps the failed '
        'files, so Retry works once it is writable', () async {
      var readOnly = true;
      when(() => controller.retryFailedTasks(any(),
          mayProceed: any(named: 'mayProceed'),
          only: any(named: 'only'))).thenAnswer((_) async {});
      final cubit = getUploadCubitInstanceWith([], isReadOnly: (_) => readOnly);
      addTearDown(cubit.close);
      cubit.emit(UploadFailure(
        error: UploadErrors.turboPaymentRequired,
        controller: controller,
      ));

      await cubit.retryUploads();
      expect(
        cubit.state,
        isA<UploadFailure>()
            .having((s) => s.retryRefusedReadOnly, 'refused', isTrue)
            .having((s) => s.error, 'error', UploadErrors.turboPaymentRequired)
            .having((s) => s.controller, 'controller', controller),
      );
      verifyNever(() => controller.retryFailedTasks(any(),
          mayProceed: any(named: 'mayProceed'), only: any(named: 'only')));

      readOnly = false;
      await cubit.retryUploads();
      verify(() => controller.retryFailedTasks(any(),
          mayProceed: any(named: 'mayProceed'),
          only: any(named: 'only'))).called(1);
    });

    test(
        'a drive that turns read-only during the retry\'s key check: nothing '
        'sent, the failed files kept', () async {
      var asked = 0;
      when(() => controller.retryFailedTasks(any(),
          mayProceed: any(named: 'mayProceed'),
          only: any(named: 'only'))).thenAnswer((inv) async {
        final mayProceed =
            inv.namedArguments[#mayProceed] as FutureOr<bool> Function()?;
        if (mayProceed != null && !await mayProceed()) throw RetryRefused();
      });
      // Writable when Retry is pressed and as the check starts; read-only
      // once it is done.
      final cubit =
          getUploadCubitInstanceWith([], isReadOnly: (_) => asked++ >= 2);
      addTearDown(cubit.close);
      cubit.emit(UploadFailure(
        error: UploadErrors.turboPaymentRequired,
        controller: controller,
      ));

      await cubit.retryUploads();

      expect(
        cubit.state,
        isA<UploadFailure>()
            .having((s) => s.retryRefusedReadOnly, 'refused', isTrue)
            .having((s) => s.controller, 'controller', controller),
      );
    });

    test(
        'a drive that turns read-only while the retry waits for the try '
        'before: nothing sent, the failed files kept', () async {
      var readOnly = false;
      when(() => controller.retryFailedTasks(any(),
          mayProceed: any(named: 'mayProceed'),
          only: any(named: 'only'))).thenAnswer((inv) async {
        // The wait for the try before to stop.
        readOnly = true;
        final mayProceed =
            inv.namedArguments[#mayProceed] as FutureOr<bool> Function()?;
        if (mayProceed != null && !await mayProceed()) throw RetryRefused();
      });
      final cubit = getUploadCubitInstanceWith([], isReadOnly: (_) => readOnly);
      addTearDown(cubit.close);
      cubit.emit(UploadFailure(
        error: UploadErrors.turboPaymentRequired,
        controller: controller,
      ));

      await cubit.retryUploads();

      expect(
        cubit.state,
        isA<UploadFailure>()
            .having((s) => s.retryRefusedReadOnly, 'refused', isTrue)
            .having((s) => s.controller, 'controller', controller),
      );
    });

    group('on a private drive', () {
      final driveKey = SecretKey(List.filled(32, 7));

      FileUploadTask failedFile(
        SecretKey key, {
        UploadType type = UploadType.turbo,
        UploadItem? uploadItem,
      }) =>
          FileUploadTask(
            uploadItem: uploadItem,
            file: tNoConflictingFiles.first.ioFile,
            metadata: ARFSFileUploadMetadata(
              size: 1,
              lastModifiedDate: DateTime(2024),
              dataContentType: 'text/plain',
              driveId: tDriveId,
              parentFolderId: tRootFolderId,
              name: 'file',
              id: 'file-id',
              isPrivate: true,
            ),
            type: type,
            encryptionKey: key,
            uploadThumbnail: false,
          );

      setUp(() async {
        when(() => controller.retryFailedTasks(any(),
            mayProceed: any(named: 'mayProceed'),
            only: any(named: 'only'))).thenAnswer((_) async {});
        await (db.update(db.drives)..where((d) => d.id.equals(tDriveId))).write(
            const DrivesCompanion(privacy: Value(DrivePrivacyTag.private)));
      });

      tearDown(() async {
        await db.driveDao.clearSessionMemory();
        await (db.update(db.drives)..where((d) => d.id.equals(tDriveId))).write(
            const DrivesCompanion(privacy: Value(DrivePrivacyTag.public)));
      });

      Future<UploadCubit> retried(UploadTask task) async {
        final cubit = getUploadCubitInstanceWith([]);
        addTearDown(cubit.close);
        cubit.emit(UploadFailure(
          error: UploadErrors.unknown,
          failedTasks: [task],
          controller: controller,
        ));
        await cubit.retryUploads();
        return cubit;
      }

      void nothingSent() => verifyNever(() => controller.retryFailedTasks(any(),
          mayProceed: any(named: 'mayProceed'), only: any(named: 'only')));

      test('files sealed with the current key are sent', () async {
        await db.driveDao.keepDriveKeyForSession(
            driveId: tDriveId, driveKey: DriveKey(driveKey, true));

        await retried(failedFile(SecretKey(List.filled(32, 7))));

        verify(() => controller.retryFailedTasks(any(),
            mayProceed: any(named: 'mayProceed'),
            only: any(named: 'only'))).called(1);
      });

      test(
          'files sealed with an earlier key are not sent, even once the drive '
          'is unlocked with the new password', () async {
        await db.driveDao.keepDriveKeyForSession(
            driveId: tDriveId, driveKey: DriveKey(driveKey, true));

        final cubit = await retried(failedFile(SecretKey(List.filled(32, 6))));

        expect(cubit.state,
            UploadFailure(error: UploadErrors.drivePasswordChanged));
        nothingSent();
      });

      for (final signed in [true, false]) {
        test(
            'paid from the wallet, under an earlier key: '
            '${signed ? 'a signed one is finished' : 'one never signed is not '
                'sent'}', () async {
          await db.driveDao.keepDriveKeyForSession(
              driveId: tDriveId, driveKey: DriveKey(driveKey, true));

          await retried(failedFile(
            SecretKey(List.filled(32, 6)),
            type: UploadType.d2n,
            uploadItem: signed
                ? TransactionUploadItem(size: 1, data: _FakeTransactionResult())
                : null,
          ));

          if (!signed) return nothingSent();
          verify(() => controller.retryFailedTasks(any(),
              mayProceed: any(named: 'mayProceed'),
              only: any(named: 'only'))).called(1);
        });
      }

      test(
          'under an earlier key, a signed transaction is finished and the '
          'files never signed are not sent', () async {
        await db.driveDao.keepDriveKeyForSession(
            driveId: tDriveId, driveKey: DriveKey(driveKey, true));
        final signed = failedFile(
          SecretKey(List.filled(32, 6)),
          type: UploadType.d2n,
          uploadItem:
              TransactionUploadItem(size: 1, data: _FakeTransactionResult()),
        );
        final unsigned =
            failedFile(SecretKey(List.filled(32, 6)), type: UploadType.d2n);
        final cubit = getUploadCubitInstanceWith([]);
        addTearDown(cubit.close);
        cubit.emit(UploadFailure(
          error: UploadErrors.unknown,
          failedTasks: [signed, unsigned],
          controller: controller,
        ));

        await cubit.retryUploads();

        final only = verify(() => controller.retryFailedTasks(any(),
                mayProceed: any(named: 'mayProceed'),
                only: captureAny(named: 'only'))).captured.single
            as bool Function(UploadTask)?;
        expect(only, isNotNull);
        expect(only!(signed), isTrue);
        expect(only(unsigned), isFalse);
      });

      test('under the current key every failed file is sent', () async {
        await db.driveDao.keepDriveKeyForSession(
            driveId: tDriveId, driveKey: DriveKey(driveKey, true));

        await retried(failedFile(SecretKey(List.filled(32, 7))));

        final only = verify(() => controller.retryFailedTasks(any(),
                mayProceed: any(named: 'mayProceed'),
                only: captureAny(named: 'only'))).captured.single
            as bool Function(UploadTask);
        expect(only(failedFile(SecretKey(List.filled(32, 7)))), isTrue);
      });

      group('a password changed while the attempt before stops', () {
        /// The retry as the uploader runs it: [mayProceed] is asked once the
        /// attempt before has stopped, by which time the drive's key is new.
        Future<({UploadCubit cubit, bool Function(UploadTask)? only})>
            retriedAcrossChange(List<UploadTask> tasks) async {
          bool Function(UploadTask)? only;
          when(() => controller.retryFailedTasks(any(),
              mayProceed: any(named: 'mayProceed'),
              only: any(named: 'only'))).thenAnswer((i) async {
            await db.driveDao.keepDriveKeyForSession(
                driveId: tDriveId,
                driveKey: DriveKey(SecretKey(List.filled(32, 8)), true));
            final mayProceed =
                i.namedArguments[#mayProceed] as FutureOr<bool> Function();
            if (!await mayProceed()) throw RetryRefused();
            only = i.namedArguments[#only] as bool Function(UploadTask);
          });
          await db.driveDao.keepDriveKeyForSession(
              driveId: tDriveId, driveKey: DriveKey(driveKey, true));
          final cubit = getUploadCubitInstanceWith([]);
          addTearDown(cubit.close);
          cubit.emit(UploadFailure(
            error: UploadErrors.unknown,
            failedTasks: tasks,
            controller: controller,
          ));
          await cubit.retryUploads();
          return (cubit: cubit, only: only);
        }

        test('files never signed are not sent', () async {
          final r = await retriedAcrossChange(
              [failedFile(SecretKey(List.filled(32, 7)))]);

          expect(r.only, isNull, reason: 'nothing requeued');
          expect(r.cubit.state,
              UploadFailure(error: UploadErrors.drivePasswordChanged));
        });

        test('a signed transaction is still finished, alone', () async {
          final signed = failedFile(
            SecretKey(List.filled(32, 7)),
            type: UploadType.d2n,
            uploadItem:
                TransactionUploadItem(size: 1, data: _FakeTransactionResult()),
          );
          final unsigned = failedFile(SecretKey(List.filled(32, 7)));

          final r = await retriedAcrossChange([signed, unsigned]);

          expect(r.only!(signed), isTrue);
          expect(r.only!(unsigned), isFalse);
        });
      });

      test('a retry that cannot start goes back to the failure, with its files',
          () async {
        // No key is held: the drive is locked.
        final task = failedFile(driveKey);
        final cubit = await retried(task);

        expect(
          cubit.state,
          isA<UploadFailure>()
              .having((s) => s.controller, 'controller', controller)
              .having((s) => s.failedTasks, 'files', [task]),
        );
        nothingSent();
      });
    });

    blocTest<UploadCubit, UploadState>(
      'a second press while the retry starts is ignored',
      build: () {
        when(() => controller.retryFailedTasks(any(),
                mayProceed: any(named: 'mayProceed'), only: any(named: 'only')))
            .thenAnswer(
                (_) => Future<void>.delayed(const Duration(milliseconds: 50)));
        return getUploadCubitInstanceWith([]);
      },
      seed: () => UploadFailure(
        error: UploadErrors.turboPaymentRequired,
        controller: controller,
      ),
      act: (cubit) => Future.wait([cubit.retryUploads(), cubit.retryUploads()]),
      verify: (_) => verify(() => controller.retryFailedTasks(any(),
          mayProceed: any(named: 'mayProceed'),
          only: any(named: 'only'))).called(1),
    );
  });

  group('manifest free-vs-paid honours the wallet free allowance', () {
    final stubPaymentInfo = UploadPaymentMethodInfo(
      uploadMethod: UploadMethod.turbo,
      costEstimateTurbo: costEstimate,
      costEstimateAr: costEstimate,
      hasNoTurboBalance: false,
      isTurboUploadPossible: true,
      arBalance: '0',
      sufficientArBalance: true,
      turboCredits: '0',
      sufficentCreditsBalance: true,
      freeStatus: FreeUploadStatus.free,
      totalSize: 1,
    );

    FileEntry manifestEntry(int size) => FileEntry(
          dataTxId: 'manifest-tx',
          dateCreated: DateTime(2026),
          size: size,
          name: 'manifest',
          parentFolderId: tRootFolderId,
          lastUpdated: DateTime(2026),
          lastModifiedDate: DateTime(2026),
          id: 'manifest-file-id',
          driveId: tDriveId,
          isHidden: false,
          path: '',
        );

    setUp(() {
      when(() => mockProfileCubit!.state).thenReturn(
        ProfileLoggedIn(
          user: User(
            password: '123',
            wallet: tWallet,
            walletAddress: tWalletAddress!,
            walletBalance: BigInt.one,
            cipherKey: SecretKey(tKeyBytes),
            profileType: ProfileType.json,
            errorFetchingIOTokens: false,
          ),
          useTurbo: false,
        ),
      );
      when(() => mockProfileCubit!.checkIfWalletMismatch())
          .thenAnswer((i) => Future.value(false));
      when(() => mockProfileCubit!.isCurrentProfileArConnect())
          .thenAnswer((i) => Future.value(false));
      when(() => mockArDriveAuth.getWalletAddress())
          .thenAnswer((_) async => tWalletAddress);
      when(() => mockArDriveAuth.currentUser).thenAnswer(
        (_) => User(
          password: 'password',
          wallet: getTestWallet(),
          walletAddress: tWalletAddress!,
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        ),
      );
      when(() => mockUploadFileSizeChecker.hasFileAboveWarningSizeLimit(
          files: any(named: 'files'))).thenAnswer((_) async => false);

      // A manifest at the free item size limit.
      when(() => mockManifestRepository.getManifestFilesInFolder(
              driveId: any(named: 'driveId'), folderId: any(named: 'folderId')))
          .thenAnswer((_) async => [manifestEntry(1)]);
    });

    blocTest<UploadCubit, UploadState>(
      'marks a small manifest free when the allowance covers it',
      build: () {
        when(() => mockArDriveUploadPreparationManager.getFreeAllowance())
            .thenAnswer((_) async => const TurboFreeAllowance.unlimited());
        return getUploadCubitInstanceWith([]);
      },
      act: (bloc) async {
        await bloc.startUploadPreparation();
        await bloc.checkConflictingFiles();
        bloc.setUploadMethod(UploadMethod.turbo, stubPaymentInfo, true);
      },
      verify: (bloc) {
        final state = bloc.state as UploadReady;
        expect(state.manifestFiles.single.freeThanksToTurbo, isTrue);
      },
    );

    blocTest<UploadCubit, UploadState>(
      'Upload on the review pays the way the review showed, not the way the '
      'payment sheet last defaulted',
      build: () {
        when(() => mockArDriveUploadPreparationManager.getFreeAllowance())
            .thenAnswer((_) async => const TurboFreeAllowance.unlimited());
        return getUploadCubitInstanceWith([]);
      },
      act: (bloc) async {
        await bloc.startUploadPreparation();
        await bloc.checkConflictingFiles();
        // Preparation defaulted to the wallet: credits short, or Turbo down.
        bloc.setUploadMethod(UploadMethod.ar, stubPaymentInfo, false);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(bloc.state, isA<UploadReady>());
        // The review showed Turbo Credits. A CC license with no type picked
        // yet holds the upload back, and keeps the method set here.
        bloc.uploadFromReview(
          method: UploadMethod.turbo,
          licenseCategory: LicenseCategory.cc,
        );
      },
      verify: (bloc) {
        expect(bloc.state, isA<UploadReady>());
        expect(bloc.uploadMethod, UploadMethod.turbo);
      },
    );

    // The license is set in the review's options now, with no step of its
    // own: Upload must still record exactly the one they say.
    // The review stays on screen while the wallet is checked: a change
    // made there in that time is not what was confirmed.
    test(
        'Upload pays, with the payer, and updates deployments as they were '
        'when it was pressed, whatever changes during the wallet check',
        () async {
      when(() => mockArDriveUploadPreparationManager.getFreeAllowance())
          .thenAnswer((_) async => const TurboFreeAllowance.unlimited());
      // Preparation checks the wallet too: only the check after the press
      // is held open.
      Completer<bool>? walletCheck;
      when(() => mockProfileCubit!.checkIfWalletMismatch())
          .thenAnswer((_) => walletCheck?.future ?? Future.value(false));
      Object? paidWith = #none;
      Object? paidBy = #none;
      when(() => mockUploadRepository.uploadFiles(
            files: any(named: 'files'),
            targetDrive: any(named: 'targetDrive'),
            conflictingFiles: any(named: 'conflictingFiles'),
            licenseStateConfigured: any(named: 'licenseStateConfigured'),
            targetFolder: any(named: 'targetFolder'),
            uploadMethod: any(named: 'uploadMethod'),
            uploadThumbnail: any(named: 'uploadThumbnail'),
            paidBy: any(named: 'paidBy'),
            compressTextAndCode: any(named: 'compressTextAndCode'),
          )).thenAnswer((i) async {
        paidWith = i.namedArguments[#uploadMethod];
        paidBy = i.namedArguments[#paidBy];
        return _MockUploadController();
      });
      final cubit = getUploadCubitInstanceWith([]);
      addTearDown(cubit.close);
      await cubit.startUploadPreparation();
      await cubit.checkConflictingFiles();
      final uploadPlan = await UploadPlan.create(
        useTurbo: false,
        maxDataItemCount: 10,
        fileV2UploadHandles: {},
        fileDataItemUploadHandles: {},
        folderDataItemUploadHandles: {},
        turboUploadService: DontUseUploadService(),
      );
      final info = stubPaymentInfo
          .copyWith(uploadPlanForAR: uploadPlan, paidBy: ['confirmed-payer']);
      cubit.setUploadMethod(UploadMethod.turbo, info, true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final confirmed = ManifestSelection(manifest: _manifestEntry('site'));
      cubit.updateManifestSelection([confirmed]);

      walletCheck = Completer<bool>();
      cubit.uploadFromReview(method: UploadMethod.turbo);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      // During the wallet check: the wallet picked, the deployment unticked
      // and another ticked.
      cubit.setUploadMethod(
          UploadMethod.ar, info.copyWith(paidBy: ['other-payer']), true);
      cubit.updateManifestSelection(
          [ManifestSelection(manifest: _manifestEntry('other'))]);
      walletCheck.complete(false);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(paidWith, UploadMethod.turbo);
      expect(paidBy, ['confirmed-payer']);
      expect(cubit.pressedManifests, [confirmed]);
    });

    test('Upload on the review records the license set in its options',
        () async {
      when(() => mockArDriveUploadPreparationManager.getFreeAllowance())
          .thenAnswer((_) async => const TurboFreeAllowance.unlimited());
      when(() => mockProfileCubit!.checkIfWalletMismatch())
          .thenAnswer((_) async => false);
      Object? recorded = #none;
      when(() => mockUploadRepository.uploadFiles(
            files: any(named: 'files'),
            targetDrive: any(named: 'targetDrive'),
            conflictingFiles: any(named: 'conflictingFiles'),
            licenseStateConfigured: any(named: 'licenseStateConfigured'),
            targetFolder: any(named: 'targetFolder'),
            uploadMethod: any(named: 'uploadMethod'),
            uploadThumbnail: any(named: 'uploadThumbnail'),
            paidBy: any(named: 'paidBy'),
            compressTextAndCode: any(named: 'compressTextAndCode'),
          )).thenAnswer((i) async {
        recorded = i.namedArguments[#licenseStateConfigured];
        return _MockUploadController();
      });
      final cubit = getUploadCubitInstanceWith([]);
      addTearDown(cubit.close);
      await cubit.startUploadPreparation();
      await cubit.checkConflictingFiles();
      final uploadPlan = await UploadPlan.create(
        useTurbo: false,
        maxDataItemCount: 10,
        fileV2UploadHandles: {},
        fileDataItemUploadHandles: {},
        folderDataItemUploadHandles: {},
        turboUploadService: DontUseUploadService(),
      );
      cubit.setUploadMethod(
        UploadMethod.turbo,
        stubPaymentInfo.copyWith(uploadPlanForAR: uploadPlan),
        true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(cubit.state, isA<UploadReady>());

      final type = ccLicensesEnabled[1];
      cubit.licenseCcTypeForm.control('ccTypeField').value = type;
      cubit.uploadFromReview(
        method: UploadMethod.turbo,
        licenseCategory: LicenseCategory.cc,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(recorded, isA<LicenseState>());
      expect((recorded as LicenseState).meta, type);
    });

    /// The license's settings sit in the review's options, and the license
    /// recorded is the one they say, as the old license step recorded.
    test('the license comes from the settings in the review', () {
      final cubit = getUploadCubitInstanceWith([]);

      // No CC type is preselected: it is recorded with the file for good.
      expect(cubit.configuredLicense(LicenseCategory.cc), isNull);
      final type = ccLicensesEnabled.first;
      cubit.licenseCcTypeForm.control('ccTypeField').value = type;
      expect(cubit.configuredLicense(LicenseCategory.cc)!.meta, type);

      // UDL starts complete, from its defaults.
      final udl = cubit.configuredLicense(LicenseCategory.udl)!;
      expect(udl.meta, udlLicenseDefault);
      expect(udl.params, isNotNull);

      // A fee that is not a number holds it back.
      cubit.licenseUdlParamsForm.control('licenseFeeAmount').value = 'abc';
      expect(cubit.configuredLicense(LicenseCategory.udl), isNull);
    });

    blocTest<UploadCubit, UploadState>(
      'does not mark it free when the allowance is used up, so payment '
      'selection is not skipped',
      build: () {
        when(() => mockArDriveUploadPreparationManager.getFreeAllowance())
            .thenAnswer((_) async => const TurboFreeAllowance.disabled());
        return getUploadCubitInstanceWith([]);
      },
      act: (bloc) async {
        await bloc.startUploadPreparation();
        await bloc.checkConflictingFiles();
        bloc.setUploadMethod(UploadMethod.turbo, stubPaymentInfo, true);
      },
      verify: (bloc) {
        final state = bloc.state as UploadReady;
        expect(state.manifestFiles.single.freeThanksToTurbo, isFalse);
      },
    );
  });

  // Only the name branch marked a deployment done, so without a name each
  // one kept its spinner and the count stayed at "0 of N".
  blocTest<UploadCubit, UploadState>(
    'marks each updated deployment done and counts it',
    build: () {
      when(() => mockCreateManifestCubit.prepareManifestTx(
            manifestName: any(named: 'manifestName'),
            folderId: any(named: 'folderId'),
            existingManifestFileId: any(named: 'existingManifestFileId'),
          )).thenAnswer((_) async {});
      when(() => mockCreateManifestCubit.uploadManifest(
          method: any(named: 'method'))).thenAnswer((_) async {});
      return getUploadCubitInstanceWith([]);
    },
    act: (bloc) async {
      final entries = await Future.wait([
        for (final i in [0, 1])
          mockDriveDao.fileById(fileId: '$tRootFolderId$i').getSingle(),
      ]);
      await bloc.uploadManifests([
        for (final entry in entries)
          UploadManifestModel(
            entry: entry,
            freeThanksToTurbo: true,
            existingManifestFileId: entry.id,
          ),
      ]);
    },
    verify: (bloc) {
      expect(bloc.state, isA<UploadComplete>());
    },
    expect: () => [
      isA<UploadingManifests>(),
      isA<UploadingManifests>(),
      isA<UploadingManifests>()
          .having((s) => s.completedCount, 'completedCount', 1),
      isA<UploadingManifests>(),
      isA<UploadingManifests>(),
      isA<UploadingManifests>()
          .having((s) => s.completedCount, 'completedCount', 2)
          // The states share one list, so this reads how it ends: every
          // deployment done, none still spinning.
          .having((s) => s.manifestFiles.every((m) => m.isCompleted),
              'all done', true)
          .having((s) => s.manifestFiles.any((m) => m.isUploading),
              'any spinning', false),
      isA<UploadComplete>(),
    ],
  );

  group('check if there are some conflicting file', () {
    setUp(() {
      when(() => mockProfileCubit!.state).thenReturn(
        ProfileLoggedIn(
          user: User(
            password: '123',
            wallet: tWallet,
            walletAddress: tWalletAddress!,
            walletBalance: BigInt.one,
            cipherKey: SecretKey(tKeyBytes),
            profileType: ProfileType.json,
            errorFetchingIOTokens: false,
          ),
          useTurbo: false,
        ),
      );
      when(() => mockProfileCubit!.checkIfWalletMismatch())
          .thenAnswer((i) => Future.value(false));
      when(() => mockProfileCubit!.isCurrentProfileArConnect())
          .thenAnswer((i) => Future.value(false));
      when(() => mockPst.getPSTFee(BigInt.zero))
          .thenAnswer((invocation) => Future.value(Winston(BigInt.zero)));
      when(() => mockUploadCostEstimateCalculatorForAR.calculateCost(
              totalSize: any(named: 'totalSize')))
          .thenAnswer((invocation) => Future.value(costEstimate));

      when(() => mockTurboUploadCostCalculator.calculateCost(
              totalSize: any(named: 'totalSize')))
          .thenAnswer((invocation) => Future.value(costEstimate));
      when(() => mockTurboBalanceRetriever.getBalance(any()))
          .thenAnswer((invocation) => Future.value(BigInt.zero));
      when(() => mockArDriveAuth.currentUser).thenAnswer(
        (_) => User(
          password: 'password',
          wallet: getTestWallet(),
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        ),
      );

      setDumbUploadPlan();
    });
    blocTest<UploadCubit, UploadState>(
        'should found the conflicting files correctly and set isAllFilesConflicting to true'
        ' when all files are conflicting',
        build: () {
          when(() => mockUploadFileSizeChecker.hasFileAboveWarningSizeLimit(
                  files: any(named: 'files')))
              .thenAnswer((invocation) => Future.value(false));
          when(() => mockArDriveAuth.getWalletAddress())
              .thenAnswer((invocation) => Future.value(tWalletAddress));
          return getUploadCubitInstanceWith(tAllConflictingFiles);
        },
        act: (cubit) async {
          await cubit.startUploadPreparation();
          await cubit.checkConflictingFiles();
        },
        expect: () => <dynamic>[
              const TypeMatcher<UploadPreparationInitialized>(),
              const TypeMatcher<UploadPreparationInProgress>(),
              UploadFileConflict(
                  areAllFilesConflicting: true,
                  conflictingFileNames: const [
                    '${tRootFolderId}1'
                  ],
                  conflictingFileNamesForFailedFiles: const [
                    '${tRootFolderId}1'
                  ]),
            ]);

    blocTest<UploadCubit, UploadState>(
        'should found the conflicting files correctly and set isAllFilesConflicting to false'
        ' when there is at least one file that is not conflicting',
        build: () {
          return getUploadCubitInstanceWith(tSomeConflictingFiles);
        },
        tearDown: () {},
        act: (cubit) async {
          await cubit.startUploadPreparation();
          await cubit.checkConflictingFiles();
        },
        expect: () => <dynamic>[
              const TypeMatcher<UploadPreparationInitialized>(),
              const TypeMatcher<UploadPreparationInProgress>(),
              UploadFileConflict(
                areAllFilesConflicting: false,
                conflictingFileNames: const ['${tRootFolderId}1'],
                conflictingFileNamesForFailedFiles: const ['${tRootFolderId}1'],
              )
            ]);

    blocTest<UploadCubit, UploadState>(
      'should not found any conflicting file when there isnt any conflicting file to upload',
      build: () {
        return getUploadCubitInstanceWith(tNoConflictingFiles);
      },
      act: (cubit) async {
        await cubit.startUploadPreparation();
        await cubit.checkConflictingFiles();
      },
      expect: () => <dynamic>[
        const TypeMatcher<UploadPreparationInitialized>(),
        const TypeMatcher<UploadPreparationInProgress>(),
        const TypeMatcher<UploadReadyToPrepare>()
      ],
    );
  });

  group(
    'verify if is there any files above the safe limit for public files',
    () {
      setUp(() {
        when(() => mockProfileCubit!.state).thenReturn(
          ProfileLoggedIn(
            useTurbo: false,
            user: User(
              password: '123',
              wallet: tWallet,
              walletAddress: tWalletAddress!,
              walletBalance: BigInt.one,
              cipherKey: SecretKey(tKeyBytes),
              profileType: ProfileType.json,
              errorFetchingIOTokens: false,
            ),
          ),
        );
        when(() => mockProfileCubit!.checkIfWalletMismatch())
            .thenAnswer((i) => Future.value(false));
        when(() => mockPst.getPSTFee(BigInt.zero))
            .thenAnswer((invocation) => Future.value(Winston(BigInt.zero)));
        when(() => mockArweave.getArUsdConversionRate())
            .thenAnswer((invocation) => Future.value(10));
        when(() => mockUploadPlanUtils.filesToUploadPlan(
            files: any(named: 'files'),
            cipherKey: any(named: 'cipherKey'),
            wallet: any(named: 'wallet'),
            conflictingFiles: any(named: 'conflictingFiles'),
            targetDrive: any(named: 'targetDrive'),
            targetFolder: any<FolderEntry>(named: 'targetFolder'))).thenAnswer(
          (invocation) => Future.value(
            UploadPlan.create(
              useTurbo: false,
              maxDataItemCount: 10,
              turboUploadService: DontUseUploadService(),
              fileV2UploadHandles: {},
              fileDataItemUploadHandles: {},
              folderDataItemUploadHandles: {},
            ),
          ),
        );
        when(() => mockProfileCubit!.isCurrentProfileArConnect())
            .thenAnswer((i) => Future.value(true));
      });

      blocTest<UploadCubit, UploadState>(
          'should show the warning when file checker found files above safe limit',
          setUp: () {
            when(() => mockUploadFileSizeChecker.hasFileAboveWarningSizeLimit(
                    files: any(named: 'files')))
                .thenAnswer((invocation) async => true);
          },
          build: () {
            return getUploadCubitInstanceWith(tNoConflictingFiles);
          },
          act: (cubit) async {
            await cubit.startUploadPreparation();
            await cubit.verifyFilesAboveWarningLimit();
          },
          expect: () => <dynamic>[
                const TypeMatcher<UploadPreparationInitialized>(),
                const TypeMatcher<UploadPreparationInProgress>(),
                const TypeMatcher<UploadShowingWarning>()
              ]);
      blocTest<UploadCubit, UploadState>(
          'should show the warning when file checker found files above safe limit and emit UploadReady when user confirm the upload',
          setUp: () {
            when(() => mockUploadFileSizeChecker.hasFileAboveSizeLimit(
                    files: any(named: 'files')))
                .thenAnswer((invocation) async => true);
          },
          build: () {
            return getUploadCubitInstanceWith(tNoConflictingFiles);
          },
          act: (cubit) async {
            await cubit.startUploadPreparation();
            await cubit.verifyFilesAboveWarningLimit();
            await cubit.checkConflictingFiles();
          },
          expect: () => <dynamic>[
                const TypeMatcher<UploadPreparationInitialized>(),
                const TypeMatcher<UploadPreparationInProgress>(),
                const TypeMatcher<UploadShowingWarning>(),
                const TypeMatcher<UploadPreparationInProgress>(),
                const TypeMatcher<UploadPreparationInProgress>(),
                const TypeMatcher<UploadReadyToPrepare>(),
              ]);
      blocTest<UploadCubit, UploadState>(
          'should not show the warning when file checker not found files above safe limit and emit UploadReady without user confirmation',
          setUp: () {
            when(() => mockUploadFileSizeChecker.hasFileAboveSizeLimit(
                    files: any(named: 'files')))
                .thenAnswer((invocation) async => false);
          },
          build: () {
            return getUploadCubitInstanceWith(tNoConflictingFiles);
          },
          act: (cubit) async {
            await cubit.startUploadPreparation();
            await cubit.checkConflictingFiles();
          },
          expect: () => <dynamic>[
                const TypeMatcher<UploadPreparationInitialized>(),
                const TypeMatcher<UploadPreparationInProgress>(),
                const TypeMatcher<UploadPreparationInProgress>(),
                const TypeMatcher<UploadReadyToPrepare>(),
              ]);
    },
  );

  group('prepare upload plan and costs estimates', () {
    setUp(() {
      when(() => mockProfileCubit!.state).thenReturn(
        ProfileLoggedIn(
          user: User(
            password: '123',
            wallet: tWallet,
            walletAddress: tWalletAddress!,
            walletBalance: BigInt.one,
            cipherKey: SecretKey(tKeyBytes),
            profileType: ProfileType.json,
            errorFetchingIOTokens: false,
          ),
          useTurbo: false,
        ),
      );
      when(() => mockProfileCubit!.checkIfWalletMismatch())
          .thenAnswer((i) => Future.value(false));
      when(() => mockPst.getPSTFee(BigInt.zero))
          .thenAnswer((invocation) => Future.value(Winston(BigInt.zero)));
      when(() => mockArweave.getArUsdConversionRate())
          .thenAnswer((invocation) => Future.value(10));
      when(() => mockUploadPlanUtils.filesToUploadPlan(
          files: any(named: 'files'),
          cipherKey: any(named: 'cipherKey'),
          wallet: any(named: 'wallet'),
          conflictingFiles: any(named: 'conflictingFiles'),
          targetDrive: any(named: 'targetDrive'),
          targetFolder: any<FolderEntry>(named: 'targetFolder'))).thenAnswer(
        (invocation) => Future.value(
          UploadPlan.create(
            useTurbo: false,
            maxDataItemCount: 10,
            fileV2UploadHandles: {},
            fileDataItemUploadHandles: {},
            folderDataItemUploadHandles: {},
            turboUploadService: DontUseUploadService(),
          ),
        ),
      );
      when(() => mockProfileCubit!.isCurrentProfileArConnect())
          .thenAnswer((i) => Future.value(true));
    });

    blocTest<UploadCubit, UploadState>(
      'should set the isArconnect to true when user is ArConnect '
      'and prepare the upload and set it to ready',
      build: () {
        return getUploadCubitInstanceWith(tNoConflictingFiles);
      },
      act: (cubit) async {
        await cubit.startUploadPreparation();
        await cubit.prepareUploadPlanAndCostEstimates();
      },
      expect: () => <dynamic>[
        UploadPreparationInitialized(),
        UploadPreparationInProgress(isArConnect: true),
        const TypeMatcher<UploadReadyToPrepare>()
      ],
    );
    blocTest<UploadCubit, UploadState>(
      'should set the isArconnect to false when user isnt ArConnect '
      'and prepare the upload and set it to ready',
      setUp: () {
        when(() => mockProfileCubit!.isCurrentProfileArConnect())
            .thenAnswer((i) => Future.value(false));
      },
      build: () {
        return getUploadCubitInstanceWith(tNoConflictingFiles);
      },
      act: (cubit) async {
        await cubit.startUploadPreparation();
        await cubit.prepareUploadPlanAndCostEstimates();
      },
      expect: () => <dynamic>[
        UploadPreparationInitialized(),
        UploadPreparationInProgress(isArConnect: false),
        const TypeMatcher<UploadReadyToPrepare>()
      ],
    );

    group(
      'file size above limit',
      () {
        late UploadFile tTooLargeFile;
        late List<UploadFile> tTooLargeFiles;

        blocTest<UploadCubit, UploadState>(
          'should emit UploadFileTooLarge with hasFilesToUpload false when we have'
          ' only a file larger than privateFileSizeLimit'
          ' is intended to upload',
          setUp: () async {
            final tFile = File('some_file.txt');
            tFile
                .writeAsBytesSync(Uint8List(tPrivateFileSizeLimit.toInt() + 1));
            tTooLargeFile = UploadFile(
                ioFile: await IOFile.fromData(tFile.readAsBytesSync(),
                    lastModifiedDate: tDefaultDate, name: 'some_file.txt'),
                parentFolderId: tRootFolderId);

            tTooLargeFiles = [tTooLargeFile];
            when(() => mockUploadFileSizeChecker.getFilesAboveSizeLimit(
                    files: any(named: 'files')))
                .thenAnswer((invocation) async => ['some_file.txt']);
          },
          build: () {
            return getUploadCubitInstanceWith(tTooLargeFiles);
          },
          tearDown: () {
            File('some_file.txt').deleteSync();
          },
          act: (cubit) async {
            cubit.isPrivateForTesting = true;
            await cubit.startUploadPreparation();
            await cubit.checkFilesAboveLimit();
          },
          expect: () => <dynamic>[
            UploadPreparationInitialized(),
            UploadFileTooLarge(
                hasFilesToUpload: false,
                tooLargeFileNames: [tTooLargeFiles.first.getIdentifier()],
                isPrivate: false)
          ],
        );

        blocTest<UploadCubit, UploadState>(
          'should emit UploadFileTooLarge with hasFilesToUpload true when we have'
          ' others files not too large to upload',
          setUp: () async {
            final tFile = File('some_file.txt');
            tFile
                .writeAsBytesSync(Uint8List(tPrivateFileSizeLimit.toInt() + 1));
            tTooLargeFile = UploadFile(
                ioFile: await IOFile.fromData(
                    File(tFile.path).readAsBytesSync(),
                    lastModifiedDate: tDefaultDate,
                    name: 'some_file.txt'),
                parentFolderId: tRootFolderId);
            when(() => mockUploadFileSizeChecker.getFilesAboveSizeLimit(
                    files: any(named: 'files')))
                .thenAnswer((invocation) async => ['some_file.txt']);
          },
          build: () {
            final tTooLargeFilesWithNoConflictingFiles = tNoConflictingFiles
              ..add(tTooLargeFile);

            return getUploadCubitInstanceWith(
                tTooLargeFilesWithNoConflictingFiles);
          },
          tearDown: () {
            File('some_file.txt').deleteSync();
          },
          act: (cubit) async {
            cubit.isPrivateForTesting = true;

            await cubit.startUploadPreparation();
            await cubit.checkFilesAboveLimit();
          },
          expect: () => <dynamic>[
            UploadPreparationInitialized(),
            UploadFileTooLarge(
                hasFilesToUpload: false,
                tooLargeFileNames: [tTooLargeFiles.first.getIdentifier()],
                isPrivate: false)
          ],
        );

        blocTest<UploadCubit, UploadState>(
          'should UploadReady when we have a big file under 5GiB and is public and all files are under private size limit',
          setUp: () async {
            final tFile = File('some_file.txt');
            tFile
                .writeAsBytesSync(Uint8List(tPrivateFileSizeLimit.toInt() + 1));
            tTooLargeFile = UploadFile(
                ioFile: await IOFile.fromData(
                    File(tFile.path).readAsBytesSync(),
                    lastModifiedDate: tDefaultDate,
                    name: 'some_file.txt'),
                parentFolderId: tRootFolderId);
          },
          build: () {
            final tTooLargeFilesWithNoConflictingFiles = tNoConflictingFiles
              ..add(tTooLargeFile);

            return getUploadCubitInstanceWith(
                tTooLargeFilesWithNoConflictingFiles);
          },
          tearDown: () {
            File('some_file.txt').deleteSync();
          },
          act: (cubit) async {
            await cubit.startUploadPreparation();
            await cubit.checkFilesAboveLimit();
          },
          expect: () => <dynamic>[
            UploadPreparationInitialized(),
            const TypeMatcher<UploadPreparationInProgress>(),
            const TypeMatcher<UploadPreparationInProgress>(),
            const TypeMatcher<UploadReadyToPrepare>(),
          ],
        );

        blocTest<UploadCubit, UploadState>(
          'should emit UploadReady when we have too large files but at least a not too large'
          ' and skip large files',
          setUp: () async {
            final tFile = File('some_file.txt');

            tFile
                .writeAsBytesSync(Uint8List(tPrivateFileSizeLimit.toInt() + 1));
            tTooLargeFile = UploadFile(
                ioFile: await IOFile.fromData(
                    File(tFile.path).readAsBytesSync(),
                    lastModifiedDate: tDefaultDate,
                    name: 'some_file.txt'),
                parentFolderId: tRootFolderId);
            when(() => mockProfileCubit!.isCurrentProfileArConnect())
                .thenAnswer((i) => Future.value(false));
            when(() => mockUploadFileSizeChecker.getFilesAboveSizeLimit(
                    files: any(named: 'files')))
                .thenAnswer((invocation) async => ['some_file.txt']);
          },
          build: () {
            final tTooLargeFilesWithNoConflictingFiles = tNoConflictingFiles
              ..add(tTooLargeFile);
            final files =
                tNoConflictingFiles + tTooLargeFilesWithNoConflictingFiles;
            return getUploadCubitInstanceWith(files);
          },
          act: (cubit) async {
            cubit.isPrivateForTesting = true;

            await cubit.startUploadPreparation();
            await cubit.checkFilesAboveLimit();
            await cubit.skipLargeFilesAndCheckForConflicts();
          },
          tearDown: () {
            File('some_file.txt').deleteSync();
          },
          expect: () => <dynamic>[
            UploadPreparationInitialized(),
            const TypeMatcher<UploadFileTooLarge>(),
            const TypeMatcher<UploadPreparationInProgress>(),
            const TypeMatcher<UploadReadyToPrepare>(),
          ],
        );
      },
    );

    blocTest<UploadCubit, UploadState>(
      'should emit the upload wallet mismatch state and does nothing',
      setUp: () {
        // wallet mismatch
        when(() => mockProfileCubit!.checkIfWalletMismatch())
            .thenAnswer((i) => Future.value(true));
      },
      build: () {
        return getUploadCubitInstanceWith(tNoConflictingFiles);
      },
      act: (cubit) async {
        await cubit.startUploadPreparation();
        await cubit.prepareUploadPlanAndCostEstimates();
      },
      expect: () =>
          <UploadState>[UploadPreparationInitialized(), UploadWalletMismatch()],
    );

    blocTest<UploadCubit, UploadState>(
      'ends in a failure the form can close when Wander is unavailable and '
      'the person cancels',
      setUp: () {
        // The mocks outlive each test: only this one's calls count.
        clearInteractions(mockManifestRepository);
        when(() => mockProfileCubit!.checkIfWalletMismatch()).thenThrow(
          const ArConnectUnavailableException(
            ArConnectUnavailableReason.noAnswer,
          ),
        );
      },
      build: () => getUploadCubitInstanceWith(tNoConflictingFiles),
      act: (cubit) async {
        await cubit.startUploadPreparation();
        await cubit.prepareUploadPlanAndCostEstimates();
      },
      expect: () => <UploadState>[
        UploadPreparationInitialized(),
        UploadFailure(error: UploadErrors.unknown),
      ],
      verify: (_) {
        verifyNever(() => mockManifestRepository.getManifestFilesInFolder(
              folderId: any(named: 'folderId'),
              driveId: any(named: 'driveId'),
            ));
      },
    );

    group('starting the upload', () {
      Future<UploadPlan> plan() => UploadPlan.create(
            useTurbo: false,
            maxDataItemCount: 10,
            fileV2UploadHandles: {},
            fileDataItemUploadHandles: {},
            folderDataItemUploadHandles: {},
            turboUploadService: DontUseUploadService(),
          );

      group('lowers the uploading flag however the upload ends', () {
        late ActivityTracker tracker;
        late _MockUploadController controller;
        void Function(List<UploadTask>)? onError;
        void Function(UploadProgress)? onProgress;

        setUp(() {
          tracker = ActivityTracker();
          controller = _MockUploadController();
          onError = null;
          onProgress = null;
          when(() => controller.onError(any())).thenAnswer((i) {
            onError =
                i.positionalArguments[0] as void Function(List<UploadTask>);
          });
          when(() => controller.onProgressChange(any())).thenAnswer((i) {
            onProgress =
                i.positionalArguments[0] as void Function(UploadProgress);
          });
          when(() => mockProfileCubit!.checkIfWalletMismatch())
              .thenAnswer((_) async => false);
          when(() => mockUploadRepository.uploadFiles(
                files: any(named: 'files'),
                targetDrive: any(named: 'targetDrive'),
                conflictingFiles: any(named: 'conflictingFiles'),
                licenseStateConfigured: any(named: 'licenseStateConfigured'),
                targetFolder: any(named: 'targetFolder'),
                uploadMethod: any(named: 'uploadMethod'),
                uploadThumbnail: any(named: 'uploadThumbnail'),
                paidBy: any(named: 'paidBy'),
                compressTextAndCode: any(named: 'compressTextAndCode'),
              )).thenAnswer((_) async => controller);
        });

        Future<void> pressUpload(UploadCubit cubit) async {
          await cubit.startUploadPreparation();
          cubit.setUploadMethod(
            UploadMethod.turbo,
            UploadPaymentMethodInfo(
              uploadMethod: UploadMethod.turbo,
              costEstimateTurbo: costEstimate,
              costEstimateAr: costEstimate,
              hasNoTurboBalance: false,
              isTurboUploadPossible: true,
              arBalance: '0',
              sufficientArBalance: true,
              turboCredits: '0',
              sufficentCreditsBalance: true,
              freeStatus: FreeUploadStatus.free,
              totalSize: 1,
            ),
            true,
          );
          await cubit.startUpload(uploadPlanForAr: await plan());
        }

        void nothingWasSent() =>
            verifyNever(() => mockUploadRepository.uploadFiles(
                  files: any(named: 'files'),
                  targetDrive: any(named: 'targetDrive'),
                  conflictingFiles: any(named: 'conflictingFiles'),
                  licenseStateConfigured: any(named: 'licenseStateConfigured'),
                  targetFolder: any(named: 'targetFolder'),
                  uploadMethod: any(named: 'uploadMethod'),
                  uploadThumbnail: any(named: 'uploadThumbnail'),
                  paidBy: any(named: 'paidBy'),
                  compressTextAndCode: any(named: 'compressTextAndCode'),
                ));

        test('refused, sending nothing, on a drive read-only at Upload',
            () async {
          clearInteractions(mockUploadRepository);
          clearInteractions(mockProfileCubit);
          final cubit = getUploadCubitInstanceWith(tNoConflictingFiles,
              activityTracker: tracker, isReadOnly: (_) => true);
          addTearDown(cubit.close);

          await pressUpload(cubit);

          expect(cubit.state, UploadFailure(error: UploadErrors.driveReadOnly));
          expect(tracker.isUploading, isFalse);
          verifyNever(() => mockProfileCubit!.checkIfWalletMismatch());
          nothingWasSent();
        });

        test(
            'refused on a drive that turns read-only during the wallet check, '
            'and Upload works again once it is writable', () async {
          clearInteractions(mockUploadRepository);
          var readOnly = false;
          when(() => mockProfileCubit!.checkIfWalletMismatch())
              .thenAnswer((_) async {
            readOnly = true;
            return false;
          });
          final cubit = getUploadCubitInstanceWith(tNoConflictingFiles,
              activityTracker: tracker, isReadOnly: (_) => readOnly);
          addTearDown(cubit.close);
          final states = <UploadState>[];
          final sub = cubit.stream.listen(states.add);
          addTearDown(sub.cancel);

          await pressUpload(cubit);
          await Future<void>.delayed(Duration.zero);
          expect(cubit.state, UploadFailure(error: UploadErrors.driveReadOnly));
          expect(states.whereType<UploadSigningInProgress>(), isEmpty,
              reason: 'nothing is offered for signing');
          nothingWasSent();

          // The files are ignored, or their password entered.
          readOnly = false;
          when(() => mockProfileCubit!.checkIfWalletMismatch())
              .thenAnswer((_) async => false);
          await cubit.startUpload(uploadPlanForAr: await plan());
          expect(tracker.isUploading, isTrue, reason: 'upload started');
        });

        test(
            'a write key refused as the upload starts fails it, and Upload '
            'works again: the form is never left on signing', () async {
          when(() => mockUploadRepository.uploadFiles(
                    files: any(named: 'files'),
                    targetDrive: any(named: 'targetDrive'),
                    conflictingFiles: any(named: 'conflictingFiles'),
                    licenseStateConfigured:
                        any(named: 'licenseStateConfigured'),
                    targetFolder: any(named: 'targetFolder'),
                    uploadMethod: any(named: 'uploadMethod'),
                    uploadThumbnail: any(named: 'uploadThumbnail'),
                    paidBy: any(named: 'paidBy'),
                    compressTextAndCode: any(named: 'compressTextAndCode'),
                  ))
              .thenThrow(const DriveWriteKeyException('changed',
                  passwordChanged: true));
          final cubit = getUploadCubitInstanceWith(tNoConflictingFiles,
              activityTracker: tracker);
          addTearDown(cubit.close);

          await pressUpload(cubit);

          expect(cubit.state,
              UploadFailure(error: UploadErrors.drivePasswordChanged));
          expect(tracker.isUploading, isFalse);
        });

        test('refused on a drive that turns read-only just before sending',
            () async {
          clearInteractions(mockUploadRepository);
          var readOnly = false;
          when(() => mockProfileCubit!.isCurrentProfileArConnect())
              .thenAnswer((_) async {
            readOnly = true;
            return false;
          });
          addTearDown(() =>
              when(() => mockProfileCubit!.isCurrentProfileArConnect())
                  .thenAnswer((_) async => false));
          final cubit = getUploadCubitInstanceWith(tNoConflictingFiles,
              activityTracker: tracker, isReadOnly: (_) => readOnly);
          addTearDown(cubit.close);

          await pressUpload(cubit);

          expect(cubit.state, UploadFailure(error: UploadErrors.driveReadOnly));
          expect(tracker.isUploading, isFalse);
          nothingWasSent();
        });

        Future<UploadCubit> startedUpload() async {
          final cubit = getUploadCubitInstanceWith(tNoConflictingFiles,
              activityTracker: tracker);
          await cubit.startUploadPreparation();
          cubit.setUploadMethod(
            UploadMethod.turbo,
            UploadPaymentMethodInfo(
              uploadMethod: UploadMethod.turbo,
              costEstimateTurbo: costEstimate,
              costEstimateAr: costEstimate,
              hasNoTurboBalance: false,
              isTurboUploadPossible: true,
              arBalance: '0',
              sufficientArBalance: true,
              turboCredits: '0',
              sufficentCreditsBalance: true,
              freeStatus: FreeUploadStatus.free,
              totalSize: 1,
            ),
            true,
          );
          await cubit.startUpload(uploadPlanForAr: await plan());
          expect(tracker.isUploading, isTrue, reason: 'upload started');
          return cubit;
        }

        test('canceled', () async {
          when(() => controller.cancel()).thenAnswer((_) async {});
          final cubit = await startedUpload();
          onProgress!(UploadProgress.notStarted());
          await cubit.cancelUpload();
          expect(cubit.state, isA<UploadCanceled>());
          expect(tracker.isUploading, isFalse);
          await cubit.close();
        });

        test('failed', () async {
          final cubit = await startedUpload();
          onError!([]);
          expect(cubit.state, isA<UploadFailure>());
          expect(tracker.isUploading, isFalse);
          await cubit.close();
        });

        test('a failed cancel keeps it up, as the upload goes on', () async {
          when(() => controller.cancel()).thenThrow(Exception('no'));
          final cubit = await startedUpload();
          onProgress!(UploadProgress.notStarted());
          await cubit.cancelUpload();
          expect(
              cubit.state,
              isA<UploadFailure>()
                  .having((s) => s.error, 'error', UploadErrors.cancelFailed));
          expect(tracker.isUploading, isTrue);
          await cubit.close();
          expect(tracker.isUploading, isFalse, reason: 'dialog closed');
        });

        test('completed', () async {
          void Function(List<UploadTask>)? onDone;
          when(() => controller.onDone(any())).thenAnswer((i) {
            onDone =
                i.positionalArguments[0] as void Function(List<UploadTask>);
          });
          when(() => mockProfileCubit!.refreshBalance())
              .thenAnswer((_) async {});
          final cubit = await startedUpload();
          onDone!([]);
          await Future<void>.delayed(Duration.zero);
          expect(cubit.state, isA<UploadComplete>());
          expect(tracker.isUploading, isFalse);
          await cubit.close();
        });

        test('Re-upload after a failure raises it again until it ends',
            () async {
          final retry = Completer<void>();
          when(() => mockArDriveAuth.currentUser).thenReturn(getFakeUser());
          when(() => controller.retryFailedTasks(any(),
              mayProceed: any(named: 'mayProceed'),
              only: any(named: 'only'))).thenAnswer((_) => retry.future);
          final cubit = await startedUpload();
          onError!([]);
          expect(tracker.isUploading, isFalse);
          final retrying = cubit.retryUploads();
          expect(tracker.isUploading, isTrue);
          onError!([]);
          expect(tracker.isUploading, isFalse);
          retry.complete();
          await retrying;
          await cubit.close();
        });

        test('a retry refused while the try before finishes keeps it up',
            () async {
          when(() => mockArDriveAuth.currentUser).thenReturn(getFakeUser());
          when(() => controller.retryFailedTasks(any(),
                  mayProceed: any(named: 'mayProceed'),
                  only: any(named: 'only')))
              .thenThrow(PreviousAttemptStillRunning());
          final cubit = await startedUpload();
          onError!([]);
          await cubit.retryUploads();
          expect(
              cubit.state,
              isA<UploadFailure>().having(
                  (s) => s.lastTryStillFinishing, 'still finishing', isTrue));
          expect(tracker.isUploading, isTrue);
          await cubit.close();
          expect(tracker.isUploading, isFalse, reason: 'dialog closed');
        });

        test(
            'a retry that finished only the signed transactions ends saying '
            'the password was changed', () async {
          void Function(List<UploadTask>)? onDone;
          when(() => controller.onDone(any())).thenAnswer((i) {
            onDone =
                i.positionalArguments[0] as void Function(List<UploadTask>);
          });
          when(() => mockProfileCubit!.refreshBalance())
              .thenAnswer((_) async {});
          when(() => mockArDriveAuth.currentUser).thenReturn(getFakeUser());
          when(() => controller.retryFailedTasks(any(),
              mayProceed: any(named: 'mayProceed'),
              only: any(named: 'only'))).thenAnswer((_) async {});
          final cubit = await startedUpload();
          addTearDown(cubit.close);
          // The drive turned out private, its password changed since.
          await (db.update(db.drives)..where((d) => d.id.equals(tDriveId)))
              .write(const DrivesCompanion(
                  privacy: Value(DrivePrivacyTag.private)));
          addTearDown(() async {
            await db.driveDao.clearSessionMemory();
            await (db.update(db.drives)..where((d) => d.id.equals(tDriveId)))
                .write(const DrivesCompanion(
                    privacy: Value(DrivePrivacyTag.public)));
          });
          await db.driveDao.keepDriveKeyForSession(
              driveId: tDriveId,
              driveKey: DriveKey(SecretKey(List.filled(32, 7)), true));
          UploadTask file(UploadItem? item) => FileUploadTask(
                uploadItem: item,
                file: tNoConflictingFiles.first.ioFile,
                metadata: ARFSFileUploadMetadata(
                  size: 1,
                  lastModifiedDate: DateTime(2024),
                  dataContentType: 'text/plain',
                  driveId: tDriveId,
                  parentFolderId: tRootFolderId,
                  name: 'file',
                  id: 'file-id',
                  isPrivate: true,
                ),
                type: UploadType.d2n,
                encryptionKey: SecretKey(List.filled(32, 6)),
                uploadThumbnail: false,
              );
          cubit.emit(UploadFailure(
            error: UploadErrors.unknown,
            failedTasks: [
              file(TransactionUploadItem(
                  size: 1, data: _FakeTransactionResult())),
              file(null),
            ],
            controller: controller,
          ));

          await cubit.retryUploads();
          // The signed one fails again, alone, and is retried again.
          cubit.emit(UploadFailure(
            error: UploadErrors.unknown,
            failedTasks: [
              file(TransactionUploadItem(
                  size: 1, data: _FakeTransactionResult())),
            ],
            controller: controller,
          ));
          await cubit.retryUploads();
          onDone!([]);
          await Future<void>.delayed(Duration.zero);

          expect(cubit.state,
              UploadFailure(error: UploadErrors.drivePasswordChanged));
        });

        test('a cubit that never uploaded leaves it alone', () async {
          tracker.setUploading(true);
          await getUploadCubitInstanceWith([], activityTracker: tracker)
              .close();
          expect(tracker.isUploading, isTrue);
        });
      });

      // Broken since the warning was added: the first call left the
      // upload marked in progress, so "Upload anyway" did nothing.
      blocTest<UploadCubit, UploadState>(
        'Upload anyway, after the large Turbo upload warning, uploads once',
        setUp: () {
          clearInteractions(mockUploadRepository);
          when(() => mockProfileCubit!.checkIfWalletMismatch())
              .thenAnswer((_) async => false);
          when(() => mockUploadFileSizeChecker.hasFileAboveSizeLimit(
              files: any(named: 'files'))).thenAnswer((_) async => true);
          when(() => mockUploadRepository.uploadFiles(
                files: any(named: 'files'),
                targetDrive: any(named: 'targetDrive'),
                conflictingFiles: any(named: 'conflictingFiles'),
                licenseStateConfigured: any(named: 'licenseStateConfigured'),
                targetFolder: any(named: 'targetFolder'),
                uploadMethod: any(named: 'uploadMethod'),
                uploadThumbnail: any(named: 'uploadThumbnail'),
                paidBy: any(named: 'paidBy'),
                compressTextAndCode: any(named: 'compressTextAndCode'),
              )).thenAnswer((_) async => _MockUploadController());
        },
        tearDown: () {
          when(() => mockUploadFileSizeChecker.hasFileAboveSizeLimit(
              files: any(named: 'files'))).thenAnswer((_) async => false);
        },
        build: () => getUploadCubitInstanceWith(tNoConflictingFiles),
        act: (cubit) async {
          await cubit.startUploadPreparation();
          cubit.setUploadMethod(
            UploadMethod.turbo,
            UploadPaymentMethodInfo(
              uploadMethod: UploadMethod.turbo,
              costEstimateTurbo: costEstimate,
              costEstimateAr: costEstimate,
              hasNoTurboBalance: false,
              isTurboUploadPossible: true,
              arBalance: '0',
              sufficientArBalance: true,
              turboCredits: '0',
              sufficentCreditsBalance: true,
              freeStatus: FreeUploadStatus.free,
              totalSize: 1,
            ),
            true,
          );
          final uploadPlan = await plan();
          await cubit.startUpload(uploadPlanForAr: uploadPlan);
          expect(cubit.state, isA<UploadShowingWarning>());

          // Upload anyway, pressed twice.
          await Future.wait([
            cubit.startUpload(uploadPlanForAr: uploadPlan),
            cubit.startUpload(uploadPlanForAr: uploadPlan),
          ]);
        },
        verify: (_) {
          verify(() => mockUploadRepository.uploadFiles(
                files: any(named: 'files'),
                targetDrive: any(named: 'targetDrive'),
                conflictingFiles: any(named: 'conflictingFiles'),
                licenseStateConfigured: any(named: 'licenseStateConfigured'),
                targetFolder: any(named: 'targetFolder'),
                uploadMethod: any(named: 'uploadMethod'),
                uploadThumbnail: any(named: 'uploadThumbnail'),
                paidBy: any(named: 'paidBy'),
                compressTextAndCode: any(named: 'compressTextAndCode'),
              )).called(1);
        },
      );

      // Canceling sends a last progress update per task through a debounced
      // stream that flushes on close, so one can arrive after Canceled. It
      // used to bring the upload screen back; with isCanceling it would be
      // stuck on Canceling with a cancel that does nothing.
      test('a progress update after the cancel leaves it canceled', () async {
        final controller = _MockUploadController();
        void Function(UploadProgress)? onProgress;
        when(() => controller.onProgressChange(any())).thenAnswer((i) {
          onProgress = i.positionalArguments.single;
        });
        when(() => controller.cancel()).thenAnswer((_) async {});
        when(() => mockProfileCubit!.checkIfWalletMismatch())
            .thenAnswer((_) async => false);
        when(() => mockUploadRepository.uploadFiles(
              files: any(named: 'files'),
              targetDrive: any(named: 'targetDrive'),
              conflictingFiles: any(named: 'conflictingFiles'),
              licenseStateConfigured: any(named: 'licenseStateConfigured'),
              targetFolder: any(named: 'targetFolder'),
              uploadMethod: any(named: 'uploadMethod'),
              uploadThumbnail: any(named: 'uploadThumbnail'),
              paidBy: any(named: 'paidBy'),
              compressTextAndCode: any(named: 'compressTextAndCode'),
            )).thenAnswer((_) async => controller);
        final cubit = getUploadCubitInstanceWith(tNoConflictingFiles);
        addTearDown(cubit.close);
        await cubit.startUploadPreparation();
        cubit.setUploadMethod(
          UploadMethod.turbo,
          UploadPaymentMethodInfo(
            uploadMethod: UploadMethod.turbo,
            costEstimateTurbo: costEstimate,
            costEstimateAr: costEstimate,
            hasNoTurboBalance: false,
            isTurboUploadPossible: true,
            arBalance: '0',
            sufficientArBalance: true,
            turboCredits: '0',
            sufficentCreditsBalance: true,
            freeStatus: FreeUploadStatus.free,
            totalSize: 1,
          ),
          true,
        );
        await cubit.startUpload(uploadPlanForAr: await plan());
        onProgress!(UploadProgress.notStarted());
        expect(cubit.state, isA<UploadInProgress>());

        await cubit.cancelUpload();
        expect(cubit.state, isA<UploadCanceled>());
        onProgress!(UploadProgress.notStarted());
        await pumpEventQueue();

        expect(cubit.state, isA<UploadCanceled>());
      });

      blocTest<UploadCubit, UploadState>(
        'on another wallet, says so and uploads nothing',
        setUp: () {
          clearInteractions(mockUploadRepository);
          when(() => mockProfileCubit!.checkIfWalletMismatch())
              .thenAnswer((_) async => true);
        },
        build: () => getUploadCubitInstanceWith(tNoConflictingFiles),
        act: (cubit) async {
          await cubit.startUploadPreparation();
          await cubit.startUpload(uploadPlanForAr: await plan());
        },
        expect: () => <UploadState>[
          UploadPreparationInitialized(),
          UploadWalletMismatch(),
        ],
        verify: (_) {
          verifyZeroInteractions(mockUploadRepository);
        },
      );

      blocTest<UploadCubit, UploadState>(
        'when Wander is unavailable and the person cancels, uploads nothing '
        'and Upload works again',
        setUp: () {
          // The mocks outlive each test: only this one's calls count.
          clearInteractions(mockProfileCubit);
          clearInteractions(mockUploadRepository);
          when(() => mockProfileCubit!.checkIfWalletMismatch()).thenThrow(
            const ArConnectUnavailableException(
              ArConnectUnavailableReason.noAnswer,
            ),
          );
        },
        build: () => getUploadCubitInstanceWith(tNoConflictingFiles),
        act: (cubit) async {
          await cubit.startUploadPreparation();
          await cubit.startUpload(uploadPlanForAr: await plan());
          // Pressed again: asks again rather than doing nothing.
          await cubit.startUpload(uploadPlanForAr: await plan());
        },
        // Stays where Upload was pressed.
        expect: () => <UploadState>[UploadPreparationInitialized()],
        verify: (_) {
          verify(() => mockProfileCubit!.checkIfWalletMismatch()).called(2);
          verifyZeroInteractions(mockUploadRepository);
        },
      );
    });

    // A file chosen to upload as a manifest is read before anything is sent.
    // If it can't be read any more, the form ends on a failure it can close.
    blocTest<UploadCubit, UploadState>(
      'a manifest file that can no longer be read fails the upload',
      // The profile cubit mock is shared with the tests before this one.
      setUp: () => clearInteractions(mockProfileCubit!),
      build: () => getUploadCubitInstanceWith([
        UploadFile(ioFile: _UnreadableFile(), parentFolderId: tRootFolderId),
      ]),
      seed: () {
        final ready = _MockUploadReady();
        when(() => ready.copyWith(
            uploadFileAsCustomManifest:
                any(named: 'uploadFileAsCustomManifest'))).thenReturn(ready);
        return ready;
      },
      act: (cubit) async {
        cubit.setIsUploadingCustomManifest(true);
        await cubit.startUpload(uploadPlanForAr: _MockUploadPlan());
      },
      expect: () => [
        isA<UploadFailure>()
            .having((f) => f.error, 'error', UploadErrors.unknown),
      ],
      verify: (_) {
        verifyNever(() => mockProfileCubit!.checkIfWalletMismatch());
      },
    );

    // The manifest is read between the in-progress check and the upload, so
    // a second press while it was being read passed the check too, and the
    // file was uploaded twice.
    blocTest<UploadCubit, UploadState>(
      'a double press on a manifest upload starts it once',
      setUp: () {
        clearInteractions(mockProfileCubit!);
        // The first thing an upload that got past the check does. Stopping
        // there keeps this to the check itself.
        when(() => mockProfileCubit!.checkIfWalletMismatch())
            .thenAnswer((_) async => true);
      },
      build: () => getUploadCubitInstanceWith([
        UploadFile(ioFile: _SlowManifestFile(), parentFolderId: tRootFolderId),
      ]),
      seed: () {
        final ready = _MockUploadReady();
        when(() => ready.copyWith(
            uploadFileAsCustomManifest:
                any(named: 'uploadFileAsCustomManifest'))).thenReturn(ready);
        return ready;
      },
      act: (cubit) async {
        cubit.setIsUploadingCustomManifest(true);
        final uploadPlan = await UploadPlan.create(
          useTurbo: false,
          maxDataItemCount: 10,
          fileV2UploadHandles: {},
          fileDataItemUploadHandles: {},
          folderDataItemUploadHandles: {},
          turboUploadService: DontUseUploadService(),
        );
        await Future.wait([
          cubit.startUpload(uploadPlanForAr: uploadPlan),
          cubit.startUpload(uploadPlanForAr: uploadPlan),
        ]);
      },
      verify: (_) {
        verify(() => mockProfileCubit!.checkIfWalletMismatch()).called(1);
      },
    );

    // A failed read gives the upload back, so Upload works again.
    blocTest<UploadCubit, UploadState>(
      'a manifest that could not be read can be uploaded again',
      setUp: () {
        clearInteractions(mockProfileCubit!);
        when(() => mockProfileCubit!.checkIfWalletMismatch())
            .thenAnswer((_) async => true);
      },
      build: () => getUploadCubitInstanceWith([
        UploadFile(
          ioFile: _SlowManifestFile(failFirstRead: true),
          parentFolderId: tRootFolderId,
        ),
      ]),
      seed: () {
        final ready = _MockUploadReady();
        when(() => ready.copyWith(
            uploadFileAsCustomManifest:
                any(named: 'uploadFileAsCustomManifest'))).thenReturn(ready);
        return ready;
      },
      act: (cubit) async {
        cubit.setIsUploadingCustomManifest(true);
        final uploadPlan = await UploadPlan.create(
          useTurbo: false,
          maxDataItemCount: 10,
          fileV2UploadHandles: {},
          fileDataItemUploadHandles: {},
          folderDataItemUploadHandles: {},
          turboUploadService: DontUseUploadService(),
        );
        await cubit.startUpload(uploadPlanForAr: uploadPlan);
        await cubit.startUpload(uploadPlanForAr: uploadPlan);
      },
      verify: (_) {
        verify(() => mockProfileCubit!.checkIfWalletMismatch()).called(1);
      },
    );
  });

  group('compress text and code', () {
    AppConfig configWith({required bool compress}) => AppConfig(
          allowedDataItemSizeForTurbo: 1,
          stripePublishableKey: 'stripePublishableKey',
          defaultTurboUploadUrl: 'defaultTurboUploadUrl',
          arweaveGatewayForDataRequest: const SelectedGateway(
            label: 'Turbo Gateway',
            url: 'https://turbo-gateway.com',
          ),
          compressDeployments: compress,
        );

    Future<UploadFile> file(String name, String contentType) async =>
        UploadFile(
          ioFile: await IOFile.fromData(Uint8List.fromList([1, 2, 3]),
              name: name,
              lastModifiedDate: tDefaultDate,
              contentType: contentType),
          parentFolderId: tRootFolderId,
        );

    Future<UploadPlan> plan() => UploadPlan.create(
          useTurbo: false,
          maxDataItemCount: 10,
          fileV2UploadHandles: {},
          fileDataItemUploadHandles: {},
          folderDataItemUploadHandles: {},
          turboUploadService: DontUseUploadService(),
        );

    late _MockUploadController controller;

    setUp(() {
      controller = _MockUploadController();
      when(() => controller.onError(any())).thenAnswer((_) {});
      when(() => controller.onProgressChange(any())).thenAnswer((_) {});
      when(() => mockUploadFileSizeChecker.hasFileAboveWarningSizeLimit(
          files: any(named: 'files'))).thenAnswer((_) async => false);
      when(() => mockProfileCubit!.checkIfWalletMismatch())
          .thenAnswer((_) async => false);
      when(() => mockProfileCubit!.isCurrentProfileArConnect())
          .thenAnswer((_) async => false);
      when(() => mockArDriveAuth.getWalletAddress())
          .thenAnswer((_) async => tWalletAddress);
      when(() => mockUploadRepository.uploadFiles(
            files: any(named: 'files'),
            targetDrive: any(named: 'targetDrive'),
            conflictingFiles: any(named: 'conflictingFiles'),
            licenseStateConfigured: any(named: 'licenseStateConfigured'),
            targetFolder: any(named: 'targetFolder'),
            uploadMethod: any(named: 'uploadMethod'),
            uploadThumbnail: any(named: 'uploadThumbnail'),
            paidBy: any(named: 'paidBy'),
            compressTextAndCode: any(named: 'compressTextAndCode'),
          )).thenAnswer((_) async => controller);
    });

    tearDown(() async {
      // Back to what the rest of the file runs on.
      when(() => mockConfigService.config)
          .thenReturn(configWith(compress: false));
      await (db.update(db.drives)..where((d) => d.id.equals(tDriveId)))
          .write(const DrivesCompanion(privacy: Value('public')));
    });

    Future<UploadCubit> prepared({
      required bool switchOn,
      bool isPrivate = false,
      List<UploadFile>? files,
    }) async {
      when(() => mockConfigService.config)
          .thenReturn(configWith(compress: switchOn));
      await (db.update(db.drives)..where((d) => d.id.equals(tDriveId))).write(
          DrivesCompanion(privacy: Value(isPrivate ? 'private' : 'public')));
      final cubit = getUploadCubitInstanceWith(
          files ?? [await file('app.js', 'text/javascript')]);
      await cubit.startUploadPreparation();
      return cubit;
    }

    test('is offered on a public drive with the switch on and a js file',
        () async {
      final cubit = await prepared(switchOn: true);
      expect(cubit.compressionOffered, isTrue);
      // Never on by itself.
      expect(cubit.compressTextAndCode, isFalse);
    });

    test('is not offered with the switch off', () async {
      final cubit = await prepared(switchOn: false);
      expect(cubit.compressionOffered, isFalse);
      cubit.changeCompressTextAndCode(true);
      expect(cubit.compressTextAndCode, isFalse);
    });

    test('is offered on a private drive, and off by default', () async {
      final cubit = await prepared(switchOn: true, isPrivate: true);
      expect(cubit.targetDriveIsPrivate, isTrue);
      expect(cubit.compressionOffered, isTrue);
      expect(cubit.compressTextAndCode, isFalse);
      cubit.changeCompressTextAndCode(true);
      expect(cubit.compressTextAndCode, isTrue);
    });

    test('is not offered when nothing would compress', () async {
      final cubit = await prepared(
        switchOn: true,
        files: [await file('photo.png', 'image/png')],
      );
      expect(cubit.compressionOffered, isFalse);
    });

    test('is withdrawn when skipping conflicts leaves nothing to compress',
        () async {
      // `${tRootFolderId}1` already exists in the folder (addTestFilesToDb),
      // so it is the conflicting file; the png alone would not compress.
      final cubit = await prepared(
        switchOn: true,
        files: [
          await file('${tRootFolderId}1', 'text/javascript'),
          await file('photo.png', 'image/png'),
        ],
      );
      expect(cubit.compressionOffered, isTrue);
      cubit.changeCompressTextAndCode(true);

      await cubit.checkConflicts();
      await cubit.prepareUploadPlanAndCostEstimates(
          uploadAction: UploadActions.skip);

      expect(cubit.compressionOffered, isFalse);
      expect(cubit.compressTextAndCode, isFalse);
    });

    test('the choice is remembered by the cubit while the review is open',
        () async {
      final cubit = await prepared(switchOn: true);
      cubit.changeCompressTextAndCode(true);
      expect(cubit.compressTextAndCode, isTrue);
      cubit.changeCompressTextAndCode(false);
      expect(cubit.compressTextAndCode, isFalse);
    });

    Future<bool?> uploadedWith({required bool choose}) async {
      final cubit = await prepared(switchOn: true);
      if (choose) cubit.changeCompressTextAndCode(true);
      cubit.setUploadMethod(
        UploadMethod.turbo,
        UploadPaymentMethodInfo(
          uploadMethod: UploadMethod.turbo,
          costEstimateTurbo: costEstimate,
          costEstimateAr: costEstimate,
          hasNoTurboBalance: false,
          isTurboUploadPossible: true,
          arBalance: '0',
          sufficientArBalance: true,
          turboCredits: '0',
          sufficentCreditsBalance: true,
          freeStatus: FreeUploadStatus.free,
          totalSize: 1,
        ),
        true,
      );
      await cubit.startUpload(uploadPlanForAr: await plan());
      return verify(() => mockUploadRepository.uploadFiles(
            files: any(named: 'files'),
            targetDrive: any(named: 'targetDrive'),
            conflictingFiles: any(named: 'conflictingFiles'),
            licenseStateConfigured: any(named: 'licenseStateConfigured'),
            targetFolder: any(named: 'targetFolder'),
            uploadMethod: any(named: 'uploadMethod'),
            uploadThumbnail: any(named: 'uploadThumbnail'),
            paidBy: any(named: 'paidBy'),
            compressTextAndCode: captureAny(named: 'compressTextAndCode'),
          )).captured.single as bool?;
    }

    test('an upload with the toggle on asks the repository to compress',
        () async {
      expect(await uploadedWith(choose: true), isTrue);
    });

    test('an upload with the toggle left alone does not', () async {
      expect(await uploadedWith(choose: false), isFalse);
    });
  });
}

/// A file chosen to upload as a manifest whose read takes a moment, as a
/// real one's does: long enough for a second press to land during it.
class _SlowManifestFile extends Fake implements IOFile {
  _SlowManifestFile({this.failFirstRead = false});

  final bool failFirstRead;
  var _reads = 0;

  @override
  String get name => 'manifest.json';

  @override
  String get path => 'manifest.json';

  @override
  DateTime get lastModifiedDate => DateTime(2026);

  @override
  Future<Uint8List> readAsBytes() async {
    _reads++;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    if (failFirstRead && _reads == 1) {
      throw Exception('NotReadableError');
    }
    return Uint8List.fromList('{"manifest":"arweave/paths"}'.codeUnits);
  }
}

class _MockUploadReady extends Mock implements UploadReady {}

class _MockUploadPlan extends Mock implements UploadPlan {}

/// A chosen file the browser can no longer read.
class _UnreadableFile extends Fake implements IOFile {
  @override
  String get name => 'manifest.json';

  @override
  String get path => 'manifest.json';

  @override
  DateTime get lastModifiedDate => DateTime(2026);

  @override
  Future<Uint8List> readAsBytes() =>
      Future.error(Exception('NotReadableError'));
}

class _MockUploadController extends Mock implements UploadController {}

FileEntry _manifestEntry(String name) => FileEntry(
      id: name,
      driveId: 'drive',
      parentFolderId: 'root',
      name: name,
      dataTxId: 'tx-$name',
      size: 100,
      lastModifiedDate: DateTime(2026),
      dateCreated: DateTime(2026),
      lastUpdated: DateTime(2026),
      dataContentType: 'application/x.arweave-manifest+json',
      isHidden: false,
      path: '',
    );

class _FakeTransactionResult extends Fake implements TransactionResult {}
