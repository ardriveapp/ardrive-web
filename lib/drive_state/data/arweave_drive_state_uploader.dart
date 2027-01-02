import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_uploader.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' show decodeBase64ToString;

/// Chooses what sits behind the confirm button, and is the rail that decides
/// whether publishing is possible at all.
///
/// `AppConfig.enableDriveStatePublishing` gates the New menu item too, but a
/// menu gate is a gate on one caller. This is the gate on the capability: with
/// [publishingEnabled] false, [whenEnabled] is **not called**, so no object
/// that knows how to reach a network is constructed, let alone reached. That
/// is what `docs/drive-state/DECISIONS.md` D8 asks for — "the way to hold a
/// rail is to have no code that could cross it".
DriveStateUploader driveStateUploaderFor({
  required bool publishingEnabled,
  required DriveStateUploader Function() whenEnabled,
}) =>
    publishingEnabled ? whenEnabled() : const UnwiredDriveStateUploader();

/// Puts a prepared artifact on Arweave, over whichever transport the user
/// paid for.
///
/// Reached from exactly one place: [DriveStateCreationCubit.publish], itself
/// reached from exactly one place, the confirm button. Nothing constructs
/// this class on a timer, during preparation, or at start-up, and the flow
/// that does construct it is behind `AppConfig.enableDriveStatePublishing`
/// (`DECISIONS.md` D8; the reasoning is on [DriveStateUploader]).
///
/// ## Both transports, neither required
///
/// `docs/DRIVE_STATE_ARTIFACT.md` §4.4 is a requirement, not a preference: an
/// artifact must be publishable as a plain L1 transaction so the format
/// outlives Turbo, and as a bundled data item so it is cheap while Turbo is
/// there. Both branches exist here and neither is a fallback for the other —
/// the user chose, and this class does what they chose.
///
/// ## Why it mirrors `create_snapshot_cubit.dart`
///
/// That cubit is the closest analogue in the app and it has already been
/// taught the awkward parts of this path. Two are load-bearing:
///
/// - **Prepare without signing, sign afterwards.** `skipSignature: true` on
///   both prepare calls, then an explicit `sign`. It is what lets signing be
///   retried on its own when the wallet is a browser extension.
/// - **ArConnect cannot sign while the tab is in the background.** The call
///   throws, and the fix is to wait for the tab to be focused and try the
///   same step again rather than to fail the publish. A real bug class: a
///   user who switches tabs during a signature prompt otherwise loses the
///   artifact they just paid to prepare.
///
/// ## The two transports fail differently, and are reported differently
///
/// A data item is one request: Turbo either accepted it or it did not, so a
/// failure there is a failure, and nothing was spent.
///
/// An L1 transaction is not one request. `TransactionUploader.upload`
/// (arweave-dart v4.0.2) posts the **header** first — `_postTransactionHeader`
/// is awaited before the first event is yielded — and only then streams the
/// chunks, retrying each up to fifteen times. So a failure part-way leaves a
/// transaction that exists on the network, will be charged for, and is
/// missing some of its data. An artifact is tens of MiB and therefore always
/// many chunks, so that window is always open.
///
/// Reporting that as an ordinary failure would tell the user nothing was
/// spent and invite a retry that prepares a second transaction and pays for
/// it too. It is reported as [DriveStateUploadResult.uncertain] instead,
/// carrying the id, which is knowable because a transaction is signed before
/// it is posted.
///
/// ## What it deliberately does not do
///
/// No row is written to `network_transactions`. A snapshot does that so the
/// Snapshots tab can show a pending status; an artifact has no such surface,
/// and its readers discover it by GraphQL rather than from this database. A
/// speculative row here would be an orphan the export lane has to reason
/// about for no benefit.
class ArweaveDriveStateUploader implements DriveStateUploader {
  final ArweaveService _arweave;
  final TurboUploadService _turboUploadService;
  final ProfileCubit _profileCubit;
  final TabVisibilitySingleton _tabVisibility;

  /// Whether a drive is read-only now (`ReadOnlyDrives.isReadOnly`). Asked
  /// again after the wallet check and after signing, the waits a drive can
  /// turn read-only in; nothing is posted for one that did.
  final bool Function(String driveId)? _isReadOnly;

  ArweaveDriveStateUploader({
    required ArweaveService arweave,
    required TurboUploadService turboUploadService,
    required ProfileCubit profileCubit,
    required TabVisibilitySingleton tabVisibility,
    bool Function(String driveId)? isReadOnly,
  })  : _isReadOnly = isReadOnly,
        _arweave = arweave,
        _turboUploadService = turboUploadService,
        _profileCubit = profileCubit,
        _tabVisibility = tabVisibility;

  bool _readOnly(PreparedDriveStateArtifact artifact) {
    final readOnly = _isReadOnly?.call(artifact.driveId) ?? false;
    if (readOnly) {
      logger.w('[drive-state] refusing to publish: the drive is read-only');
    }
    return readOnly;
  }

  static const _refusedAsReadOnly = DriveStateUploadResult.failed(
    'Some of this drive needs another password, so it is read-only. '
    'Nothing was uploaded and nothing was spent.',
    failure: DriveStateUploadFailure.driveReadOnly,
  );

  @override
  Future<DriveStateUploadResult> publish(
    PreparedDriveStateArtifact artifact, {
    required UploadMethod method,
  }) async {
    final profile = _profileCubit.state;
    if (profile is! ProfileLoggedIn) {
      return const DriveStateUploadResult.failed(
        'You are no longer logged in. Nothing was uploaded and nothing was '
        'spent.',
        failure: DriveStateUploadFailure.notLoggedIn,
      );
    }

    // The wallet may have been switched in the extension between preparing
    // the artifact and confirming it. Readers only accept an artifact the
    // drive's owner uploaded, so publishing under a different wallet would
    // pay for an artifact no importer accepts.
    try {
      if (await _profileCubit.logoutIfWalletMismatch()) {
        logger.w('[drive-state] refusing to publish: wallet mismatch');
        return const DriveStateUploadResult.failed(
          'Your wallet changed while this snapshot was being prepared. '
          'Nothing was uploaded and nothing was spent.',
          failure: DriveStateUploadFailure.walletChanged,
        );
      }
    } on ArConnectUnavailableException catch (e) {
      logger.w('[drive-state] could not check the wallet: $e');
      return const DriveStateUploadResult.failed(
        "Wander didn't answer. Nothing was uploaded and nothing was spent.",
        failure: DriveStateUploadFailure.walletUnavailable,
      );
    }

    if (_readOnly(artifact)) return _refusedAsReadOnly;

    final wallet = profile.user.wallet;
    final isArConnectProfile = await _profileCubit.isCurrentProfileArConnect();
    final useTurbo = method == UploadMethod.turbo;

    /// Set the moment the L1 transaction header is accepted, which is before
    /// a single chunk is sent. From then on the transaction exists and is
    /// paid for, so no failure after this point may be reported as one that
    /// spent nothing. See [DriveStateUploadResult.uncertain].
    String? postedTxId;
    Transaction? postedTx;

    try {
      if (useTurbo) {
        final dataItem = await _prepareDataItem(
          artifact,
          wallet,
          isArConnectProfile,
        );
        await _signDataItem(dataItem, wallet, isArConnectProfile);
        if (_readOnly(artifact)) return _refusedAsReadOnly;

        logger.i('[drive-state] posting artifact ${dataItem.id} to Turbo');
        await _turboUploadService.postDataItem(
          dataItem: dataItem,
          wallet: wallet,
        );

        return DriveStateUploadResult.published(
          dataItem.id,
          tags: decodedTags(dataItem.tags),
        );
      }

      final tx = await _prepareTx(artifact, wallet, isArConnectProfile);
      await _signTx(tx, wallet, isArConnectProfile);
      if (_readOnly(artifact)) return _refusedAsReadOnly;

      logger.i('[drive-state] posting artifact ${tx.id} to Arweave');
      // Chunked, one request at a time, exactly as a snapshot is posted: an
      // artifact runs to tens of MiB, and firing chunks concurrently before
      // the gateway has indexed the data root earns 400s.
      //
      // Tens of MiB is also why the header/chunk split matters here and not
      // for a small transaction: an artifact is always many chunks, so the
      // window between "the transaction exists" and "its data is all there"
      // is always open, and every one of those chunk requests can fail.
      await _arweave.uploadTx(
        tx,
        maxConcurrentUploadCount: 1,
        onTransactionPosted: () {
          postedTxId = tx.id;
          postedTx = tx;
        },
      );

      return DriveStateUploadResult.published(
        tx.id,
        tags: decodedTags(tx.tags),
      );
    } catch (e, stackTrace) {
      logger.e('[drive-state] publishing an artifact failed', e, stackTrace);

      final txId = postedTxId;
      if (txId != null) {
        // The one outcome the user must not be told was free. The header was
        // accepted, so the network has a transaction it will charge for; only
        // its data is in doubt. Saying "try again" here without saying what
        // that costs is how someone pays twice for one artifact.
        logger.e(
          '[drive-state] artifact transaction $txId was posted before the '
          'upload failed; it is paid for and its data may be incomplete',
        );
        final tx = postedTx!;
        return DriveStateUploadResult.uncertain(
          txId: txId,
          tags: decodedTags(tx.tags),
          resume: () => _resumeUpload(tx),
          reason: 'The transaction for this snapshot ($txId) reached the '
              'network before the upload failed, so it has been paid for, but '
              'its data may be incomplete. Look it up on a gateway before '
              'trying again. A second attempt creates a second '
              'transaction and pays for it a second time.',
        );
      }

      if (e is DriveReadOnlyException) {
        // Refused before anything was signed or posted.
        return _refusedAsReadOnly;
      }

      if (isTurboPaymentError(e)) {
        return const DriveStateUploadResult.failed(
          'Turbo declined the payment for this snapshot. Add credits or '
          'pay with AR, then try again.',
          failure: DriveStateUploadFailure.paymentDeclined,
        );
      }

      return const DriveStateUploadResult.failed(
        'The snapshot could not be created. If nothing was posted, nothing '
        'was spent. Check your drive before trying again.',
      );
    }
  }

  /// Sends [tx]'s data again after its header was accepted and a chunk
  /// failed. The transaction is the same one, paid for once: a header the
  /// network already has is answered 208, and chunks are idempotent.
  Future<DriveStateUploadResult> _resumeUpload(Transaction tx) async {
    try {
      await _arweave.uploadTx(tx, maxConcurrentUploadCount: 1);
      return DriveStateUploadResult.published(
        tx.id,
        tags: decodedTags(tx.tags),
      );
    } catch (e, stackTrace) {
      logger.e('[drive-state] resuming ${tx.id} failed', e, stackTrace);
      return DriveStateUploadResult.uncertain(
        txId: tx.id,
        tags: decodedTags(tx.tags),
        resume: () => _resumeUpload(tx),
        reason: 'The data of transaction ${tx.id} still did not finish '
            'uploading. It is paid for; trying again sends the rest without '
            'paying again.',
      );
    }
  }

  Future<DataItem> _prepareDataItem(
    PreparedDriveStateArtifact artifact,
    Wallet wallet,
    bool isArConnectProfile,
  ) async {
    try {
      return await _arweave.prepareEntityDataItem(
        artifact.entity,
        wallet,
        // Signed below, on its own, so a signature refused because the tab
        // was in the background can be retried without rebuilding the item.
        skipSignature: true,
      );
    } catch (e, stackTrace) {
      return _retryWhenTabRegainsFocus(
        e,
        stackTrace,
        isArConnectProfile,
        'preparing',
        () => _prepareDataItem(artifact, wallet, isArConnectProfile),
      );
    }
  }

  Future<void> _signDataItem(
    DataItem dataItem,
    Wallet wallet,
    bool isArConnectProfile,
  ) async {
    try {
      await dataItem.sign(ArweaveSigner(wallet));
    } catch (e, stackTrace) {
      await _retryWhenTabRegainsFocus(
        e,
        stackTrace,
        isArConnectProfile,
        'signing',
        () async {
          await _signDataItem(dataItem, wallet, isArConnectProfile);
          return dataItem;
        },
      );
    }
  }

  Future<Transaction> _prepareTx(
    PreparedDriveStateArtifact artifact,
    Wallet wallet,
    bool isArConnectProfile,
  ) async {
    try {
      return await _arweave.prepareEntityTx(
        artifact.entity,
        wallet,
        // The body is already sealed by `DriveStateEnvelopeCodec`; handing a
        // key here would ask the entity to encrypt a body that is either
        // already ciphertext or deliberately in the clear, and
        // `DriveStateEntity` throws rather than allow either.
        null,
        skipSignature: true,
      );
    } catch (e, stackTrace) {
      return _retryWhenTabRegainsFocus(
        e,
        stackTrace,
        isArConnectProfile,
        'preparing',
        () => _prepareTx(artifact, wallet, isArConnectProfile),
      );
    }
  }

  Future<void> _signTx(
    Transaction tx,
    Wallet wallet,
    bool isArConnectProfile,
  ) async {
    try {
      await tx.sign(ArweaveSigner(wallet));
    } catch (e, stackTrace) {
      await _retryWhenTabRegainsFocus(
        e,
        stackTrace,
        isArConnectProfile,
        'signing',
        () async {
          await _signTx(tx, wallet, isArConnectProfile);
          return tx;
        },
      );
    }
  }

  /// ArConnect throws when asked to prepare or sign while the tab is not the
  /// focused one. That is a recoverable condition and nothing else here is:
  /// only an ArConnect profile with a genuinely unfocused tab waits, and
  /// every other failure rethrows immediately so the user is told rather than
  /// left watching a spinner that will never end.
  Future<T> _retryWhenTabRegainsFocus<T>(
    Object error,
    StackTrace stackTrace,
    bool isArConnectProfile,
    String step,
    Future<T> Function() retry,
  ) async {
    final isTabFocused = _tabVisibility.isTabFocused();

    // A read-only refusal is not a wallet waiting for the tab: never retried.
    if (error is DriveReadOnlyException ||
        !isArConnectProfile ||
        isTabFocused) {
      logger.e(
        '[drive-state] $step the artifact transaction failed - '
        'isArConnectProfile: $isArConnectProfile, isTabFocused: $isTabFocused',
        error,
      );
      Error.throwWithStackTrace(error, stackTrace);
    }

    logger.i(
      '[drive-state] $step the artifact transaction while the tab is not '
      'focused. Waiting for it to come back...',
    );

    late T result;
    await _tabVisibility.onTabGetsFocusedFuture(() async {
      result = await retry();
    });

    return result;
  }
}

/// [tags] by name, decoded; the first of a repeated name wins, as GraphQL
/// readers take it.
Map<String, String> decodedTags(List<Tag> tags) {
  final decoded = <String, String>{};
  for (final tag in tags) {
    decoded.putIfAbsent(
      decodeBase64ToString(tag.name),
      () => decodeBase64ToString(tag.value),
    );
  }
  return decoded;
}
