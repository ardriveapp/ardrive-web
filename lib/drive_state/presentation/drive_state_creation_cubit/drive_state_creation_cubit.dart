import 'dart:async';

import 'package:ardrive/item_locations/domain/item_locations_service.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/fs_entry_snapshots/models/snapshot_display_item.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_publish_cost.dart';
import 'package:ardrive/drive_state/domain/drive_state_uploader.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/snapshot_events.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

part 'drive_state_creation_state.dart';

/// Drives the two-step creation flow: prepare, then — only if the user says
/// so — publish.
///
/// The split is the point. [prepare] does everything that costs nothing:
/// checks the D3 precondition, exports, seals, prices the result, and lands on
/// [DriveStateCreationReady] holding the artifact and the numbers the modal
/// shows. [publish] is reached only from the confirm button, and is the only
/// method that touches [DriveStateUploader].
///
/// Nothing here publishes on its own. There is no auto-confirm, no retry that
/// re-enters [publish], and the constructor starts no work.
///
/// Pricing is part of preparation rather than of confirmation, and the failure
/// to price is a hard stop: an artifact whose cost could not be established is
/// never offered for confirmation, because the whole purpose of the
/// confirmation is to show a price that cannot be taken back once paid.
/// How long the cost estimate may take before the user is told rather than
/// left watching a spinner.
///
/// Generous, because it fans out to a gateway, the Turbo payment service and a
/// fiat rate, and a slow answer is still a useful one. Finite, because the
/// alternative is what this replaced: no answer, no error, no log.
const kCostEstimateTimeout = Duration(seconds: 45);

/// Syncs the drive, deeply when [deep], and says whether a sync started.
/// [force] syncs even when the last sync looks complete: a drive with no
/// watermark can have a clean skip record.
typedef DriveStateSyncDrive = Future<bool> Function({
  required bool deep,
  required bool force,
  required bool Function() isCancelled,
});

class DriveStateCreationCubit extends Cubit<DriveStateCreationState> {
  final String driveId;

  final Duration _costEstimateTimeout;
  final DriveStateCreationService _service;
  final DriveStateUploader _uploader;
  final DriveStatePublishCostEstimator _costEstimator;
  final ProfileCubit _profileCubit;
  final DriveDao _driveDao;

  /// Finds where the drive's items are stored before the export, so the
  /// snapshot carries them (D21). Null skips it.
  final ItemLocationsService? _itemLocations;

  /// How long to wait after a top-up before re-reading the Turbo balance.
  ///
  /// The payment backend credits asynchronously, so reading immediately shows
  /// the old number and the user sees their top-up do nothing. Injectable only
  /// so tests do not sit through it.
  final Duration turboBalanceRefreshDelay;

  /// Called once an artifact is published, before the Snapshots tab hears of
  /// it, and whether or not the modal is still open.
  final void Function()? onPublished;

  /// Syncs this drive, for a refusal a sync can clear. Null offers no sync.
  final DriveStateSyncDrive? syncDrive;

  /// Whether [driveId] is read-only now (ReadOnlyDrives): checked again as
  /// publishing starts.
  final bool Function()? isReadOnly;

  DriveStateCreationCubit({
    required this.driveId,
    required DriveStateCreationService service,
    required DriveStateUploader uploader,
    required DriveStatePublishCostEstimator costEstimator,
    required ProfileCubit profileCubit,
    required DriveDao driveDao,
    ItemLocationsService? itemLocations,
    this.turboBalanceRefreshDelay = const Duration(seconds: 2),
    this.onPublished,
    this.syncDrive,
    this.isReadOnly,

    /// Overridable so the deadline can be tested without waiting for it. The
    /// production value is [costEstimateTimeout]; nothing but a test passes
    /// anything else.
    Duration? costEstimateTimeout,
  })  : _costEstimateTimeout = costEstimateTimeout ?? kCostEstimateTimeout,
        _service = service,
        _uploader = uploader,
        _costEstimator = costEstimator,
        _profileCubit = profileCubit,
        _driveDao = driveDao,
        _itemLocations = itemLocations,
        super(DriveStateCreationInitial());

  /// Set only by [continueAnyway]: how many unread items the user was told
  /// about and chose to go on without. A later sync that skipped a different
  /// number is refused again.
  int? _acceptedSkippedCount;

  /// Goes on without the items the last sync could not read, as a clean
  /// drive would: prepares again with the skipped-items refusal waived.
  /// Does nothing from any other state, and no other refusal is waived.
  Future<void> continueAnyway() async {
    final refused = state;
    if (refused is! DriveStateCreationRefused || !refused.canContinueAnyway) {
      return;
    }
    _acceptedSkippedCount = refused.skippedEntityCount;
    await prepare();
  }

  /// Syncs the drive a refusal named, then prepares again. Deep when the last
  /// sync skipped items: an ordinary sync starts after them and would not
  /// read them again.
  Future<void> syncThenPrepare() async {
    final refused = state;
    final sync = syncDrive;
    if (sync == null || refused is! DriveStateCreationRefused) return;
    if (!refused.canSync) return;

    // A new sync starts the question over.
    _acceptedSkippedCount = null;
    emit(DriveStateCreationSyncing());
    var started = true;
    try {
      started = await sync(
        deep: refused.refusal == DriveStateCreationRefusal.syncSkippedEntities,
        force: refused.refusal == DriveStateCreationRefusal.noWatermark,
        isCancelled: () => isClosed,
      );
    } catch (e, stackTrace) {
      // The check that follows says what the sync left.
      logger.e('[drive-state] syncing the drive failed', e, stackTrace);
    }
    if (isClosed) return;

    await prepare();
    final after = state;
    if (!started &&
        !isClosed &&
        after is DriveStateCreationRefused &&
        after.canSync) {
      emit(DriveStateCreationRefused(
        refusal: after.refusal,
        reason: after.reason,
        canSync: true,
        syncDidNotStart: true,
        skippedEntityCount: after.skippedEntityCount,
      ));
    }
  }

  /// Builds the artifact, prices it, and stops. Emits
  /// [DriveStateCreationReady] with something that has not been sent anywhere.
  ///
  /// Every step here is awaited, and the modal that owns this cubit can be
  /// dismissed while any of them is in flight — so every resumption point is
  /// guarded by [isClosed], the same shape `DriveDetailCubit` and
  /// `DriveAttachCubit` use and the shape [refreshTurboBalance] below already
  /// used. Without it the await returns into a closed cubit, `emit` throws, and
  /// the throw lands in the `catch` below, which emits again and throws again —
  /// this time with nothing to catch it. The sealing this abandons is CPU the
  /// user has already left the room for; nothing was uploaded and nothing was
  /// spent.
  Future<void> prepare() async {
    if (isClosed) return;

    emit(DriveStateCreationPreparing());

    try {
      final profile = _profileCubit.state;
      if (profile is! ProfileLoggedIn) {
        emit(DriveStateCreationRefused(
          refusal: DriveStateCreationRefusal.notDriveOwner,
          reason: 'Log in with the drive owner\'s wallet to create a '
              'snapshot of it.',
        ));
        return;
      }

      // Null for a public drive, which has no `encryptedKey` to unwrap. That
      // is no longer a refusal here, and it is deliberately not this cubit's
      // decision either: the service reads the drive row and resolves what may
      // be built from the row's own `privacy` column. A caller that decided
      // for itself would be a second place the two could disagree.
      // The newest key, as every write to the drive uses
      // (docs/ArweaveFS.md, "Drive key versions"): the artifact is sealed
      // under it and names it, and its rows name theirs.
      final DriveWriteKey? writeKey;
      try {
        writeKey = await DriveWriteKeys(driveDao: _driveDao).forDrive(
          driveId,
          profileKey: profile.user.cipherKey,
        );
      } on DriveWriteKeyException catch (e) {
        // A private drive this device holds no key for (locked), or a drive
        // detached meanwhile: told as the service would tell them, not as a
        // failure.
        if (isClosed) return;
        logger.i('[drive-state] no write key for $driveId: ${e.message}');
        emit(e.driveNotAttached
            ? DriveStateCreationRefused(
                refusal: DriveStateCreationRefusal.driveNotFound,
                reason: 'This drive is not in your local database.',
              )
            : DriveStateCreationRefused(
                refusal: DriveStateCreationRefusal.protectionUnavailable,
                reason: 'This drive is private and its key is not available, '
                    'so its state cannot be sealed.',
              ));
        return;
      }
      if (isClosed) return;

      final itemsNotLocated = await _locateItems();
      if (isClosed) return;
      emit(DriveStateCreationPreparing());

      final result = await _service.prepare(
        driveId: driveId,
        driveKey: writeKey?.key,
        driveKeyId: writeKey?.keyId,
        rowKeys: writeKey,
        wallet: profile.user.wallet,
        isCancelled: () => isClosed,
        acceptedSkippedEntityCount: _acceptedSkippedCount,
      );
      if (isClosed) return;

      if (result.isRefused) {
        logger.i(
          '[drive-state] refused to prepare an artifact for $driveId: '
          '${result.refusal!.name}',
        );

        final refused = DriveStateCreationRefused(
          refusal: result.refusal!,
          reason: result.reason,
        );
        emit(DriveStateCreationRefused(
          refusal: refused.refusal,
          reason: refused.reason,
          canSync: syncDrive != null && refused.isClearedBySync,
          skippedEntityCount: result.skippedEntityCount,
        ));
        return;
      }

      final artifact = result.artifact!;

      logger.i('[drive-state] $driveId: pricing ${artifact.sizeInBytes} bytes');

      final DriveStatePublishCost cost;
      try {
        // A deadline, because none of the calls inside `estimate` has one and
        // several are only guarded against *errors*. A `try`/`catch` does
        // nothing for a future that simply never completes, and the modal has
        // no way to say "still waiting" — it says "Preparing" for ever.
        //
        // Pricing is also the least load-bearing thing here: it decides which
        // transport is offered and what figure is shown. Failing it loudly
        // costs the user a retry; hanging on it costs them the feature with no
        // explanation.
        cost = await _costEstimator
            .estimate(
              sizeInBytes: artifact.sizeInBytes,
              wallet: profile.user.wallet,
              walletBalance: profile.user.walletBalance,
            )
            .timeout(_costEstimateTimeout);
      } catch (e, stackTrace) {
        if (isClosed) return;

        logger.e(
          '[drive-state] could not price an artifact for $driveId',
          e,
          stackTrace,
        );
        emit(DriveStateCreationFailure(
          e is TimeoutException
              ? 'Working out what this would cost took longer than '
                  '${_costEstimateTimeout.inSeconds} seconds, so nothing is '
                  'being offered for confirmation. Nothing was uploaded and '
                  'nothing was spent. Try again in a moment.'
              : 'The cost of this snapshot could not be determined, so nothing '
                  'is being offered for confirmation. Nothing was uploaded and '
                  'nothing was spent.',
          kind: e is TimeoutException
              ? DriveStateCreationFailureKind.costTimeout
              : DriveStateCreationFailureKind.costUnknown,
        ));
        return;
      }
      if (isClosed) return;

      logger.i('[drive-state] $driveId: priced, offering confirmation');

      emit(DriveStateCreationReady(
        artifact: artifact,
        cost: cost,
        method: cost.defaultMethod,
        itemsNotLocated: itemsNotLocated,
      ));
    } catch (e, stackTrace) {
      if (isClosed) return;

      logger.e('[drive-state] preparing an artifact failed', e, stackTrace);
      emit(DriveStateCreationFailure(
        'The snapshot could not be prepared. Try again.',
        kind: DriveStateCreationFailureKind.prepareFailed,
      ));
    }
  }

  /// Locates the drive's items that have no location yet, with progress.
  /// Never stops the snapshot: whatever can't be placed is counted and
  /// left out (spec section 1, "a missing record is never an error").
  Future<int> _locateItems() async {
    final service = _itemLocations;
    if (service == null) return 0;
    emit(DriveStateCreationLocating());
    try {
      final result = await service.locateDrive(
        driveId,
        onProgress: (done, total) {
          if (!isClosed) {
            emit(DriveStateCreationLocating(done: done, total: total));
          }
        },
        isCanceled: () => isClosed,
      );
      // Only items new enough to be waiting to be indexed are worth a word:
      // an older one with no location still opens and is still exported.
      return result.recentMissing;
    } catch (e, stackTrace) {
      logger.e('[drive-state] locating items failed', e, stackTrace);
      return 0;
    }
  }

  /// Switches the transport the user would pay with. Changes what the confirm
  /// button costs and whether it is enabled; publishes nothing.
  void setUploadMethod(UploadMethod method) {
    final ready = state;
    if (ready is! DriveStateCreationReady) return;

    emit(ready.copyWith(method: method));
  }

  /// Re-reads the balances after a Turbo top-up, so the confirm button stops
  /// being disabled once the credits land. Re-prices nothing else and
  /// publishes nothing.
  Future<void> refreshTurboBalance() async {
    final ready = state;
    if (ready is! DriveStateCreationReady) return;

    final profile = _profileCubit.state;
    if (profile is! ProfileLoggedIn) return;

    await Future.delayed(turboBalanceRefreshDelay);

    try {
      final cost = await _costEstimator.estimate(
        sizeInBytes: ready.artifact.sizeInBytes,
        wallet: profile.user.wallet,
        walletBalance: profile.user.walletBalance,
      );

      if (isClosed) return;

      final current = state;
      if (current is! DriveStateCreationReady) return;

      emit(current.copyWith(cost: cost));
    } catch (e) {
      // The artifact stays: a failed refresh must not throw away what the
      // user paid CPU time for. But the balance on screen is no longer known
      // to be true, so the review says so and offers Try again.
      logger.w('[drive-state] could not refresh the Turbo balance: $e');
      if (isClosed) return;
      final current = state;
      if (current is DriveStateCreationReady) {
        emit(current.copyWith(cost: current.cost.withTurboUnreachable()));
      }
    }
  }

  /// Publishes the prepared artifact. Reachable only from the confirm button,
  /// and only from [DriveStateCreationReady] — a state that exists solely
  /// because a user was shown what would be published, and what it costs, and
  /// agreed to it.
  ///
  /// The upload is a network round trip and the modal can be dismissed during
  /// it, so the result is emitted only into a cubit that is still open; see
  /// [prepare]. Closing does **not** cancel the upload — the artifact was paid
  /// for the moment it was posted, and abandoning it half-posted would be
  /// worse than finishing it — it only means the outcome is written to the log
  /// instead of to a modal that is no longer on screen.
  Future<void> publish() async {
    if (isClosed) return;

    final ready = state;
    if (ready is! DriveStateCreationReady) {
      logger.w(
        '[drive-state] publish called in ${state.runtimeType}; ignoring',
      );
      return;
    }

    // The button is disabled in this case, so reaching here means the UI and
    // the state disagreed. Spending money on the strength of a stale frame is
    // not a risk worth taking, so the cubit refuses independently.
    if (!ready.canPublish) {
      logger.w(
        '[drive-state] publish called with an unaffordable artifact; ignoring',
      );
      return;
    }

    // The drive may have turned read-only while the offer was open; the
    // offer's own checks were made when it opened.
    if (isReadOnly?.call() ?? false) {
      emit(DriveStateCreationRefused(
        refusal: DriveStateCreationRefusal.driveReadOnly,
        reason: 'Some of this drive needs another password, so it is '
            'read-only. Nothing was uploaded and nothing was spent.',
      ));
      return;
    }

    emit(DriveStateCreationPublishing(ready.artifact));

    try {
      final result = await _uploader.publish(
        ready.artifact,
        method: ready.effectiveMethod,
      );

      // Before the closed check: the artifact is on its way whether or not
      // the modal is still open, and the Snapshots tab lists it as pending
      // straight away, as it does an older snapshot.
      // Guarded on their own: the snapshot is posted and paid for, so
      // nothing after this point may report it as a failure that spent
      // nothing.
      if (result.isPublished) {
        try {
          onPublished?.call();
        } catch (e, stackTrace) {
          logger.e('[drive-state] onPublished failed', e, stackTrace);
        }
        try {
          SnapshotEventBus.instance.emitSnapshotCreated(
            SnapshotDisplayItem(
              txId: result.txId!,
              driveId: ready.artifact.driveId,
              blockStart: ready.artifact.blockStart,
              blockEnd: ready.artifact.blockEnd,
              createdAt: DateTime.now(),
              status: TransactionStatus.pending,
            ),
          );
        } catch (e, stackTrace) {
          logger.e(
            '[drive-state] announcing a published artifact failed',
            e,
            stackTrace,
          );
        }
      }

      if (isClosed) {
        logger.i(
          '[drive-state] the publish of an artifact for $driveId finished '
          '(published: ${result.isPublished}) after its modal was dismissed',
        );
        return;
      }

      if (result.isPublished) {
        emit(DriveStateCreationPublished(
          artifact: ready.artifact,
          txId: result.txId!,
        ));
      } else if (result.failure == DriveStateUploadFailure.driveReadOnly) {
        emit(DriveStateCreationRefused(
          refusal: DriveStateCreationRefusal.driveReadOnly,
          reason: result.reason!,
        ));
      } else {
        emit(DriveStateCreationFailure(
          result.reason!,
          kind: result.isUncertain
              ? DriveStateCreationFailureKind.publishUncertain
              : switch (result.failure) {
                  DriveStateUploadFailure.notEnabled =>
                    DriveStateCreationFailureKind.notEnabled,
                  DriveStateUploadFailure.notLoggedIn =>
                    DriveStateCreationFailureKind.notLoggedIn,
                  DriveStateUploadFailure.walletChanged =>
                    DriveStateCreationFailureKind.walletChanged,
                  DriveStateUploadFailure.walletUnavailable =>
                    DriveStateCreationFailureKind.walletUnavailable,
                  DriveStateUploadFailure.paymentDeclined =>
                    DriveStateCreationFailureKind.paymentDeclined,
                  // Handled above.
                  DriveStateUploadFailure.driveReadOnly =>
                    DriveStateCreationFailureKind.publishFailed,
                  DriveStateUploadFailure.other =>
                    DriveStateCreationFailureKind.publishFailed,
                },
          txId: result.txId,
        ));
      }
    } catch (e, stackTrace) {
      logger.e('[drive-state] publishing an artifact failed', e, stackTrace);
      if (isClosed) return;

      emit(DriveStateCreationFailure(
        'The snapshot could not be created. Nothing was spent.',
        kind: DriveStateCreationFailureKind.publishThrew,
      ));
    }
  }
}
