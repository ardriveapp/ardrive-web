import 'dart:async';
import 'dart:math';

import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/utils/local_key_value_store.dart';
import 'package:ardrive/blocs/constants.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/data/drive_state_import.dart';
import 'package:ardrive/drive_state/data/drive_state_sync_source.dart';
import 'package:ardrive/drive_state/domain/drive_state_outcome.dart';
import 'package:ardrive/drive_state/domain/drive_state_protection.dart';
import 'package:ardrive/entities/constants.dart';
import 'package:ardrive/entities/drive_entity.dart';
import 'package:ardrive/entities/file_entity.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/entities/folder_entity.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:ardrive/models/drive.dart';
import 'package:ardrive/models/drive_revision.dart';
import 'package:ardrive/models/enums.dart';
import 'package:ardrive/models/file_revision.dart';
import 'package:ardrive/models/folder_revision.dart';
import 'package:ardrive/services/arweave/arweave.dart'
    hide SnapshotEntityTransaction;
import 'package:ardrive/services/config/config.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:ardrive/sync/constants.dart';
import 'package:ardrive/sync/data/snapshot_validation_service.dart';
import 'package:ardrive/sync/domain/ghost_folder.dart';
import 'package:ardrive/sync/domain/models/drive_entity_history.dart';
import 'package:ardrive/sync/domain/sync_cancellation_token.dart';
import 'package:ardrive/sync/domain/sync_failure_simulator.dart';
import 'package:ardrive/sync/domain/sync_progress.dart';
import 'package:ardrive/sync/utils/batch_processor.dart';
import 'package:ardrive/sync/utils/network_transaction_utils.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/opaque_error_text.dart';
import 'package:ardrive/utils/snapshots/drive_history_composite.dart';
import 'package:ardrive/utils/snapshots/gql_drive_history.dart';
import 'package:ardrive/utils/snapshots/height_range.dart';
import 'package:ardrive/utils/snapshots/range.dart';
import 'package:ardrive/utils/snapshots/snapshot_drive_history.dart';
import 'package:ardrive/utils/snapshots/snapshot_item.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';
import 'package:retry/retry.dart';

/// Timeout for a single transaction-status confirmation batch
/// ([ArweaveService.getTransactionConfirmations]).
///
/// A gateway can be intermittently slow to answer a status query — a request may
/// take several seconds and still return valid data. This is set well above
/// typical response times so a slow-but-successful response isn't cancelled:
/// cancelling early discards the batch's confirmations and leaves
/// already-confirmed txs stuck showing as pending. Normal responses are fast, so
/// this only lengthens waits while a gateway is degraded — when we want to wait
/// rather than drop the batch. Partial progress is still preserved by the
/// verified sink regardless.
const _txConfirmationBatchTimeout = Duration(seconds: 15);

/// Overall timeout for a drive's transaction-status update (across batches).
/// Sits above [_txConfirmationBatchTimeout] so at least one slow-but-successful
/// batch can complete. What is left is stopped and reported on
/// [SyncProgress.statusPassTimedOut], and `SyncCubit` finishes it in the
/// background, outside the sync.
const _txStatusUpdateTimeout = Duration(seconds: 30);

/// Where each phase of a sync ends on the 0..1 progress bar.
///
/// The split follows one rule: bar travel goes where progress is real. A phase
/// that reports what it has actually done gets room to report it; a phase that
/// cannot report gets almost none, because every point handed to it is a point
/// the bar crosses without knowing anything.
///
/// The walk keeps the large share. It is the only phase whose length grows
/// with the user's history, and the only one that already reports continuously
/// - per drive, and per block range inside a drive - so its share is the part
/// of the bar that genuinely tracks work. The four phases after it split the
/// remaining sixth between them by the same rule.
const _progressDriveWalkEnd = 0.85;

/// Ghost folder creation: local database writes over a map already in memory,
/// usually empty. A phase that flashes past does not get bar real estate it
/// cannot use, so the share is small - but it is not zero, because a drive
/// with hundreds of ghosts really does take a moment, and this reports per row
/// written.
const _progressGhostFoldersEnd = 0.88;

/// Reading what the snapshots already covered, and the hidden-item preference.
/// Local queries that already happen, reported per chunk read. Fast for most
/// wallets and slow for a few, so: a small share, spent granularly.
const _progressPendingScanEnd = 0.92;

/// The local half of the transaction-status phase: the pinned-data owner
/// overrides, the per-drive owners, the pending rows, and the date pre-load.
/// All local reads that were already being made and were counted in nothing
/// before. They report a step each, which is why this share is the largest of
/// the tail - it is the last stretch of the bar backed by finished work.
const _progressTxPrepEnd = 0.97;

/// Asking the gateway which pending transactions confirmed - the one phase in
/// the tail that leaves the machine, bounded only by [_txStatusUpdateTimeout].
///
/// It gets the smallest share of all, which is the opposite of what its
/// duration would suggest, and deliberate: it reports one step per 5000
/// pending transactions, so for a real user it reports exactly one step, when
/// the gateway answers. Points given to it would be points the bar crosses on
/// no evidence. Instead the bar goes indeterminate for the duration - see
/// [SyncProgress.isIndeterminate] - and this constant is only where the number
/// picks back up once the gateway is done with.
const _progressTxStatusEnd = 0.99;

/// The last hundredth is completion itself - the final writes and the summary
/// - so a finished sync says so by moving, not by having sat at the end for a
/// while already. Success lands here exactly.
const _progressComplete = 1.0;

/// What a single-drive sync calls the stretch between asking the gateway for
/// the drive's history and the first block height coming back.
///
/// Named rather than left blank because that stretch has no fraction to
/// report and the panel falls through to the percentage when there is no
/// phase - which is how the whole wait came to read "0% complete" without
/// moving. The all-drives path names each of its phases; this one is not
/// allowed to be the silent one.
const String _readingDriveHistoryMessage = 'Reading the drive history...';

/// Linear interpolation inside one phase's share of the bar, where [fraction]
/// is how much of that phase's own work is done.
double _phaseProgress(double start, double end, double fraction) =>
    start + (end - start) * fraction.clamp(0.0, 1.0);

/// The one place a sync's progress reaches the outside world.
///
/// Every emission passes through here, and `progress` is never published below
/// the highest value already published. A bar that jumps backwards reads as a
/// bug even when both numbers are individually defensible, and there is more
/// than one way to produce one here: drives sync concurrently over a shared
/// counter, and a single drive's progress is derived from block heights that a
/// composite history can hand back out of order. Enforcing the guarantee where
/// progress is published means no future caller can regress it by accident.
@visibleForTesting
class MonotonicProgressSink {
  final StreamController<SyncProgress> _controller =
      StreamController<SyncProgress>.broadcast();

  double _highWaterMark = 0;

  Stream<SyncProgress> get stream => _controller.stream;

  bool get isClosed => _controller.isClosed;

  /// Bounds and clamps without publishing, for the emissions a sync yields
  /// directly. Returns what the caller should go on holding as its progress.
  ///
  /// The bound to 0..1 is not defensive tidiness: a drive's walk progress is
  /// `1 - (head - blockHeight) / range`, and `head` is read once at the top of
  /// a sync that then runs for minutes. A transaction mined after that read
  /// sits above the head and makes the term negative, so the walk hands up a
  /// number greater than 1. Un-bounded, that number became the high-water mark
  /// and pinned every later emission - the whole tail, and "Sync complete"
  /// itself - to a bar that read 240% and never moved again.
  SyncProgress raise(SyncProgress progress) {
    final bounded = progress.progress.clamp(0.0, _progressComplete);
    if (bounded < _highWaterMark) {
      return progress.copyWith(progress: _highWaterMark);
    }
    _highWaterMark = bounded;
    return bounded == progress.progress
        ? progress
        : progress.copyWith(progress: bounded);
  }

  /// Clamps and publishes. Returns what was published, so the caller's copy
  /// and the listener's copy never disagree.
  ///
  /// Publishing to a closed controller throws, and this sink is reachable from
  /// work the sync has already stopped waiting for: `Future.timeout` does not
  /// cancel its source, so an abandoned `_updateTransactionStatuses` can still
  /// report for the moment it takes to notice it was cancelled (see
  /// `statusPassTokenFor`), after the sync has finished and closed here. A throw
  /// there would be swallowed by the fired timeout. Reporting stops at close.
  SyncProgress add(SyncProgress progress) {
    final raised = raise(progress);
    if (!_controller.isClosed) {
      _controller.add(raised);
    }
    return raised;
  }

  void addError(Object error) {
    if (_controller.isClosed) {
      return;
    }
    _controller.addError(error);
  }

  Future<void> close() => _controller.close();
}

abstract class SyncRepository {
  /// The drives the last sync found entities of that were written with a
  /// drive key this device doesn't hold (the drive's password was changed
  /// elsewhere). Their saved position was not moved. Empty before a sync and
  /// after one that found none.
  Set<String> get drivesNeedingAnotherKey;

  // `syncDriveById` used to live here. It had no callers anywhere in the app -
  // not on this branch, not on `dev` - and it passed `currentBlockHeight: 0`
  // into `_syncDrive`, which writes that value back as the drive's
  // `lastBlockHeight` at the end of a successful sync. Wiring it up would have
  // reset a drive's watermark to zero.
  //
  // Removed rather than repaired: an unreachable method cannot be verified
  // against a caller's intent, so "correct" has no meaning for it, and a
  // corrected version would still be a second, untested entry point beside
  // [syncSingleDrive], which does the same job and is the one the app calls.

  /// The total transaction-parse budget, shared out across the drives still to
  /// be synced.
  @visibleForTesting
  static const maxTransactionParseBatchSize = 200;

  /// How many transactions each remaining drive may parse per batch.
  ///
  /// The budget is divided by the drives left to sync, so a wallet with more of
  /// them parses in smaller batches. Integer division makes that reach **zero**
  /// once more than [maxTransactionParseBatchSize] drives remain, and
  /// `BatchProcessor` throws `ArgumentError('Batch size cannot be 0')` on a
  /// batch of zero - so past that point a wallet could not sync at all, and the
  /// failure was an argument error rather than anything naming the cause.
  ///
  /// Clamped to at least one. A batch of one is slow; a batch of zero is a
  /// crash. No wallet is known to hold that many drives today, so this is a
  /// floor under a future scale rather than a fix for anyone's sync now.
  ///
  /// The subtraction is guarded too: `drivesSynced` reaching `drivesCount`
  /// would divide by zero, which throws a different error for the same reason.
  @visibleForTesting
  static int transactionParseBatchSizeFor({
    required int drivesCount,
    required int drivesSynced,
  }) {
    final remaining = drivesCount - drivesSynced;

    if (remaining <= 1) {
      return maxTransactionParseBatchSize;
    }

    return max(1, maxTransactionParseBatchSize ~/ remaining);
  }

  /// Syncs a single drive by its ID, with optional deep sync.
  /// Returns a stream of SyncProgress that can be used to track progress.
  Stream<SyncProgress> syncSingleDrive({
    required String driveId,
    bool syncDeep = false,
    Wallet? wallet,
    String? password,
    SecretKey? cipherKey,
    SyncCancellationToken? cancellationToken,
    Function(String driveId, int txCount)? txFechedCallback,
  });

  Stream<SyncProgress> syncAllDrives({
    bool syncDeep = false,
    Wallet? wallet,
    String? password,
    SecretKey? cipherKey,
    SyncCancellationToken? cancellationToken,
    List<String>? onlyDriveIds,

    /// This was required because the usage of the `PromptToSnapshotBloc` in the
    /// `SyncCubit` and the `PromptToSnapshotBloc` is not available in the `SyncRepository`
    ///
    /// This functionality should be refactored. The count of synced tx must be done
    /// at the `SyncRepository` level, not at the `PromptToSnapshotBloc` level.
    Function(String driveId, int txCount)? txFechedCallback,
  });

  Future<void> updateUserDrives({
    required Wallet wallet,
    required String password,
    required SecretKey cipherKey,
    bool forceRefresh = false,

    /// Called as the drive listing is read, with how many have come back and
    /// how many there are. See [ArweaveService.getUniqueUserDriveEntities].
    void Function(int read, int found)? onDriveRead,

    /// Called as each private drive is unlocked. See the same.
    void Function(int unlocked, int total)? onDriveUnlocked,

    /// Whether to ask the wallet again for drives whose prompt was cancelled
    /// earlier this session. Only when the user asked for this sync: a
    /// background pass must not bring back a prompt they just dismissed.
    bool askWalletAgain = false,

    /// Asks again for these drives only: the user synced one drive.
    Iterable<String>? askWalletAgainFor,
  });

  Future<void> createGhosts({
    required DriveDao driveDao,
    required Map<FolderID, GhostFolder> ghostFolders,
    String? ownerAddress,

    /// Called as each ghost row is written, with the fraction of them done.
    /// Reporting only; it changes nothing about what is written or in what
    /// order.
    void Function(double fraction)? onProgress,
  });

  Future<int> getCurrentBlockHeight();

  Future<int> numberOfFilesInWallet();
  Future<int> numberOfFoldersInWallet();

  /// Whether any transaction this wallet made is still unresolved - neither
  /// confirmed nor failed.
  ///
  /// A local database read against the status index and nothing else: this
  /// makes no network request. It is the signal that there is real work a sync
  /// would do, since resolving these is exactly what a sync does.
  ///
  /// Self-limiting, so a caller cannot be made to sync forever by it:
  /// `_updateTransactionStatuses` resolves a transaction to `confirmed` at
  /// [kRequiredTxConfirmationCount], or to `failed` once the gateway no longer
  /// knows it and it is past [kRequiredTxConfirmationPendingThreshold].
  Future<bool> hasPendingTransactions();

  /// Which already-read drives have activity on chain the device has not read.
  ///
  /// Read-only. It writes nothing, touches no sync state and starts no sync -
  /// it runs the same per-owner query [syncAllDrives] uses to skip unchanged
  /// drives, and hands back the answer instead of acting on it. That is the
  /// whole point: a returning reader gets told what is stale and decides for
  /// themselves, rather than having a sync begun on their behalf.
  ///
  /// Drives that have never been read are **not** included. Their rows already
  /// say `Never synced`, and folding them in here would make one number mean
  /// two different things.
  ///
  /// An empty set means "nothing to say", and that deliberately covers three
  /// situations at once: nothing changed, the probe could not confirm it had
  /// checked everything, and the probe failed outright. Inside a sync an
  /// unanswerable probe means *sync everything*, because the cost of guessing
  /// wrong is a slower sync. Here the cost of guessing wrong is a banner
  /// claiming changes that may not exist, which is a nag - so the fallback
  /// runs the other way.
  Future<Set<String>> probeDrivesWithChanges();

  /// Re-asks the gateway about every transaction still recorded as pending.
  ///
  /// The status pass a sync ends with, on its own. That pass is already
  /// wallet-wide and independent of which drives the run covered - it reads the
  /// pending transactions out of the local tables rather than out of the walk -
  /// so nothing about it needs a sync around it.
  ///
  /// This exists because there was no way to ask "did my upload land?" without
  /// starting one. A confirmation is owed within twenty minutes either way; the
  /// point of this is the twenty minutes.
  ///
  /// It walks no history and moves no block-height watermark, so it cannot find
  /// a file somebody else uploaded - only resolve the state of one already
  /// known about.
  ///
  /// Takes a cancellation token for the same reason [syncAllDrives] does, and it
  /// is not optional in practice: this writes rows, `ArDriveAuth.logout()`
  /// empties every table *before* the cubit closes, and this repository is an
  /// app-level singleton above the auth gate. Without a token an in-flight
  /// refresh spends the next few seconds writing the previous wallet's
  /// transaction statuses into a database that has just been cleared.
  Future<void> refreshTransactionStatuses({
    String? ownerAddress,
    SyncCancellationToken? cancellationToken,
  });

  factory SyncRepository({
    required ArweaveService arweave,
    required DriveDao driveDao,
    required ConfigService configService,
    required BatchProcessor batchProcessor,
    required SnapshotValidationService snapshotValidationService,
    required UserPreferencesRepository userPreferencesRepository,
    DriveStateSyncSource? driveStateSyncSource,

    /// Opens private drives during discovery. The app passes its one shared
    /// unlocker; a test that leaves it out gets a fresh one with its own
    /// session.
    DriveUnlocker? driveUnlocker,

    /// Continues this device's drive password changes in progress
    /// (DrivePasswordChange.resume). Run before drives are discovered and
    /// before each sync, so a record that arrived is acted on before a sync
    /// finds it.
    Future<void> Function(Wallet wallet, SecretKey? cipherKey)?
        resumeKeyChanges,

    /// How long a sync waits for those changes to go on; a post still under
    /// way goes on, and the next pass looks at it again.
    @visibleForTesting
    Duration resumeKeyChangesWait = const Duration(seconds: 20),

    /// Replaces [_txStatusUpdateTimeout] so a test need not wait thirty seconds.
    @visibleForTesting Duration? statusUpdateTimeout,

    /// False for a sync into a scratch database (reading a drive to pin
    /// it): the repair, and its once-per-device mark, are for the app's.
    bool repairMisdecodedNames = true,

    /// Replaces [_txConfirmationBatchTimeout], for the same reason.
    @visibleForTesting Duration? statusBatchTimeout,
  }) {
    return _SyncRepository(
      statusUpdateTimeout: statusUpdateTimeout ?? _txStatusUpdateTimeout,
      statusBatchTimeout: statusBatchTimeout ?? _txConfirmationBatchTimeout,
      arweave: arweave,
      driveDao: driveDao,
      configService: configService,
      batchProcessor: batchProcessor,
      snapshotValidationService: snapshotValidationService,
      userPreferencesRepository: userPreferencesRepository,
      driveStateSyncSource: driveStateSyncSource,
      resumeKeyChanges: resumeKeyChanges,
      resumeKeyChangesWait: resumeKeyChangesWait,
      repairMisdecodedNames: repairMisdecodedNames,
      driveUnlocker: driveUnlocker ??
          DriveUnlocker(
            crypto: ArDriveCrypto(),
            arweave: arweave,
            driveDao: driveDao,
            session: DriveUnlockSession(),
          ),
    );
  }
}

class _SyncRepository implements SyncRepository {
  static const _misdecodedNamesRepairedKey = 'misdecodedNamesRepaired_v1';

  /// Runs [DriveDao.repairMisdecodedNames] the first time a sync starts on
  /// this device, and never again. A failure is logged and tried again on the
  /// next sync: it must never stop one.
  Future<void> _repairMisdecodedNamesOnce() async {
    if (!_repairMisdecodedNames) return;
    try {
      final store = await LocalKeyValueStore.getInstance();

      if (store.getBool(_misdecodedNamesRepairedKey) == true) {
        return;
      }

      final repaired = await _driveDao.repairMisdecodedNames();
      logger.i('Repaired $repaired names damaged by misread snapshots');

      await store.putBool(_misdecodedNamesRepairedKey, true);
    } catch (e) {
      logger.w('Could not repair names damaged by misread snapshots: $e');
    }
  }

  final Duration _statusUpdateTimeout;
  final Duration _statusBatchTimeout;
  final ArweaveService _arweave;
  final DriveDao _driveDao;
  final DriveUnlocker _driveUnlocker;
  final ConfigService _configService;
  final BatchProcessor _batchProcessor;
  final SnapshotValidationService _snapshotValidationService;
  final UserPreferencesRepository _userPreferencesRepository;

  /// The drive state artifact source (`docs/DRIVE_STATE_ARTIFACT.md` §5).
  ///
  /// Null until first used, and only ever used behind
  /// [AppConfig.enableSyncFromDriveState], because building it reads
  /// [ArweaveService.graphQLRetry] - work no sync should pay for while the
  /// feature is off.
  DriveStateSyncSource? _driveStateSyncSource;

  DriveStateSyncSource get _driveStateSource =>
      _driveStateSyncSource ??= DriveStateSyncSource(
        arweave: _arweave,
        discovery: GraphQLDriveStateDiscovery(
          graphQLRetry: _arweave.graphQLRetry,
        ),
        importer: DriveStateImporter(_driveDao),
      );

  final Map<String, GhostFolder> _ghostFolders = {};
  final Set<String> _folderIds = <String>{};

  /// Entities skipped this sync because their metadata could not be read,
  /// keyed by drive id. Reported on [SyncProgress] so a later pass can surface
  /// "failed files" in the UI.
  ///
  /// In-memory only — cleared at the start of each sync. They are not lost:
  /// the drive's position stays below them ([_lowestSkippedHeightByDrive]), so
  /// the next sync reads them again.
  final Map<String, Set<String>> _skippedEntityTxIdsByDrive = {};

  int get _skippedEntityCount => _skippedEntityTxIdsByDrive.values
      .fold(0, (sum, txIds) => sum + txIds.length);

  Map<String, List<String>> get _skippedEntityTxIdsByDriveSnapshot => {
        for (final entry in _skippedEntityTxIdsByDrive.entries)
          entry.key: [...entry.value],
      };

  /// Entities this sync could not open because they were written with a
  /// drive key this device doesn't hold, by drive
  /// ([DriveEntityHistory.unopenedKeyedTxIds]).
  ///
  /// A drive in here keeps the position it had before this sync: the next
  /// sync reads the same history again, and once the key is on the device
  /// these entities open. Its ghost folders are not made either, since a
  /// folder that looks missing may be one of these.
  final Map<String, Map<String, String>> _unopenedKeyedTxIdsByDrive = {};

  @override
  Set<String> get drivesNeedingAnotherKey =>
      Set.unmodifiable(_unopenedKeyedTxIdsByDrive.keys);

  /// The ghost folders to make: not those of a drive with entities this
  /// device can't open yet. A folder such a drive seems to lack may be one
  /// of them, and a ghost made for it would be a false repair.
  ///
  /// Nor those of a drive held when its sync began whose hold this sync has
  /// not lifted: a sync that failed part way never got to decide.
  Map<String, GhostFolder> _ghostsOfDrivesReadInFull() => {
        for (final entry in _ghostFolders.entries)
          if (!_unopenedKeyedTxIdsByDrive.containsKey(entry.value.driveId) &&
              !_heldTxIdsAtStartByDrive.containsKey(entry.value.driveId))
            entry.key: entry.value,
      };

  /// The lowest block of a drive's entities in [_unopenedKeyedTxIdsByDrive],
  /// when any of them is mined.
  final Map<String, int> _lowestUnopenedHeightByDrive = {};

  /// The lowest block of a drive's owner's entities whose metadata this sync
  /// could not read (a gateway error, usually for a moment). The drive's
  /// position stays below it like below an unopened one: moved past, the
  /// next sync would see nothing new and never try them again.
  final Map<String, int> _lowestSkippedHeightByDrive = {};

  /// The transactions holding each drive when its sync began
  /// (drives_held_for_keys), and those of them this sync read and opened:
  /// what lifts a hold. Only these are kept, not every transaction read.
  final Map<String, Map<String, String>> _heldTxIdsAtStartByDrive = {};

  /// [DriveDao.rewalksOf] each drive when its sync began.
  final Map<String, int?> _rewalksAtStartByDrive = {};

  /// [DriveDao.rewalksSnapshot] taken before this sync read its drives'
  /// positions: a key that joins between that read and the drive's walk
  /// (a password change finishing) still sends the drive back to the start.
  Map<String, int>? _rewalksBeforeRead;

  /// Where a finished sync leaves [driveId]: [height], unless a key joined
  /// its ring during the sync and sent it back to the start. Then 0, so the
  /// next sync still reads its history again with that key.
  int _positionAfterSync(String driveId, int height) =>
      _driveDao.rewalksOf(driveId) == _rewalksAtStartByDrive[driveId]
          ? height
          : 0;
  final Map<String, Set<String>> _openedTxIdsByDrive = {};

  /// Puts [driveId] back at the start if a key joined its ring during this
  /// sync ([_positionAfterSync] is 0). The key sent it there, and an artifact
  /// imported since may have moved it on: the next sync must read its history
  /// with that key. Runs however the sync ends, so a cancel or a failure
  /// after the import doesn't keep the imported position.
  Future<void> _keepRewalk(String driveId, int currentBlockHeight) async {
    if (_positionAfterSync(driveId, currentBlockHeight) != 0) return;
    await _driveDao.writeToDrive(DrivesCompanion(
      id: Value(driveId),
      lastBlockHeight: const Value(0),
      syncCursor: const Value(null),
    ));
  }

  void _recordUnopenedKeyedEntities(
    String driveId,
    Map<String, String> txIds, {
    int? lowestHeight,
  }) {
    if (txIds.isEmpty) return;
    if (lowestHeight != null) {
      final known = _lowestUnopenedHeightByDrive[driveId];
      if (known == null || lowestHeight < known) {
        _lowestUnopenedHeightByDrive[driveId] = lowestHeight;
      }
    }
    _unopenedKeyedTxIdsByDrive
        .putIfAbsent(driveId, () => <String, String>{})
        .addAll(txIds);
  }

  /// Moves [driveId]'s stored position to just below the lowest entity of
  /// [_unopenedKeyedTxIdsByDrive] or [_lowestSkippedHeightByDrive], if it is
  /// above that. Never raises it, and a drive never synced keeps no position.
  Future<void> _lowerPositionBelowUnread(String driveId) async {
    final lowest = _lowestUnreadHeight(driveId);
    if (lowest == null) return;
    // As stored now: an artifact read earlier in the sync may have moved it.
    final saved = (await _driveDao.driveById(driveId: driveId).getSingle())
        .lastBlockHeight;
    if (saved != null && lowest - 1 < saved) {
      await _driveDao.writeToDrive(DrivesCompanion(
        id: Value(driveId),
        lastBlockHeight: Value(max(lowest - 1, 0)),
      ));
    }
  }

  /// The lowest block this sync left unread in [driveId]: unopened for a key
  /// or not read at all. Null when there is none, or none is mined.
  int? _lowestUnreadHeight(String driveId) {
    final unopened = _lowestUnopenedHeightByDrive[driveId];
    final skipped = _lowestSkippedHeightByDrive[driveId];
    if (unopened == null) return skipped;
    if (skipped == null) return unopened;
    return min(unopened, skipped);
  }

  void _recordSkippedEntities(
    String driveId,
    List<String> txIds, {
    int? lowestHeight,
  }) {
    if (txIds.isEmpty) return;
    _skippedEntityTxIdsByDrive
        .putIfAbsent(driveId, () => <String>{})
        .addAll(txIds);
    if (lowestHeight != null) {
      final known = _lowestSkippedHeightByDrive[driveId];
      if (known == null || lowestHeight < known) {
        _lowestSkippedHeightByDrive[driveId] = lowestHeight;
      }
    }
  }

  /// Number of file and folder revisions this sync actually wrote to the
  /// database, keyed by drive id. Accumulated here for the same reason the
  /// skipped tx ids are: the write is the only place that knows what was
  /// written, and `SyncProgress.entitiesSynced` is otherwise a number nothing
  /// ever sets - it stayed 0 through a sync that pulled in five hundred files,
  /// and every surface built on it reported "nothing new".
  ///
  /// Taken from the revisions actually inserted, not from the lists the batch
  /// hands back. Those also carry revisions read from the cache for entities
  /// that turned out not to have changed, and every sync re-walks the last
  /// [kBlockHeightLookBack] blocks - so counting them would report a drive
  /// full of new items on a sync that wrote none.
  ///
  /// Ids, not revisions: one file arriving with three historical versions
  /// writes three revisions but is one item to the person reading the summary,
  /// and a first sync walks a drive's whole history.
  ///
  /// In-memory only - cleared at the start of each sync.
  final Map<String, Set<String>> _syncedEntityIdsByDrive = {};

  /// The drives this run has walked to the end of and raised the watermark
  /// on. A stop can land after that and before the drive is counted as
  /// synced; the drive is finished all the same, and the next sync starts
  /// above everything it read. See [_createGhostsForFinishedDrives].
  final Set<String> _drivesWalkedToTheEnd = {};

  int get _syncedEntityCount =>
      _syncedEntityIdsByDrive.values.fold(0, (sum, ids) => sum + ids.length);

  /// Entity metadata bodies this sync has asked the gateway for, and how many
  /// of those have come back.
  ///
  /// One tally for the whole sync rather than one per drive: an all-drives
  /// sync runs its drives concurrently, and a per-drive figure would be
  /// several numbers taking turns in one line, each of them dropping when
  /// another drive got a word in. Both of these only ever climb.
  ///
  /// The total is what has been asked for so far, never a guess at the size of
  /// the drive: history arrives in chunks of
  /// [kStreamTransactionChunkSize] and only a chunk that has arrived can be
  /// counted. It rises as the walk finds more.
  ///
  /// In-memory only - reset at the start of each sync, exactly like
  /// [_syncedEntityIdsByDrive].
  int _metadataFetchesScheduled = 0;
  int _metadataFetchesCompleted = 0;

  void _resetMetadataFetchCounts() {
    _metadataFetchesScheduled = 0;
    _metadataFetchesCompleted = 0;
  }

  /// Entities written by the transaction currently open, not yet counted.
  ///
  /// The tally is what the user is shown as "N items changed" and what goes
  /// into the sync history, so it may only count what actually landed. These
  /// are recorded from inside `runTransaction`, before the commit - so a
  /// transaction that rolled back used to leave its rows counted anyway, and
  /// the sync reported changes the database never took.
  final Map<String, Set<String>> _pendingSyncedEntityIdsByDrive = {};

  void _recordSyncedEntities(String driveId, Iterable<String> entityIds) {
    if (entityIds.isEmpty) return;
    _pendingSyncedEntityIdsByDrive
        .putIfAbsent(driveId, () => <String>{})
        .addAll(entityIds);
  }

  /// Promotes what the just-committed transaction wrote into the tally.
  void _commitSyncedEntities() {
    for (final entry in _pendingSyncedEntityIdsByDrive.entries) {
      _syncedEntityIdsByDrive
          .putIfAbsent(entry.key, () => <String>{})
          .addAll(entry.value);
    }
    _pendingSyncedEntityIdsByDrive.clear();
  }

  /// Throws away what a transaction that did not commit had staged.
  void _discardPendingSyncedEntities() {
    _pendingSyncedEntityIdsByDrive.clear();
  }

  void _logSkippedEntities() {
    if (_skippedEntityTxIdsByDrive.isEmpty) return;
    logger.w(
      'Sync skipped $_skippedEntityCount entities across '
      '${_skippedEntityTxIdsByDrive.length} drive(s); their metadata could '
      'not be read from the configured gateway. The next sync reads them '
      'again.',
    );
    for (final entry in _skippedEntityTxIdsByDrive.entries) {
      logger.w('Drive ${entry.key} skipped tx ids: ${entry.value.join(', ')}');
    }
  }

  /// Maximum number of transactions to hold in memory during streaming sync.
  /// Larger values = better throughput, higher memory usage
  /// Smaller values = lower memory usage, more frequent DB commits
  static const kStreamTransactionChunkSize = 1000;

  /// In-flight or completed [updateUserDrives] future to avoid redundant GQL
  /// calls when multiple entry points (syncMetadataOnly, startSync,
  /// startSyncForDrive) call it concurrently or in quick succession.
  /// Cleared after sync completes or when a drive is created/updated.
  Future<void>? _userDrivesUpdateFuture;

  DateTime? _lastSync;

  _SyncRepository({
    required ArweaveService arweave,
    required DriveDao driveDao,
    required ConfigService configService,
    required BatchProcessor batchProcessor,
    required SnapshotValidationService snapshotValidationService,
    required UserPreferencesRepository userPreferencesRepository,
    DriveStateSyncSource? driveStateSyncSource,
    required DriveUnlocker driveUnlocker,
    required Duration statusUpdateTimeout,
    required Duration statusBatchTimeout,
    Future<void> Function(Wallet wallet, SecretKey? cipherKey)?
        resumeKeyChanges,
    required Duration resumeKeyChangesWait,
    required bool repairMisdecodedNames,
  })  : _repairMisdecodedNames = repairMisdecodedNames,
        _resumeKeyChanges = resumeKeyChanges,
        _resumeKeyChangesWait = resumeKeyChangesWait,
        _statusUpdateTimeout = statusUpdateTimeout,
        _statusBatchTimeout = statusBatchTimeout,
        _driveStateSyncSource = driveStateSyncSource,
        _driveUnlocker = driveUnlocker,
        _arweave = arweave,
        _driveDao = driveDao,
        _configService = configService,
        _snapshotValidationService = snapshotValidationService,
        _batchProcessor = batchProcessor,
        _userPreferencesRepository = userPreferencesRepository;

  final Future<void> Function(Wallet wallet, SecretKey? cipherKey)?
      _resumeKeyChanges;

  final Duration _resumeKeyChangesWait;

  final bool _repairMisdecodedNames;

  /// See [SyncRepository]'s `resumeKeyChanges`. Never stops a sync.

  Future<void> _resumeKeyChangesFor(Wallet? wallet, SecretKey? cipherKey,
      {SyncCancellationToken? token}) async {
    final resume = _resumeKeyChanges;
    if (resume == null || wallet == null || (token?.isCancelled ?? false)) {
      return;
    }
    Future<void> run() async {
      try {
        // A sync waits this long at most: a post still under way goes on,
        // and the next pass looks at it again.
        await resume(wallet, cipherKey).timeout(_resumeKeyChangesWait);
      } on TimeoutException {
        logger.w('A drive password change is still under way; syncing on');
      } catch (e, stackTrace) {
        logger.e('Could not continue a drive password change', e, stackTrace);
      }
    }

    // Stop releases the sync at once; the change itself goes on.
    await Future.any([
      run(),
      if (token != null) token.whenCancelled,
    ]);
  }

  @override
  Stream<SyncProgress> syncAllDrives({
    bool syncDeep = false,
    Wallet? wallet,
    String? password,
    SecretKey? cipherKey,
    SyncCancellationToken? cancellationToken,
    Function(String driveId, int txCount)? txFechedCallback,
    List<String>? onlyDriveIds,
  }) async* {
    final token = cancellationToken ?? SyncCancellationToken();

    // Clear shared state from any previous sync to prevent stale data
    _ghostFolders.clear();
    _folderIds.clear();
    _skippedEntityTxIdsByDrive.clear();
    _syncedEntityIdsByDrive.clear();
    _pendingSyncedEntityIdsByDrive.clear();
    _drivesWalkedToTheEnd.clear();
    _unopenedKeyedTxIdsByDrive.clear();
    _lowestUnopenedHeightByDrive.clear();
    _lowestSkippedHeightByDrive.clear();
    _openedTxIdsByDrive.clear();
    _heldTxIdsAtStartByDrive.clear();
    _drivesSkippedWithNoKey.clear();
    _resetMetadataFetchCounts();
    // A fresh listing of the account's drive key records for every sync,
    // before any drive is looked at and before any early return: one kept
    // from an earlier sync, or from Unlock, could miss a newer record.
    _driveUnlocker.refreshKeyRecords();
    await _resumeKeyChangesFor(wallet, cipherKey, token: token);
    // Stopped during that wait: the sync ends as stopped, the change goes on.
    token.checkCancellation();

    // Names a snapshot damaged before snapshots were read as UTF-8 - see
    // [DriveDao.repairMisdecodedNames]. Once per device, before anything
    // reads them.
    await _repairMisdecodedNamesOnce();

    // Every emission of this sync, from the first to the last, goes out
    // through one sink, so the number it reports can only ever climb.
    final syncProgressController = MonotonicProgressSink();

    // The address of the currently logged-in wallet. All pending transactions
    // are uploads made by this wallet, so scoping the status query by it lets
    // the gateway prune its search space. Cross-owner txs (e.g. data txs of
    // files pinned from other authors) won't match this owner; those that we
    // can identify locally are re-queried scoped to their real owner via
    // ownerOverrides in getTransactionConfirmations.
    String? walletAddress;
    if (wallet != null) {
      walletAddress = await wallet.getAddress();
    }

    // Sync the contents of each drive attached in the app.
    _rewalksBeforeRead = _driveDao.rewalksSnapshot();
    var drives = await _driveDao.allDrives().map((d) => d).get();

    // Narrowed to the drives asked for. Named for what it does rather
    // than for its first caller: retrying the failures and syncing a chosen
    // few are the same operation over a different set.
    if (onlyDriveIds != null && onlyDriveIds.isNotEmpty) {
      final only = onlyDriveIds.toSet();
      drives = drives.where((d) => only.contains(d.id)).toList();
    }

    // A private drive with a row and no key can't be read. Syncing it would
    // fetch metadata it can't decrypt and still move its watermark on, so a
    // later attach with its key would resume past items it never read. It is
    // left alone, watermark and all, until a key comes back.
    if (cipherKey != null) {
      final readable = <Drive>[];
      for (final drive in drives) {
        if (await _hasNoKey(drive, cipherKey)) {
          logger.w('Skipping ${drive.id}: a private drive with no key on '
              'this device');
        } else {
          readable.add(drive);
        }
      }
      drives = readable;
    }

    if (drives.isEmpty) {
      yield syncProgressController.raise(SyncProgress.emptySyncCompleted());
      _lastSync = DateTime.now();
      return;
    }

    SyncProgress syncProgress =
        SyncProgress.initial().copyWith(drivesCount: drives.length);

    yield syncProgress = syncProgressController.raise(syncProgress);

    // The first network call of a sync, and the one that has nothing local to
    // fall back on. Until now the dialog sat at 0% with nothing to say while a
    // slow gateway was asked for the chain head.
    syncProgress = syncProgress.copyWith(
      statusMessage: 'Connecting to the network...',
    );
    yield syncProgress = syncProgressController.raise(syncProgress);

    final currentBlockHeight = await retry(
      () async => await _arweave.getCurrentBlockHeight(),
      onRetry: (exception) => logger.w(
        'Retrying for get the current block height',
      ),
    );

    // Probe for drive activity to skip unchanged drives.
    // Partition drives: never-synced drives always need full sync and would
    // poison the probe's minBlockHeight to 0 (causing it to query from genesis,
    // overflow the page limit, and fall back to syncing ALL drives).
    List<Drive> drivesToSync;
    if (syncDeep) {
      drivesToSync = drives;
      // A deep sync passes lastBlockHeight: 0 for every drive below, so every
      // drive is read from the start of its history - not just the ones that
      // have never been synced. Nothing is skipped, so skippedDriveCount is
      // left at its zero default.
      syncProgress = syncProgress.copyWith(
        firstTimeSyncDriveCount: drives.length,
      );
    } else {
      syncProgress = syncProgress.copyWith(
        statusMessage: 'Checking for changes...',
      );
      yield syncProgress = syncProgressController.raise(syncProgress);
      try {
        final neverSyncedDrives = <Drive>[];
        final previouslySyncedDrives = <Drive>[];

        for (final drive in drives) {
          if ((drive.lastBlockHeight ?? 0) == 0) {
            neverSyncedDrives.add(drive);
          } else {
            previouslySyncedDrives.add(drive);
          }
        }

        // Never-synced drives always need full sync
        drivesToSync = [...neverSyncedDrives];

        if (previouslySyncedDrives.isEmpty) {
          // All drives are never-synced; skip probe entirely
          if (neverSyncedDrives.isNotEmpty) {
            logger.i('${neverSyncedDrives.length} drives need first-time sync');
          }
          syncProgress = syncProgress.copyWith(
            firstTimeSyncDriveCount: neverSyncedDrives.length,
          );
        } else {
          // Group previously-synced drives by owner for efficient probing
          final drivesByOwner = <String, List<Drive>>{};
          for (final drive in previouslySyncedDrives) {
            drivesByOwner.putIfAbsent(drive.ownerAddress, () => []).add(drive);
          }

          final activeDriveIds = <String>{};
          bool allComplete = true;

          for (final entry in drivesByOwner.entries) {
            token.checkCancellation();
            final ownerDrives = entry.value;
            final minBlock = ownerDrives
                .map((d) =>
                    _calculateSyncLastBlockHeight(d.lastBlockHeight ?? 0))
                .reduce(min);

            final result = await _arweave.probeActiveDriveIds(
              driveIds: ownerDrives.map((d) => d.id).toList(),
              minBlockHeight: minBlock,
              ownerAddress: entry.key,
            );

            activeDriveIds.addAll(result.activeDriveIds);
            if (!result.isComplete) allComplete = false;
          }

          if (!allComplete) {
            // Can't confirm all drives checked — sync all previously-synced
            for (final drive in previouslySyncedDrives) {
              activeDriveIds.add(drive.id);
            }
          }

          // Add previously-synced drives that have activity
          drivesToSync.addAll(
            previouslySyncedDrives.where((d) => activeDriveIds.contains(d.id)),
          );

          final skipped = drives.length - drivesToSync.length;
          if (skipped > 0) {
            logger.i('Skipping $skipped unchanged drives');
          }
          if (neverSyncedDrives.isNotEmpty) {
            logger.i('${neverSyncedDrives.length} drives need first-time sync');
          }
          syncProgress = syncProgress.copyWith(
            firstTimeSyncDriveCount: neverSyncedDrives.length,
            skippedDriveCount: skipped,
            // Only what the probe answered for: when it could not answer for
            // every owner, every previously synced drive is walked instead.
            unchangedDriveIds: {
              for (final drive in previouslySyncedDrives)
                if (!activeDriveIds.contains(drive.id)) drive.id,
            },
          );
        }
      } on SyncCancelledException {
        // A stop is not a probe failure. Without this the reader's cancel was
        // swallowed here and the sync carried on into the walk - the phase
        // this catch exists for is a best-effort optimisation, and being
        // tolerant of its failure must not make it tolerant of being stopped.
        rethrow;
      } catch (e) {
        logger.w('Drive activity probe failed, syncing all drives: $e');
        drivesToSync = drives;
        // The probe could not answer, so every drive is synced and none is
        // skipped. Each still walks from its own watermark, so the drives read
        // from the start of their history are exactly the never-synced ones.
        syncProgress = syncProgress.copyWith(
          firstTimeSyncDriveCount:
              drives.where((d) => (d.lastBlockHeight ?? 0) == 0).length,
          skippedDriveCount: 0,
        );
      }
    }

    // Clear the probe status message
    syncProgress = syncProgress.copyWith(statusMessage: null);
    yield syncProgress = syncProgressController.raise(syncProgress);

    final numberOfDrivesToSync = drivesToSync.length;

    if (numberOfDrivesToSync == 0) {
      // Probe found no drives with activity — this is a successful no-op sync.
      // It examined nothing, and `emptySyncCompleted` says so: a sync that
      // looked at no drive vouches for no drive.
      logger.i('No drives need syncing');
      // Carry the probe's counts through. "Nothing to do" is exactly the sync
      // where the number of drives it skipped is the whole story.
      yield syncProgressController.raise(
        SyncProgress.emptySyncCompleted().copyWith(
          firstTimeSyncDriveCount: syncProgress.firstTimeSyncDriveCount,
          skippedDriveCount: syncProgress.skippedDriveCount,
          unchangedDriveIds: syncProgress.unchangedDriveIds,
        ),
      );
      _lastSync = DateTime.now();
      return;
    }

    // Name the drives this sync is about to open, before it opens any of them.
    // The probe above may have set some aside as unchanged; those are neither
    // synced nor failed, so nothing else in this report distinguishes them
    // from drives that were read and found clean. See
    // [SyncProgress.examinedDriveIds] - the publish precondition reads this,
    // and it is announced up front so that a sync which dies part-way has
    // still said which drives it may have advanced.
    syncProgress = syncProgress.copyWith(
      drivesCount: numberOfDrivesToSync,
      examinedDriveIds: {for (final drive in drivesToSync) drive.id},
    );
    yield syncProgress = syncProgressController.raise(syncProgress);

    // Batch-fetch snapshots for all drives per owner (1 GQL query per owner
    // instead of 1 per drive). Results are grouped by Drive-Id and passed to
    // each drive's sync to avoid redundant per-drive snapshot queries.
    final prefetchedSnapshots = <String, List<SnapshotEntityTransaction>>{};
    if (_configService.config.enableSyncFromSnapshot && !syncDeep) {
      // The single largest download of a sync - tens of MB for a wallet with
      // history - and the longest stretch of it that said nothing at all.
      syncProgress = syncProgress.copyWith(
        statusMessage: 'Downloading drive snapshots...',
      );
      yield syncProgress = syncProgressController.raise(syncProgress);

      try {
        // Reuse the drivesByOwner grouping from the probe (or rebuild it)
        final snapshotDrivesByOwner = <String, List<Drive>>{};
        for (final drive in drivesToSync) {
          snapshotDrivesByOwner
              .putIfAbsent(drive.ownerAddress, () => [])
              .add(drive);
        }

        for (final entry in snapshotDrivesByOwner.entries) {
          token.checkCancellation();
          final ownerDrives = entry.value;
          // Use only previously-synced drives for minBlock so never-synced
          // drives (lastBlockHeight=0) don't drag the query back to genesis.
          final syncedHeights = ownerDrives
              .where((d) => (d.lastBlockHeight ?? 0) > 0)
              .map(
                  (d) => _calculateSyncLastBlockHeight(d.lastBlockHeight ?? 0));
          final minBlock =
              syncedHeights.isNotEmpty ? syncedHeights.reduce(min) : 0;

          var queryFailed = false;
          final snapshotsStream = _arweave.getAllSnapshotsForDrives(
            ownerDrives.map((d) => d.id).toList(),
            minBlock,
            ownerAddress: entry.key,
            onQueryFailure: () => queryFailed = true,
          );

          await for (final snapshot in snapshotsStream) {
            // The largest download of a sync: a stop must not wait it out.
            token.checkCancellation();
            final driveIdTag = snapshot.tags
                .where((t) => t.name == 'Drive-Id')
                .firstOrNull
                ?.value;
            if (driveIdTag != null) {
              prefetchedSnapshots
                  .putIfAbsent(driveIdTag, () => [])
                  .add(snapshot);
            } else {
              logger.w('Snapshot ${snapshot.id} has no Drive-Id tag, skipping');
            }
          }

          // Record an answer for every drive the query covered, including the
          // ones it found nothing for. `_syncDrive` reads a missing entry as
          // "nobody asked" and asks again per drive, so without this a drive
          // with no snapshots pays for a second, identical query on every
          // sync - the batch already told us the answer was none.
          //
          // Only when the query ran to completion: if it gave up part-way, a
          // drive it never reached would be recorded as having none, and the
          // per-drive fallback that exists for exactly that case would be
          // suppressed.
          if (!queryFailed) {
            for (final drive in ownerDrives) {
              prefetchedSnapshots.putIfAbsent(drive.id, () => []);
            }
          }
        }

        final withSnapshots =
            prefetchedSnapshots.values.where((v) => v.isNotEmpty).length;
        logger.i('[snapshot] prefetched '
            '${prefetchedSnapshots.values.expand((v) => v).length} '
            'for $withSnapshots of ${prefetchedSnapshots.length} drive(s); '
            'the rest are known to have none and will not be re-queried');
      } on SyncCancelledException {
        // Same again: failing to prefetch snapshots is recoverable, being
        // stopped is not something to recover from.
        rethrow;
      } catch (e) {
        logger.w('Snapshot prefetch failed, will fetch per-drive: $e');
        prefetchedSnapshots.clear();
      }

      // Clear the prefetch status message
      syncProgress = syncProgress.copyWith(statusMessage: null);
      yield syncProgress = syncProgressController.raise(syncProgress);
    }

    double totalProgress = 0;

    // Reset the failure simulator for new sync session
    if (SyncFailureSimulator.instance.isEnabled) {
      SyncFailureSimulator.instance.resetFirstDrive();
    }

    // Track if sync was cancelled
    bool wasCancelled = false;

    // The one thing that moves during the drive walk's longest stretch.
    //
    // Published from inside the fetch loop rather than from the `await for`
    // below, because that loop only turns when a batch has been parsed and
    // written - which is after the whole batch's HTTP round trips are done,
    // and those round trips are nearly all of the phase.
    void reportMetadataFetchProgress() {
      syncProgress = syncProgress.copyWith(
        metadataFetchesCompleted: _metadataFetchesCompleted,
        metadataFetchesTotal: _metadataFetchesScheduled,
      );
      syncProgress = syncProgressController.add(syncProgress);
    }

    // Start the async work but don't wait for it yet
    // Using Future.wait with eagerError: false to continue even if some drives fail
    Future.wait(
      drivesToSync.map((drive) async {
        try {
          // Check for cancellation before starting each drive
          token.checkCancellation();

          // Inject simulated failure if enabled (for testing)
          await SyncFailureSimulator.instance.maybeInjectFailure(drive.id);

          final driveSyncProgress = _syncDrive(
            drive.id,
            cipherKey: cipherKey,
            lastBlockHeight: syncDeep
                ? 0
                : _calculateSyncLastBlockHeight(drive.lastBlockHeight ?? 0),
            currentBlockHeight: currentBlockHeight,
            syncDeep: syncDeep,
            transactionParseBatchSize: _transactionParseBatchSize(syncProgress),
            ownerAddress: drive.ownerAddress,
            txFechedCallback: txFechedCallback,
            cancellationToken: token,
            prefetchedSnapshots: prefetchedSnapshots[drive.id],
            skipPendingTxFetch:
                walletAddress != null && drive.ownerAddress != walletAddress,
            walletAddress: walletAddress,
            onMetadataFetchProgress: reportMetadataFetchProgress,
          );

          double currentDriveProgress = 0;
          await for (var driveProgress in driveSyncProgress) {
            // Check for cancellation during sync
            token.checkCancellation();

            // The walk's whole share of the bar, divided across the drives
            // in it. The sink guards the ordering - these drives run
            // concurrently over a shared counter, and a drive's own progress
            // is read off block heights a composite history can hand back out
            // of order - but the ceiling has to be applied here, at the phase
            // it belongs to. A transaction mined after the head was read
            // yields a drive progress above 1, and a walk value above the
            // walk's end would become the high-water mark and pin the whole
            // tail behind it without ever exceeding 1.0.
            currentDriveProgress = ((totalProgress + driveProgress) /
                    numberOfDrivesToSync *
                    _progressDriveWalkEnd)
                .clamp(0.0, _progressDriveWalkEnd);
            syncProgress = syncProgress.copyWith(
              progress: currentDriveProgress,
              // Live, for the same reason as the single-drive walk: a count
              // that can only rise is a better thing to watch than a fraction
              // that cannot move.
              entitiesSynced: _syncedEntityCount,
            );
            syncProgress = syncProgressController.add(syncProgress);
          }
          totalProgress += 1;
          final skipped = _drivesSkippedWithNoKey.contains(drive.id);
          syncProgress = syncProgress.copyWith(
            // Counts drives done, as the catch below does for failures.
            drivesSynced: syncProgress.drivesSynced + 1,
            // Recorded only on the path that got to the end. The catch below
            // increments the same counters for a drive that failed, and a
            // drive that failed has not been synced. Nor has one skipped for
            // having no key.
            syncedDriveIds: [
              ...syncProgress.syncedDriveIds,
              if (!skipped) drive.id,
            ],
            progress:
                (totalProgress / numberOfDrivesToSync) * _progressDriveWalkEnd,
          );
          syncProgress = syncProgressController.add(syncProgress);
        } catch (e) {
          // Handle cancellation specially
          if (e is SyncCancelledException) {
            wasCancelled = true;
            // Don't count as failure, just stop processing this drive
            return;
          }

          // Track the failure but continue with other drives
          logger.e('Failed to sync drive ${drive.id}', e);

          final updatedFailedDrives =
              List<String>.from(syncProgress.failedDriveIds)..add(drive.id);
          final updatedErrorMessages = Map<String, String>.from(
              syncProgress.errorMessages)
            ..putIfAbsent(
                drive.id, () => '${drive.name}: ${_extractErrorMessage(e)}');

          // Still increment progress but mark as failed
          totalProgress += 1;
          syncProgress = syncProgress.copyWith(
            drivesSynced: syncProgress.drivesSynced + 1,
            progress:
                (totalProgress / numberOfDrivesToSync) * _progressDriveWalkEnd,
            failedQueries: syncProgress.failedQueries + 1,
            failedDriveIds: updatedFailedDrives,
            errorMessages: updatedErrorMessages,
          );
          syncProgress = syncProgressController.add(syncProgress);
        }
      }),
      eagerError: false, // Continue processing even if some drives fail
    ).then((_) async {
      try {
        // If sync was cancelled during drive sync, add error to stream
        if (wasCancelled) {
          logger.d(
              'Sync was cancelled during drive sync, adding error to stream');
          await _createGhostsForFinishedDrives(
            {...syncProgress.syncedDriveIds, ..._drivesWalkedToTheEnd},
            ownerAddress: walletAddress,
          );
          // Clear the maps on cancellation to prevent state issues
          _ghostFolders.clear();
          _folderIds.clear();
          syncProgressController.addError(SyncCancelledException());
          await syncProgressController.close();
          return; // Exit early
        }

        // Check if we should skip post-sync operations due to failures
        final successfulSyncs =
            syncProgress.drivesSynced - syncProgress.failedQueries;
        if (successfulSyncs == 0) {
          logger.w('All drives failed to sync. Skipping post-sync operations.');
          logger.d('Closing sync progress controller due to all failures');
          await syncProgressController.close();
          return; // Exit early if all drives failed
        }

        // Continue with post-sync operations only if at least some drives succeeded
        logger.i('Creating ghosts...');

        // Check for cancellation before ghost creation
        token.checkCancellation();

        // The walk is over, so this phase starts where the walk ended
        // rather than skipping past it.
        syncProgress = syncProgress.copyWith(
          progress: _progressDriveWalkEnd,
          statusMessage: 'Creating ghost folders...',
          // Given back with the walk that owned it. Left set, "Reading n of n"
          // would sit on top of every phase that follows - all of which have
          // something of their own to say.
          metadataFetchesCompleted: 0,
          metadataFetchesTotal: 0,
        );
        syncProgress = syncProgressController.add(syncProgress);

        await createGhosts(
          driveDao: _driveDao,
          ownerAddress: await wallet?.getAddress(),
          ghostFolders: _ghostsOfDrivesReadInFull(),
          onProgress: (fraction) {
            syncProgress = syncProgress.copyWith(
              progress: _phaseProgress(
                _progressDriveWalkEnd,
                _progressGhostFoldersEnd,
                fraction,
              ),
            );
            syncProgress = syncProgressController.add(syncProgress);
          },
        );

        // Ghosts are done whether there were any to write or not, so the
        // phase closes on its own boundary instead of leaving the bar
        // wherever the loop happened to stop.
        syncProgress = syncProgress.copyWith(
          progress: _progressGhostFoldersEnd,
        );
        syncProgress = syncProgressController.add(syncProgress);

        /// Clear the ghost folders after they are created
        _ghostFolders.clear();

        /// Clear the folder ids after they are created
        _folderIds.clear();

        logger.i('Ghosts created...');

        // License sync removed — licenses are now fetched on-demand when the
        // user views file details. This avoids thousands of GraphQL queries
        // during sync for display-only data.

        logger.i('Updating transaction statuses...');

        // Check for cancellation before transaction status updates
        token.checkCancellation();

        syncProgress = syncProgress.copyWith(
          progress: _progressGhostFoldersEnd,
          statusMessage: 'Updating transaction statuses...',
        );
        syncProgress = syncProgressController.add(syncProgress);

        final metadataTxsFromSnapshots =
            await SnapshotItemOnChain.getAllCachedTransactionIds();
        final confirmedFileTxIds = <String>[];
        if (metadataTxsFromSnapshots.isNotEmpty) {
          final chunkCount = (metadataTxsFromSnapshots.length / 500).ceil();
          var chunksRead = 0;
          for (var i = 0; i < metadataTxsFromSnapshots.length; i += 500) {
            final chunk = metadataTxsFromSnapshots.sublist(
                i, min(i + 500, metadataTxsFromSnapshots.length));
            final rows = await _driveDao
                .fileRevisionDataTxIdsByMetadataTxIds(metadataTxIds: chunk)
                .get();
            confirmedFileTxIds.addAll(rows);
            // One chunk read is one step of this phase - reported off the
            // query that was already being made, not a new one.
            chunksRead++;
            syncProgress = syncProgress.copyWith(
              progress: _phaseProgress(
                _progressGhostFoldersEnd,
                _progressPendingScanEnd,
                chunksRead / chunkCount,
              ),
            );
            syncProgress = syncProgressController.add(syncProgress);
          }
        }
        // Clear cached transaction IDs now that we've used them
        SnapshotItemOnChain.clearAllCachedTransactionIds();
        final hasHiddenItems = await _driveDao.hasHiddenItems().getSingle();
        await _userPreferencesRepository.saveUserHasHiddenItem(hasHiddenItems);
        await _userPreferencesRepository.load();

        // Everything readable locally has been read; what is left is the
        // gateway.
        syncProgress = syncProgress.copyWith(
          progress: _progressPendingScanEnd,
        );
        syncProgress = syncProgressController.add(syncProgress);

        // Wrap transaction status update with cancellation check and timeout
        final statusPass = statusPassTokenFor(token);
        try {
          await Future.wait(
            [
              _updateTransactionStatuses(
                driveDao: _driveDao,
                arweave: _arweave,
                // Scope the gateway query to the logged-in wallet for selectivity.
                ownerAddress: walletAddress,
                txsIdsToSkip: confirmedFileTxIds,
                cancellationToken: statusPass.token,
                onLocalProgress: (fraction) {
                  syncProgress = syncProgress.copyWith(
                    progress: _phaseProgress(
                      _progressPendingScanEnd,
                      _progressTxPrepEnd,
                      fraction,
                    ),
                  );
                  syncProgress = syncProgressController.add(syncProgress);
                },
                onProgress: (fraction) {
                  syncProgress = syncProgress.copyWith(
                    progress: _phaseProgress(
                      _progressTxPrepEnd,
                      _progressTxStatusEnd,
                      fraction,
                    ),
                  );
                  syncProgress = syncProgressController.add(syncProgress);
                },
                onGatewayPhase: (active) {
                  syncProgress = syncProgress.copyWith(isIndeterminate: active);
                  syncProgress = syncProgressController.add(syncProgress);
                },
                // Part of a batch went unanswered: owed, like a timed out pass.
                onBatchTimedOut: () {
                  syncProgress =
                      syncProgress.copyWith(statusPassTimedOut: true);
                  syncProgress = syncProgressController.add(syncProgress);
                },
              ).timeout(
                _statusUpdateTimeout,
                onTimeout: () {
                  // Check if cancelled before timing out
                  token.checkCancellation();
                  logger.w('Transaction status update timed out after '
                      '${_statusUpdateTimeout.inSeconds}s');
                  // Stop the abandoned pass, so the follow-up that
                  // `SyncCubit` starts on the flag below is the only one.
                  statusPass.token.cancel();
                  // Update status message to indicate timeout but don't treat as error
                  syncProgress = syncProgress.copyWith(
                    statusMessage: 'Completing sync...',
                    isIndeterminate: false,
                    statusPassTimedOut: true,
                  );
                  syncProgress = syncProgressController.add(syncProgress);
                  // Continue without updating transaction statuses
                },
              ),
            ],
          );
        } catch (e) {
          // Re-throw cancellation exceptions
          if (e is SyncCancelledException) {
            rethrow;
          }
          logger.w('Failed to update transaction statuses, continuing: $e');
          // Don't fail the entire sync if transaction status update fails
        } finally {
          statusPass.dispose();
        }

        // The gateway is done with, however that went - answered, failed or
        // timed out. The phase closes on its boundary either way, because the
        // work after it is the completion itself, and the bar goes back to
        // being a number here whatever the loop did or did not manage to say.
        syncProgress = syncProgress.copyWith(
          progress: _progressTxStatusEnd,
          isIndeterminate: false,
        );
        syncProgress = syncProgressController.add(syncProgress);

        _lastSync = DateTime.now();
        // Invalidate drive caches so next sync re-fetches fresh data
        _userDrivesUpdateFuture = null;
        _arweave.clearUserDriveTxsCache();

        // Exactly 1.0, and only here.
        syncProgress = syncProgress.copyWith(
          progress: _progressComplete,
          statusMessage: 'Sync complete',
          entitiesSynced: _syncedEntityCount,
          skippedEntityCount: _skippedEntityCount,
          skippedEntityTxIdsByDrive: _skippedEntityTxIdsByDriveSnapshot,
        );
        syncProgress = syncProgressController.add(syncProgress);
        _logSkippedEntities();

        // Close the controller when everything is done
        logger.d('Sync completed successfully, closing controller');
        await syncProgressController.close();
      } catch (e) {
        // Handle cancellation during post-sync operations
        if (e is SyncCancelledException) {
          logger.i('Sync cancelled during post-sync operations');
          // Every drive in the walk finished, so each keeps its ghosts. A
          // no-op when they were already written before the stop.
          await _createGhostsForFinishedDrives(
            {...syncProgress.syncedDriveIds, ..._drivesWalkedToTheEnd},
            ownerAddress: walletAddress,
          );
          // Clear the maps on cancellation to prevent state issues
          _ghostFolders.clear();
          _folderIds.clear();
          syncProgressController
              .addError(e); // Add error to stream so cubit sees it
          await syncProgressController.close();
          return; // Don't rethrow - error is in stream
        }
        // Other errors - log and add to stream
        logger.e('Error during post-sync operations', e);
        // Clear the maps on any error to prevent state issues
        _ghostFolders.clear();
        _folderIds.clear();
        syncProgressController.addError(e);
        await syncProgressController.close();
        return;
      }
    }).catchError((error) async {
      // Clear the maps on any error to prevent state issues
      _ghostFolders.clear();
      _folderIds.clear();
      // Add error to stream and close
      logger.d('Sync failed with error, closing controller: $error');
      if (!syncProgressController.isClosed) {
        syncProgressController.addError(error);
        await syncProgressController.close();
      }
    });

    // Yield from the stream while the sync is happening
    yield* syncProgressController.stream;
  }

  String _extractErrorMessage(dynamic error) {
    if (error == null) return 'Unknown error';

    final errorStr = error.toString();

    // Check for common error patterns
    if (errorStr.contains('504')) {
      return 'Gateway timeout (504)';
    } else if (errorStr.contains('502')) {
      return 'Bad gateway (502)';
    } else if (errorStr.contains('503')) {
      return 'Service unavailable (503)';
    } else if (errorStr.contains('timeout')) {
      return 'Request timeout';
    } else if (errorStr.contains('GraphQL')) {
      return 'GraphQL query failed';
    } else if (errorStr.contains('network')) {
      return 'Network error';
    }

    // A release build names classes "minified:Xy", which no person can read:
    // those parts say "Unknown error" instead. The error itself is in the log.
    final readable = withoutOpaqueParts(errorStr);

    // Return a truncated version of the error message
    return readable.length > 100
        ? '${readable.substring(0, 100)}...'
        : readable;
  }

  @override
  Stream<SyncProgress> syncSingleDrive({
    required String driveId,
    bool syncDeep = false,
    Wallet? wallet,
    String? password,
    SecretKey? cipherKey,
    SyncCancellationToken? cancellationToken,
    Function(String driveId, int txCount)? txFechedCallback,
  }) async* {
    final token = cancellationToken ?? SyncCancellationToken();

    // Clear shared state from any previous sync to prevent stale data
    _ghostFolders.clear();
    _folderIds.clear();
    _skippedEntityTxIdsByDrive.clear();
    _syncedEntityIdsByDrive.clear();
    _pendingSyncedEntityIdsByDrive.clear();
    _drivesWalkedToTheEnd.clear();
    _unopenedKeyedTxIdsByDrive.clear();
    _lowestUnopenedHeightByDrive.clear();
    _lowestSkippedHeightByDrive.clear();
    _openedTxIdsByDrive.clear();
    _heldTxIdsAtStartByDrive.clear();
    _drivesSkippedWithNoKey.clear();
    _resetMetadataFetchCounts();
    // A fresh listing of the account's drive key records for every sync,
    // before any drive is looked at and before any early return: one kept
    // from an earlier sync, or from Unlock, could miss a newer record.
    _driveUnlocker.refreshKeyRecords();

    // Names a snapshot damaged before snapshots were read as UTF-8 - see
    // [DriveDao.repairMisdecodedNames]. Once per device, before anything
    // reads them.
    await _repairMisdecodedNamesOnce();

    // Every emission of this sync, from the first to the last, goes out
    // through one sink, so the number it reports can only ever climb.
    final syncProgressController = MonotonicProgressSink();

    // Get the specific drive
    _rewalksBeforeRead = _driveDao.rewalksSnapshot();
    final drive = await _driveDao.driveById(driveId: driveId).getSingleOrNull();
    if (drive == null) {
      yield syncProgressController.raise(SyncProgress.emptySyncCompleted());
      return;
    }

    SyncProgress syncProgress = SyncProgress.initial().copyWith(
      drivesCount: 1,
      isSingleDriveSync: true,
      driveName: drive.name,
      // The one drive this sync opens. Announced here, before any of its work,
      // for the reason given on [SyncProgress.examinedDriveIds]. Note the
      // early return above: a drive that is not in the database is *not*
      // examined, and `emptySyncCompleted` names nobody.
      examinedDriveIds: {driveId},
      // Same question this path already answers below when it decides where to
      // start the walk: a deep sync reads from block zero, and so does a drive
      // that has never been synced. Set here rather than left at its default,
      // because a field that is only correct on the all-drives path is worse
      // than one that is absent - a caller cannot tell which it is holding.
      firstTimeSyncDriveCount:
          syncDeep || (drive.lastBlockHeight ?? 0) == 0 ? 1 : 0,
    );
    yield syncProgress = syncProgressController.raise(syncProgress);

    // Same silent first call as the all-drives path.
    syncProgress = syncProgress.copyWith(
      statusMessage: 'Connecting to the network...',
    );
    yield syncProgress = syncProgressController.raise(syncProgress);

    final currentBlockHeight = await retry(
      () async => await _arweave.getCurrentBlockHeight(),
      onRetry: (exception) => logger.w(
        'Retrying for get the current block height',
      ),
    );

    // The walk that follows is reported as a percentage - but not yet. Its
    // first fraction is read off a block height, and no block height exists
    // until the gateway has answered the whole first history query, which on a
    // never-walked drive is the longest single wait in the sync. Clearing the
    // message here is what put a motionless "0% complete" on screen for that
    // entire round trip: a figure the sync did not have, sitting still, which
    // is the one thing this panel exists to stop.
    //
    // So the phase names itself and the bar is told it has nothing to measure.
    // Both are given up the moment the walk reports a fraction of its own -
    // see walkHasMeasuredProgress below - and the percentage takes over
    // from there, exactly as it did.
    syncProgress = syncProgress.copyWith(
      statusMessage: _readingDriveHistoryMessage,
      isIndeterminate: true,
    );
    yield syncProgress = syncProgressController.raise(syncProgress);

    // Store ghost folders for this drive only
    final driveGhostFolders = <String, GhostFolder>{};

    // The one thing that moves while the drive's metadata is being fetched -
    // see the identical closure on the all-drives path.
    void reportMetadataFetchProgress() {
      syncProgress = syncProgress.copyWith(
        metadataFetchesCompleted: _metadataFetchesCompleted,
        metadataFetchesTotal: _metadataFetchesScheduled,
      );
      syncProgress = syncProgressController.add(syncProgress);
    }

    // Start the async work
    Future.microtask(() async {
      try {
        // Check for cancellation before starting
        token.checkCancellation();

        final walletAddress = await wallet?.getAddress();

        final driveSyncProgress = _syncDrive(
          drive.id,
          cipherKey: cipherKey,
          lastBlockHeight: syncDeep
              ? 0
              : _calculateSyncLastBlockHeight(drive.lastBlockHeight ?? 0),
          currentBlockHeight: currentBlockHeight,
          syncDeep: syncDeep,
          transactionParseBatchSize: 200,
          ownerAddress: drive.ownerAddress,
          txFechedCallback: txFechedCallback,
          cancellationToken: token,
          skipPendingTxFetch:
              walletAddress != null && drive.ownerAddress != walletAddress,
          walletAddress: walletAddress,
          onMetadataFetchProgress: reportMetadataFetchProgress,
        );

        // Whether the walk has yet produced a fraction that means something.
        // Until it has, the panel is showing a named phase and a sweeping bar
        // rather than a number; the first real measurement is what hands the
        // display back to the percentage.
        var walkHasMeasuredProgress = false;

        await for (var driveProgress in driveSyncProgress) {
          // Check for cancellation during sync
          token.checkCancellation();

          if (!walkHasMeasuredProgress && driveProgress > 0) {
            walkHasMeasuredProgress = true;

            syncProgress = syncProgress.copyWith(
              statusMessage: null,
              isIndeterminate: false,
            );
          }

          // The walk's whole share of the bar. The sink guards the ordering
          // - a drive's progress is read off block heights a composite
          // history can hand back out of order - but the ceiling belongs
          // here: a transaction mined after the head was read yields a drive
          // progress above 1, and a walk value above the walk's end would
          // pin every phase after it without ever exceeding 1.0.
          syncProgress = syncProgress.copyWith(
            progress: (driveProgress * _progressDriveWalkEnd)
                .clamp(0.0, _progressDriveWalkEnd),
            // The count is already accumulating per batch in
            // _recordSyncedEntities; it was only ever read at the final
            // emission. Published live it is a better number than the
            // percentage beside it: it needs no total, so it is honest from
            // the first batch, it can only go up, and it is in the user's own
            // units rather than blocks.
            entitiesSynced: _syncedEntityCount,
          );
          syncProgress = syncProgressController.add(syncProgress);
        }

        // A drive skipped for having no key was not synced: nothing was
        // read, so nothing follows, and it is neither counted nor named as
        // synced ("Synced just now" would be false).
        if (_drivesSkippedWithNoKey.contains(driveId)) {
          syncProgress = syncProgress.copyWith(
            progress: _progressComplete,
            statusMessage: null,
            isIndeterminate: false,
            metadataFetchesCompleted: 0,
            metadataFetchesTotal: 0,
          );
          syncProgress = syncProgressController.add(syncProgress);
          await syncProgressController.close();
          return;
        }

        // The walk is over however it went, so whatever it was allowed to
        // withhold while it had nothing to measure is given back here: a walk
        // that ended without ever reporting a fraction must not leave the bar
        // sweeping into the phases that follow it.
        syncProgress = syncProgress.copyWith(
          drivesSynced: 1,
          syncedDriveIds: [driveId],
          progress: _progressDriveWalkEnd,
          statusMessage: null,
          isIndeterminate: false,
          // Given back with the walk that owned it, for the same reason the
          // sweeping bar is: nothing after this point is a metadata fetch.
          metadataFetchesCompleted: 0,
          metadataFetchesTotal: 0,
        );
        syncProgress = syncProgressController.add(syncProgress);

        // Copy ghost folders for this drive only
        for (final entry in _ghostsOfDrivesReadInFull().entries) {
          if (entry.value.driveId == driveId) {
            driveGhostFolders[entry.key] = entry.value;
          }
        }

        // Check for cancellation before ghost creation
        token.checkCancellation();

        // The walk is over, so this phase starts where the walk ended
        // rather than skipping past it.
        syncProgress = syncProgress.copyWith(
          progress: _progressDriveWalkEnd,
          statusMessage: 'Creating ghost folders...',
        );
        syncProgress = syncProgressController.add(syncProgress);

        logger.i('Creating ghosts for single drive sync...');

        await createGhosts(
          driveDao: _driveDao,
          ownerAddress: await wallet?.getAddress(),
          ghostFolders: driveGhostFolders,
          onProgress: (fraction) {
            syncProgress = syncProgress.copyWith(
              progress: _phaseProgress(
                _progressDriveWalkEnd,
                _progressGhostFoldersEnd,
                fraction,
              ),
            );
            syncProgress = syncProgressController.add(syncProgress);
          },
        );

        // Ghosts are done whether there were any to write or not, so the
        // phase closes on its own boundary.
        syncProgress = syncProgress.copyWith(
          progress: _progressGhostFoldersEnd,
        );
        syncProgress = syncProgressController.add(syncProgress);

        // Remove processed ghost folders from the main map
        for (final key in driveGhostFolders.keys) {
          _ghostFolders.remove(key);
        }

        logger.i('Ghosts created for single drive...');

        // Check for cancellation before license sync
        token.checkCancellation();

        // License sync removed — fetched on-demand in file details panel.

        // Check for cancellation before transaction status updates
        token.checkCancellation();

        syncProgress = syncProgress.copyWith(
          progress: _progressGhostFoldersEnd,
          statusMessage: 'Updating transaction statuses...',
        );
        syncProgress = syncProgressController.add(syncProgress);

        logger.i('Updating transaction statuses for single drive...');

        // This phase's local reads: the drive's revisions, the transaction ids
        // the snapshots already covered, then the hidden-item preference.
        // Three steps, reported as each one lands. All three reads already
        // happened; only the reporting is new.
        const localReadCount = 3;
        var localReadsDone = 0;
        void reportLocalRead() {
          localReadsDone++;
          syncProgress = syncProgress.copyWith(
            progress: _phaseProgress(
              _progressGhostFoldersEnd,
              _progressPendingScanEnd,
              localReadsDone / localReadCount,
            ),
          );
          syncProgress = syncProgressController.add(syncProgress);
        }

        // The drive's own transactions, to scope the status pass: its files'
        // data and the metadata of every change to the drive, its folders and
        // its files. Publish waits while that metadata is pending; with the
        // data alone, the drive menu's "Sync this drive" left it waiting until
        // the next full sync.
        final db = _driveDao.db;
        final driveFileRevisions = await (db.fileRevisions.select()
              ..where((r) => r.driveId.equals(driveId)))
            .get();
        final folderMetadataTxIds = await (db.selectOnly(db.folderRevisions)
              ..addColumns([db.folderRevisions.metadataTxId])
              ..where(db.folderRevisions.driveId.equals(driveId)))
            .map((row) => row.read(db.folderRevisions.metadataTxId)!)
            .get();
        final driveMetadataTxIds = await (db.selectOnly(db.driveRevisions)
              ..addColumns([db.driveRevisions.metadataTxId])
              ..where(db.driveRevisions.driveId.equals(driveId)))
            .map((row) => row.read(db.driveRevisions.metadataTxId)!)
            .get();
        reportLocalRead();
        final driveTxIds = {
          for (final r in driveFileRevisions) ...[r.dataTxId, r.metadataTxId],
          ...folderMetadataTxIds,
          ...driveMetadataTxIds,
        };

        final metadataTxsFromSnapshots =
            await SnapshotItemOnChain.getAllCachedTransactionIds();
        reportLocalRead();
        final confirmedFileTxIds = driveFileRevisions
            .where((file) =>
                file.driveId == driveId &&
                metadataTxsFromSnapshots.contains(file.metadataTxId))
            .map((file) => file.dataTxId)
            .toList();

        // Clear cached transaction IDs for this drive
        SnapshotItemOnChain.clearAllCachedTransactionIds();

        // Check for hidden items in this drive and update preferences
        final hasHiddenItems = await _driveDao.hasHiddenItems().getSingle();
        await _userPreferencesRepository.saveUserHasHiddenItem(hasHiddenItems);
        await _userPreferencesRepository.load();
        reportLocalRead();

        final statusPass = statusPassTokenFor(token);
        try {
          await _updateTransactionStatusesForDrive(
            driveDao: _driveDao,
            arweave: _arweave,
            driveTxIds: driveTxIds,
            // Scope the gateway query to this drive's owner for selectivity.
            ownerAddress: drive.ownerAddress,
            txsIdsToSkip: confirmedFileTxIds,
            cancellationToken: statusPass.token,
            onLocalProgress: (fraction) {
              syncProgress = syncProgress.copyWith(
                progress: _phaseProgress(
                  _progressPendingScanEnd,
                  _progressTxPrepEnd,
                  fraction,
                ),
              );
              syncProgress = syncProgressController.add(syncProgress);
            },
            onProgress: (fraction) {
              syncProgress = syncProgress.copyWith(
                progress: _phaseProgress(
                  _progressTxPrepEnd,
                  _progressTxStatusEnd,
                  fraction,
                ),
              );
              syncProgress = syncProgressController.add(syncProgress);
            },
            onGatewayPhase: (active) {
              syncProgress = syncProgress.copyWith(isIndeterminate: active);
              syncProgress = syncProgressController.add(syncProgress);
            },
            // See the same callback in [syncAllDrives].
            onBatchTimedOut: () {
              syncProgress = syncProgress.copyWith(statusPassTimedOut: true);
              syncProgress = syncProgressController.add(syncProgress);
            },
          ).timeout(
            _statusUpdateTimeout,
            onTimeout: () {
              token.checkCancellation();
              logger.w('Transaction status update timed out after '
                  '${_statusUpdateTimeout.inSeconds}s for single drive');
              // See the same branch in [syncAllDrives].
              statusPass.token.cancel();
              syncProgress = syncProgress.copyWith(
                statusMessage: 'Completing sync...',
                isIndeterminate: false,
                statusPassTimedOut: true,
              );
              syncProgress = syncProgressController.add(syncProgress);
            },
          );
        } catch (e) {
          if (e is SyncCancelledException) {
            rethrow;
          }
          logger.w(
              'Failed to update transaction statuses for single drive, continuing: $e');
        } finally {
          statusPass.dispose();
        }

        // The gateway is done with, however that went. The phase closes on its
        // boundary either way, because the work after it is the completion,
        // and the bar goes back to being a number here regardless.
        syncProgress = syncProgress.copyWith(
          progress: _progressTxStatusEnd,
          isIndeterminate: false,
        );
        syncProgress = syncProgressController.add(syncProgress);

        _lastSync = DateTime.now();
        // Invalidate drive caches so next sync re-fetches fresh data
        _userDrivesUpdateFuture = null;
        _arweave.clearUserDriveTxsCache();

        // Exactly 1.0, and only here.
        syncProgress = syncProgress.copyWith(
          progress: _progressComplete,
          statusMessage: 'Sync complete',
          entitiesSynced: _syncedEntityCount,
          skippedEntityCount: _skippedEntityCount,
          skippedEntityTxIdsByDrive: _skippedEntityTxIdsByDriveSnapshot,
        );
        syncProgress = syncProgressController.add(syncProgress);
        _logSkippedEntities();

        logger
            .d('Single drive sync completed successfully, closing controller');
        await syncProgressController.close();
      } catch (e) {
        if (e is SyncCancelledException) {
          logger.i('Single drive sync cancelled');
          // A stop after the watermark was raised leaves a finished drive,
          // and the next sync starts above the files that called for its
          // ghosts. See [_createGhostsForFinishedDrives].
          if (_drivesWalkedToTheEnd.contains(driveId)) {
            String? ownerAddress;
            try {
              ownerAddress = await wallet?.getAddress();
            } catch (_) {}
            await _createGhostsForFinishedDrives(
              {driveId},
              ownerAddress: ownerAddress,
            );
          }
          // Clear per-sync state to prevent leaking into subsequent runs
          driveGhostFolders.clear();
          _folderIds.clear();
          // Remove any ghost folders for this drive from the instance map
          _ghostFolders.removeWhere((_, v) => v.driveId == driveId);
          syncProgressController.addError(e);
          await syncProgressController.close();
          return;
        }

        // Track the failure
        logger.e('Failed to sync drive $driveId', e);

        // Clear per-sync state on error to prevent leaking into subsequent runs
        driveGhostFolders.clear();
        _folderIds.clear();
        // Remove any ghost folders for this drive from the instance map
        _ghostFolders.removeWhere((_, v) => v.driveId == driveId);

        final updatedErrorMessages =
            Map<String, String>.from(syncProgress.errorMessages)
              ..putIfAbsent(
                  driveId, () => '${drive.name}: ${_extractErrorMessage(e)}');

        // Whatever phase the sync was in, it is not in it any more. A
        // terminal emission that still names the wait it died during - and
        // still tells the bar it cannot be measured - describes work nothing
        // is doing.
        syncProgress = syncProgress.copyWith(
          drivesSynced: 1,
          progress: _progressComplete,
          failedQueries: 1,
          failedDriveIds: [driveId],
          errorMessages: updatedErrorMessages,
          statusMessage: null,
          isIndeterminate: false,
        );
        syncProgress = syncProgressController.add(syncProgress);
        await syncProgressController.close();
      }
    }).catchError((error) async {
      // Clear per-sync state on error to prevent leaking into subsequent runs
      driveGhostFolders.clear();
      _folderIds.clear();
      // Remove any ghost folders for this drive from the instance map
      _ghostFolders.removeWhere((_, v) => v.driveId == driveId);
      logger
          .d('Single drive sync failed with error, closing controller: $error');
      if (!syncProgressController.isClosed) {
        syncProgressController.addError(error);
        await syncProgressController.close();
      }
    });

    // Yield from the stream while the sync is happening
    yield* syncProgressController.stream;
  }

  /// Updates transaction statuses scoped to a specific drive's transactions
  Future<void> _updateTransactionStatusesForDrive({
    required DriveDao driveDao,
    required ArweaveService arweave,
    required Set<String> driveTxIds,
    String? ownerAddress,
    List<TxID> txsIdsToSkip = const [],
    SyncCancellationToken? cancellationToken,

    /// Called as this phase's local database reads land, with the fraction of
    /// them done. Both already happened; only the reporting is new.
    void Function(double fraction)? onLocalProgress,

    /// Called as the rest of the phase lands - the date pre-load chunks and
    /// each gateway confirmation batch - with the fraction of it done.
    /// Reporting only.
    void Function(double fraction)? onProgress,

    /// Called with true when the gateway confirmation loop begins and false
    /// when it is over. See [_updateTransactionStatuses].
    void Function(bool active)? onGatewayPhase,

    /// Called when a batch of the gateway's answers ran out of time, so some
    /// of its transactions stay pending though the pass as a whole finished.
    void Function()? onBatchTimedOut,
  }) async {
    cancellationToken?.checkCancellation();

    // The two local reads this phase makes before it touches the gateway,
    // reported as each lands. Both were already being made.
    const localReadCount = 2;
    var localReadsDone = 0;
    void reportLocalRead() {
      localReadsDone++;
      onLocalProgress?.call(localReadsDone / localReadCount);
    }

    final ownerOverrides = await _buildPinnedDataTxOwnerOverrides(driveDao);
    reportLocalRead();

    // Load all pending transactions and filter to this drive
    final allPendingTxs = await driveDao.pendingTransactions().get();
    reportLocalRead();
    final drivePendingTxs =
        allPendingTxs.where((tx) => driveTxIds.contains(tx.id)).toList();

    logger.i(
        'Loaded ${drivePendingTxs.length} pending transactions for drive (from ${allPendingTxs.length} total)');

    final pendingTxMap = <String, NetworkTransaction>{
      for (final tx in drivePendingTxs) tx.id: tx,
    };

    // Remove transactions to skip
    for (final txId in txsIdsToSkip) {
      pendingTxMap.remove(txId);
    }

    // Bulk pre-load dateCreated for pending txs missing it (avoids N+1 queries)
    final txIdsNeedingDates = pendingTxMap.entries
        .where((e) => e.value.transactionDateCreated == null)
        .map((e) => e.key)
        .toList();

    // What is left of the phase after the local reads above, counted off the
    // work it already does: one step per date pre-load chunk, one per
    // confirmation batch. No extra query, and no invented ramp - a phase with
    // a single batch reports a single step, because a single step is what it
    // has. Finer detail than this lives inside the gateway call itself and
    // would mean changing ArweaveService, which is why the gateway stretch is
    // drawn as indeterminate rather than as a number.
    const page = 5000;
    final totalSteps = (txIdsNeedingDates.length / 500).ceil() +
        (pendingTxMap.length / page).ceil();
    var stepsDone = 0;
    void reportStep() {
      if (totalSteps == 0) return;
      stepsDone++;
      onProgress?.call(stepsDone / totalSteps);
    }

    final dateCreatedCache = <String, DateTime?>{};
    if (txIdsNeedingDates.isNotEmpty) {
      for (var i = 0; i < txIdsNeedingDates.length; i += 500) {
        final chunk = txIdsNeedingDates.sublist(
            i, min(i + 500, txIdsNeedingDates.length));
        final rows = await driveDao
            .fileRevisionDateCreatedByDataTxIds(txIds: chunk)
            .get();
        for (final row in rows) {
          dateCreatedCache[row.dataTxId] = row.dateCreated;
        }
        reportStep();
      }
    }

    final length = pendingTxMap.length;
    final list = pendingTxMap.keys.toList();

    // From here the phase belongs to the gateway, and how long it takes is
    // the gateway's to know. Rather than cross points of the bar on no
    // evidence, the bar goes indeterminate for the duration and picks the
    // number back up on the far side - however that side is reached.
    final batchCount = (length / page).ceil();
    if (batchCount > 0) {
      onGatewayPhase?.call(true);
    }

    for (var i = 0; i < length / page; i++) {
      cancellationToken?.checkCancellation();

      final confirmations = <String?, int>{};
      final currentPage = <String>[];

      for (var j = i * page; j < ((i + 1) * page); j++) {
        if (j >= length) {
          break;
        }
        currentPage.add(list[j]);
      }

      cancellationToken?.checkCancellation();

      // Caller-owned sink populated with each resolved confirmation; on timeout
      // we fall back to it so progress made before the deadline isn't lost.
      final verified = <String?, int>{};

      final map = await arweave
          .getTransactionConfirmations(currentPage.toList(),
              owner: ownerAddress,
              ownerOverrides: ownerOverrides,
              verifiedSink: verified)
          .timeout(
        _statusBatchTimeout,
        onTimeout: () {
          logger.w('Individual transaction confirmation timeout; '
              'applying ${verified.length} confirmations resolved so far');
          onBatchTimedOut?.call();
          return verified;
        },
      );

      map.forEach((key, value) {
        confirmations.putIfAbsent(key, () => value);
      });

      final updates = <NetworkTransactionsCompanion>[];
      for (final txId in currentPage) {
        cancellationToken?.checkCancellation();

        // Skip if confirmation data is missing (e.g., timeout or partial response)
        final confirmationCount = confirmations[txId];
        if (confirmationCount == null) {
          continue;
        }

        final txConfirmed = confirmationCount >= kRequiredTxConfirmationCount;
        final txNotFound = confirmationCount < 0;

        String? txStatus;
        DateTime? transactionDateCreated;

        if (pendingTxMap[txId]!.transactionDateCreated != null) {
          transactionDateCreated = pendingTxMap[txId]!.transactionDateCreated!;
        } else {
          transactionDateCreated = dateCreatedCache[txId];
        }

        if (txConfirmed) {
          txStatus = TransactionStatus.confirmed;
        } else if (txNotFound) {
          final abovePendingThreshold = DateTime.now()
                  .difference(pendingTxMap[txId]!.dateCreated)
                  .inMinutes >=
              kRequiredTxConfirmationPendingThreshold;

          if (abovePendingThreshold ||
              _isOverThePendingTime(transactionDateCreated)) {
            txStatus = TransactionStatus.failed;
          }
        }
        if (txStatus != null) {
          updates.add(
            NetworkTransactionsCompanion(
              transactionDateCreated: Value(transactionDateCreated),
              id: Value(txId),
              status: Value(txStatus),
            ),
          );
        }
      }
      if (updates.isNotEmpty) {
        await driveDao.insertNewNetworkTransactions(updates);
      }
      reportStep();
    }

    if (batchCount > 0) {
      onGatewayPhase?.call(false);
    }

    // Mark skipped transactions as confirmed. Not by a pass already stopped:
    // with every pending one in a snapshot there is no gateway batch above
    // to notice the stop, and an abandoned pass must write nothing.
    if (txsIdsToSkip.isNotEmpty) {
      cancellationToken?.checkCancellation();
      await driveDao.insertNewNetworkTransactions(
        txsIdsToSkip
            .map((txId) => NetworkTransactionsCompanion(
                  id: Value(txId),
                  status: const Value(TransactionStatus.confirmed),
                ))
            .toList(),
      );
    }
  }

  @override
  Future<void> createGhosts({
    required DriveDao driveDao,
    required Map<FolderID, GhostFolder> ghostFolders,
    String? ownerAddress,
    void Function(double fraction)? onProgress,
  }) async {
    final ghostFoldersByDrive =
        <DriveID, Map<FolderID, FolderEntriesCompanion>>{};

    // Collect all ghost folders to be created
    final ghostFoldersToCreate = <FolderEntry>[];

    if (ghostFolders.isEmpty) return;

    // Bulk pre-load existing folders and drives to avoid N+1 queries
    final existingFolderIds = (await driveDao
            .foldersByIds(folderIds: ghostFolders.keys.toList())
            .get())
        .map((f) => f.id)
        .toSet();
    final drivesMap = {
      for (final d in await driveDao.allDrives().get()) d.id: d
    };

    for (final ghostFolder in ghostFolders.values) {
      if (existingFolderIds.contains(ghostFolder.folderId)) {
        continue;
      }

      final drive = drivesMap[ghostFolder.driveId];
      if (drive == null) {
        continue;
      }

      // Don't create ghost folder if the ghost is a missing root folder
      // Or if the drive doesn't belong to the user
      final isReadOnlyDrive = drive.ownerAddress != ownerAddress;
      final isRootFolderGhost = drive.rootFolderId == ghostFolder.folderId;

      if (isReadOnlyDrive || isRootFolderGhost) {
        continue;
      }

      final folderEntry = FolderEntry(
        id: ghostFolder.folderId,
        driveId: drive.id,
        parentFolderId: drive.rootFolderId,
        name: ghostFolder.folderId,
        lastUpdated: DateTime.now(),
        isGhost: true,
        dateCreated: DateTime.now(),
        isHidden: ghostFolder.isHidden,
        path: '',
      );
      ghostFoldersToCreate.add(folderEntry);
      ghostFoldersByDrive.putIfAbsent(
        drive.id,
        () => {folderEntry.id: folderEntry.toCompanion(false)},
      );
    }

    // Insert all ghost folders in a single transaction
    if (ghostFoldersToCreate.isNotEmpty) {
      await driveDao.transaction(() async {
        var inserted = 0;
        for (final folderEntry in ghostFoldersToCreate) {
          await driveDao.into(driveDao.folderEntries).insert(folderEntry);
          // The same single transaction over the same rows in the same order.
          // The only new thing is that each row is reported as it lands.
          inserted++;
          onProgress?.call(inserted / ghostFoldersToCreate.length);
        }
      });
    }
  }

  @override
  Future<void> updateUserDrives({
    required Wallet wallet,
    required String password,
    required SecretKey cipherKey,
    bool forceRefresh = false,
    void Function(int read, int found)? onDriveRead,
    void Function(int unlocked, int total)? onDriveUnlocked,
    bool askWalletAgain = false,
    Iterable<String>? askWalletAgainFor,
  }) async {
    // The user asked for this sync: every drive whose wallet prompt they
    // cancelled earlier may ask again. Before joining a fetch in flight, so
    // the request is honoured on the next pass even if this one is shared.
    if (askWalletAgain) {
      _driveUnlocker.session.forgetWalletDeclined();
    } else if (askWalletAgainFor != null) {
      final owner = await wallet.getAddress();
      for (final driveId in askWalletAgainFor) {
        _driveUnlocker.session
            .forgetWalletDeclined(ownerAddress: owner, driveId: driveId);
      }
    }

    // Two callers that overlap share one fetch. A caller that arrives after
    // one has *finished* does not.
    //
    // It used to reuse a completed future as well, to spare a second query
    // when `syncMetadataOnly` and `startSync` ran seconds apart. That cache
    // hangs off this object, which `main.dart` provides above the auth gate,
    // so it outlives the session - while logging out drops every local table
    // (`deleteAllTables`). Logging back in then joined a fetch that had
    // already happened, wrote nothing into the emptied drive table, and left
    // the app stating as a fact that the user has no drives. Not only across
    // wallets: the same wallet in the same tab was enough, and nothing short
    // of a page reload recovered it.
    //
    // The full sync used to clear this on every login, which is what hid it
    // until the default stopped running one.
    if (!forceRefresh && _userDrivesUpdateFuture != null) {
      logger.d('Joining the drive-list fetch already in flight');
      return _userDrivesUpdateFuture!;
    }

    // Discovery decides from the account's drive key records, and the app
    // runs it before a sync starts: a fresh listing for it too.
    _driveUnlocker.refreshKeyRecords();
    final future = _doUpdateUserDrives(
      wallet: wallet,
      password: password,
      cipherKey: cipherKey,
      onDriveRead: onDriveRead,
      onDriveUnlocked: onDriveUnlocked,
    );

    _userDrivesUpdateFuture = future;

    try {
      return await future;
    } finally {
      // Guarded on identity so a fetch that started while this one was
      // settling is not thrown away with it.
      if (identical(_userDrivesUpdateFuture, future)) {
        _userDrivesUpdateFuture = null;
      }
    }
  }

  Future<void> _doUpdateUserDrives({
    required Wallet wallet,
    required String password,
    required SecretKey cipherKey,
    void Function(int read, int found)? onDriveRead,
    void Function(int unlocked, int total)? onDriveUnlocked,
  }) async {
    await _resumeKeyChangesFor(wallet, cipherKey);
    // This syncs in the latest info on drives owned by the user and will be overwritten
    // below when the full sync process is ran.
    //
    // It also adds the encryption keys onto the drive models which isn't touched by the
    // later system.
    //
    // Each private drive is opened by a key the session already holds - in
    // memory, or stored on this device under the profile key - before the
    // sign-in password is tried, which may ask the wallet. A drive whose
    // prompt was cancelled this session is not asked again here; see
    // [updateUserDrives]'s `askWalletAgain`.
    // A drive unlocked while this pass runs was read as locked by it.
    final unlockGeneration = _driveUnlocker.session.unlockGeneration;

    // The sign-in password is tried on every private drive here too, so a
    // wallet that prompts gets the same small budget as at sign-in: drives
    // whose signature is held cost nothing, and past the budget the rest stay
    // locked for their own Unlock. No popup storm after a sign-in. A Wander
    // that batch-signs spends one prompt on all of them.
    //
    // And none at all while that password is unproven: it opened none of the
    // wallet's drives at sign-in and the user continued, so it is probably a
    // typo, and asking the wallet to try it again - even in a sync the user
    // started - would only cost prompts. The drives open with Unlock.
    final address = await wallet.getAddress();
    // While the sign-in password is unproven, a password that opened one of
    // the user's drives this session (Create drive, Unlock) is tried instead.
    //
    // Someone who signed in with a browser wallet has no sign-in password at
    // all (an empty one): only a password that opened one of their drives
    // this session is tried, and with none, nothing is, and the wallet is
    // never asked. Their drives open from the keys this device remembers, or
    // with Unlock.
    final signInUnproven = password.isEmpty ||
        _driveUnlocker.session.signInPasswordProven(address) == false;
    final checkedDrivePassword = signInUnproven
        ? _driveUnlocker.session.provenDrivePassword(address)
        : null;
    // A wallet that prompts is never asked by discovery for a password other
    // than the sign-in one: that one is tried at sign-in, where the person
    // expects Wander to ask. A password from Create drive or Unlock opens only
    // the drives whose signature is already held; for the rest, discovery
    // would open a Wander window nobody asked for. They stay locked for their
    // own Unlock.
    final promptBudget = wallet is ArConnectWallet
        ? WalletPromptBudget(signInUnproven ? 0 : WalletPromptBudget.perPass)
        : null;
    // The "Remember on this device" choice made with that other password.
    final keepKeysOpenedByPassword = checkedDrivePassword == null ||
        _driveUnlocker.session.provenDrivePasswordKeepsKeys(address);
    final openedForSessionOnly = <String, DriveKey>{};

    // Drives this device was told not to keep a key for: opened only by the
    // person, never by the sign-in password.
    final forgotten = await _driveDao.forgottenDriveIds();

    final discovery = await _arweave.getUniqueUserDriveEntities(
      wallet,
      password,
      onDriveRead: onDriveRead,
      onDriveUnlocked: onDriveUnlocked,
      // One Wander approval for every drive below that would ask it.
      beforeResolvingPrivateDrives: wallet is ArConnectWallet
          ? (drives) => _driveUnlocker.signForDiscovery(
                wallet: wallet,
                drives: drives,
                storedKey: (driveId) =>
                    _driveDao.getStoredDriveKey(driveId, cipherKey),
                promptBudget: promptBudget,
              )
          : null,
      resolvePrivateDriveKey: (driveTx, data) async {
        final driveId = driveTx.getTag(EntityTag.driveId);
        final attempt = await _driveUnlocker.resolveForDiscovery(
          wallet: wallet,
          driveTx: driveTx,
          data: data,
          password: checkedDrivePassword ?? password,
          storedKey: (driveId) =>
              _driveDao.getStoredDriveKey(driveId, cipherKey),
          storedRing: (driveId) =>
              _driveDao.getDriveKeyRing(driveId, profileKey: cipherKey),
          mayAskWallet: false,
          promptBudget: promptBudget,
          forgotten: forgotten.contains(driveId),
        );
        // Opened by the password just now, not by a key already held.
        if (attempt.opened &&
            attempt.passwordInfo != null &&
            !keepKeysOpenedByPassword &&
            driveId != null) {
          openedForSessionOnly[driveId] = attempt.key!;
        }
        return attempt;
      },
    );

    // Before the rows are written, so none of them stores these keys.
    for (final entry in openedForSessionOnly.entries) {
      await _driveDao.keepDriveKeyForSession(
          driveId: entry.key, driveKey: entry.value, profileKey: cipherKey);
    }

    final walletAddress = await wallet.getAddress();

    // From the listing the call above just made. Cached only: if a finished
    // sync has cleared it since, stored dates are left alone this pass.
    final creationTimes = _arweave.cachedUserDriveCreationTimes(walletAddress);

    await _driveDao.updateUserDrives(
      discovery.drives,
      cipherKey,
      creationTimes: creationTimes,
    );

    // Listed, never written: a locked drive has no name or root folder to
    // write, and a row without them is a drive everything else would read.
    // See [LockedDrive].
    _driveUnlocker.session.setLockedDrives(
      walletAddress,
      discovery.lockedDrives,
      since: unlockGeneration,
    );
  }

  @override
  Future<int> getCurrentBlockHeight() {
    return retry(
      () async => await _arweave.getCurrentBlockHeight(),
      onRetry: (exception) => logger.w(
        'Retrying for get the current block height',
      ),
    );
  }

  int _transactionParseBatchSize(SyncProgress progress) =>
      SyncRepository.transactionParseBatchSizeFor(
        drivesCount: progress.drivesCount,
        drivesSynced: progress.drivesSynced,
      );

  int _calculateSyncLastBlockHeight(int lastBlockHeight) {
    logger.d('Calculating sync last block height: $lastBlockHeight');
    if (_lastSync != null) {
      return lastBlockHeight;
    } else {
      return max(lastBlockHeight - kBlockHeightLookBack, 0);
    }
  }

  /// Maps the data tx id of each pinned file to the address that actually owns
  /// it on-chain (the original uploader, not the drive owner). Used to resolve
  /// confirmation status for these cross-owner txs with a selective,
  /// owner-scoped query instead of an expensive unscoped one.
  Future<Map<String, String>> _buildPinnedDataTxOwnerOverrides(
    DriveDao driveDao,
  ) async {
    final pinnedFileRevisions = await driveDao.pinnedFileRevisions().get();
    return {
      for (final row in pinnedFileRevisions)
        if (row.pinnedDataOwnerAddress != null)
          row.dataTxId: row.pinnedDataOwnerAddress!,
    };
  }

  /// Maps each pending data tx id to the owner of the drive it belongs to, so
  /// the confirmation query can be scoped per-tx by the actual drive owner.
  /// This is needed because a single sync can span the user's own drives and
  /// attached drives owned by other wallets — assuming the logged-in wallet
  /// owns every pending tx would send an unscoped (or wrongly-scoped) query for
  /// the attached ones.
  Future<Map<String, String>> _buildPendingTxDriveOwners(
    DriveDao driveDao,
  ) async {
    final pendingRevisions = await driveDao.pendingDataFileRevisions().get();
    final ownerByDriveId = {
      for (final drive in await driveDao.allDrives().get())
        drive.id: drive.ownerAddress,
    };
    return {
      for (final revision in pendingRevisions)
        if ((ownerByDriveId[revision.driveId] ?? '').isNotEmpty)
          revision.dataTxId: ownerByDriveId[revision.driveId]!,
    };
  }

  Future<void> _updateTransactionStatuses({
    required DriveDao driveDao,
    required ArweaveService arweave,
    String? ownerAddress,
    List<TxID> txsIdsToSkip = const [],
    SyncCancellationToken? cancellationToken,

    /// Called as this phase's local database reads land, with the fraction of
    /// them done. Every one of them already happened; only the reporting is
    /// new.
    void Function(double fraction)? onLocalProgress,

    /// Called as the rest of the phase lands - the date pre-load chunks and
    /// each gateway confirmation batch - with the fraction of it done.
    /// Reporting only.
    void Function(double fraction)? onProgress,

    /// Called with true when the gateway confirmation loop begins and false
    /// when it is over. Nothing in here can measure that loop, so the bar is
    /// told to stop pretending to for its duration.
    void Function(bool active)? onGatewayPhase,

    /// Called when a batch of the gateway's answers ran out of time, so some
    /// of its transactions stay pending though the pass as a whole finished.
    void Function()? onBatchTimedOut,
  }) async {
    // Check for cancellation at the start
    cancellationToken?.checkCancellation();

    // Three local database reads happen before the gateway is touched, and
    // were counted in nothing: the bar rested on the number the phase started
    // from until the gateway answered. A step each costs nothing - the reads
    // were already being made - and is the only granularity in this phase that
    // is real.
    const localReadCount = 3;
    var localReadsDone = 0;
    void reportLocalRead() {
      localReadsDone++;
      onLocalProgress?.call(localReadsDone / localReadCount);
    }

    final ownerOverrides = await _buildPinnedDataTxOwnerOverrides(driveDao);
    reportLocalRead();
    // Scope each pending tx by the owner of its own drive rather than assuming
    // the logged-in wallet owns everything (which is wrong for attached drives
    // owned by other wallets, and null when browsing without a wallet).
    final ownersByTxId = await _buildPendingTxDriveOwners(driveDao);
    reportLocalRead();

    // Load all pending transactions
    // Note: We load all at once here, but the memory impact is acceptable
    // since we're just building a map. The original code did the same.
    final allPendingTxs = await driveDao.pendingTransactions().get();
    reportLocalRead();

    logger.i('Loaded ${allPendingTxs.length} pending transactions');

    final pendingTxMap = <String, NetworkTransaction>{
      for (final tx in allPendingTxs) tx.id: tx,
    };

    /// Remove all confirmed transactions from the pending map
    /// and update the status of the remaining ones

    logger.i(
      'Skipping status update for ${txsIdsToSkip.length} transactions that were captured in snapshots',
    );

    for (final txId in txsIdsToSkip) {
      pendingTxMap.remove(txId);
    }

    // Bulk pre-load dateCreated for pending txs missing it (avoids N+1 queries)
    final txIdsNeedingDates = pendingTxMap.entries
        .where((e) => e.value.transactionDateCreated == null)
        .map((e) => e.key)
        .toList();

    // What is left of the phase after the local reads above, counted off the
    // work it already does: one step per date pre-load chunk, one per
    // confirmation batch. No extra query, and no invented ramp - a phase with
    // a single batch reports a single step, because a single step is what it
    // has. Finer detail than this lives inside the gateway call itself and
    // would mean changing ArweaveService, which is why the gateway stretch is
    // drawn as indeterminate rather than as a number.
    const page = 5000;
    final totalSteps = (txIdsNeedingDates.length / 500).ceil() +
        (pendingTxMap.length / page).ceil();
    var stepsDone = 0;
    void reportStep() {
      if (totalSteps == 0) return;
      stepsDone++;
      onProgress?.call(stepsDone / totalSteps);
    }

    final dateCreatedCache = <String, DateTime?>{};
    if (txIdsNeedingDates.isNotEmpty) {
      for (var i = 0; i < txIdsNeedingDates.length; i += 500) {
        final chunk = txIdsNeedingDates.sublist(
            i, min(i + 500, txIdsNeedingDates.length));
        final rows = await driveDao
            .fileRevisionDateCreatedByDataTxIds(txIds: chunk)
            .get();
        for (final row in rows) {
          dateCreatedCache[row.dataTxId] = row.dateCreated;
        }
        reportStep();
      }
    }

    final length = pendingTxMap.length;
    final list = pendingTxMap.keys.toList();

    // From here the phase belongs to the gateway, and how long it takes is
    // the gateway's to know. Rather than cross points of the bar on no
    // evidence, the bar goes indeterminate for the duration and picks the
    // number back up on the far side - however that side is reached.
    final batchCount = (length / page).ceil();
    if (batchCount > 0) {
      onGatewayPhase?.call(true);
    }

    for (var i = 0; i < length / page; i++) {
      // Check for cancellation before each batch
      cancellationToken?.checkCancellation();

      final confirmations = <String?, int>{};
      final currentPage = <String>[];

      /// Mounts the list to be iterated
      for (var j = i * page; j < ((i + 1) * page); j++) {
        if (j >= length) {
          break;
        }
        currentPage.add(list[j]);
      }

      // Check cancellation before making the GraphQL call
      cancellationToken?.checkCancellation();

      // Caller-owned sink that getTransactionConfirmations populates with each
      // resolved confirmation. On timeout we fall back to it so the work done
      // before the deadline isn't discarded (it holds only verified
      // confirmations, so it never marks anything failed off a partial run).
      final verified = <String?, int>{};

      // Give each batch a generous timeout so a slow-but-successful response
      // can land instead of being discarded.
      final map = await arweave
          .getTransactionConfirmations(currentPage.toList(),
              owner: ownerAddress,
              ownersByTxId: ownersByTxId,
              ownerOverrides: ownerOverrides,
              verifiedSink: verified)
          .timeout(
        _statusBatchTimeout,
        onTimeout: () {
          logger.w('Individual transaction confirmation timeout; '
              'applying ${verified.length} confirmations resolved so far');
          onBatchTimedOut?.call();
          return verified;
        },
      );

      map.forEach((key, value) {
        confirmations.putIfAbsent(key, () => value);
      });

      final updates = <NetworkTransactionsCompanion>[];
      for (final txId in currentPage) {
        // Check cancellation for each transaction
        cancellationToken?.checkCancellation();

        // Skip if confirmation data is missing (e.g., timeout or partial response)
        final confirmationCount = confirmations[txId];
        if (confirmationCount == null) {
          continue;
        }

        final txConfirmed = confirmationCount >= kRequiredTxConfirmationCount;
        final txNotFound = confirmationCount < 0;

        String? txStatus;

        DateTime? transactionDateCreated;

        if (pendingTxMap[txId]!.transactionDateCreated != null) {
          transactionDateCreated = pendingTxMap[txId]!.transactionDateCreated!;
        } else {
          transactionDateCreated = dateCreatedCache[txId];
        }

        if (txConfirmed) {
          txStatus = TransactionStatus.confirmed;
        } else if (txNotFound) {
          // Not immediately: a transaction is not queryable for a short while
          // after it is created, so a young one being absent means nothing.
          // See [kRequiredTxConfirmationPendingThreshold] for how long is long
          // enough, and why.
          final abovePendingThreshold = DateTime.now()
                  .difference(pendingTxMap[txId]!.dateCreated)
                  .inMinutes >=
              kRequiredTxConfirmationPendingThreshold;

          // Assume that data tx that weren't mined up to a maximum of
          // `_pendingWaitTime` was failed.
          if (abovePendingThreshold ||
              _isOverThePendingTime(transactionDateCreated)) {
            txStatus = TransactionStatus.failed;
          }
        }
        if (txStatus != null) {
          updates.add(
            NetworkTransactionsCompanion(
              transactionDateCreated: Value(transactionDateCreated),
              id: Value(txId),
              status: Value(txStatus),
            ),
          );
        }
      }
      if (updates.isNotEmpty) {
        await driveDao.insertNewNetworkTransactions(updates);
      }
      reportStep();
    }

    if (batchCount > 0) {
      onGatewayPhase?.call(false);
    }

    // As in [_updateTransactionStatusesForDrive]: a stopped pass writes
    // nothing, these included.
    if (txsIdsToSkip.isNotEmpty) {
      cancellationToken?.checkCancellation();
      await driveDao.insertNewNetworkTransactions(
        txsIdsToSkip
            .map((txId) => NetworkTransactionsCompanion(
                  id: Value(txId),
                  status: const Value(TransactionStatus.confirmed),
                ))
            .toList(),
      );
    }
  }

  bool _isOverThePendingTime(DateTime? transactionCreatedDate) {
    // If don't have the date information we cannot assume that is over the pending time
    if (transactionCreatedDate == null) {
      return false;
    }

    return DateTime.now().isAfter(transactionCreatedDate.add(pendingWaitTime));
  }

  /// Reads this drive's state artifact before the snapshot pass, and returns
  /// the block height the rest of the sync should start from.
  ///
  /// `docs/DRIVE_STATE_ARTIFACT.md` §5 makes the artifact the first of three
  /// sources; what it covers, the two below it need not. That composition is
  /// the return value: [lastBlockHeight] raised to the top of the range an
  /// import actually landed, which the caller feeds to the same
  /// `obscuredBy`/[HeightRange.difference] arithmetic that already composes
  /// snapshots - one mechanism, one more range in it.
  ///
  /// Four gates, in the order they cost anything:
  ///
  ///  * the config flag, off by default, so nothing changes for anyone until
  ///    it is switched on;
  ///  * a resolvable [DriveStateProtection]. Both privacies read artifacts:
  ///    a private drive needs its key, and a public drive needs no key at all
  ///    because a public drive's artifact is not encrypted (§2.6).
  ///    What the resolution refuses is a private drive whose key is missing -
  ///    which used to be indistinguishable from a public drive here, since
  ///    both arrive as a null key;
  ///  * [syncDeep], because a deep sync is the one thing an artifact must not
  ///    accelerate - see below;
  ///  * a `try` around everything, because no drive may fail over an artifact.
  ///
  /// Returns [lastBlockHeight] unchanged on every path but a successful
  /// import, so the worst an artifact can do to a sync is cost it a query.
  Future<int> _readDriveStateArtifact({
    required String driveId,
    required String ownerAddress,
    required String privacy,
    required SecretKey? driveKey,
    required DriveKeyRing? ring,
    required int lastBlockHeight,
    required int currentBlockHeight,
    required bool syncDeep,
    required bool heldForKeys,
    required SyncCancellationToken token,
  }) async {
    // Before anything is fetched. This runs ahead of the fetch loop's own
    // first check, and the read below downloads a body sized like a snapshot
    // and will try up to three candidates — so without a check here a user who
    // cancelled would keep downloading until the read returned, once per drive
    // under `syncAllDrives`.
    token.checkCancellation();

    if (!_configService.config.enableSyncFromDriveState) {
      return lastBlockHeight;
    }

    // The drive row's own privacy decides which chain an artifact for this
    // drive must have taken, and the reader carries that value down so the
    // artifact's cipher-presence can be checked against it. A null key is no
    // longer the question: for a public drive it is expected, and for a
    // private one it is the refusal below.
    final resolved = DriveStateProtection.forDrive(
      privacy: privacy,
      driveKey: driveKey,
      // A drive whose password changed: its artifact is opened with the key
      // its tag names, and its rows' key ids are checked against these.
      ring: ring,
    );

    if (resolved.isRefused) {
      logger.w('${DriveStateOutcomeReporter.logPrefix} $driveId: no artifact '
          'was read - ${resolved.reason}');
      return lastBlockHeight;
    }

    // A deep sync means "distrust what is local and rebuild this drive from
    // the chain". An artifact is local state - someone else's, arrived at by
    // the same reasoning this sync has been asked to stop trusting - so
    // reading one here would answer a request to start over by starting from
    // a stranger's copy of where we already were.
    //
    // That matters more than it sounds, because deep sync is the *only*
    // remedy the UI offers for a drive that looks wrong, and it is offered in
    // four places. A user who reaches for it because an artifact left their
    // drive incomplete would, with the flag on, re-apply the cause, and have
    // no way out from inside the app.
    //
    // Stated here rather than left to fall out of the `lastBlockHeight: 0` the
    // deep paths already pass, because that exempts nothing: discovery still
    // runs, the artifact still imports, and `[0, tip]` still collapses to
    // `[Block-End, tip]`.
    if (syncDeep) {
      logger.i('${DriveStateOutcomeReporter.logPrefix} $driveId: deep sync, so '
          'the artifact is not read and the whole range is walked');
      return lastBlockHeight;
    }

    // A drive held for entities its key doesn't open has its position just
    // below them, so the walk reads them again. An artifact covering past
    // them would start the walk above them, and they would never be read:
    // not even once the newer password is entered. An artifact can claim
    // their blocks and still leave them out, so nothing in it can say
    // otherwise. The hold is on disk (drives_held_for_keys), so a restart
    // does not lift it.
    if (heldForKeys) {
      logger.i('${DriveStateOutcomeReporter.logPrefix} $driveId: has entities '
          'its key does not open, so the artifact is not read and the walk '
          'starts below them');
      return lastBlockHeight;
    }

    // Revisions whose contents key isn't known yet are matched only by
    // reading their history again. An artifact would start the walk at its
    // Block-End, above them, and its own copies of them don't replace the
    // stored rows: they'd stay unmatched. So the whole range is walked.
    if (await _driveDao.hasUnmatchedDataKeys(driveId)) {
      logger.i('${DriveStateOutcomeReporter.logPrefix} $driveId: has files '
          'whose contents key is not matched yet, so the artifact is not read '
          'and the whole range is walked');
      return lastBlockHeight;
    }

    try {
      final result = await _driveStateSource.read(
        driveId: driveId,
        ownerAddress: ownerAddress,
        protection: resolved.protection!,
        lastBlockHeight: lastBlockHeight,
      );

      // Resumed [kBlockHeightLookBack] blocks below `Block-End`, as the
      // first sync of a session resumes below the drive's own watermark. `Block-End` is the
      // producer's watermark, which is the node's `/info` height at its last
      // sync, not a height the GraphQL index had reached: the producer's copy
      // can lack an entity mined just below it and indexed late. A later
      // sync of the producer's finds it in its look-back; the artifact keeps
      // the gap, and a reader starting at `Block-End` would never re-read it
      // once its watermark moved on. Re-reading the band costs one query and
      // records nothing twice: revisions no newer than the latest are skipped.
      final covered = result.coveredThroughBlock;
      final resumeFrom =
          covered > 0 ? max(covered - kBlockHeightLookBack, 0) : 0;

      // Never past the tip. The range below is built as
      // `Range(start: <this>, end: currentBlockHeight)`, and `Range` throws
      // when start runs past end - which would fail the drive, the one thing
      // this feature may not do. `Block-End` is a tag on a transaction nobody
      // has to trust, so an artifact claiming more than this node has seen is
      // an ordinary thing to meet, not a malformed one.
      return min(
        max(lastBlockHeight, resumeFrom),
        max(lastBlockHeight, currentBlockHeight),
      );
    } catch (e) {
      // [DriveStateSyncSource.read] does not throw, so this is unreachable by
      // design - which is exactly why it is here. The one thing this feature
      // may never do is fail a drive, and that promise should not rest on
      // another file continuing to keep its own.
      logger.w('${DriveStateOutcomeReporter.logPrefix} $driveId: the artifact '
          'path threw and was abandoned; syncing normally: $e');
      return lastBlockHeight;
    }
  }

  /// The drives [_syncDrive] left alone this sync because no key opens them.
  /// Not synced, so never counted or named as synced.
  final Set<String> _drivesSkippedWithNoKey = {};

  /// Whether [drive] is private and this device holds no key for it. A key
  /// that can't be read is not this: that drive is synced, and fails.
  Future<bool> _hasNoKey(Drive drive, SecretKey cipherKey) async {
    if (!drive.isPrivate) return false;
    try {
      return await _driveDao.getDriveKey(drive.id, cipherKey) == null;
    } catch (_) {
      return false;
    }
  }

  Stream<double> _syncDrive(
    String driveId, {
    SecretKey? cipherKey,
    required int currentBlockHeight,
    required int lastBlockHeight,
    required int transactionParseBatchSize,
    required String ownerAddress,
    Function(String driveId, int txCount)? txFechedCallback,
    SyncCancellationToken? cancellationToken,
    List<SnapshotEntityTransaction>? prefetchedSnapshots,
    bool skipPendingTxFetch = false,

    /// Who is signed in: ghost folders are only made in their own drives.
    String? walletAddress,

    /// The caller asked to rebuild this drive from the chain rather than
    /// resume from where it left off. Both deep entry points already express
    /// that by passing `lastBlockHeight: 0`, but a height alone cannot say
    /// *why* it is zero - a never-synced drive passes zero too - and the drive
    /// state artifact has to tell those apart. See [_readDriveStateArtifact].
    bool syncDeep = false,
    void Function()? onMetadataFetchProgress,
  }) async* {
    final token = cancellationToken ?? SyncCancellationToken();
    final before = _rewalksBeforeRead;
    _rewalksAtStartByDrive[driveId] =
        before != null ? before[driveId] : _driveDao.rewalksOf(driveId);

    /// Variables to count the current drive's progress information
    final drive = await _driveDao.driveById(driveId: driveId).getSingle();
    final startSyncDT = DateTime.now();

    logger.i('Syncing drive: ${drive.id}');

    DriveKey? driveKey;
    DriveKeyRing? ring;

    if (drive.isPrivate) {
      // Only sync private drives when the user is logged in.
      if (cipherKey != null) {
        driveKey = await _driveDao.getDriveKey(drive.id, cipherKey);

        // Nothing to decrypt it with: see [syncAllDrives]. Its watermark is
        // left where it is.
        if (driveKey == null) {
          logger.w('Not syncing ${drive.id}: a private drive with no key on '
              'this device');
          _drivesSkippedWithNoKey.add(drive.id);
          return;
        }
      } else {
        driveKey = await _driveDao.getDriveKeyFromMemory(drive.id);

        if (driveKey == null) {
          throw StateError('Drive key not found');
        }
      }
      // Every key this device holds, so an item written under an earlier key
      // (or a later one this device has) still opens.
      Object? ringError;
      try {
        ring = await _driveDao.getDriveKeyRing(drive.id, profileKey: cipherKey);
      } catch (e) {
        ringError = e;
      }
      if (ring == null) {
        // The key above alone is every key of a drive whose password never
        // changed. Of one that changed it is not: rows it opened would be
        // recorded as under the original key, which they are not. That
        // drive fails this sync instead, its watermark where it was.
        if (await _driveDao.hasKeyVersions(drive.id)) {
          throw StateError('The keys of ${drive.id} did not load: $ringError');
        }
        logger.w('Syncing ${drive.id} with its one key: $ringError');
      }
    }

    // The first of the three sources §5 composes: whatever the artifact
    // covered, the snapshot and GraphQL passes below need not. Off by default,
    // never on a deep sync, and every failure inside is a fallback - so this
    // can only ever move the start of the work below forward.
    // Held for transactions its key didn't open (drives_held_for_keys):
    // neither an artifact nor a snapshot may take the walk past them, since
    // either can claim their blocks and leave them out. A deep sync starts
    // the drive over, holds included: it is the way out of a hold on a
    // transaction no gateway will ever serve again.
    final heldTxIds =
        syncDeep ? <String, String>{} : await _driveDao.heldTxs(driveId);
    final heldForKeys = heldTxIds.isNotEmpty;
    if (heldForKeys) {
      _heldTxIdsAtStartByDrive[driveId] = heldTxIds;
    } else {
      _heldTxIdsAtStartByDrive.remove(driveId);
    }

    final int syncFromBlockHeight;
    try {
      syncFromBlockHeight = await _readDriveStateArtifact(
        driveId: driveId,
        ownerAddress: ownerAddress,
        privacy: drive.privacy,
        driveKey: driveKey?.key,
        ring: ring,
        lastBlockHeight: lastBlockHeight,
        currentBlockHeight: currentBlockHeight,
        syncDeep: syncDeep,
        heldForKeys: heldForKeys,
        token: token,
      );

      // And again after: the artifact read is the longest thing that can
      // happen before the fetch loop starts, so a cancel arriving during it
      // is observed here rather than after the first page of GraphQL.
      token.checkCancellation();
    } catch (_) {
      // The artifact may have imported, and moved the drive on, after a key
      // sent it back to the start.
      await _keepRewalk(drive.id, currentBlockHeight);
      rethrow;
    }

    final fetchPhaseStartDT = DateTime.now();

    logger.d('Fetching all transactions for drive ${drive.id}');

    final transactionBuffer = <DriveEntityHistoryTransactionModel>[];
    int totalTransactionsProcessed = 0;
    int totalTransactionsReceived = 0;

    List<SnapshotItem> snapshotItems = [];

    // Wrap snapshot processing in try/finally to ensure disposal
    try {
      if (_configService.config.enableSyncFromSnapshot && !heldForKeys) {
        // Use prefetched snapshots if available (batched query),
        // otherwise fall back to per-drive query
        final source = prefetchedSnapshots != null ? 'prefetched' : 'per-drive';
        final snapshotsStream = prefetchedSnapshots != null
            ? Stream.fromIterable(prefetchedSnapshots)
            : _arweave.getAllSnapshotsOfDrive(driveId, syncFromBlockHeight,
                ownerAddress: ownerAddress);

        final instantiated = await SnapshotItem.instantiateAll(
          snapshotsStream,
          lastBlockHeight: syncFromBlockHeight,
          arweave: _arweave,
        ).toList();

        // Snapshots whose every block is already accounted for.
        //
        // `instantiateAll` hands each snapshot the range left after the
        // obscuring accumulator - seeded here with everything through
        // [syncFromBlockHeight] - has taken its share, so one that ends below
        // that line is left with no sub-ranges at all. It can serve no block:
        // [SnapshotDriveHistory] maps items by their sub-ranges, and an item
        // with none belongs to no range and is never read from.
        //
        // Dropping it is worth these lines because keeping it costs a network
        // probe - [SnapshotValidationService] retries a HEAD for up to ~50s
        // before giving up - whose answer cannot change this sync either way.
        // The batched prefetch makes these routine rather than rare: it
        // queries once per owner from the *lowest* start height across their
        // drives and gives every result to every drive, so a drive that a
        // drive state artifact moved far ahead is handed the snapshots its
        // neighbours needed.
        final coversNothing = <SnapshotItem>[];
        snapshotItems = <SnapshotItem>[];
        for (final item in instantiated) {
          if (item.subRanges.rangeSegments.isEmpty) {
            coversNothing.add(item);
          } else {
            snapshotItems.add(item);
          }
        }

        if (coversNothing.isNotEmpty) {
          logger.i('[snapshot] $driveId: ${coversNothing.length} already '
              'covered at or below block $syncFromBlockHeight, so not '
              'probed: ${coversNothing.map((i) => i.txId).join(', ')}');
        }

        logger.i('[snapshot] $driveId: ${snapshotItems.length} usable '
            'from $source source (above block $syncFromBlockHeight)');

        final beforeValidation = snapshotItems.length;
        List<SnapshotItem> snapshotsVerified = await _snapshotValidationService
            .validateSnapshotItems(snapshotItems);

        if (snapshotsVerified.length != beforeValidation) {
          final rejected = snapshotItems
              .where((i) => !snapshotsVerified.contains(i))
              .map((i) => i.txId)
              .join(', ');
          logger.w('[snapshot] $driveId: '
              '${snapshotsVerified.length}/$beforeValidation available; '
              'unreachable: $rejected');
        } else if (beforeValidation > 0) {
          logger.i('[snapshot] $driveId: all $beforeValidation available');
        }

        snapshotItems = snapshotsVerified;
      } else {
        logger.i('[snapshot] $driveId: disabled by config '
            '(enableSyncFromSnapshot)');
      }

      final SnapshotDriveHistory snapshotDriveHistory = SnapshotDriveHistory(
        items: snapshotItems,
      );

      final totalRangeToQueryFor = HeightRange(
        rangeSegments: [
          Range(
            start: syncFromBlockHeight,
            end: currentBlockHeight,
          ),
        ],
      );

      final HeightRange gqlDriveHistorySubRanges = HeightRange.difference(
        totalRangeToQueryFor,
        snapshotDriveHistory.subRanges,
      );

      final GQLDriveHistory gqlDriveHistory = GQLDriveHistory(
        subRanges: gqlDriveHistorySubRanges,
        arweave: _arweave,
        driveId: driveId,
        ownerAddress: ownerAddress,
      );

      // The line that says whether this sync took the fast path. Blocks served
      // from a snapshot are read from one already-downloaded body; blocks left
      // to GraphQL are walked a page at a time, which for an old drive is
      // thousands of transactions and minutes of work. At info level
      // deliberately: when a sync is inexplicably slow, this is the first
      // thing worth seeing, and it is one line per drive.
      // `Range.end` is inclusive - `isInRange` tests `value <= end`, and
      // `union` treats `end + 1 == start` as contiguous - so the count has to
      // include both endpoints. Without the +1 a single-block range reports
      // zero, which is the one number this line must never print wrongly.
      int blocksIn(HeightRange r) =>
          r.rangeSegments.fold(0, (sum, s) => sum + (s.end - s.start + 1));

      final fromSnapshots = blocksIn(snapshotDriveHistory.subRanges);
      final fromGql = blocksIn(gqlDriveHistorySubRanges);

      if (snapshotItems.isEmpty) {
        logger.i('[snapshot] $driveId: none usable - walking all $fromGql '
            'blocks over GraphQL');
      } else {
        logger.i('[snapshot] $driveId: $fromSnapshots blocks from '
            '${snapshotItems.length} snapshot(s), $fromGql over GraphQL');
      }

      logger.d(
          'Total range to query for: ${totalRangeToQueryFor.rangeSegments}\n'
          'Sub ranges in snapshots (DRIVE ID: $driveId): ${snapshotDriveHistory.subRanges.rangeSegments}\n'
          'Sub ranges in GQL (DRIVE ID: $driveId): ${gqlDriveHistorySubRanges.rangeSegments}');

      final DriveHistoryComposite driveHistory = DriveHistoryComposite(
        subRanges: totalRangeToQueryFor,
        gqlDriveHistory: gqlDriveHistory,
        snapshotDriveHistory: snapshotDriveHistory,
      );

      final transactionsStream = driveHistory.getNextStream();

      /// The first block height of this drive.
      int? firstBlockHeight;

      /// In order to measure the sync progress by the block height, we use the difference
      /// between the first block and the `currentBlockHeight`
      late int totalBlockHeightDifference;

      /// This percentage is based on block heights.
      var fetchPhasePercentage = 0.0;

      /// Streaming phase: fetch and parse in chunks to reduce memory usage
      await for (DriveEntityHistoryTransactionModel t in transactionsStream) {
        // Check for cancellation periodically
        token.checkCancellation();

        /// Initialize only once `firstBlockHeight` and `totalBlockHeightDifference`
        if (firstBlockHeight == null) {
          final block = t.transactionCommonMixin.block;
          if (block != null) {
            firstBlockHeight = block.height;
            totalBlockHeightDifference = currentBlockHeight - firstBlockHeight;
            logger.d(
              'First height: $firstBlockHeight, totalHeightDiff: $totalBlockHeightDifference',
            );
          } else {
            logger.d(
              'The transaction block is null. Transaction node id: ${t.transactionCommonMixin.id}',
            );
          }
        }

        // Add transaction to buffer
        transactionBuffer.add(t);
        totalTransactionsReceived++;

        // Process chunk when buffer is full
        if (transactionBuffer.length >= kStreamTransactionChunkSize) {
          await _processTransactionChunk(
            transactions: List.from(transactionBuffer),
            drive: drive,
            driveKey: driveKey?.key,
            ring: ring,
            currentBlockHeight: currentBlockHeight,
            lastBlockHeight: lastBlockHeight,
            transactionParseBatchSize: transactionParseBatchSize,
            snapshotDriveHistory: snapshotDriveHistory,
            ownerAddress: ownerAddress,
            onMetadataFetchProgress: onMetadataFetchProgress,
            cancellationToken: token,
          );

          totalTransactionsProcessed += transactionBuffer.length;
          transactionBuffer.clear();

          logger.d(
              'Processed $totalTransactionsProcessed / $totalTransactionsReceived transactions');
        }

        // Calculate and yield progress based on block heights
        if (firstBlockHeight != null && totalBlockHeightDifference > 0) {
          final block = t.transactionCommonMixin.block;
          if (block != null) {
            fetchPhasePercentage = 1 -
                ((currentBlockHeight - block.height) /
                    totalBlockHeightDifference);
          }

          // Yield progress (80% for streaming, 20% reserved for final operations)
          final streamProgress = fetchPhasePercentage * 0.8;
          yield streamProgress;
        }
      }

      // Process remaining transactions in buffer
      if (transactionBuffer.isNotEmpty) {
        logger.d(
            'Processing final chunk of ${transactionBuffer.length} transactions');

        try {
          await _processTransactionChunk(
            transactions: transactionBuffer,
            drive: drive,
            driveKey: driveKey?.key,
            ring: ring,
            currentBlockHeight: currentBlockHeight,
            lastBlockHeight: lastBlockHeight,
            transactionParseBatchSize: transactionParseBatchSize,
            snapshotDriveHistory: snapshotDriveHistory,
            ownerAddress: ownerAddress,
            onMetadataFetchProgress: onMetadataFetchProgress,
            cancellationToken: token,
          );

          totalTransactionsProcessed += transactionBuffer.length;
          transactionBuffer.clear();
        } catch (e) {
          logger.e(
              '[Sync Drive] Error while parsing final transaction chunk', e);
          rethrow;
        }
      }

      logger.d(
          'Done processing all $totalTransactionsProcessed transactions - ${gqlDriveHistory.driveId}');

      txFechedCallback?.call(drive.id, gqlDriveHistory.txCount);

      final fetchPhaseTotalTime =
          DateTime.now().difference(fetchPhaseStartDT).inMilliseconds;

      logger.d(
          'Duration of streaming phase for ${drive.name}: $fetchPhaseTotalTime ms. Processed $totalTransactionsProcessed transactions');

      // Fetch pending (unmined) transactions to show Turbo uploads immediately.
      // This is best-effort: errors here should not fail the drive sync.
      // Skip for non-owned drives (can't have this user's pending uploads)
      // and when no locally-tracked pending transactions exist for this drive.
      int pendingTransactionCount = 0;

      if (skipPendingTxFetch) {
        logger.d(
            'Skipping pending tx fetch for drive ${drive.id} (not owned by user)');
      } else {
        // Check local DB first: only query the gateway if we have
        // locally-tracked pending transactions for this drive
        final localPending =
            await _driveDao.pendingTransactionsForDrive(driveId: driveId).get();

        // A held drive is asked even with none of its own pending: what
        // held it may be another device's upload, not yet mined.
        if (localPending.isEmpty && !heldForKeys) {
          logger.d(
              'No locally pending transactions for drive ${drive.id}, skipping GQL query');
        } else {
          logger.d('Fetching pending transactions for drive ${drive.id} '
              '(${localPending.length} locally pending)');

          try {
            await for (final pendingTxBatch
                in _arweave.getPendingTransactionsForDrive(
              driveId,
              ownerAddress: ownerAddress,
            )) {
              // Check for cancellation before processing each batch
              if (token.isCancelled) {
                logger.d(
                    'Pending transactions fetch cancelled for drive ${drive.id}');
                break;
              }

              if (pendingTxBatch.isNotEmpty) {
                logger.d(
                    'Processing ${pendingTxBatch.length} pending transactions');

                await _processTransactionChunk(
                  transactions: pendingTxBatch,
                  drive: drive,
                  driveKey: driveKey?.key,
                  ring: ring,
                  currentBlockHeight: currentBlockHeight,
                  lastBlockHeight: lastBlockHeight,
                  transactionParseBatchSize: transactionParseBatchSize,
                  snapshotDriveHistory: snapshotDriveHistory,
                  ownerAddress: ownerAddress,
                );

                pendingTransactionCount += pendingTxBatch.length;
              }
            }
          } catch (e) {
            // Log but don't rethrow - pending tx fetch is best-effort. A
            // drive held for its key stays held: what held it is not read.
            logger.w(
                'Error fetching pending transactions for drive ${drive.id}: $e');
          }

          if (pendingTransactionCount > 0) {
            logger.i(
                'Processed $pendingTransactionCount pending transactions for drive ${drive.name}');
          }
        }
      }

      // The watermark says every row below it is stored, so it is raised once,
      // here, after the last chunk and the pending transactions have committed. It used to be raised inside
      // the parse, on any page shorter than the batch: the last page of every
      // 1000-transaction chunk whenever the batch size does not divide 1000
      // (it is 200 shared between the drives left to sync), or any page with
      // a skipped entity, and before that page's own rows were written. A sync
      // that stopped after that point - a closed tab, a cancel, a failed
      // fetch - left the drive claiming the tip without the rest of its
      // history, and later syncs re-read only the look-back below it. A drive
      // state artifact published from such a drive carried the same claim.
      //
      // Only when something was processed, as before: a sync that found no
      // transactions leaves the watermark where it was. Counted as received:
      // every one received went into a chunk, and every chunk has committed
      // by here. `totalTransactionsProcessed` undercounts, since the batch
      // processor empties the final chunk's list before it is added. `isHidden` is no
      // longer rewritten with the value from the start of this sync, which
      // could only undo a hide or unhide applied since. The sync cursor is
      // reset to pick up files from other instances of the app (a different
      // tab, window or device).
      //
      // Never when the drive has entities that need a drive key this device
      // doesn't hold, in its history or among its pending transactions: its
      // position stays where it was, so the next sync reads them again, and
      // it is not counted as walked to the end.
      //
      // Nor is it left above them: a sync later in this session starts at
      // the saved position itself, without the look-back of the first, and
      // would never read them again. The position goes down to just below
      // the lowest of them; a drive never synced keeps no position.
      //
      // What held the drive when this sync began holds it still unless this
      // sync read it and opened it: a read that failed, a page that never
      // came, a pending pass that was skipped, all leave it held.
      final opened = _openedTxIdsByDrive[drive.id] ?? const <String>{};
      final carried = {
        for (final held in heldTxIds.entries)
          if (!opened.contains(held.key)) held.key: held.value,
      };
      if (carried.isNotEmpty) {
        final unopenedNow = _unopenedKeyedTxIdsByDrive.putIfAbsent(
            drive.id, () => <String, String>{});
        // The key ID this sync read wins over the one stored: a hold kept
        // from schema 34 has none yet.
        for (final held in carried.entries) {
          unopenedNow.putIfAbsent(held.key, () => held.value);
        }
      }
      final unopened = _unopenedKeyedTxIdsByDrive[drive.id];
      if (unopened != null) {
        logger.w('Drive ${drive.id} has ${unopened.length} entities written '
            'with a drive key this device does not hold; its sync position '
            'is not moved past them');
        await _lowerPositionBelowUnread(drive.id);
        // After the position: a stop between the two then leaves a lower
        // position and no hold, and the next sync finds them again. The
        // other order could leave a hold above what it holds, for good.
        await _driveDao.setHeldTxs(drive.id, unopened);
      } else {
        // While it was held, no ghost folder was made for it: a folder it
        // seemed to lack might have been one of the entities that held it.
        // Those files came before the walk's start, so this sync didn't meet
        // them again: their missing folders are found in what is stored.
        // Written before the hold goes, so a stop between the two leaves the
        // hold, and the next sync does this again.
        if (heldForKeys) {
          final ghosts = {
            for (final folderId
                in await _driveDao.missingParentFolderIds(drive.id))
              folderId: GhostFolder(folderId: folderId, driveId: drive.id),
          };
          await createGhosts(
            driveDao: _driveDao,
            ghostFolders: ghosts,
            ownerAddress: walletAddress,
          );
          ghosts.keys.forEach(_ghostFolders.remove);
        }
        await _driveDao.setHeldTxs(drive.id, const {});
        _heldTxIdsAtStartByDrive.remove(drive.id);
        if (totalTransactionsReceived > 0) {
          final walked = _positionAfterSync(drive.id, currentBlockHeight);
          // Not past what could not be read: the next sync tries it again.
          final unread = _lowestUnreadHeight(drive.id);
          await _driveDao.writeToDrive(DrivesCompanion(
            id: Value(drive.id),
            lastBlockHeight: Value(
                unread == null ? walked : min(walked, max(unread - 1, 0))),
            syncCursor: const Value(null),
          ));
          _drivesWalkedToTheEnd.add(drive.id);
        }
      }

      // Yield final progress before cleanup
      yield 0.8;

      final syncDriveTotalTime =
          DateTime.now().difference(startSyncDT).inMilliseconds;

      final averageBetweenFetchAndGet =
          fetchPhaseTotalTime / syncDriveTotalTime;

      logger.i(
          'Drive ${drive.name} completed parse phase. Progress by block height: $fetchPhasePercentage%. Starting parse phase. Sync duration: $syncDriveTotalTime ms. Fetching used ${(averageBetweenFetchAndGet * 100).toStringAsFixed(2)}% of drive sync process');
    } finally {
      // Where this drive's entity metadata actually came from. A snapshot
      // that covers a range but serves none of its metadata is indis-
      // tinguishable, from the outside, from one that is working - both look
      // like "3 snapshots loaded" followed by a long sync. This is the line
      // that tells them apart.
      //
      // Drained here rather than at the end of the happy path, for the same
      // reason the cache below is: a sync that throws or is cancelled would
      // otherwise leave its counts behind, and they are keyed by drive - so
      // the next sync of that drive would add to them and report a total that
      // never happened. Cancelling mid-sync is a normal thing to do.
      final hits = _arweave.snapshotMetadataHits.remove(drive.id) ?? 0;
      final misses = _arweave.snapshotMetadataMisses.remove(drive.id) ?? 0;
      if (hits + misses > 0) {
        logger.i('[snapshot] ${drive.id}: $hits entity metadata read(s) from '
            'snapshots, $misses fetched from the gateway');
      }

      // Always dispose snapshot cache, even on error or cancellation
      await SnapshotItemOnChain.dispose(drive.id);

      // However this sync ends: walked nothing, cancelled, or failed.
      await _keepRewalk(drive.id, currentBlockHeight);
      logger.d('Disposed snapshot cache for drive ${drive.id}');
    }
  }

  /// Writes the ghost folders of the drives that finished before a stop.
  ///
  /// A drive that finished has raised its watermark, so the next sync reads
  /// only what came after it and never meets the files that called for these
  /// ghosts again. Dropping them on a stop left those files with no folder to
  /// sit in for good. A drive that did not finish keeps its old watermark and
  /// finds its ghosts again when the next sync redoes it, so its own are left.
  ///
  /// Best effort: a stop must end as a stop, whatever happens here.
  Future<void> _createGhostsForFinishedDrives(
    Iterable<String> finishedDriveIds, {
    String? ownerAddress,
  }) async {
    final finished = finishedDriveIds.toSet();
    final ghosts = {
      for (final entry in _ghostsOfDrivesReadInFull().entries)
        if (finished.contains(entry.value.driveId)) entry.key: entry.value,
    };
    if (ghosts.isEmpty) return;

    try {
      await createGhosts(
        driveDao: _driveDao,
        ghostFolders: ghosts,
        ownerAddress: ownerAddress,
      );
      for (final folderId in ghosts.keys) {
        _ghostFolders.remove(folderId);
      }
    } catch (e) {
      logger.w('Could not write the ghost folders of drives that finished '
          'before the stop: $e');
    }
  }

  /// Process a chunk of transactions through the entity parsing pipeline.
  /// This helper method is used by streaming sync to process transactions in batches.
  Future<void> _processTransactionChunk({
    required List<DriveEntityHistoryTransactionModel> transactions,
    required Drive drive,
    required SecretKey? driveKey,
    required DriveKeyRing? ring,
    required int currentBlockHeight,
    required int lastBlockHeight,
    required int transactionParseBatchSize,
    required SnapshotDriveHistory snapshotDriveHistory,
    required String ownerAddress,

    /// Read between the batches inside this chunk, so a stop is noticed
    /// without waiting for the whole chunk to finish.
    SyncCancellationToken? cancellationToken,
    void Function()? onMetadataFetchProgress,
  }) async {
    if (transactions.isEmpty) return;

    logger.d('Processing chunk of ${transactions.length} transactions');

    // What this chunk will ask for, announced before it asks for any of it.
    //
    // The total used to grow one batch at a time, from inside the batch loop -
    // and every batch's fetches finished before the next batch was scheduled,
    // so the two numbers met at every boundary and the only value that ever
    // sat on screen long enough to read was "N of N". A denominator that is
    // always the numerator tells the reader nothing.
    //
    // This is still a figure the sync actually has rather than a guess at the
    // drive's size: it is the length of the history chunk in hand.
    _metadataFetchesScheduled += transactions.length;
    onMetadataFetchProgress?.call();

    await for (final _ in _parseDriveTransactionsIntoDatabaseEntities(
      transactions: transactions,
      drive: drive,
      driveKey: driveKey,
      ring: ring,
      currentBlockHeight: currentBlockHeight,
      lastBlockHeight: lastBlockHeight,
      batchSize: transactionParseBatchSize,
      snapshotDriveHistory: snapshotDriveHistory,
      ownerAddress: ownerAddress,
      onMetadataFetchProgress: onMetadataFetchProgress,
      cancellationToken: cancellationToken,
    )) {
      // Progress is handled in the main loop; what this consumes it for is the
      // chance to stop.
      //
      // The walk checks the token once per transaction *arriving*, which is
      // fine - but a chunk already handed to this method used to run to the
      // end whatever the reader asked for, and a chunk is up to
      // `transactionParseBatchSize` metadata fetches. On a slow gateway that
      // is the whole of the delay between pressing stop and stopping. This
      // stream yields once per batch inside the chunk, so asking here moves
      // the worst case from a chunk to a batch.
      cancellationToken?.checkCancellation();
    }
  }

  /// Process the transactions from the first phase into database entities.
  /// This is done in batches to improve performance and provide more granular progress
  Stream<double> _parseDriveTransactionsIntoDatabaseEntities({
    required List<DriveEntityHistoryTransactionModel> transactions,
    required Drive drive,
    required SecretKey? driveKey,
    required DriveKeyRing? ring,
    required int lastBlockHeight,
    required int currentBlockHeight,
    required int batchSize,
    required SnapshotDriveHistory snapshotDriveHistory,
    // required Map<FolderID, GhostFolder> ghostFolders,
    required String ownerAddress,

    /// Called whenever [_metadataFetchesScheduled] or
    /// [_metadataFetchesCompleted] moves, so the sync can republish them.
    ///
    /// Threaded down rather than read off a field the repository sets, because
    /// only the sync that is running owns the sink these numbers go out on -
    /// and `syncDriveById` walks a drive with no sink at all.
    void Function()? onMetadataFetchProgress,

    /// Stops the batch's metadata fetches as well as the batches after it.
    /// Checking only between batches left a stop waiting for every fetch of
    /// the batch in hand - a hundred or more round trips per drive, which was
    /// most of the ten to twenty seconds Stop used to take.
    SyncCancellationToken? cancellationToken,
  }) async* {
    final numberOfDriveEntitiesToParse = transactions.length;
    var numberOfDriveEntitiesParsed = 0;

    double driveEntityParseProgress() =>
        numberOfDriveEntitiesParsed / numberOfDriveEntitiesToParse;

    if (transactions.isEmpty) {
      await _driveDao.writeToDrive(
        DrivesCompanion(
          id: Value(drive.id),
          lastBlockHeight:
              Value(_positionAfterSync(drive.id, currentBlockHeight)),
          syncCursor: const Value(null),
        ),
      );

      /// If there's nothing to sync, we assume that all were synced

      yield 1;
      return;
    }

    logger.d(
      'no. of entities in drive with id ${drive.id} to be parsed are: $numberOfDriveEntitiesToParse\n',
    );

    // Key IDs the person chose to ignore here (Ignore these): items under
    // them don't hold the drive.
    final ignoredKeyIds = await _driveDao.ignoredKeyIds(drive.id);

    // Pre-load all latest/oldest revisions for this drive into maps.
    // Replaces thousands of individual DB queries with 4 bulk queries.
    // [drive] was read before the sync began. On a first sync a drive state
    // artifact may since have landed rows and a watermark; those rows are
    // what the walk must compare against, or an older revision mined late
    // would read as a file's first and replace the imported entry.
    var watermark = drive.lastBlockHeight ?? 0;
    if (watermark == 0) {
      watermark =
          (await _driveDao.driveById(driveId: drive.id).getSingleOrNull())
                  ?.lastBlockHeight ??
              0;
    }
    // Loaded even at block 0: a drive sent back to the start to match a
    // key (DriveDao.putDriveKeyRing) still holds its rows, and a walk that
    // didn't compare against them would store every revision again. On a
    // drive with none the queries return nothing.

    final latestFileRevisionsCache = <String, FileRevisionsCompanion>{
      for (final e
          in (await _driveDao.getAllLatestFileRevisionsMap(drive.id)).entries)
        e.key: e.value.toCompanion(true),
    };

    final latestFolderRevisionsCache = <String, FolderRevisionsCompanion>{
      for (final e
          in (await _driveDao.getAllLatestFolderRevisionsMap(drive.id)).entries)
        e.key: e.value.toCompanion(true),
    };

    // Oldest revision maps — immutable during processing since inserting
    // newer revisions doesn't change the oldest.
    final oldestFileRevisionsCache =
        await _driveDao.getAllOldestFileRevisionsMap(drive.id);

    final oldestFolderRevisionsCache =
        await _driveDao.getAllOldestFolderRevisionsMap(drive.id);

    if (latestFileRevisionsCache.isNotEmpty ||
        latestFolderRevisionsCache.isNotEmpty) {
      logger.d('Pre-loaded revision caches: '
          '${latestFileRevisionsCache.length} files, '
          '${latestFolderRevisionsCache.length} folders');
    }

    yield* _batchProcessor.batchProcess<DriveEntityHistoryTransactionModel>(
        list: transactions,
        batchSize: batchSize,
        endOfBatchCallback: (items) async* {
          final entityHistory =
              await _arweave.createDriveEntityHistoryFromTransactions(
            items,
            driveKey,
            lastBlockHeight,
            driveId: drive.id,
            ring: ring,
            ownerAddress: ownerAddress,
            currentBlockHeight: currentBlockHeight,
            // The count of what is *done*, as each one finishes - not what has
            // been started, and not one step per batch. This is the whole of
            // what moves during the phase; everything else the sync publishes
            // is frozen until the batch is over.
            onEntityFetched: () {
              _metadataFetchesCompleted++;
              onMetadataFetchProgress?.call();
            },
            cancellationToken: cancellationToken,
          );

          _recordSkippedEntities(drive.id, entityHistory.skippedTxIds,
              lowestHeight: entityHistory.lowestSkippedHeight);
          // Items under a key ID the person chose to ignore hold nothing.
          final unopenedKeyed = {
            for (final tx in entityHistory.unopenedKeyed.entries)
              if (!ignoredKeyIds.contains(tx.value)) tx.key: tx.value,
          };
          _recordUnopenedKeyedEntities(
            drive.id,
            unopenedKeyed,
            // Lowest of all, ignored ones included: lower is only safer.
            lowestHeight: entityHistory.lowestUnopenedKeyedHeight,
          );
          // Stored now, not only when the drive's sync ends: a later batch
          // that fails would otherwise lose them, and the next sync, not
          // held, could take a drive state file or snapshot past them. Added
          // to, never replaced; the end of the sync stores the exact set.
          // Kept even if this batch's own write rolls back.
          if (unopenedKeyed.isNotEmpty) {
            await _lowerPositionBelowUnread(drive.id);
            await _driveDao.addHeldTxs(drive.id, unopenedKeyed);
          }

          // Create entries for all the new revisions of file and folders in this drive.
          final newEntities = entityHistory.blockHistory
              .map((b) => b.entities)
              .expand((entities) => entities);

          // Held transactions this batch opened. They count as read only
          // once the batch has committed, like the tally below: a batch that
          // rolled back stored nothing.
          final held = _heldTxIdsAtStartByDrive[drive.id];
          final openedHeld = held == null
              ? const <String>{}
              : {
                  for (final entity in newEntities)
                    if (entity != null && held.containsKey(entity.txId))
                      entity.txId,
                };

          numberOfDriveEntitiesParsed += items.length - newEntities.length;

          yield driveEntityParseProgress();

          // The tally only counts what committed - see
          // [_pendingSyncedEntityIdsByDrive].
          var committed = false;
          try {
            await _driveDao.runTransaction(() async {
              // Every drive's batch commits through the one database, one at
              // a time. A stop that lands while this one waits its turn
              // writes nothing: the drive keeps its old watermark and the next
              // sync reads the batch again. Without this each drive queued
              // behind another committed anyway, and Stop waited for them all
              // in turn.
              cancellationToken?.checkCancellation();
              final latestDriveRevision = await _addNewDriveEntityRevisions(
                newEntities: newEntities.whereType<DriveEntity>(),
                recovered: openedHeld,
              );
              final latestFolderRevisions = await _addNewFolderEntityRevisions(
                driveId: drive.id,
                newEntities: newEntities.whereType<FolderEntity>(),
                latestRevisionsCache: latestFolderRevisionsCache,
                recovered: openedHeld,
              );
              final latestFileRevisions = await _addNewFileEntityRevisions(
                driveId: drive.id,
                newEntities: newEntities.whereType<FileEntity>(),
                latestRevisionsCache: latestFileRevisionsCache,
                recovered: openedHeld,
              );

              for (final entity in latestFileRevisions) {
                if (!_folderIds.contains(entity.parentFolderId.value)) {
                  _ghostFolders.putIfAbsent(
                    entity.parentFolderId.value,
                    () => GhostFolder(
                      driveId: drive.id,
                      folderId: entity.parentFolderId.value,
                      isHidden: false,
                    ),
                  );
                }
              }

              // Check and handle cases where there's no more revisions
              final updatedDrive = latestDriveRevision != null
                  ? await _computeRefreshedDriveFromRevision(
                      driveDao: _driveDao,
                      latestRevision: latestDriveRevision,
                    )
                  : null;

              final updatedFoldersById =
                  await _computeRefreshedFolderEntriesFromRevisions(
                driveDao: _driveDao,
                driveId: drive.id,
                revisionsByFolderId: latestFolderRevisions,
                oldestRevisionsCache: oldestFolderRevisionsCache,
              );
              final updatedFilesById =
                  await _computeRefreshedFileEntriesFromRevisions(
                driveDao: _driveDao,
                driveId: drive.id,
                revisionsByFileId: latestFileRevisions,
                oldestRevisionsCache: oldestFileRevisionsCache,
              );

              numberOfDriveEntitiesParsed += newEntities.length;

              numberOfDriveEntitiesParsed -=
                  updatedFoldersById.length + updatedFilesById.length;

              // Update the drive model, making sure to not overwrite the existing keys defined on the drive.
              if (updatedDrive != null) {
                await _driveDao.updateDrive(updatedDrive);
              }

              // Update the folder and file entries before generating their new paths.
              await _driveDao
                  .updateFolderEntries(updatedFoldersById.values.toList());
              await _driveDao
                  .updateFileEntries(updatedFilesById.values.toList());

              numberOfDriveEntitiesParsed +=
                  updatedFoldersById.length + updatedFilesById.length;

              latestFolderRevisions.clear();
              latestFileRevisions.clear();
            });
            committed = true;
            if (openedHeld.isNotEmpty) {
              _openedTxIdsByDrive
                  .putIfAbsent(drive.id, () => <String>{})
                  .addAll(openedHeld);
            }
          } finally {
            if (committed) {
              _commitSyncedEntities();
            } else {
              _discardPendingSyncedEntities();
            }
          }
          yield driveEntityParseProgress();
        });

    logger.i(
        'drive: ${drive.id} sync completed. no. of transactions to be parsed into entities: $numberOfDriveEntitiesToParse. no. of parsed entities: $numberOfDriveEntitiesParsed');
  }

  /// Computes the new drive revisions from the provided entities, inserts them into the database,
  /// and returns the latest revision.
  Future<DriveRevisionsCompanion?> _addNewDriveEntityRevisions({
    required Iterable<DriveEntity> newEntities,
    Set<String> recovered = const {},
  }) async {
    DriveRevisionsCompanion? latestRevision;

    final newRevisions = <DriveRevisionsCompanion>[];
    for (final entity in newEntities) {
      latestRevision ??= await _driveDao
          .latestDriveRevisionByDriveId(driveId: entity.id!)
          .getSingleOrNull()
          .then((r) => r?.toCompanion(true));

      if (recovered.contains(entity.txId) &&
          _isEarlier(entity.createdAt, latestRevision?.dateCreated.value)) {
        final previous = await _driveDao.driveRevisionBefore(
            driveId: entity.id!, before: entity.createdAt);
        final action = entity.getPerformedRevisionAction(previous);
        if (action != null &&
            entity.createdAt.isBefore(latestRevision!.dateCreated.value)) {
          newRevisions.add(entity.toRevisionCompanion(performedAction: action));
        }
        continue;
      }

      final revisionPerformedAction =
          entity.getPerformedRevisionAction(latestRevision);

      if (revisionPerformedAction == null) {
        continue;
      }

      final revision =
          entity.toRevisionCompanion(performedAction: revisionPerformedAction);

      if (revision.action.value.isEmpty) {
        continue;
      }

      newRevisions.add(revision);
      latestRevision = revision;
    }

    final newNetworkTransactions = createNetworkTransactionsCompanionsForDrives(
      newRevisions,
    );
    await _driveDao.insertNewDriveRevisions(newRevisions);
    await _driveDao.insertNewNetworkTransactions(newNetworkTransactions);

    return latestRevision;
  }

  /// Computes the new file revisions from the provided entities, inserts them into the database,
  /// and returns only the latest revisions.
  Future<List<FileRevisionsCompanion>> _addNewFileEntityRevisions({
    required String driveId,
    required Iterable<FileEntity> newEntities,
    required Map<String, FileRevisionsCompanion> latestRevisionsCache,
    Set<String> recovered = const {},
  }) async {
    // The latest file revisions, keyed by their entity ids.
    final latestRevisions = <String, FileRevisionsCompanion>{};

    final newRevisions = <FileRevisionsCompanion>[];
    // Revisions stored as unmatched that this read matched: metadata
    // transaction id to the key id found (DriveDao.putDriveKeyRing).
    final rematched = <String, String>{};
    for (final entity in newEntities) {
      if (!latestRevisions.containsKey(entity.id) &&
          entity.parentFolderId != null) {
        // Use pre-loaded cache instead of per-entity DB query
        final cached = latestRevisionsCache[entity.id!];
        if (cached != null) {
          latestRevisions[entity.id!] = cached;
        }
      }

      final matched = entity.dataDriveKeyId;
      if (matched != null && matched != FileEntity.dataKeyUnmatched) {
        rematched[entity.txId] = matched;
        // The same revision, already current: the entry is rebuilt from it.
        final latest = latestRevisions[entity.id];
        if (latest != null &&
            latest.metadataTxId.value == entity.txId &&
            latest.dataDriveKeyId.present &&
            latest.dataDriveKeyId.value == FileEntity.dataKeyUnmatched) {
          final upgraded = latest.copyWith(dataDriveKeyId: Value(matched));
          latestRevisions[entity.id!] = upgraded;
          latestRevisionsCache[entity.id!] = upgraded;
        }
      }

      if (recovered.contains(entity.txId) &&
          _isEarlier(entity.createdAt,
              latestRevisions[entity.id]?.dateCreated.value)) {
        entity.parentFolderId = entity.parentFolderId ?? rootPath;
        final previous = await _driveDao.fileRevisionBefore(
            driveId: driveId, fileId: entity.id!, before: entity.createdAt);
        final action = entity.getPerformedRevisionAction(previous);
        if (action != null &&
            entity.createdAt
                .isBefore(latestRevisions[entity.id]!.dateCreated.value)) {
          newRevisions.add(entity.toRevisionCompanion(performedAction: action));
        }
        continue;
      }

      final revisionPerformedAction =
          entity.getPerformedRevisionAction(latestRevisions[entity.id]);

      if (revisionPerformedAction == null) {
        continue;
      }

      // If Parent-Folder-Id is missing for a file, put it in the root folder
      try {
        entity.parentFolderId = entity.parentFolderId ?? rootPath;

        final revision = entity.toRevisionCompanion(
            performedAction: revisionPerformedAction);

        if (revision.action.value.isEmpty) {
          continue;
        }

        if (latestRevisions.containsKey(entity.id)) {
          final latestRevision = latestRevisions[entity.id];

          if (revision.dateCreated.value
              .isAfter(latestRevision!.dateCreated.value)) {
            latestRevisions[entity.id!] = revision;
            latestRevisionsCache[entity.id!] = revision;
            newRevisions.add(revision);
          }
        } else {
          latestRevisions[entity.id!] = revision;
          latestRevisionsCache[entity.id!] = revision;
          newRevisions.add(revision);
        }
      } catch (e, stacktrace) {
        logger.e('Error adding revision for entity', e, stacktrace);
      }
    }
    final newNetworkTransactions = createNetworkTransactionsCompanionsForFiles(
      newRevisions,
    );
    await _driveDao.insertNewFileRevisions(newRevisions);
    await _driveDao.insertNewNetworkTransactions(newNetworkTransactions);
    await _driveDao.matchUnmatchedDataKeys(driveId, rematched);

    _recordSyncedEntities(driveId, newRevisions.map((r) => r.fileId.value));

    return latestRevisions.values.toList();
  }

  /// Computes the new folder revisions from the provided entities, inserts them into the database,
  /// and returns only the latest revisions.
  Future<List<FolderRevisionsCompanion>> _addNewFolderEntityRevisions({
    required String driveId,
    required Iterable<FolderEntity> newEntities,
    required Map<String, FolderRevisionsCompanion> latestRevisionsCache,
    Set<String> recovered = const {},
  }) async {
    _folderIds.addAll(newEntities.map((e) => e.id!));
    // The latest folder revisions, keyed by their entity ids.
    final latestRevisions = <String, FolderRevisionsCompanion>{};

    final newRevisions = <FolderRevisionsCompanion>[];
    for (final entity in newEntities) {
      if (!latestRevisions.containsKey(entity.id)) {
        // Use pre-loaded cache instead of per-entity DB query
        final cached = latestRevisionsCache[entity.id!];
        if (cached != null) {
          latestRevisions[entity.id!] = cached;
        }
      }

      if (recovered.contains(entity.txId) &&
          _isEarlier(entity.createdAt,
              latestRevisions[entity.id]?.dateCreated.value)) {
        final previous = await _driveDao.folderRevisionBefore(
            driveId: driveId, folderId: entity.id!, before: entity.createdAt);
        final action = entity.getPerformedRevisionAction(previous);
        if (action != null &&
            entity.createdAt
                .isBefore(latestRevisions[entity.id]!.dateCreated.value)) {
          newRevisions.add(entity.toRevisionCompanion(performedAction: action));
        }
        continue;
      }

      final revisionPerformedAction =
          entity.getPerformedRevisionAction(latestRevisions[entity.id]);
      if (revisionPerformedAction == null) {
        continue;
      }
      final revision =
          entity.toRevisionCompanion(performedAction: revisionPerformedAction);

      if (revision.action.value.isEmpty) {
        continue;
      }

      newRevisions.add(revision);
      latestRevisions[entity.id!] = revision;
      latestRevisionsCache[entity.id!] = revision;
    }
    final newNetworkTransactions =
        createNetworkTransactionsCompanionsForFolders(
      newRevisions,
    );
    await _driveDao.insertNewFolderRevisions(newRevisions);
    await _driveDao.insertNewNetworkTransactions(newNetworkTransactions);

    _recordSyncedEntities(driveId, newRevisions.map((r) => r.folderId.value));

    return latestRevisions.values.toList();
  }

  @override
  Future<int> numberOfFilesInWallet() {
    return _driveDao.numberOfFiles();
  }

  @override
  Future<int> numberOfFoldersInWallet() {
    return _driveDao.numberOfFolders();
  }

  @override
  @override
  Future<bool> hasPendingTransactions() {
    return _driveDao.hasPendingTransactions();
  }

  @override
  Future<void> refreshTransactionStatuses({
    String? ownerAddress,
    SyncCancellationToken? cancellationToken,
  }) {
    return _updateTransactionStatuses(
      driveDao: _driveDao,
      arweave: _arweave,
      ownerAddress: ownerAddress,
      cancellationToken: cancellationToken,
    );
  }

  @override
  Future<Set<String>> probeDrivesWithChanges() async {
    try {
      final drives = await _driveDao.allDrives().get();

      // Only drives with a watermark to compare against. A never-read drive
      // has a block height of zero, which would drag its owner's floor down to
      // genesis - the same poisoning [syncAllDrives] partitions to avoid, and
      // there it costs a slow query. Here it would also make the probe answer
      // a question nobody asked, since those rows already say `Never synced`.
      final readDrives =
          drives.where((d) => (d.lastBlockHeight ?? 0) > 0).toList();

      if (readDrives.isEmpty) {
        return const {};
      }

      final drivesByOwner = <String, List<Drive>>{};
      for (final drive in readDrives) {
        drivesByOwner.putIfAbsent(drive.ownerAddress, () => []).add(drive);
      }

      final changed = <String>{};

      for (final entry in drivesByOwner.entries) {
        final ownerDrives = entry.value;
        // From before the lowest height, looking back as a sync does after a
        // reload, so a change a gateway indexed late is still found. What is
        // already on this device, and anything at or below a drive's own
        // height that this device never keeps as a row, is left out (see
        // [ArweaveService.probeActiveDriveIds]): otherwise a drive's own
        // writes before its last read are "changed" after every reload.
        final minBlock = ownerDrives
            .map((d) => _calculateSyncLastBlockHeight(d.lastBlockHeight ?? 0))
            .reduce(min);

        final result = await _arweave.probeActiveDriveIds(
          driveIds: ownerDrives.map((d) => d.id).toList(),
          minBlockHeight: minBlock,
          ownerAddress: entry.key,
          readUpTo: {
            for (final drive in ownerDrives) drive.id: drive.lastBlockHeight!,
          },
          knownTxIds: _driveDao.knownTransactionIds,
        );

        // One unconfirmable owner ends the whole probe, rather than dropping
        // that owner and reporting the rest.
        //
        // `continue` here would have returned a partial answer through an
        // interface documented to return none: a count that reads as "these are
        // the drives that changed" when it is really "these are the ones we
        // could confirm, out of some number we cannot state". Silence is the
        // fallback this whole method is built around, and it has to hold for a
        // partial failure too, or the contract means nothing.
        if (!result.isComplete) {
          return const {};
        }

        changed.addAll(result.activeDriveIds);
      }

      return changed;
    } catch (e) {
      // Nothing downstream of this is load-bearing: the drives list still
      // shows every drive and its last-read time, and Sync still works. A
      // failure here costs the reader a prompt, so it is logged and swallowed
      // rather than surfaced.
      logger.w('Could not probe for unread drive changes: $e');
      return const {};
    }
  }
}

const fetchPhaseWeight = 0.1;
const parsePhaseWeight = 0.9;

/// Computes the refreshed file entries from the provided revisions and returns them as a map keyed by their ids.
Future<Map<String, FileEntriesCompanion>>
    _computeRefreshedFileEntriesFromRevisions({
  required DriveDao driveDao,
  required String driveId,
  required List<FileRevisionsCompanion> revisionsByFileId,
  required Map<String, FileRevision> oldestRevisionsCache,
}) async {
  // Build map of entry companions AND keep revision dateCreated for fallback
  final revisionDateByFileId = <String, DateTime>{};
  final updatedFilesById = <String, FileEntriesCompanion>{};
  for (final revision in revisionsByFileId) {
    final fileId = revision.fileId.value;
    updatedFilesById[fileId] = revision.toEntryCompanion();
    revisionDateByFileId[fileId] = revision.dateCreated.value;
  }

  for (final fileId in updatedFilesById.keys) {
    // Use pre-loaded cache instead of per-entity DB query.
    // Fall back to the revision's own dateCreated (not the entry companion's,
    // which may be Value.absent due to schema defaults).
    final oldestRevision = oldestRevisionsCache[fileId];
    final dateCreated =
        oldestRevision?.dateCreated ?? revisionDateByFileId[fileId]!;

    updatedFilesById[fileId] = updatedFilesById[fileId]!.copyWith(
      dateCreated: Value<DateTime>(dateCreated),
    );
  }

  return updatedFilesById;
}

/// Whether a revision made at [createdAt] is older than the stored one made
/// at [latest]: a held transaction opened late can be. It is history then,
/// and the newer one stays current. One made in the same second is not
/// stored at all, since its row's key is the newer one's and would replace it.
bool _isEarlier(DateTime createdAt, DateTime? latest) =>
    latest != null && !createdAt.isAfter(latest);

/// Computes the refreshed folder entries from the provided revisions and returns them as a map keyed by their ids.
Future<Map<String, FolderEntriesCompanion>>
    _computeRefreshedFolderEntriesFromRevisions({
  required DriveDao driveDao,
  required String driveId,
  required List<FolderRevisionsCompanion> revisionsByFolderId,
  required Map<String, FolderRevision> oldestRevisionsCache,
}) async {
  // Build map of entry companions AND keep revision dateCreated for fallback
  final revisionDateByFolderId = <String, DateTime>{};
  final updatedFoldersById = <String, FolderEntriesCompanion>{};
  for (final revision in revisionsByFolderId) {
    final folderId = revision.folderId.value;
    updatedFoldersById[folderId] = revision.toEntryCompanion();
    revisionDateByFolderId[folderId] = revision.dateCreated.value;
  }

  for (final folderId in updatedFoldersById.keys) {
    // Use pre-loaded cache instead of per-entity DB query.
    // Fall back to the revision's own dateCreated (not the entry companion's,
    // which may be Value.absent due to schema defaults).
    final oldestRevision = oldestRevisionsCache[folderId];
    final dateCreated =
        oldestRevision?.dateCreated ?? revisionDateByFolderId[folderId]!;

    updatedFoldersById[folderId] = updatedFoldersById[folderId]!.copyWith(
      dateCreated: Value<DateTime>(dateCreated),
    );
  }

  return updatedFoldersById;
}

/// Computes the refreshed drive entries from the provided revisions and returns them as a map keyed by their ids.
Future<DrivesCompanion> _computeRefreshedDriveFromRevision({
  required DriveDao driveDao,
  required DriveRevisionsCompanion latestRevision,
}) async {
  final oldestRevision = await driveDao
      .oldestDriveRevisionByDriveId(driveId: latestRevision.driveId.value)
      .getSingleOrNull();

  return latestRevision.toEntryCompanion().copyWith(
        dateCreated: Value(
          oldestRevision?.dateCreated ?? latestRevision.dateCreated.value,
        ),
      );
}

/// A token for one status pass that follows [sync] and can also be stopped
/// on its own. `Future.timeout` abandons its source without stopping it, so
/// a pass that timed out would go on issuing batches next to the follow-up
/// pass that takes over from it. Cancelling this one is what stops it, and
/// the batches it already wrote stay written. Call [dispose] when the pass
/// is over.
@visibleForTesting
({SyncCancellationToken token, void Function() dispose}) statusPassTokenFor(
  SyncCancellationToken sync,
) {
  final pass = SyncCancellationToken();
  final sub = sync.onCancelled.listen((_) => pass.cancel());
  // The stream is broadcast: a sync cancelled before this subscribed sent
  // its event to nobody, so the pass would run on.
  if (sync.isCancelled) pass.cancel();
  return (
    token: pass,
    dispose: () {
      sub.cancel();
      pass.dispose();
    },
  );
}
