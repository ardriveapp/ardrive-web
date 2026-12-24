import 'dart:async';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/upload/models/upload_file.dart';
import 'package:ardrive/blocs/upload/models/upload_plan.dart';
import 'package:ardrive/blocs/upload/models/web_folder.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart';
import 'package:ardrive/blocs/upload/upload_handles/handles.dart';
import 'package:ardrive/core/upload/cost_calculator.dart';
import 'package:ardrive/entities/constants.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/turbo/models/free_upload_status.dart';
import 'package:ardrive/turbo/models/turbo_free_allowance.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/turbo/turbo.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/filesize.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/size_utils.dart';
import 'package:ardrive/utils/upload_plan_utils.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart'
    show d2nThumbnailAllowance;
import 'package:arweave/arweave.dart';
import 'package:tuple/tuple.dart';

import '../../turbo/services/payment_service.dart';

class ArDriveUploaderFromHandles {
  final BundleUploader _bundleUploader;
  final FileV2Uploader _fileV2Uploader;
  final Future<void> Function(BundleUploadHandle handle) _prepareBundle;
  final Future<void> Function(FileV2UploadHandle handle) _prepareFile;
  final Future<void> Function(BundleUploadHandle handle) _onFinishBundleUpload;
  final Future<void> Function(FileV2UploadHandle handle) _onFinishFileUpload;
  final Future<void> Function(BundleUploadHandle handle, Object error)
      _onUploadBundleError;
  final Future<void> Function(FileV2UploadHandle handle, Object error)
      _onUploadFileError;

  ArDriveUploaderFromHandles({
    required BundleUploader bundleUploader,
    required FileV2Uploader fileV2Uploader,
    required Future<void> Function(BundleUploadHandle handle) prepareBundle,
    required Future<void> Function(FileV2UploadHandle handle) prepareFile,
    required Future<void> Function(BundleUploadHandle handle)
        onFinishBundleUpload,
    required Future<void> Function(FileV2UploadHandle handle)
        onFinishFileUpload,
    required Future<void> Function(BundleUploadHandle handle, Object error)
        onUploadBundleError,
    required Future<void> Function(FileV2UploadHandle handle, Object error)
        onUploadFileError,
  })  : _bundleUploader = bundleUploader,
        _fileV2Uploader = fileV2Uploader,
        _prepareBundle = prepareBundle,
        _prepareFile = prepareFile,
        _onFinishBundleUpload = onFinishBundleUpload,
        _onFinishFileUpload = onFinishFileUpload,
        _onUploadBundleError = onUploadBundleError,
        _onUploadFileError = onUploadFileError;

  Stream<double> uploadFromHandles({
    List<BundleUploadHandle> bundleHandles = const [],
    List<FileV2UploadHandle> fileV2Handles = const [],
    bool enableLogs = true,
  }) async* {
    final List<double> progresses = List.filled(
      bundleHandles.length + fileV2Handles.length,
      0.0,
    );

    int index = 0;

    for (final bundleHandle in bundleHandles) {
      try {
        await _prepareBundle(bundleHandle);
      } catch (e) {
        logger.e('Error preparing bundle', e);
        _onUploadBundleError(bundleHandle, e);
        return;
      }

      Stopwatch stopwatch = Stopwatch()..start();
      int dataSize = bundleHandle.size;

      await for (var progress in _uploadItem(
        index: index++,
        itemHandle: bundleHandle,
        upload: _bundleUploader.upload,
        onFinishUpload: _onFinishBundleUpload,
        onUploadError: _onUploadBundleError,
        dispose: (handle) =>
            handle.clearBundleData(useTurbo: _bundleUploader.useTurbo),
      )) {
        progresses[progress.item1] = progress.item2;
        yield progresses.reduce((a, b) => a + b) / progresses.length;
      }

      stopwatch.stop();

      if (enableLogs) {
        final elapsedSeconds = stopwatch.elapsedMilliseconds / 1000.0;
        final uploadSpeed = dataSize / elapsedSeconds;

        logger.i('Total time elapsed: $elapsedSeconds seconds. '
            'Average upload speed: ${filesize(uploadSpeed.toInt())}/sec');
      }
    }

    for (final fileV2Handle in fileV2Handles) {
      logger.i('Uploading fileV2Handle...');

      try {
        await _prepareFile(fileV2Handle);
      } catch (e) {
        logger.e('Error preparing file', e);
        _onUploadFileError(fileV2Handle, e);
        return;
      }

      final stopwatch = Stopwatch()..start();

      final dataSize = fileV2Handle.size;

      await for (var progress in _uploadItem(
        index: index++,
        itemHandle: fileV2Handle,
        upload: _fileV2Uploader.upload,
        onFinishUpload: _onFinishFileUpload,
        onUploadError: _onUploadFileError,
        dispose: (handle) => handle.dispose(),
      )) {
        progresses[progress.item1] = progress.item2;
        yield progresses.reduce((a, b) => a + b) / progresses.length;
      }

      stopwatch.stop();

      if (enableLogs) {
        final elapsedSeconds = stopwatch.elapsedMilliseconds / 1000.0;
        final uploadSpeed = dataSize / elapsedSeconds;

        logger.i('Total time elapsed: $elapsedSeconds seconds '
            'Average upload speed: ${filesize(uploadSpeed.toInt())}/sec');
      }
    }
  }

  Stream<Tuple2<int, double>> _uploadItem<T>({
    required T itemHandle,
    required int index,
    required Stream<double> Function(T handle) upload,
    required Future<void> Function(T handle) onFinishUpload,
    required Future<void> Function(T handle, Object error) onUploadError,
    required void Function(T handle) dispose,
  }) async* {
    try {
      await for (var progress in upload(itemHandle).handleError((e, s) {
        logger.e('[UPLOADER]: Handling error on ArDriveUploader', e, s);

        onUploadError(itemHandle, e).then((value) => dispose(itemHandle));

        // Breaks the upload
        throw e;
      })) {
        yield Tuple2(index, progress);
      }

      logger.i('[UPLOADER]: Finished uploading item handle '
          '[UPLOADER]: Disposing item handle');

      onFinishUpload(itemHandle).then((value) => dispose(itemHandle));
    } catch (e, stacktrace) {
      logger.e(
        '[UPLOADER]: Disposing item handleError in ${itemHandle.toString()} upload',
        e,
        stacktrace,
      );

      onUploadError(itemHandle, e);

      rethrow;
    }
  }
}

class BundleUploader extends Uploader<BundleUploadHandle> {
  final TurboUploader _turbo;
  final ArweaveBundleUploader _arweave;
  final bool useTurbo;

  late Uploader _uploader;

  BundleUploader(this._turbo, this._arweave, this.useTurbo) {
    logger.i('Creating BundleUploader');

    if (useTurbo) {
      logger.i('Using TurboUploader');

      _uploader = _turbo;
    } else {
      logger.i('Using ArweaveBundleUploader');

      _uploader = _arweave;
    }
  }

  @override
  Stream<double> upload(BundleUploadHandle handle) async* {
    yield* _uploader.upload(handle);
  }

  @override
  String toString() {
    return 'BundleUploader{_turbo: $_turbo, _arweave: $_arweave, _useTurbo: $useTurbo}';
  }
}

abstract class Uploader<T extends UploadHandle> {
  Stream<double> upload(
    T handle,
  );
}

class TurboUploader implements Uploader<BundleUploadHandle> {
  final TurboUploadService _turbo;
  final Wallet _wallet;

  TurboUploader(this._turbo, this._wallet);

  @override
  Stream<double> upload(handle) async* {
    yield* _turbo
        .postDataItemWithProgress(
            dataItem: handle.bundleDataItem, wallet: _wallet)
        .map((progress) {
      handle.setUploadProgress(progress);
      return progress;
    });
  }
}

class ArweaveBundleUploader implements Uploader<BundleUploadHandle> {
  final Arweave _arweave;

  ArweaveBundleUploader(this._arweave);

  @override
  Stream<double> upload(handle) async* {
    yield* _arweave.transactions
        .upload(handle.bundleTx,
            maxConcurrentUploadCount: maxConcurrentUploadCount)
        .map((upload) {
      handle.setUploadProgress(upload.progress);
      return upload.progress;
    });
  }
}

class FileV2Uploader implements Uploader<FileV2UploadHandle> {
  final Arweave _arweave;
  final ArweaveService _arweaveService;

  FileV2Uploader(this._arweave, this._arweaveService);

  @override
  Stream<double> upload(handle) async* {
    await _arweaveService
        .postTx(handle.entityTx)
        .onError((error, stackTrace) => handle.hasError = true);

    yield* _arweave.transactions
        .upload(handle.dataTx, maxConcurrentUploadCount: 1)
        .map((upload) {
      handle.uploadProgress = upload.progress;
      return upload.progress;
    });
  }
}

class UploadPreparer {
  final UploadPlanUtils _uploadPlanUtils;

  UploadPreparer({
    required UploadPlanUtils uploadPlanUtils,
  }) : _uploadPlanUtils = uploadPlanUtils;

  Future<UploadPlansPreparation> prepareFileUpload(UploadParams params) async {
    // Create both upload plans in parallel — they're independent.
    final plans = await Future.wait([
      _mountUploadPlan(params: params, method: UploadMethod.ar),
      _mountUploadPlan(params: params, method: UploadMethod.turbo),
    ]);

    return UploadPlansPreparation(
      uploadPlanForAr: plans[0],
      uploadPlanForTurbo: plans[1],
    );
  }

  Future<UploadPlan> _mountUploadPlan({
    required UploadParams params,
    required UploadMethod method,
  }) async {
    final uploadPlan = await _uploadPlanUtils.filesToUploadPlan(
      targetFolder: params.targetFolder,
      targetDrive: params.targetDrive,
      files: params.files,
      cipherKey: params.user.cipherKey,
      wallet: params.user.wallet,
      conflictingFiles: params.conflictingFiles,
      foldersByPath: params.foldersByPath,
      useTurbo: method == UploadMethod.turbo,
    );

    return uploadPlan;
  }
}

class UploadPaymentEvaluator {
  final TurboBalanceRetriever _turboBalanceRetriever;
  final UploadCostEstimateCalculatorForAR _uploadCostEstimateCalculatorForAR;
  final TurboUploadCostCalculator _turboUploadCostCalculator;
  final ArDriveAuth _auth;
  final SizeUtils sizeUtils = SizeUtils();
  final AppConfig _appConfig;
  final TurboUploadService? _turboUploadService;

  UploadPaymentEvaluator({
    required TurboBalanceRetriever turboBalanceRetriever,
    required UploadCostEstimateCalculatorForAR
        uploadCostEstimateCalculatorForAR,
    required ArDriveAuth auth,
    required TurboUploadCostCalculator turboUploadCostCalculator,
    required AppConfig appConfig,
    TurboUploadService? turboUploadService,
  })  : _turboBalanceRetriever = turboBalanceRetriever,
        _appConfig = appConfig,
        _uploadCostEstimateCalculatorForAR = uploadCostEstimateCalculatorForAR,
        _auth = auth,
        _turboUploadService = turboUploadService,
        _turboUploadCostCalculator = turboUploadCostCalculator;

  /// The maximum size, in bytes, of an item eligible for a free Turbo upload.
  /// Prefers the server-reported value from GET /v1/info (via the upload
  /// service); falls back to the config value when no service is wired.
  int get _maxFreeItemBytes =>
      _turboUploadService?.maxFreeItemSizeBytes ??
      _appConfig.allowedDataItemSizeForTurbo;

  /// Even if this feature flag is off, it will be possible to upload using turbo
  /// for free files
  bool get _canUseTurbo => _appConfig.useTurboUpload;
  bool _isTurboAvailableToUploadAllFiles = true;

  Future<UploadPaymentInfo> getUploadPaymentInfoForEntities({
    required DataItem dataItem,
  }) async {
    final dataItemSize = dataItem.getSize();

    UploadMethod uploadMethod;

    int totalSize = 0;

    TurboBalanceInterface turboBalance;

    // Each preparation asks again: one failed lookup must not leave Turbo off
    // for the rest of the session.
    _isTurboAvailableToUploadAllFiles = true;

    // Only needs the wallet, so start it now and let it run concurrently with
    // the balance and cost round-trips below — it is awaited where the free
    // status is computed. getFreeAllowance never throws (see its wrapper), so
    // an in-flight future here cannot become an unhandled rejection.
    final freeAllowanceFuture = getFreeAllowance();

    turboBalance = await _getTurboBalance(canUseTurbo: _canUseTurbo);
    final turboCostEstimate = await _turboUploadCostCalculator.calculateCost(
      totalSize: dataItemSize,
    );

    /// Calculate the upload cost with AR (D2N). If the gateway is
    /// unavailable, fall back to a zero estimate so the modal can still
    /// show Turbo as an option instead of crashing entirely.
    UploadCostEstimate arCostEstimate;
    try {
      arCostEstimate = await _uploadCostEstimateCalculatorForAR.calculateCost(
        totalSize: dataItemSize,
      );
    } catch (e) {
      logger.e('Failed to get AR cost estimate, falling back to zero', e);
      arCostEstimate = UploadCostEstimate.zero();
    }

    final allowedDataItemSizeForTurbo = _maxFreeItemBytes;

    /// An item is free only if it is both small enough to qualify AND the
    /// wallet still has free allowance to cover it. Size alone would promise
    /// "free" to a user whose pool is used up, and then fail with a 402.
    final freeAllowance = await freeAllowanceFuture;
    final freeStatus = freeUploadStatusFor(
      isSizeEligible: dataItemSize <= allowedDataItemSizeForTurbo,
      byteCount: dataItemSize,
      allowance: freeAllowance,
      // An allowance that could not be read is not a promise of free: the
      // price shows instead.
      unknownIsFree: false,
    );

    uploadMethod = await _determineUploadMethod(
      turboBalance.balance,
      dataItemSize,
      allowedDataItemSizeForTurbo,
      _isTurboAvailableToUploadAllFiles,
      freeAllowance,
      unknownAllowanceIsFree: false,
    );

    return UploadPaymentInfo(
      isTurboAvailable: _isTurboAvailableToUploadAllFiles,
      defaultPaymentMethod: uploadMethod,
      isUploadEligibleToTurbo: true,
      arCostEstimate: arCostEstimate,
      turboCostEstimate: turboCostEstimate,
      freeStatus: freeStatus,
      totalSize: totalSize,
      turboBalance: turboBalance,
    );
  }

  Future<UploadPaymentInfo> getUploadPaymentInfoForUploadPlans({
    required UploadPlan uploadPlanForAR,
    required UploadPlan uploadPlanForTurbo,
  }) async {
    UploadMethod uploadMethod;

    int totalSize = 0;

    TurboBalanceInterface turboBalance;

    // Each preparation asks again. This used to stay false for the rest of the
    // session after one failed price or balance request, so trying again
    // could never bring Turbo back.
    _isTurboAvailableToUploadAllFiles = true;

    // Whether Turbo's price or the balance could not be read, for this
    // preparation only: preparations can overlap, so it is not a field.
    var turboUnreachable = false;

    // Only needs the wallet, so start it now and let it run concurrently with
    // the balance, size and cost round-trips below — it is awaited where the
    // free status is computed. getFreeAllowance never throws (see its
    // wrapper), so an in-flight future here cannot become an unhandled
    // rejection.
    final freeAllowanceFuture = getFreeAllowance();

    // Fetch turbo balance and compute AR sizes in parallel — these are
    // independent operations (1 network call + 2 local computations). If the
    // balance call fails turbo is marked unavailable inside _getTurboBalance.
    final parallelResults = await Future.wait([
      _getTurboBalance(
        canUseTurbo: _canUseTurbo,
        onFailure: () => turboUnreachable = true,
      ),
      d2nTransactionSizes(uploadPlanForAR),
    ]);
    turboBalance = parallelResults[0] as TurboBalanceInterface;
    final arTransactionSizes = parallelResults[1] as List<int>;
    final arSize = arTransactionSizes.fold(0, (sum, size) => sum + size);

    bool isUploadEligibleToTurbo =
        uploadPlanForTurbo.fileV2UploadHandles.isEmpty &&
            uploadPlanForTurbo.bundleUploadHandles.isNotEmpty;

    UploadCostEstimate turboCostEstimate = UploadCostEstimate.zero();

    int turboBundleSizes = 0;

    // Calculate AR and Turbo costs in parallel — they're independent.
    final arCostFuture = () async {
      try {
        // Each transaction on its own, as each is paid for. A price that
        // cannot be read leaves the whole estimate at zero, which the wallet
        // cannot pay: never a total that is missing a transaction.
        return await _uploadCostEstimateCalculatorForAR
            .calculateCostOfTransactions(arTransactionSizes);
      } catch (e) {
        logger.e('Failed to get AR cost estimate, falling back to zero', e);
        return UploadCostEstimate.zero();
      }
    }();

    Future<UploadCostEstimate>? turboCostFuture;
    if (isUploadEligibleToTurbo) {
      turboBundleSizes = await sizeUtils
          .getSizeOfAllBundles(uploadPlanForTurbo.bundleUploadHandles);
      turboCostFuture = () async {
        try {
          return await _turboUploadCostCalculator.calculateCost(
            totalSize: turboBundleSizes,
          );
        } catch (e) {
          logger.w('Could not get the Turbo price for this upload: $e');
          _isTurboAvailableToUploadAllFiles = false;
          turboUnreachable = true;
          return UploadCostEstimate.zero();
        }
      }();
    }

    // Await both cost calculations (they've been running in parallel). The AR
    // future already falls back to a zero estimate on gateway failure so the
    // modal can still offer Turbo instead of crashing.
    UploadCostEstimate arCostEstimate = await arCostFuture;
    if (turboCostFuture != null) {
      turboCostEstimate = await turboCostFuture;
    }

    final freeAllowance = await freeAllowanceFuture;

    /// Every item being small enough is not sufficient — the wallet's free
    /// pool has to cover the whole upload too. When it does not, we report the
    /// upload as exceeding the allowance rather than guessing how much of it
    /// ends up free: Turbo decides that server-side and does not expose the
    /// split (see [freeUploadStatusFor]).
    var freeStatus = FreeUploadStatus.notEligible;

    if (isUploadEligibleToTurbo) {
      final allowedDataItemSizeForTurbo = _maxFreeItemBytes;

      freeStatus = freeUploadStatusFor(
        isSizeEligible: uploadPlanForTurbo.bundleUploadHandles.every(
          (bundle) => bundle.fileDataItemUploadHandles.every(
            (file) => file.size <= allowedDataItemSizeForTurbo,
          ),
        ),
        byteCount: turboBundleSizes,
        allowance: freeAllowance,
        // An allowance that could not be read is not a promise: the upload
        // review shows the price instead, and never starts an upload that
        // is neither free nor paid for.
        unknownIsFree: false,
      );
    }

    final isFreeUploadPossibleUsingTurbo = freeStatus == FreeUploadStatus.free;

    // Checking isFreeUploadPossibleUsingTurbo uses the 100KB file size check
    // against the date, but using _determineUploadMethod() additionally uses the
    // Turbo bundle headers as part of the size check. A 100KB file might be
    // larger than _appConfig.allowedDataItemSizeForTurbo due to the headers,
    // so we need to catch that here.
    uploadMethod = isFreeUploadPossibleUsingTurbo
        ? UploadMethod.turbo
        : await _determineUploadMethod(
            turboBalance.balance,
            turboBundleSizes,
            _maxFreeItemBytes,
            _isTurboAvailableToUploadAllFiles,
            freeAllowance,
            unknownAllowanceIsFree: false,
          );

    if (uploadMethod == UploadMethod.turbo) {
      totalSize = turboBundleSizes;
    } else if (uploadMethod == UploadMethod.ar) {
      totalSize = arSize;
    }

    logger.d('Upload payment info prepared with method: $uploadMethod, '
        'total size: $totalSize, turbo balance: $turboBalance');
    return UploadPaymentInfo(
      isTurboAvailable: _isTurboAvailableToUploadAllFiles,
      defaultPaymentMethod: uploadMethod,
      isUploadEligibleToTurbo: isUploadEligibleToTurbo,
      arCostEstimate: arCostEstimate,
      turboCostEstimate: turboCostEstimate,
      freeStatus: freeStatus,
      totalSize: totalSize,
      turboBalance: turboBalance,
      turboUnreachable: isUploadEligibleToTurbo && turboUnreachable,
    );
  }

  /// The maximum size of an item eligible for a free upload, preferring
  /// Turbo's server-reported value over the static config one.
  int get maxFreeItemBytes => _maxFreeItemBytes;

  /// The wallet's remaining free-upload allowance for this preparation.
  ///
  /// Deliberately NOT gated on [_canUseTurbo]: free uploads bypass the turbo
  /// feature flag (see [_canUseTurbo]), so an upload that can still go over
  /// Turbo for free must have its free-ness checked against the allowance
  /// even when the flag is off. Gating this was the last place "free" was
  /// promised without verifying the allowance. Fetched per preparation rather
  /// than cached like the item-size limit: the limit is static server config,
  /// but the allowance is mutable per-wallet state that other devices and
  /// uploads consume. Never throws — see
  /// [TurboBalanceRetriever.getFreeAllowance].
  Future<TurboFreeAllowance> getFreeAllowance() =>
      _turboBalanceRetriever.getFreeAllowance(_auth.currentUser.wallet);

  Future<TurboBalanceInterface> _getTurboBalance({
    required bool canUseTurbo,
    void Function()? onFailure,
  }) async {
    if (!canUseTurbo) {
      _isTurboAvailableToUploadAllFiles = false;
      return TurboBalanceInterface(
        balance: BigInt.zero,
        paidBy: [],
      );
    }

    try {
      return await _turboBalanceRetriever
          .getBalanceAndPaidBy(_auth.currentUser.wallet);
    } catch (e, stacktrace) {
      logger.e(
        'An error occurred while getting the turbo balance',
        e,
        stacktrace,
      );
      _isTurboAvailableToUploadAllFiles = false;
      onFailure?.call();
      return TurboBalanceInterface(
        balance: BigInt.zero,
        paidBy: [],
      );
    }
  }

  Future<UploadMethod> _determineUploadMethod(
    BigInt turboBalance,
    int turboBundleSizes,
    int allowedSizeForTurbo,
    bool isTurboAvailableToUploadAllFiles,
    TurboFreeAllowance freeAllowance, {
    bool unknownAllowanceIsFree = true,
  }) async {
    bool isFreeUploadPossibleUsingTurbo =
        turboBundleSizes <= allowedSizeForTurbo &&
            (freeAllowance.isKnown || unknownAllowanceIsFree) &&
            freeAllowance.covers(turboBundleSizes);

    if (isFreeUploadPossibleUsingTurbo) {
      return UploadMethod.turbo;
    }

    try {
      final turboCostEstimate = await _turboUploadCostCalculator.calculateCost(
        totalSize: turboBundleSizes,
      );

      if ((isTurboAvailableToUploadAllFiles &&
              turboBalance >= turboCostEstimate.totalCost) ||
          isFreeUploadPossibleUsingTurbo) {
        return UploadMethod.turbo;
      } else {
        return UploadMethod.ar;
      }
    } catch (e) {
      _isTurboAvailableToUploadAllFiles = false;

      return UploadMethod.ar;
    }
  }
}

class UploadPreparation {
  final UploadPlansPreparation uploadPlansPreparation;
  final UploadPaymentInfo uploadPaymentInfo;

  UploadPreparation({
    required this.uploadPlansPreparation,
    required this.uploadPaymentInfo,
  });
}

/// The size of each network transaction an upload paid from the wallet
/// sends, as [plan] has them: each bundle, with what the quote allows for its
/// images' thumbnails (see [d2nThumbnailAllowance]), then each file too large
/// to bundle, as its data and its metadata.
Future<List<int>> d2nTransactionSizes(UploadPlan plan) async => [
      for (final bundle in plan.bundleUploadHandles)
        await bundle.computeBundleSize() +
            [
              for (final file in bundle.fileDataItemUploadHandles)
                _thumbnailBytes(file.entity.dataContentType),
            ].fold(0, (sum, bytes) => sum + bytes),
      for (final file in plan.fileV2UploadHandles.values) ...[
        file.getFileDataSize(),
        file.getMetadataJSONSize(),
      ],
    ];

/// The bytes a file's thumbnails add to its bundle: their data, and an entry
/// in the bundle's header for each of the two.
int _thumbnailBytes(String? contentType) {
  final allowance = d2nThumbnailAllowance(contentType);
  return allowance == 0 ? 0 : allowance + 2 * 64;
}

class UploadPaymentInfo {
  final UploadMethod defaultPaymentMethod;
  final bool isUploadEligibleToTurbo;
  final bool isTurboAvailable;
  final UploadCostEstimate arCostEstimate;
  final UploadCostEstimate turboCostEstimate;
  final int totalSize;
  final TurboBalanceInterface turboBalance;

  /// Whether this upload is free, and if not, why not. Single source of truth
  /// for the booleans below, which cannot therefore contradict each other.
  final FreeUploadStatus freeStatus;

  /// Turbo's price for this upload, or the wallet's balance, could not be
  /// read. [turboCostEstimate] is then a zero placeholder and
  /// [turboBalance] may be one too, so neither may be shown or compared.
  final bool turboUnreachable;

  UploadPaymentInfo({
    required this.defaultPaymentMethod,
    required this.isUploadEligibleToTurbo,
    required this.arCostEstimate,
    required this.turboCostEstimate,
    required this.freeStatus,
    required this.totalSize,
    required this.isTurboAvailable,
    required this.turboBalance,
    this.turboUnreachable = false,
  });

  bool get isFreeUploadPossibleUsingTurbo =>
      freeStatus == FreeUploadStatus.free;

  /// Would have been free on size, but the wallet's allowance is known to be
  /// used up. False when the allowance simply could not be determined.
  bool get isFreeAllowanceExhausted =>
      freeStatus == FreeUploadStatus.allowanceUsedUp;

  /// Every item is small enough to qualify, regardless of allowance left.
  bool get isSizeEligibleForFree => freeStatus != FreeUploadStatus.notEligible;
}

class UploadPlansPreparation {
  final UploadPlan uploadPlanForAr;
  final UploadPlan uploadPlanForTurbo;

  UploadPlansPreparation({
    required this.uploadPlanForAr,
    required this.uploadPlanForTurbo,
  });
}

class ArDriveUploadPreparationManager {
  final UploadPreparer _uploadPreparer;
  final UploadPaymentEvaluator _uploadPaymentEvaluator;

  ArDriveUploadPreparationManager({
    required UploadPreparer uploadPreparer,
    required UploadPaymentEvaluator uploadPreparePaymentOptions,
  })  : _uploadPreparer = uploadPreparer,
        _uploadPaymentEvaluator = uploadPreparePaymentOptions;

  /// The wallet's remaining free-upload allowance, for callers that decide
  /// free-vs-paid themselves instead of going through [prepareUpload].
  /// Returns [TurboFreeAllowance.unknown] rather than throwing.
  Future<TurboFreeAllowance> getFreeAllowance() =>
      _uploadPaymentEvaluator.getFreeAllowance();

  /// The maximum size of an item eligible for a free upload, for callers that
  /// decide free-vs-paid themselves instead of going through [prepareUpload].
  int getMaxFreeItemBytes() => _uploadPaymentEvaluator.maxFreeItemBytes;

  Future<UploadPreparation> prepareUpload({
    required UploadParams params,
  }) async {
    final uploadPreparation = await _uploadPreparer.prepareFileUpload(params);

    final uploadPaymentInfo =
        await _uploadPaymentEvaluator.getUploadPaymentInfoForUploadPlans(
      uploadPlanForAR: uploadPreparation.uploadPlanForAr,
      uploadPlanForTurbo: uploadPreparation.uploadPlanForTurbo,
    );

    return UploadPreparation(
      uploadPlansPreparation: uploadPreparation,
      uploadPaymentInfo: uploadPaymentInfo,
    );
  }

  Future<UploadPaymentInfo> getUploadPaymentInfoForEntityUpload({
    required DataItem dataItem,
  }) async {
    final uploadPaymentInfo =
        await _uploadPaymentEvaluator.getUploadPaymentInfoForEntities(
      dataItem: dataItem,
    );

    return uploadPaymentInfo;
  }
}

class UploadParams {
  final User user;
  final List<UploadFile> files;
  final FolderEntry targetFolder;
  final Drive targetDrive;
  final Map<String, String> conflictingFiles;
  final Map<String, WebFolder> foldersByPath;
  final bool containsSupportedImageTypeForThumbnailGeneration;
  final List<String>? paidBy;

  UploadParams({
    required this.user,
    required this.files,
    required this.targetFolder,
    required this.targetDrive,
    required this.conflictingFiles,
    required this.foldersByPath,
    required this.containsSupportedImageTypeForThumbnailGeneration,
    this.paidBy,
  });

  UploadParams copyWith({
    List<String>? paidBy,
  }) {
    return UploadParams(
      user: user,
      files: files,
      targetFolder: targetFolder,
      targetDrive: targetDrive,
      conflictingFiles: conflictingFiles,
      foldersByPath: foldersByPath,
      containsSupportedImageTypeForThumbnailGeneration:
          containsSupportedImageTypeForThumbnailGeneration,
      paidBy: paidBy,
    );
  }
}
