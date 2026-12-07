import 'dart:async';
import 'dart:convert';
import 'dart:io' show BytesBuilder;

import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/constants.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart';
import 'package:ardrive/core/upload/cost_calculator.dart';
import 'package:ardrive/entities/snapshot_entity.dart';
import 'package:ardrive/models/daos/daos.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/models/enums.dart';
import 'package:drift/drift.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/models/free_upload_status.dart';
import 'package:ardrive/turbo/services/payment_service.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/turbo/turbo.dart';
import 'package:ardrive/turbo/utils/utils.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/metadata_cache.dart';
import 'package:ardrive/utils/snapshot_events.dart';
import 'package:ardrive/blocs/fs_entry_snapshots/models/snapshot_display_item.dart';
import 'package:ardrive/utils/snapshots/height_range.dart';
import 'package:ardrive/utils/snapshots/range.dart';
import 'package:ardrive/utils/snapshots/snapshot_item_to_be_created.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:pst/pst.dart';
import 'package:stash_shared_preferences/stash_shared_preferences.dart';
import 'package:uuid/uuid.dart';

part 'create_snapshot_state.dart';

class CreateSnapshotCubit extends Cubit<CreateSnapshotState> {
  final ArweaveService _arweave;
  final PaymentService _paymentService;
  final DriveDao _driveDao;
  final ProfileCubit _profileCubit;
  final PstService _pst;
  final TabVisibilitySingleton _tabVisibility;
  final TurboBalanceRetriever turboBalanceRetriever;
  final ArDriveAuth auth;
  final ConfigService configService;
  final TurboUploadService turboService;
  @visibleForTesting
  bool throwOnDataComputingForTesting;
  @visibleForTesting
  bool throwOnSignTxForTesting;
  @visibleForTesting
  bool returnWithoutSigningForTesting;

  late DriveID _driveId;

  /// Whether a drive is read-only now (ReadOnlyDrives).
  final bool Function(DriveID driveId)? _isReadOnly;
  late String _ownerAddress;
  late Range _range;
  late int _currentHeight;
  Uint8List? data;
  DataItem? _preparedDataItem;
  Transaction? _preparedTx;

  UploadMethod _uploadMethod = UploadMethod.ar;
  UploadCostEstimate _costEstimateAr = UploadCostEstimate.zero();
  UploadCostEstimate _costEstimateTurbo = UploadCostEstimate.zero();
  bool _hasNoTurboBalance = false;
  String _arBalance = '';
  String _turboCredits = '';
  BigInt _turboBalance = BigInt.zero;

  /// The last read of the Turbo balance failed: [_turboBalance] is stale.
  bool _turboUnreachable = false;
  bool _isButtonToUploadEnabled = false;
  bool _isTurboUploadPossible = true;
  bool _sufficentCreditsBalance = false;
  bool _sufficientArBalance = false;
  FreeUploadStatus _freeStatus = FreeUploadStatus.notEligible;
  bool _wasSnapshotDataComputingCanceled = false;

  bool get _useTurboUpload =>
      _uploadMethod == UploadMethod.turbo ||
      _freeStatus == FreeUploadStatus.free;

  AppConfig get appConfig => configService.config;

  SnapshotItemToBeCreated? _itemToBeCreated;
  SnapshotEntity? _snapshotEntity;
  Uint8List? _cachedSnapshotData;
  bool _isPrivateDrive = false;
  MetadataCache? _metadataCache;

  CreateSnapshotCubit({
    required ArweaveService arweave,
    required PaymentService paymentService,
    required ProfileCubit profileCubit,
    required DriveDao driveDao,
    required PstService pst,
    required TabVisibilitySingleton tabVisibility,
    required this.turboBalanceRetriever,
    required this.auth,
    required this.configService,
    required this.turboService,
    this.throwOnDataComputingForTesting = false,
    this.throwOnSignTxForTesting = false,
    this.returnWithoutSigningForTesting = false,
    bool Function(DriveID driveId)? isReadOnly,
  })  : _isReadOnly = isReadOnly,
        _arweave = arweave,
        _paymentService = paymentService,
        _profileCubit = profileCubit,
        _driveDao = driveDao,
        _pst = pst,
        _tabVisibility = tabVisibility,
        super(CreateSnapshotInitial());

  Future<void> confirmDriveAndHeighRange(
    DriveID driveId, {
    Range? range,
  }) async {
    // On retry after upload failure, reuse previously computed data
    final isRetry = _cachedSnapshotData != null && _driveId == driveId;

    if (!isRetry) {
      _cachedSnapshotData = null;
      try {
        await _reset(driveId);
      } catch (e) {
        emit(ComputeSnapshotDataFailure(errorMessage: e.toString()));
        logger.e('Error while resetting snapshot creation parameters', e);
        return;
      }
    }

    late Uint8List data;
    try {
      final profileState = _profileCubit.state as ProfileLoggedIn;
      _ownerAddress = profileState.user.walletAddress;

      if (isRetry) {
        data = _cachedSnapshotData!;
        logger.i('Reusing cached snapshot data for retry '
            '(${data.length} bytes)');
      } else {
        _setTrustedRange(range);
        data = await _getSnapshotData();
        _cachedSnapshotData = data;
      }

      if (_wasCancelled()) return;

      _setupSnapshotEntityWithBlob(data);

      logger.d('Computed snapshot data size: ${data.length} bytes');
      logger.d('Computing cost and balance estimate');

      await _computeCost();
      await _computeBalanceEstimate();
      _computeIsSufficientBalance();
      _computeIsTurboEnabled();
      await _computeIsFreeThanksToTurbo();
      _computeIsButtonEnabled();

      logger.d('Computed cost and balance estimate');

      emit(
        ConfirmingSnapshotCreation(
          snapshotSize: data.length,
          costEstimateAr: _costEstimateAr,
          costEstimateTurbo: _costEstimateTurbo,
          hasNoTurboBalance: _hasNoTurboBalance,
          isTurboUploadPossible: _isTurboUploadPossible,
          arBalance: _arBalance,
          turboCredits: _turboCredits,
          turboBalance: _turboBalance,
          turboUnreachable: _turboUnreachable,
          uploadMethod: _uploadMethod,
          isButtonToUploadEnabled: _isButtonToUploadEnabled,
          sufficientBalanceToPayWithAr: _sufficientArBalance,
          sufficientBalanceToPayWithTurbo: _sufficentCreditsBalance,
          freeStatus: _freeStatus,
        ),
      );
    } catch (e) {
      if (_wasCancelled()) return;

      // If it was not cancelled, then there was a failure.
      emit(ComputeSnapshotDataFailure(errorMessage: e.toString()));
      logger.e('Error while getting snapshot data', e);
    }
  }

  bool _wasCancelled() {
    if (_wasSnapshotDataComputingCanceled) {
      _wasSnapshotDataComputingCanceled = false;
      _cachedSnapshotData = null; // Don't reuse data from cancelled computation

      return true;
    }

    return false;
  }

  Future<void> _reset(DriveID driveId) async {
    _currentHeight = await _arweave.getCurrentBlockHeight();
    _driveId = driveId;
    _itemToBeCreated = null;
    _snapshotEntity = null;
    _wasSnapshotDataComputingCanceled = false;

    // Cache drive privacy once to avoid N+1 DB queries during metadata fetch
    final drive = await _driveDao.driveById(driveId: driveId).getSingleOrNull();
    _isPrivateDrive = drive != null && drive.privacy != DrivePrivacyTag.public;

    // Clear MetadataCache so it's refreshed on next use (lazy init in
    // _jsonMetadataOfTxId avoids shared_preferences plugin in tests)
    _metadataCache = null;
  }

  void _setTrustedRange(Range? range) {
    final maximumHeightToSnapshot =
        _currentHeight - kRequiredTxConfirmationCount;

    if (range != null) {
      _range = range.end > maximumHeightToSnapshot
          ? Range(start: range.start, end: maximumHeightToSnapshot)
          : range;
    } else {
      _range = Range(start: 0, end: maximumHeightToSnapshot);
    }

    logger.d(
      'Trusted range to be snapshotted (Current height: $_currentHeight): $_range)',
    );
  }

  SnapshotItemToBeCreated get _newItemToBeCreated {
    if (_itemToBeCreated != null) {
      return _itemToBeCreated!;
    }

    // declare the GQL read stream out of arweave
    final gqlEdgesStream = _arweave.getSegmentedTransactionsFromDrive(
      _driveId,
      minBlockHeight: _range.start,
      maxBlockHeight: _range.end,
      ownerAddress: _ownerAddress,
    );

    // transforms the stream of arrays into a flat stream
    final flatGQLEdgesStream = gqlEdgesStream.expand((element) => element);

    // declares the reading stream from the SnapshotItemToBeCreated
    final snapshotItemToBeCreated = SnapshotItemToBeCreated(
      blockStart: _range.start,
      blockEnd: _range.end,
      driveId: _driveId,
      subRanges: HeightRange(rangeSegments: [_range]),
      source: flatGQLEdgesStream,
      jsonMetadataOfTxId: _jsonMetadataOfTxId,
      onProgress: (processed, total) {
        if (!isClosed) {
          emit(ComputingSnapshotData(
            driveId: _driveId,
            range: _range,
            processedTransactions: processed,
            totalTransactions: total,
          ));
        }
      },
    );

    _itemToBeCreated = snapshotItemToBeCreated;

    return snapshotItemToBeCreated;
  }

  Future<void> _prepareAndSignTx(
    SnapshotEntity snapshotEntity,
  ) async {
    logger.i('About to prepare and sign snapshot transaction');

    final isArConnectProfile = await _profileCubit.isCurrentProfileArConnect();

    emit(PreparingAndSigningTransaction(
      isArConnectProfile: isArConnectProfile,
    ));

    await prepareTx(isArConnectProfile);
    await signTx(isArConnectProfile);

    if (_useTurboUpload) {
      snapshotEntity.txId = _preparedDataItem!.id;
    } else {
      snapshotEntity.txId = _preparedTx!.id;
    }
  }

  @visibleForTesting
  Future<void> prepareTx(bool isArConnectProfile) async {
    final profile = _profileCubit.state as ProfileLoggedIn;
    final wallet = profile.user.wallet;

    try {
      logger.i(
        'Preparing snapshot transaction with ${isArConnectProfile ? 'ArConnect' : 'JSON wallet'}',
      );

      if (_useTurboUpload) {
        _preparedDataItem = await _arweave.prepareEntityDataItem(
          _snapshotEntity!,
          wallet,
          // We'll sign it just after adding the tip
          skipSignature: true,
        );
      } else {
        _preparedTx = await _arweave.prepareEntityTx(
          _snapshotEntity!,
          wallet,
          null,
          // We'll sign it just after adding the tip
          skipSignature: true,
        );
      }
    } catch (e) {
      // Refused, not a wallet that needs the tab: never retried.
      if (e is DriveReadOnlyException) rethrow;
      final isTabFocused = _tabVisibility.isTabFocused();
      if (isArConnectProfile && !isTabFocused) {
        logger.i(
          'Preparing snapshot transaction while user is not focusing the tab. Waiting...',
        );
        await _tabVisibility.onTabGetsFocusedFuture(
          () async => await prepareTx(isArConnectProfile),
        );
      } else {
        logger.e(
          'Error preparing snapshot transaction - isArConnectProfile: $isArConnectProfile, isTabFocused: $isTabFocused',
          e,
        );
        rethrow;
      }
    }
  }

  @visibleForTesting
  Future<void> signTx(bool isArConnectProfile) async {
    final profile = _profileCubit.state as ProfileLoggedIn;
    final wallet = profile.user.wallet;
    final signer = ArweaveSigner(wallet);

    try {
      logger.i(
        'Signing snapshot transaction with ${isArConnectProfile ? 'ArConnect' : 'JSON wallet'}',
      );

      // Before every attempt, a retry after a wait included.
      if (_isReadOnly?.call(_driveId) ?? false) {
        throw DriveReadOnlyException(_driveId);
      }
      if (throwOnSignTxForTesting) {
        throw Exception('Throwing on purpose for testing');
      } else if (returnWithoutSigningForTesting) {
        return;
      }

      if (_useTurboUpload) {
        await _preparedDataItem!.sign(signer);
      } else {
        await _preparedTx!.sign(signer);
      }
    } catch (e) {
      // Refused, not a wallet that needs the tab: never retried.
      if (e is DriveReadOnlyException) rethrow;
      final isTabFocused = _tabVisibility.isTabFocused();
      if (isArConnectProfile && !isTabFocused) {
        logger.i(
          'Signing snapshot transaction while user is not focusing the tab. Waiting...',
        );
        await _tabVisibility.onTabGetsFocusedFuture(
          () async {
            await signTx(isArConnectProfile);
          },
        );
      } else {
        logger.e(
          'Error signing snapshot transaction isArConnectProfile: $isArConnectProfile, isTabFocused: $isTabFocused',
          e,
        );
        rethrow;
      }
    }
  }

  Future<Uint8List> _getSnapshotData() async {
    logger.i('Computing snapshot data');

    emit(ComputingSnapshotData(
      driveId: _driveId,
      range: _range,
    ));

    // For testing purposes
    if (throwOnDataComputingForTesting) {
      throw Exception('Fake network error');
    }

    // FIXME: This uses a lot of memory
    // it will be a Uint8List buffer for now
    // ignore: deprecated_export_use
    final dataBuffer = BytesBuilder(copy: false);

    await for (final chunk in _newItemToBeCreated.getSnapshotData()) {
      if (_wasSnapshotDataComputingCanceled) {
        emit(CreateSnapshotInitial());

        throw Exception('Snapshot data stream subscription was canceled');
      }

      dataBuffer.add(chunk);
    }

    logger.i('Finished computing snapshot data');

    final data = dataBuffer.takeBytes();
    return data;
  }

  void _setupSnapshotEntityWithBlob(Uint8List data) {
    final dataStart = _newItemToBeCreated.dataStart;
    final dataEnd = _newItemToBeCreated.dataEnd;

    // declares the new snapshot entity
    final snapshotEntity = SnapshotEntity(
      id: const Uuid().v4(),
      driveId: _driveId,
      blockStart: _range.start,
      blockEnd: _range.end,
      dataStart: dataStart,
      dataEnd: dataEnd,
      data: data,
    );

    _snapshotEntity = snapshotEntity;
  }

  Future<void> _computeCost() async {
    final profileState = _profileCubit.state as ProfileLoggedIn;
    final wallet = profileState.user.wallet;

    UploadCostEstimateCalculatorForAR costCalculatorForAr =
        UploadCostEstimateCalculatorForAR(
      arweaveService: _arweave,
      pstService: _pst,
      arCostToUsd: ConvertArToUSD(arweave: _arweave),
    );

    final turboCostCalc = TurboCostCalculator(paymentService: _paymentService);
    TurboUploadCostCalculator costCalculatorForTurbo =
        TurboUploadCostCalculator(
      turboCostCalculator: turboCostCalc,
      priceEstimator: TurboPriceEstimator(
        wallet: wallet,
        paymentService: _paymentService,
        costCalculator: turboCostCalc,
      ),
    );

    _costEstimateAr = await costCalculatorForAr.calculateCost(
      totalSize: _snapshotEntity!.data!.length,
    );
    // Turbo uploads off: Turbo is neither priced nor offered nor posted to.
    if (!appConfig.useTurboUpload) {
      _costEstimateTurbo = UploadCostEstimate.zero();
      _isTurboUploadPossible = false;
      return;
    }
    try {
      _costEstimateTurbo = await costCalculatorForTurbo.calculateCost(
        totalSize: _snapshotEntity!.data!.length,
      );
    } catch (e) {
      logger.w('Turbo cost estimation failed, AR payment still available: $e');
      _costEstimateTurbo = UploadCostEstimate.zero();
      _isTurboUploadPossible = false;
    }
  }

  Future<void> refreshTurboBalance() async {
    final profileState = _profileCubit.state as ProfileLoggedIn;
    final wallet = profileState.user.wallet;

    /// necessary to wait for backend update the balance
    await Future.delayed(const Duration(seconds: 2));

    await _readTurboBalance(wallet);
    final turboBalance = _turboBalance;

    logger.d('Balance after topping up: $turboBalance');

    // As in _computeIsSufficientBalance: a zero estimate is no price.
    _sufficentCreditsBalance = _costEstimateTurbo.totalCost > BigInt.zero &&
        _costEstimateTurbo.totalCost <= _turboBalance;
    _computeIsTurboEnabled();
    _computeIsButtonEnabled();

    if (state is ConfirmingSnapshotCreation) {
      final stateAsConfirming = state as ConfirmingSnapshotCreation;

      logger.d(
        'Refreshing turbo balance\n'
        'Turbo balance: $_turboCredits\n'
        'Has no turbo balance: $_hasNoTurboBalance\n'
        'Sufficient balance to pay with turbo: $_sufficentCreditsBalance\n'
        'Upload method: $_uploadMethod',
      );

      emit(
        stateAsConfirming.copyWith(
          turboCredits: _turboCredits,
          turboBalance: _turboBalance,
          turboUnreachable: _turboUnreachable,
          hasNoTurboBalance: _hasNoTurboBalance,
          sufficientBalanceToPayWithTurbo: _sufficentCreditsBalance,
          uploadMethod: _uploadMethod,
          isButtonToUploadEnabled: _isButtonToUploadEnabled,
        ),
      );
    }
  }

  /// Reads the Turbo balance. A read that fails leaves the balance as it
  /// was and says so: it is not zero credits, and the review must not invite
  /// a payment on the strength of it.
  Future<void> _readTurboBalance(Wallet wallet) async {
    try {
      final balance = await turboBalanceRetriever.getBalance(wallet);
      _turboBalance = balance;
      _turboUnreachable = false;
    } catch (e) {
      logger.e('Error while retrieving turbo balance', e);
      _turboUnreachable = appConfig.useTurboUpload;
    }
    _hasNoTurboBalance = _turboBalance == BigInt.zero;
    _turboCredits = convertWinstonToLiteralString(_turboBalance);
  }

  Future<void> _computeBalanceEstimate() async {
    final ProfileLoggedIn profileState = _profileCubit.state as ProfileLoggedIn;
    final Wallet wallet = profileState.user.wallet;

    await _readTurboBalance(wallet);

    logger.d('Balance before topping up: $_turboBalance');

    _arBalance = convertWinstonToLiteralString(auth.currentUser.walletBalance);
  }

  void _computeIsTurboEnabled() async {
    bool isTurboEnabled = appConfig.useTurboUpload;
    _isTurboUploadPossible = isTurboEnabled && _sufficentCreditsBalance;
  }

  void _computeIsSufficientBalance() {
    final profileState = _profileCubit.state as ProfileLoggedIn;

    bool sufficientBalanceToPayWithAR =
        profileState.user.walletBalance >= _costEstimateAr.totalCost;
    // A zero Turbo estimate is the placeholder for a price Turbo did not
    // give, never a price the balance covers.
    bool sufficientBalanceToPayWithTurbo =
        _costEstimateTurbo.totalCost > BigInt.zero &&
            _costEstimateTurbo.totalCost <= _turboBalance;

    _sufficientArBalance = sufficientBalanceToPayWithAR;
    _sufficentCreditsBalance = sufficientBalanceToPayWithTurbo;
  }

  Future<void> _computeIsFreeThanksToTurbo() async {
    // Free is a Turbo billing outcome: with Turbo uploads off there is none.
    if (!appConfig.useTurboUpload) {
      _freeStatus = FreeUploadStatus.notEligible;
      return;
    }

    final allowedDataItemSizeForTurbo = appConfig.allowedDataItemSizeForTurbo;
    final snapshotSize = _snapshotEntity!.data!.length;
    final isSizeEligibleForFree = snapshotSize <= allowedDataItemSizeForTurbo;

    if (!isSizeEligibleForFree) {
      _freeStatus = FreeUploadStatus.notEligible;
      return;
    }

    /// Being small enough is not sufficient: the wallet's free allowance has
    /// to cover it too, or Turbo rejects the upload with a 402 after we have
    /// already told the user it was free.
    final freeAllowance =
        await turboBalanceRetriever.getFreeAllowance(auth.currentUser.wallet);

    _freeStatus = freeUploadStatusFor(
      isSizeEligible: true,
      byteCount: snapshotSize,
      allowance: freeAllowance,
      // An allowance that could not be read is not a promise of free: the
      // price shows instead.
      unknownIsFree: false,
    );
  }

  void setUploadMethod(UploadMethod method) {
    // Create was pressed: it pays the way it showed then. The review stays
    // on screen while the wallet is checked.
    if (_confirming) return;
    // Never to Turbo while Turbo uploads are off.
    if (method == UploadMethod.turbo && !appConfig.useTurboUpload) return;
    logger.d('Upload method set to $method');
    _uploadMethod = method;

    _computeIsButtonEnabled();
    if (state is ConfirmingSnapshotCreation) {
      final stateAsConfirming = state as ConfirmingSnapshotCreation;
      emit(
        stateAsConfirming.copyWith(
          uploadMethod: method,
          isButtonToUploadEnabled: _isButtonToUploadEnabled,
        ),
      );
    }
  }

  void _computeIsButtonEnabled() {
    _isButtonToUploadEnabled = false;

    logger.d('Sufficient Balance To Pay With AR: $_sufficientArBalance');
    if (_uploadMethod == UploadMethod.ar && _sufficientArBalance) {
      logger.d('Enabling button for AR payment method');
      _isButtonToUploadEnabled = true;
    } else if (_uploadMethod == UploadMethod.turbo &&
        _isTurboUploadPossible &&
        _sufficentCreditsBalance) {
      logger.d('Enabling button for Turbo payment method');
      _isButtonToUploadEnabled = true;
    } else if (_freeStatus == FreeUploadStatus.free) {
      logger.d('Enabling button for free upload using Turbo');
      _isButtonToUploadEnabled = true;
    } else {
      logger.d('Disabling button');
    }
  }

  Future<Uint8List> _jsonMetadataOfTxId(String txId) async {
    _metadataCache ??= await MetadataCache.fromCacheStore(
      await newSharedPreferencesCacheStore(),
    );
    final Uint8List? cachedMetadata = await _metadataCache?.get(txId);

    final Uint8List entityJsonData = cachedMetadata ??
        await _arweave.dataFromTxId(
          txId,
          null, // key is null because we don't re-encrypt the snapshot data
        );

    if (cachedMetadata == null) {
      await _metadataCache?.put(txId, entityJsonData);
    }

    if (_isPrivateDrive) {
      return Uint8List.fromList(utf8.encode(base64Encode(entityJsonData)));
    }

    return entityJsonData;
  }

  Future<void> confirmSnapshotCreation() async {
    // The Upload button stays enabled while the wallet is checked, so a
    // second tap lands here before the first has signed: it would pay twice.
    if (_confirming || state is! ConfirmingSnapshotCreation) return;
    _confirming = true;
    try {
      await _confirmSnapshotCreation();
    } finally {
      _confirming = false;
    }
  }

  /// Whether [confirmSnapshotCreation] is running.
  bool _confirming = false;

  /// Refuses the snapshot when the drive is read-only now.
  bool _refusedAsReadOnly() {
    if (!(_isReadOnly?.call(_driveId) ?? false)) return false;
    logger.w('Not creating a snapshot: the drive is read-only');
    emit(SnapshotUploadFailure());
    return true;
  }

  Future<void> _confirmSnapshotCreation() async {
    // The drive may have turned read-only while the confirmation was open,
    // which a retry reaches too: nothing is signed for it.
    if (_refusedAsReadOnly()) return;

    try {
      if (await _profileCubit.logoutIfWalletMismatch()) {
        logger.w('Failed to confirm the upload: Wallet mismatch');
        emit(SnapshotUploadFailure());
        return;
      }
    } on ArConnectUnavailableException catch (e) {
      // Wander couldn't be reached and the person chose Cancel. Nothing was
      // signed or sent: the confirmation stays, to try again or close.
      logger.w('Could not check the wallet before a snapshot: $e');
      return;
    }
    // Again after that wait, and again after signing: nothing is posted
    // for a drive that turned read-only meanwhile.
    if (_refusedAsReadOnly()) return;

    // Set once an AR upload starts sending: from then on a failure may have
    // posted, and paid for, the transaction.
    String? sendingArTxId;
    try {
      // Inside the try: a signature Wander never gave, then Cancel, is a
      // failure the dialog can close, not a spinner that never ends.
      await _prepareAndSignTx(
        _snapshotEntity!,
      );
      if (_refusedAsReadOnly()) return;

      emit(UploadingSnapshot());

      if (_useTurboUpload) {
        await _postTurboDataItem(
          dataItem: _preparedDataItem!,
        );
      } else {
        sendingArTxId = _preparedTx!.id;
        await _arweave.uploadTx(_preparedTx!, maxConcurrentUploadCount: 1);
      }

      final txId = _useTurboUpload ? _preparedDataItem!.id : _preparedTx!.id;

      // Non-critical bookkeeping should not flip upload success into failure.
      // Wrap in try-catch so DB/event-bus errors don't mislead users into
      // retrying a snapshot that already went through.
      try {
        // Track transaction for confirmation via sync process
        await _driveDao.writeToTransaction(
          NetworkTransactionsCompanion.insert(
            id: txId,
            status: const Value(TransactionStatus.pending),
          ),
        );

        // Emit optimistic update event for the Snapshots tab
        SnapshotEventBus.instance.emitSnapshotCreated(
          SnapshotDisplayItem(
            txId: txId,
            driveId: _driveId,
            blockStart: _range.start,
            blockEnd: _range.end,
            createdAt: DateTime.now(),
            status: TransactionStatus.pending,
          ),
        );
      } catch (bookkeepingErr) {
        logger.w(
          'Snapshot uploaded successfully, but post-upload bookkeeping failed: $bookkeepingErr',
        );
      }

      _cachedSnapshotData = null; // Clear cache on success
      emit(SnapshotUploadSuccess());
    } catch (err, stacktrace) {
      logger.e('Error while posting the snapshot transaction', err, stacktrace);
      emit(SnapshotUploadFailure(
        isPaymentError: isTurboPaymentError(err),
        postedTxId: sendingArTxId,
      ));
    }
  }

  Future<void> _postTurboDataItem({required DataItem dataItem}) async {
    final profile = _profileCubit.state as ProfileLoggedIn;
    final wallet = profile.user.wallet;

    logger.d('Posting snapshot transaction to Turbo');

    await turboService.postDataItem(
      dataItem: dataItem,
      wallet: wallet,
    );
  }

  void cancelSnapshotCreation() {
    logger.i('User cancelled the snapshot creation');

    _wasSnapshotDataComputingCanceled = true;
  }
}
