import 'dart:async';
import 'dart:math';

import 'package:ardrive/blocs/activity/activity_cubit.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_bloc.dart';
import 'package:ardrive/blocs/prompt_to_snapshot/prompt_to_snapshot_event.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/constants.dart';
import 'package:ardrive/sync/domain/ghost_folder.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/domain/sync_cancellation_token.dart';
import 'package:ardrive/sync/domain/sync_progress.dart';
import 'package:ardrive/sync/domain/sync_refusal.dart';
import 'package:ardrive/sync/domain/sync_run.dart';
import 'package:ardrive/sync/domain/sync_trigger.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/opaque_error_text.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:rxdart/rxdart.dart';

/// Re-exported so every surface that already imports this cubit keeps seeing
/// [SyncTrigger] - it moved to its own file because the persisted sync history
/// records it and must not depend on the cubit.
export 'package:ardrive/sync/domain/sync_trigger.dart';

export 'package:ardrive/sync/domain/sync_refusal.dart';

part 'sync_state.dart';

// TODO: PE-2782: Abstract auto-generated GQL types
typedef DriveHistoryTransaction
    = DriveEntityHistory$Query$TransactionConnection$TransactionEdge$Transaction;

/// What the sync reports between Stop being pressed and the run having
/// stopped: the drives in flight finish the request they are on, and nothing
/// else starts.
const syncStoppingStatus = 'Stopping...';

/// The [SyncCubit] periodically syncs the user's owned and attached drives and their contents.
/// It also checks the status of unconfirmed transactions made by revisions.
class SyncCubit extends Cubit<SyncState> {
  final ProfileCubit _profileCubit;
  final ActivityCubit _activityCubit;
  final PromptToSnapshotBloc _promptToSnapshotBloc;
  final TabVisibilitySingleton _tabVisibility;
  final ConfigService _configService;
  final SyncRepository _syncRepository;
  final UserPreferencesRepository _userPreferencesRepository;

  StreamSubscription? _restartOnFocusStreamSubscription;
  StreamSubscription? _restartArConnectOnFocusStreamSubscription;
  StreamSubscription? _syncSub;
  StreamSubscription? _arconnectSyncSub;
  final StreamController<SyncProgress> syncProgressController =
      StreamController<SyncProgress>.broadcast();
  DateTime? _lastSync;
  DateTime _initSync = DateTime.now();

  String? _syncingDriveId;

  /// The single drive a running sync covers, or null.
  ///
  /// Null means two different things and the state says which: no sync is
  /// running, or the running sync covers every drive. A surface that lists
  /// drives needs this to say "Syncing..." on the row it is true of instead of
  /// on all of them - [SyncProgress] carries a drive *name* for the modal to
  /// print, and names are not identity.
  String? get syncingDriveId => _syncingDriveId;

  /// Which drives this run covers at all, or null when it covers every one.
  ///
  /// A run over a chosen few is still `syncingDriveId == null` - that field
  /// answers "is this a single-drive sync", not "what is in scope" - so
  /// without this a four-of-ten run reads as an all-drives sync on every
  /// surface: ten rows saying "Syncing...", and six drives held shut for a run
  /// that was never going to touch them.
  Set<String>? _runDriveIds;

  Set<String>? get syncingDriveIds => _runDriveIds;

  /// Drives whose last sync on this device stopped before it had read them to
  /// the end: it was cancelled, or ended with an error, part way through.
  ///
  /// Kept until a later sync reads the drive to the end, so the drives list can
  /// say "Sync stopped" rather than state a half-read drive's figures as fact.
  /// In memory only: a reload forgets it.
  final Set<String> _stoppedDriveIds = {};

  Set<String> get stoppedDriveIds => Set.unmodifiable(_stoppedDriveIds);

  /// Marks the drives [progress] opened and did not finish as stopped, and
  /// clears the mark from every drive it did finish.
  void _noteStoppedDrives(SyncProgress progress, {required bool stopped}) {
    _stoppedDriveIds.removeAll(progress.syncedDriveIds);
    if (!stopped) return;
    _stoppedDriveIds.addAll(
      progress.examinedDriveIds.difference(progress.syncedDriveIds.toSet()),
    );
  }

  /// What the failure [onError] is about to report was, set by the sync that
  /// is handing it the error. See [SyncFailure.kind].
  SyncFailure Function(Object error, StackTrace stackTrace)? _describeFailure;

  /// The drives this run has finished walking, in the order they finished.
  ///
  /// Appended per drive on the success path only - a drive that failed is not
  /// in here - and live, so a surface can act on it while the run continues.
  /// Reset with the progress at the start of every run.
  List<String> get completedDriveIds => _syncProgress.syncedDriveIds;

  /// Whether a sync in [state] for [syncingDriveId] could be writing
  /// [driveId].
  ///
  /// A sync of one drive does not touch another, so a reader who wants a drive
  /// that nothing is writing should not be made to wait for one that is. This
  /// is what makes drive A openable while drive B syncs.
  ///
  /// An all-drives sync (`syncingDriveId == null`) covers every drive it has
  /// not yet finished. [completedDriveIds] is how it says which those are: a
  /// drive whose history has been walked to the end is no longer being written
  /// by this run, so a ten-drive sync stops holding the first drive shut for
  /// the nine that follow it.
  ///
  /// **"Walked" is not "nothing will touch this again."** Two phases run after
  /// every drive's walk: `createGhosts` writes the ghost folders accumulated
  /// across all drives, and transaction statuses are resolved at the end. Both
  /// are additive row writes that reach a reader through the Drift stream, so
  /// what a reader sees is rows appearing - never a half-written folder - but
  /// this predicate must not be read as a promise that the drive is finished
  /// with. It says only that its history is read.
  ///
  /// Static, and reading only what callers already hold, so it adds no surface
  /// a test has to stub.
  static bool syncTouchesDrive({
    required SyncState state,
    required String? syncingDriveId,
    required String driveId,
    Iterable<String> completedDriveIds = const [],
    Set<String>? runDriveIds,
  }) {
    if (!(state is SyncInProgress || state is SyncLoadingDrives)) {
      return false;
    }

    // Only for a run covering more than one drive.
    //
    // The point of releasing early is that a ten-drive run should not hold the
    // drive it finished first. A single-drive sync has nothing to hold but the
    // drive it was asked for, and it appends that drive to the completed list
    // after its walk while the phases that follow are still running - so
    // releasing there would have the row go quiet, and the panel open, while
    // the sync the reader started is still going. Nothing is gained and the
    // report contradicts itself.
    //
    // Not for SyncLoadingDrives either: that phase writes the drives table
    // itself, and a drive read in a previous run tells us nothing about
    // whether this one is about to rewrite the row.
    if (state is SyncInProgress &&
        syncingDriveId == null &&
        completedDriveIds.contains(driveId)) {
      return false;
    }

    // A run over a chosen few does not touch the rest, however it was started.
    if (runDriveIds != null && !runDriveIds.contains(driveId)) {
      return false;
    }

    return syncingDriveId == null || syncingDriveId == driveId;
  }

  /// Exposed so every surface counting a wait counts from the same instant -
  /// see `SyncElapsedTime`.
  DateTime get syncStartTime => _initSync;

  SyncProgress _syncProgress = SyncProgress.initial();
  SyncCancellationToken? _currentSyncToken;

  /// [work], or [SyncCancelledException] as soon as [token] is cancelled:
  /// Stop releases this sync at once. [work] itself goes on (drive
  /// discovery is shared, and a password change it continues isn't
  /// abandoned mid-post).
  static Future<void> _untilStopped(
          Future<void> work, SyncCancellationToken? token) =>
      token == null ? work : token.orStop(work);

  /// What the last sync to **examine** each drive reported for it: the
  /// transaction ids it could not read, empty when it read everything.
  ///
  /// Keyed by drive, and updated per drive rather than replaced per sync,
  /// because a sync only reports about the drives it opened. The activity
  /// probe sets aside drives it believes unchanged, and a scoped sync visits
  /// one drive; in both cases the report is silent about the rest, and that
  /// silence is not evidence. A drive with no entry here has not been examined
  /// in this session and nothing is known about it.
  ///
  /// Carrying an entry forward across syncs that did not examine its drive is
  /// the honest reading, not a convenience: nothing synced that drive, so
  /// neither its rows nor its `lastBlockHeight` moved, and the last report
  /// about it is still true of it. What must *not* be carried forward is a
  /// report from a sync that examined the drive and then stopped before
  /// reporting - see [_recordExaminedDrives].
  final Map<String, List<String>> _skipsByExaminedDrive = {};

  /// Publishes the current progress, if there is still anything to publish to.
  ///
  /// [close] cancels the running sync and closes this controller, but the sync
  /// itself unwinds afterwards - the repository only notices the cancellation
  /// at its next checkpoint, which can be a network round trip away. Adding to
  /// a closed controller throws, and that throw would surface as an unhandled
  /// asynchronous error from a cubit nothing owns any more.
  void _publishProgress() {
    if (syncProgressController.isClosed) return;

    // Once Stop has been pressed, every report says so until the run has
    // actually stopped. The drives still in flight go on reporting their own
    // phase for the second or two they take to reach a point where they can
    // stop, and without this the header went back to "Reading 412 files..."
    // as if the press had not registered.
    // The fetch count goes with it: the header puts a running count ahead of
    // any status, so left set it would go on reading "Reading 346 files...".
    if (_currentSyncToken?.isCancelled ?? false) {
      _syncProgress = _syncProgress.copyWith(
        statusMessage: syncStoppingStatus,
        metadataFetchesCompleted: 0,
        metadataFetchesTotal: 0,
      );
    }

    syncProgressController.add(_syncProgress);
  }

  /// Emits, if this cubit is still open.
  ///
  /// Same reason as [_publishProgress]: a sync unwinding after [close] still
  /// runs its own terminal-state code, and `emit` on a closed cubit throws.
  void _emitIfOpen(SyncState state) {
    if (isClosed) return;

    emit(state);
  }

  /// Transaction ids of entities sync could not read, keyed by drive id, for
  /// the drives that have any. Retained on the cubit — not just on the
  /// terminal state — so it survives a plain [SyncIdle] completion, which is
  /// the common case when items are skipped but no drive outright fails.
  ///
  /// The next sync of those drives reads them again: their positions stay
  /// below them (`docs/SYNC_SKIPPED_ENTITY_PERSISTENCE.md`).
  Map<String, List<String>> get lastSyncSkippedEntityTxIdsByDrive => {
        for (final entry in _skipsByExaminedDrive.entries)
          if (entry.value.isNotEmpty) entry.key: entry.value,
      };

  int get lastSyncSkippedEntityCount =>
      _skipsByExaminedDrive.values.fold(0, (sum, txIds) => sum + txIds.length);

  DateTime? _lastSyncCompletedAt;

  /// When a sync last ran to completion, or `null` if none has in this
  /// session.
  ///
  /// The distinction matters to anything reading
  /// [lastSyncSkippedEntityTxIdsByDrive] as evidence: the map starts empty, so
  /// "no sync has run" and "a sync ran and skipped nothing" are otherwise the
  /// same value. A sync that did not run to the end of its progress stream -
  /// cancelled, or failed - leaves this at whatever the previous completed
  /// sync set.
  DateTime? get lastSyncCompletedAt => _lastSyncCompletedAt;

  /// The drives some completed sync examined and reported on, which is what a
  /// reader may treat its silence about skips as evidence for.
  ///
  /// Never a claim about drives no sync opened. A sync reports skips only for
  /// what it read, so the probe-skipped drives of a routine sweep, and every
  /// drive but one of a scoped sync, are absent here rather than clean.
  Set<String>? get lastSyncCoveredDriveIds =>
      _skipsByExaminedDrive.keys.toSet();

  /// Folds a sync's report into the per-drive ledger.
  ///
  /// [reachedTheEnd] is the whole guard, and it is not defensive. Both entry
  /// points call this after their `try`/`catch`, which is the right place for
  /// the state emission that follows it and the wrong place for this: a sync
  /// whose progress stream ended in an error arrives here too, having produced
  /// no final report, and stamping [lastSyncCompletedAt] then would say a sync
  /// finished and found nothing to skip when in truth it stopped early and
  /// never looked. Both also call it from their cancellation branch, which
  /// returns before reaching that point.
  ///
  /// What reads that stamp is `driveStateSyncSkipStatus`, the precondition on
  /// publishing a drive state artifact. An artifact records the gap it was
  /// built over permanently and immutably on Arweave, so this being wrong is
  /// not a stale reading - it is a permanent one.
  ///
  /// Three rules, and the middle one is the fix this method exists for:
  ///
  ///  * a sync that stopped early **erases** what it knew about the drives it
  ///    had opened. It may have advanced their `lastBlockHeight` past entities
  ///    it never read - the watermark is written per drive, inside the drive's
  ///    own work - and then died without saying so. An older report about
  ///    those drives is no longer true of them;
  ///  * a sync that reached its end records an answer **only for the drives it
  ///    examined**. Drives the probe set aside as unchanged are not in that
  ///    set, are not in `failedDriveIds` either, and so used to satisfy every
  ///    check and read as clean off the back of a sync that never opened them.
  ///    They now keep whatever was last established about them, which is
  ///    nothing at all unless some sync did open them;
  ///  * a drive that was examined and **failed** loses its entry. Its sync
  ///    threw part-way, from anywhere in the drive's work including after its
  ///    watermark was written, so it is in the same position as the first rule
  ///    and an older report about it is equally stale.
  ///
  /// A report naming skips for a drive it did not list as examined is a
  /// contradiction. It is folded in anyway: the direction that refuses to
  /// publish is the one to take when the inputs disagree.
  void _recordExaminedDrives(
    SyncProgress progress, {
    required bool reachedTheEnd,
  }) {
    final examined = {
      ...progress.examinedDriveIds,
      ...progress.skippedEntityTxIdsByDrive.keys,
    };

    if (!reachedTheEnd) {
      _skipsByExaminedDrive.removeWhere((id, _) => examined.contains(id));
      return;
    }

    _lastSyncCompletedAt = DateTime.now();

    final failed = progress.failedDriveIds.toSet();
    for (final driveId in examined) {
      if (failed.contains(driveId)) {
        _skipsByExaminedDrive.remove(driveId);
        continue;
      }
      _skipsByExaminedDrive[driveId] = List.unmodifiable(
        progress.skippedEntityTxIdsByDrive[driveId] ?? const <String>[],
      );
    }
  }

  /// What the sync that just finished found, read straight off the progress it
  /// already reported. Nothing here is recounted: the repository owns these
  /// numbers, this only carries them out to the two surfaces that say so.
  /// Counts the results this cubit has reported, so each one is a state of its
  /// own. See [SyncComplete.sequence] for why a timestamp will not do.
  int _completedSyncCount = 0;

  /// Drives with activity on chain this device has not read yet.
  ///
  /// Kept off [SyncState] on purpose. Every state in that hierarchy describes a
  /// sync that is being run; this describes one that has not been asked for and
  /// may never be. Folding it in would mean every reader of a sync state having
  /// to ignore a field about a sync that is not happening.
  ///
  /// Seeded empty, so a page that subscribes before the probe answers - or when
  /// it never does - renders exactly as it did before this existed.
  final BehaviorSubject<Set<String>> _unreadChanges =
      BehaviorSubject.seeded(const <String>{});

  /// How many sync runs this cubit has accepted.
  ///
  /// The probe is un-awaited and slow enough to be overtaken. A sync can both
  /// start *and finish* while it is in flight, and that sync's completion
  /// retires the very ids the probe is about to report - so the late answer put
  /// them back, and the list offered to sync drives it had just synced.
  ///
  /// Checking [state] again after the await does not catch it, because by then
  /// the sync is over and the state is idle again. Only something that counts
  /// runs can tell "no sync happened" from "a whole sync happened".
  int _syncGeneration = 0;

  /// See [_unreadChanges].
  Stream<Set<String>> get unreadChangesStream => _unreadChanges.stream;

  /// See [_unreadChanges].
  Set<String> get drivesWithUnreadChanges => _unreadChanges.value;

  /// Re-asks the gateway about pending transactions, and nothing else.
  ///
  /// For the reader who has just uploaded and wants to know now rather than
  /// within twenty minutes. It walks no history, so it cannot find anything
  /// new - it can only settle what is already known to be waiting, which is
  /// exactly the question a pending file raises.
  ///
  /// Refused while a sync runs, on the standing one-at-a-time rule: that sync
  /// ends with this very pass, so starting a second one would ask the same
  /// question twice and race its own answer.
  Future<bool> refreshPendingStatuses() async {
    if (isClosed || state is SyncInProgress) {
      return false;
    }

    // This writes rows, and `ArDriveAuth.logout()` empties every table *before*
    // this cubit closes - so without a token an in-flight refresh would spend
    // the next few seconds writing the previous wallet's transaction statuses
    // into a database that has just been cleared. The same hazard the sync
    // itself carries a token for, and the same answer.
    // Cancelled *then* disposed, and in that order for two reasons.
    //
    // `dispose` only closes the stream controller - it does not set
    // `isCancelled` - so a token that was disposed without being cancelled
    // reports false forever and `checkCancellation` never throws. The refresh
    // it belonged to would go on writing statuses underneath the newer one.
    //
    // And the reverse order throws: `cancel` adds to the controller `dispose`
    // has already closed.
    _statusRefreshToken?.cancel();
    _statusRefreshToken?.dispose();
    final token = _statusRefreshToken = SyncCancellationToken();

    try {
      await _syncRepository.refreshTransactionStatuses(
        ownerAddress: _profileCubit.state is ProfileLoggedIn
            ? (_profileCubit.state as ProfileLoggedIn).user.walletAddress
            : null,
        cancellationToken: token,
      );

      // Cancelled out from under us while the gateway was answering: the wallet
      // this was about is gone, so there is nothing to report to anybody.
      if (token.isCancelled) {
        return false;
      }

      return true;
    } on SyncCancelledException {
      return false;
    } catch (e, stackTrace) {
      // The status a file already shows stays showing. Nothing is lost by this
      // failing except the answer the reader asked for early.
      logger.e('Could not refresh pending transaction statuses', e, stackTrace);

      return false;
    } finally {
      if (identical(_statusRefreshToken, token)) {
        _statusRefreshToken?.dispose();
        _statusRefreshToken = null;
      }
    }
  }

  /// Finishes confirming, outside the sync, what the sync's status pass ran
  /// out of time on.
  ///
  /// The sync does not wait for it and the UI is not blocked: the watch below
  /// is the existing timer-driven refresh, which runs one pass at a time, asks
  /// the gateway through the same batched query, defers while a sync runs and
  /// stops on close. Rows update as each batch lands.
  void _finishTimedOutStatusPass() {
    if (_syncProgress.statusPassTimedOut) {
      watchForPendingConfirmations();
    }
  }

  /// Stops a standalone status refresh that is in flight. A sync ends with
  /// its own status pass, so one starting must not run beside a refresh; the
  /// confirmation watch asks again once the sync is over.
  void _stopStatusRefresh() {
    _statusRefreshToken?.cancel();
    _statusRefreshToken?.dispose();
    _statusRefreshToken = null;
  }

  /// The token for the standalone status refresh above.
  ///
  /// Its own, not [_currentSyncToken]: that one is cancelled and replaced by
  /// every sync, and a refresh must not be torn down by a sync starting - nor
  /// survive one that cancelled it.
  SyncCancellationToken? _statusRefreshToken;

  /// Asks the network which already-read drives have moved on, once.
  ///
  /// Deliberately not awaited by anything and deliberately not run while a sync
  /// is: a sync answers this question far better than a probe can, and asking
  /// during one races the answer it is about to produce.
  Future<void> checkForUnreadChanges() async {
    if (isClosed || state is SyncInProgress || PublicationMode.isOn) {
      return;
    }

    // Read before the await, compared after it. See [_syncGeneration].
    final generation = _syncGeneration;

    final Set<String> changed;
    try {
      changed = await _syncRepository.probeDrivesWithChanges();
    } catch (e) {
      // Caught here as well as in the repository, because this is the boundary
      // that matters: nothing awaits this call, so an exception escaping it is
      // an unhandled async error rather than a failed request. The cost of it
      // failing is that a reader is not offered a sync they were never
      // promised.
      logger.w('Could not ask what changed while away: $e');
      return;
    }

    // The subject, not the cubit. [close] shuts this down *before* it awaits
    // its way to `super.close()`, so there is a window where `isClosed` is
    // still false and adding here throws `Cannot add new events after calling
    // close` - out of an un-awaited future, where nothing catches it.
    // A sync ran while this was in flight, so its answer is about a state that
    // no longer exists - and the run it raced has already said what it read.
    if (isClosed || _unreadChanges.isClosed || generation != _syncGeneration) {
      return;
    }

    _unreadChanges.add(changed);

    if (changed.isNotEmpty) {
      logger.i('${changed.length} drives have changes that have not been read');
    }
  }

  /// Forgets the drives a finished run has just read.
  ///
  /// Reading a drive is the one thing that makes its unread changes read, so a
  /// completed run retires exactly the ids it covered and leaves the rest -
  /// syncing three of eight drives must not clear the offer on the other five.
  void _forgetUnreadChangesFor(Iterable<String> driveIds) {
    if (_unreadChanges.isClosed) {
      return;
    }

    final remaining = _unreadChanges.value.difference(driveIds.toSet());

    if (remaining.length != _unreadChanges.value.length) {
      _unreadChanges.add(remaining);
    }
  }

  SyncComplete _syncComplete(SyncTrigger trigger, {required bool deep}) =>
      SyncComplete(
        entitiesSynced: _syncProgress.entitiesSynced,
        skippedEntityCount: _syncProgress.skippedEntityCount,
        isSingleDriveSync: _syncProgress.isSingleDriveSync,
        driveName: _syncProgress.driveName,
        trigger: trigger,
        completedAt: DateTime.now(),
        sequence: ++_completedSyncCount,
        firstReadDriveCount: deep ? 0 : _firstReadDriveCount(),
      );

  /// See [SyncComplete.firstReadDriveCount]. A sync that read some drives from
  /// the start and some from where they left off reports what changed, as any
  /// other sync does.
  ///
  /// Never a deep resync, though it reads every drive from the start too: what
  /// it reads is mostly here already, and the count is of what it wrote, so
  /// "Synced 21 drives (8 items)" undersold it by thousands.
  int _firstReadDriveCount() {
    final read = _syncProgress.syncedDriveIds.length;
    return read > 0 && _syncProgress.firstTimeSyncDriveCount == read ? read : 0;
  }

  SyncCubit({
    required ProfileCubit profileCubit,
    required ActivityCubit activityCubit,
    required PromptToSnapshotBloc promptToSnapshotBloc,
    required TabVisibilitySingleton tabVisibility,
    required ConfigService configService,
    required ActivityTracker activityTracker,
    required SyncRepository syncRepository,
    required UserPreferencesRepository userPreferencesRepository,

    /// Drives locked because their password was changed in another tab
    /// ([ProfileCubit.lockedForChangedKey]) or on another device
    /// ([DriveUnlocker.changedElsewhere]). Each time, a sync shows them as
    /// they now are: read only, with Unlock.
    Stream<List<String>>? lockedForChangedKey,
  })  : _profileCubit = profileCubit,
        _activityCubit = activityCubit,
        _promptToSnapshotBloc = promptToSnapshotBloc,
        _configService = configService,
        _tabVisibility = tabVisibility,
        _syncRepository = syncRepository,
        _userPreferencesRepository = userPreferencesRepository,
        // Initialize with SyncLoadingDrives (not SyncIdle) to prevent race conditions
        // where DriveDetailCubit's waitCurrentSync() returns early before sync starts.
        super(SyncLoadingDrives()) {
    // A publication is exactly its snapshot (docs/PUBLICATIONS.md): nothing
    // ever syncs, and nothing is waiting for a sync to finish.
    if (PublicationMode.isOn) {
      emit(SyncIdle());
      return;
    }

    // A password changed in another tab: its drives are locked here, and a
    // sync shows them as they now are (read only, with Unlock).
    _lockedForChangedKeySub =
        lockedForChangedKey?.listen((_) => _syncAfterKeyChange());

    // Sync the user's drives on start and periodically.
    createSyncStream();
    restartSyncOnFocus();
    // Sync ArConnect
    createArConnectSyncStream();
    restartArConnectSyncOnFocus();
  }

  StreamSubscription<List<String>>? _lockedForChangedKeySub;

  /// Set when [close] begins, before [isClosed] is.
  bool _closing = false;

  /// A sync that began before the drives were locked may have read them with
  /// the old keys, so one more runs after it. One refused (an upload
  /// running, say) is tried again once it can start, as after an unlock.
  Future<void> _syncAfterKeyChange({int attempts = 3}) async {
    await waitCurrentSync();
    for (var attempt = 0; attempt < attempts; attempt++) {
      if (attempt > 0) await waitUntilSyncCanStart();
      // From the start of close(): a sync started while it tears down
      // would have no token left to cancel it.
      if (_closing || isClosed) return;
      if (await startSync(
        trigger: SyncTrigger.background,
        skipTabVisibilityCheck: true,
        askWalletAgain: false,
      )) {
        return;
      }
      if (!lastStartWasRefused) return;
    }
    logger.w('The sync after a password change elsewhere was refused; '
        'the next sync shows the drives as they are.');
  }

  /// Waits for the current sync to finish.
  /// SyncLoadingDrives is treated as non-blocking (metadata-only loading).
  /// Whether a sync has finished, by whatever route it got there.
  ///
  /// The entry guard and the loop in [waitCurrentSync] have to agree on this.
  /// They did not: the guard let through every state but two, while the loop
  /// broke on five - so a wait that BEGAN while the cubit was already sitting
  /// in `SyncCompleteWithErrors`, `SyncFailure` or `SyncCancelled` blocked on
  /// an emission that had already happened and was never coming again.
  /// Whether the sync that was running is over, however it ended.
  ///
  /// Public because waiting for `SyncIdle` is not the same question and was
  /// getting the wrong answer: `SyncCompleteWithErrors` and `SyncFailure` are
  /// rests, not way-points, and neither is a `SyncIdle`. A listener that waited
  /// for one specifically - `SharingFileListener` did - waited forever the
  /// moment a single drive failed.
  ///
  /// [SyncWalletMismatch] is terminal too: nothing follows it.
  static bool syncHasFinished(SyncState state) =>
      state is SyncIdle ||
      state is SyncFailure ||
      state is SyncCancelled ||
      state is SyncCompleteWithErrors ||
      state is SyncWalletMismatch ||
      state is SyncLoadingDrives;

  Future<void> waitCurrentSync() async {
    if (syncHasFinished(state)) return;

    await for (final state in stream) {
      if (syncHasFinished(state)) break;
    }
  }

  /// Whether the drive list itself has been refreshed.
  ///
  /// A different question from [syncHasFinished], and deliberately so.
  /// `SyncLoadingDrives` counts as finished there because a folder open must
  /// not hang behind a metadata refresh - but that is exactly the state a
  /// login sync sits in while `updateUserDrives` is still running, so anything
  /// asking "does this user have drives?" gets its answer from an empty table
  /// nobody has filled in yet. `SyncInProgress` blocks too: a full sync
  /// refreshes the list on its way through, so a wait that returned during one
  /// would be reading the same half-written table.
  static bool _driveListRefreshHasFinished(SyncState state) =>
      state is! SyncLoadingDrives && state is! SyncInProgress;

  /// Waits for the drive list to have actually been looked at.
  ///
  /// For the one caller that needs it: the screen that would otherwise tell a
  /// user with drives that they have none. Everything else still waits on
  /// [waitCurrentSync], which stays non-blocking during a metadata refresh.
  Future<void> waitForDriveListRefresh() async {
    if (_driveListRefreshHasFinished(state)) return;

    await for (final state in stream) {
      if (_driveListRefreshHasFinished(state)) break;
    }
  }

  /// Whether the last thing this cubit did to the drive list failed.
  ///
  /// [SyncFailure] is the only terminal failure state - `onError` emits it and
  /// then `SyncIdle` in the same turn - so it means precisely "the drive-list
  /// refresh could not be done", which is what the explorer needs to know
  /// before it claims the user has no drives.
  ///
  /// Only a failure to read the drive list counts. A sync that read the list
  /// and then stopped on a drive's contents leaves the list as true as it was.
  bool get driveListRefreshFailed {
    final state = this.state;
    return state is SyncFailure && state.kind == SyncFailureKind.driveList;
  }

  void createSyncStream() async {
    logger.d('Creating sync stream to periodically call sync automatically');

    // Note: Initial state is already SyncLoadingDrives (set in constructor)
    // to prevent race conditions with waitCurrentSync()

    // Check if syncAllDrivesOnLogin preference is enabled before initial sync.
    //
    // A local read that throws must not strand the app: the cubit starts in
    // SyncLoadingDrives, and anything waiting on the drive-list refresh waits
    // on leaving that state - so a throw here would pin the explorer on
    // "Loading your drives..." with nothing to end it. Falling back to the
    // shipped default keeps the login moving.
    bool syncAllDrivesOnLogin;
    try {
      syncAllDrivesOnLogin =
          (await _userPreferencesRepository.load()).syncAllDrivesOnLogin;
    } catch (e, stackTrace) {
      logger.e('Could not read preferences on login', e, stackTrace);
      syncAllDrivesOnLogin = false;
    }

    if (syncAllDrivesOnLogin) {
      // Start initial sync immediately without waiting for async operations.
      // Skip tab visibility check for initial sync because the user just logged in
      // (which requires wallet interaction, proving they're active). The wallet popup
      // may cause the browser to consider the tab unfocused momentarily.
      startSync(
        skipTabVisibilityCheck: true,
        trigger: SyncTrigger.background,
      );
    } else {
      logger.d('Skipping full sync: syncAllDrivesOnLogin is disabled');
      // Not awaited, exactly like the startSync above it: the periodic
      // subscription below must be created on the same beat it always was.
      _syncOnlyIfThereIsWork();
    }

    // Cancel any existing subscription before creating a new one
    await _syncSub?.cancel();

    _syncSub = Stream.periodic(
            Duration(seconds: _configService.config.autoSyncIntervalInSeconds))
        // Do not start another sync until the previous sync has completed.
        .map((value) {
      /// Only start sync if autoSync is enabled.
      if (_configService.config.autoSync) {
        // Nobody asked for this one either: it is a timer firing, so it has to
        // stay out of the way exactly like the sync on login.
        return Stream.fromFuture(
          startSync(trigger: SyncTrigger.background),
        );
      }
    }).listen((_) {
      logger.d('Listening to startSync periodic stream');
    });
  }

  /// The login path when the user is not syncing everything on start.
  ///
  /// Two things still have to happen. The drive list is refreshed either way -
  /// [syncMetadataOnly] is `updateUserDrives` and nothing more, so a drive that
  /// was created or renamed elsewhere still appears. Not syncing must not mean
  /// not noticing drives.
  ///
  /// Then, and only then, the one thing still owed: an upload whose
  /// transaction has not been resolved yet. That is answered by
  /// [refreshPendingStatuses] and [watchForPendingConfirmations], which ask
  /// the gateway about those transactions and walk no drive, so this path
  /// never starts a sync. Whether anything is pending is a local read.
  ///
  /// Deliberately NOT "and sync when the database is empty". A first login
  /// with this setting off shows the drive list with no contents, and each
  /// drive opens on the "Drive Not Synced" card with its own Sync button -
  /// which is the honest outcome of turning the setting off, and an
  /// affordance that already exists. Syncing anyway overrode an explicit
  /// choice to protect the user from a state they had asked for.
  ///
  /// When we skip, the user is told nothing, and that is the point. Silence is
  /// the feature being asked for here: an unlock that says "not syncing" has
  /// simply moved the interruption rather than removed it, and it would be a
  /// notice about an absence of work, which is the least useful thing to
  /// report. The state the app is in is the ordinary idle one, and Resync sits
  /// in the top bar for anyone who wants a sync anyway. The case where the
  /// silence would be a lie - work outstanding - is the case that syncs.
  Future<void> _syncOnlyIfThereIsWork() async {
    await syncMetadataOnly();

    if (isClosed) return;

    bool thereIsWork;
    try {
      thereIsWork = await _syncRepository.hasPendingTransactions();
    } catch (e, stackTrace) {
      // A failed local read is not a reason to sync, and not a reason to fail
      // a login: the drive list is already refreshed and Resync still works.
      logger.e('Could not check whether a sync was owed', e, stackTrace);
      return;
    }

    if (isClosed || !thereIsWork) {
      logger.d('Nothing owed: leaving the login sync skipped');

      // Nothing owed is not the same as nothing to say. This is the returning
      // reader's moment: the drive list has just been refreshed from the
      // network, every row is about to render counts and a last-read time from
      // the local database, and none of those numbers knows whether the drives
      // have moved on since. One query answers that, and the answer is only
      // ever offered - see [checkForUnreadChanges].
      unawaited(checkForUnreadChanges());
      return;
    }

    logger.i('Resolving pending transactions on login without a sync');

    // Asks the gateway about the transactions already known to be waiting.
    // It walks no drive, so "only the drive you open is read" stays true, and
    // it covers every pending row the full sync's own status pass did: data,
    // metadata and snapshot transactions, and the drives and folders written
    // locally.
    await refreshPendingStatuses();

    if (isClosed) return;

    // One check is not enough to confirm an upload. A transaction takes
    // several blocks to mine, so the check that runs the moment a login
    // notices something pending will usually find it still pending.
    watchForPendingConfirmations();
  }

  /// How long to leave between checks while an upload is waiting to be mined.
  ///
  /// How long the watch waits before each check, widening as it goes.
  ///
  /// It was a flat twenty minutes because each check ran a whole sync, and
  /// that is not a thing to do every half minute. A check is now a status
  /// refresh: it asks the gateway about exactly the transactions already
  /// known to be waiting, so the early ones can come quickly. A file that had
  /// settled two minutes after it was uploaded used to carry its pending mark
  /// for eighteen more, which was this schedule showing rather than the
  /// network.
  ///
  /// The tail stays at twenty minutes, which is about ten Arweave blocks:
  /// past that, asking more often mostly re-asks a question whose answer
  /// cannot have changed, of a gateway that rate limits.
  static const _pendingConfirmationBackoff = <Duration>[
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 5),
    Duration(minutes: 10),
    Duration(minutes: 20),
  ];

  Timer? _pendingConfirmationWatch;

  /// How far into [_pendingConfirmationBackoff] the watch has gone.
  int _pendingConfirmationStep = 0;

  /// Settles what is waiting to be mined, and then stops.
  ///
  /// The gap this closes: an upload writes its file locally and shows it
  /// immediately, and nothing afterwards ever confirmed it. `autoSync` ships
  /// `false` in all three flavours, so the periodic sync it gates never runs -
  /// the comment in the upload form promising that "background periodic sync
  /// will update lastBlockHeight naturally" describes a timer no shipped
  /// configuration starts. So a file sat unconfirmed until the reader either
  /// pressed sync or logged in again.
  ///
  /// Deliberately not a periodic sync with a pending check bolted on: it is a
  /// pending check. With nothing pending it costs one local database read and
  /// stops, so an app with no outstanding uploads is exactly as quiet as it is
  /// today. That is the whole difference between this and the `autoSync` flag,
  /// which is off precisely because it is unconditional.
  ///
  /// **It asks about transactions, never about drives.** A status refresh
  /// walks no history, so it cannot find anything new, cannot rewrite the rows
  /// under an open folder, and never enters [SyncInProgress]. That is why
  /// confirming an upload no longer locks multi-select or tells the reader
  /// their drive is still being read: it used to run a sync of every drive
  /// they own to answer a question about one transaction.
  void watchForPendingConfirmations() {
    if (isClosed || PublicationMode.isOn) {
      return;
    }

    // Something was just written, so the schedule starts again from the top
    // however far the last round had widened: what is pending now is seconds
    // old. Every caller of this is a write - an upload, a folder, a rename, a
    // licence - never navigation, so this cannot be pushed out indefinitely.
    _pendingConfirmationStep = 0;
    _schedulePendingConfirmation();
  }

  void _schedulePendingConfirmation() {
    _pendingConfirmationWatch?.cancel();

    final step = _pendingConfirmationStep < _pendingConfirmationBackoff.length
        ? _pendingConfirmationStep
        : _pendingConfirmationBackoff.length - 1;

    _pendingConfirmationWatch = Timer(
      _pendingConfirmationBackoff[step],
      _confirmPendingTransactions,
    );
  }

  Future<void> _confirmPendingTransactions() async {
    _pendingConfirmationWatch = null;

    if (isClosed) {
      return;
    }

    bool stillPending;

    try {
      stillPending = await _syncRepository.hasPendingTransactions();
    } catch (e, stackTrace) {
      // A local read that failed is not a reason to keep asking. The next
      // upload, or the next login, starts this again.
      logger.e('Could not check for pending transactions', e, stackTrace);
      return;
    }

    if (isClosed || !stillPending) {
      logger.d('Nothing pending: the confirmation watch stops here');
      _pendingConfirmationStep = 0;
      return;
    }

    // The narrow question: what the gateway now says about the transactions
    // this device already knows are waiting. Nothing about drives, nothing
    // about history.
    //
    // What makes a row green is unchanged and is not this method's to change:
    // a transaction is confirmed at `kRequiredTxConfirmationCount`
    // confirmations and at nothing less, and one the gateway cannot find yet
    // stays pending rather than being called failed. Asking sooner asks the
    // same question sooner; it cannot answer it more loosely.
    // A sync is running: the standing one-at-a-time rule, and that sync
    // answers this question itself. The round was never spent, so the wait
    // does not widen; ask again at the same spacing once it is over.
    if (state is SyncInProgress) {
      _schedulePendingConfirmation();
      return;
    }

    await refreshPendingStatuses();

    if (isClosed) {
      return;
    }

    // Spent, whatever came back. A refresh that failed - a gateway that would
    // not answer, a token cancelled underneath it - widens the wait like any
    // other round. Reading every `false` as "deferred" is how a gateway that
    // is down gets asked every thirty seconds until it is not.
    _pendingConfirmationStep++;

    // Round again. What is pending is what ends this, not a counter.
    _schedulePendingConfirmation();
  }

  void restartSyncOnFocus() {
    _restartOnFocusStreamSubscription =
        _tabVisibility.onTabGetsFocused(_restartSync);
  }

  void _restartSync() {
    if (PublicationMode.isOn) return;
    logger.d(
      'Attempting to create a sync subscription when the window regains focus.'
      ' Is Cubit active? ${!isClosed}',
    );

    if (_lastSync != null) {
      final syncInterval = _configService.config.autoSyncIntervalInSeconds;
      final minutesSinceLastSync =
          DateTime.now().difference(_lastSync!).inSeconds;
      final isTimerDurationReadyToSync = minutesSinceLastSync >= syncInterval;

      if (!isTimerDurationReadyToSync) {
        return;
      }
    }

    /// This delay is for don't abruptly open the modal when the user is back
    ///  to ArDrive browser tab
    Future.delayed(const Duration(seconds: 2)).then((value) {
      /// Only restart sync if autoSync is enabled.
      if (_configService.config.autoSync) createSyncStream();
    });
  }

  void createArConnectSyncStream() {
    _profileCubit.isCurrentProfileArConnect().then((isArConnect) {
      if (isArConnect) {
        _arconnectSyncSub?.cancel();
        _arconnectSyncSub = Stream.periodic(
                const Duration(minutes: kArConnectSyncTimerDuration))
            // Do not start another sync until the previous sync has completed.
            .map((value) {
          /// Only start sync if autoSync is enabled.
          if (_configService.config.autoSync) {
            return Stream.fromFuture(arconnectSync());
          }
        }).listen((_) {});
        arconnectSync();
      }
    });
  }

  Future<void> arconnectSync() async {
    if (PublicationMode.isOn) return;
    final isTabFocused = _tabVisibility.isTabFocused();
    logger.i('[ArConnect SYNC] isTabFocused: $isTabFocused');
    // Quietly: a sync is no reason to bring up Wander's unlock prompt. See
    // [ProfileCubit.logoutIfWalletMismatchInBackground].
    if (isTabFocused &&
        await _profileCubit.logoutIfWalletMismatchInBackground()) {
      _emitIfOpen(SyncWalletMismatch());
      return;
    }
  }

  void restartArConnectSyncOnFocus() async {
    if (await _profileCubit.isCurrentProfileArConnect()) {
      _restartArConnectOnFocusStreamSubscription =
          _tabVisibility.onTabGetsFocused(() {
        Future.delayed(
          const Duration(seconds: 2),
        ).then(
          (value) => createArConnectSyncStream(),
        );
      });
    }
  }

  var ghostFolders = <FolderID, GhostFolder>{};

  /// Fetches only drive metadata without full content sync.
  /// Used when syncAllDrivesOnLogin is disabled to populate the sidebar.
  /// Emits SyncLoadingDrives for UI feedback but doesn't block waitCurrentSync().
  Future<void> syncMetadataOnly() async {
    if (PublicationMode.isOn) return;
    logger.d('Starting metadata-only sync');
    final profile = _profileCubit.state;
    if (profile is ProfileLoggedIn) {
      // Only when nothing bigger is running. A full sync walking every drive
      // outranks a drive-list refresh, and this used to paint over it: the top
      // bar swapped "Syncing... 40%" for "Loading your drives...", every
      // `waitCurrentSync` waiter was released against a half-written database
      // because `SyncLoadingDrives` counts as finished, and `startSync`'s
      // guard - which asks only for `SyncInProgress` - would let a second full
      // sync start on top of the first.
      //
      // The terminal emit has had this rule since the last pass; the entry emit
      // was simply never given it. Both ends now.
      final runningSync = state is SyncInProgress;

      if (!runningSync) {
        _emitIfOpen(SyncLoadingDrives());
      }
      try {
        await _syncRepository.updateUserDrives(
          wallet: profile.user.wallet,
          password: profile.user.password,
          cipherKey: profile.user.cipherKey,
          // Only while this is still the thing running - the same rule
          // [_finishMetadataSync] applies to the terminal state, for the same
          // reason: a full sync started underneath must not be painted over.
          onDriveRead: (read, found) {
            if (!runningSync && state is SyncLoadingDrives) {
              _emitIfOpen(
                SyncLoadingDrives(drivesRead: read, drivesFound: found),
              );
            }
          },
          // The second half of the same wait, and the half that actually takes
          // the time on a wallet with private drives.
          onDriveUnlocked: (unlocked, total) {
            if (!runningSync && state is SyncLoadingDrives) {
              _emitIfOpen(
                SyncLoadingDrives(
                  drivesRead: unlocked,
                  drivesFound: total,
                  phase: SyncLoadingDrivesPhase.unlocking,
                ),
              );
            }
          },
        );
        logger.d('Metadata-only sync completed successfully');
      } catch (e, stackTrace) {
        logger.e('Error fetching drive metadata', e, stackTrace);
        _finishMetadataSync(SyncFailure(
          error: e,
          stackTrace: stackTrace,
          wasDriveListRefresh: true,
        ));
        return;
      }
      _finishMetadataSync(SyncIdle());
      return;
    } else {
      logger.d('Profile not logged in yet, skipping metadata sync');

      // A visitor's explorer starts the sync of the drive they just opened
      // as it builds, and this runs right after from the same start-up path.
      // Emitting idle over that sync told the explorer no sync touched its
      // drive, and "Drive not synced" flashed over files seconds away. A sync
      // that is running ends in its own terminal state, so nothing waiting
      // on `waitCurrentSync()` is left hanging by leaving it alone.
      if (state is SyncInProgress) {
        logger.d('A sync is running; leaving its state as it is');
        return;
      }

      // Still emit SyncIdle so waitCurrentSync() doesn't hang
      _emitIfOpen(SyncIdle());
    }
  }

  /// Ends a metadata-only sync, but only if it is still the thing running.
  ///
  /// This runs under [SyncLoadingDrives], which no "is a sync running" test in
  /// the app recognises - so while it waits on the network the drives page
  /// still offers Sync All Drives, and [startSync]'s own re-entry guard, which
  /// asks only for [SyncInProgress], lets that sync start. Emitting a terminal
  /// state unconditionally then landed it on top of a full sync that was still
  /// walking every drive: the ring went out, every row stopped saying it was
  /// syncing, and everything waiting on [waitCurrentSync] was released against
  /// a half-written database.
  ///
  /// So it only reports if nothing else has taken the state off it.
  void _finishMetadataSync(SyncState state) {
    if (this.state is! SyncLoadingDrives) {
      logger.d('Metadata sync superseded; leaving the state alone');
      return;
    }

    _emitIfOpen(state);
  }

  SyncRefusal? _lastSingleRefusal;

  /// Why the last [startSyncForDrive] was refused, or null when it was not:
  /// it ran (and may have failed or been stopped), or was never called.
  SyncRefusal? get lastSingleSyncRefusal => _lastSingleRefusal;

  bool _lastStartRefused = false;

  /// Whether the last [startSync] was refused before it ran: another sync
  /// was running, the tab had no focus, or an activity was in the way. Not a
  /// sync that ran and was stopped or failed, which also returns false and
  /// must not be started again behind the person's back.
  bool get lastStartWasRefused => _lastStartRefused;

  Future<bool> startSync({
    bool deepSync = false,
    bool skipTabVisibilityCheck = false,
    List<String>? onlyDriveIds,
    SyncTrigger trigger = SyncTrigger.userInitiated,

    /// Whether drives whose wallet prompt was cancelled this session are
    /// asked again. By default only a sync the user started asks; the sync
    /// that follows an unlock passes false, because the user acted on the
    /// drives they unlocked, not on every other one.
    bool? askWalletAgain,

    /// Asks again for these drives only, as syncing one drive does. Retrying
    /// the drives that failed passes them: the user asked for those, not for
    /// every drive whose prompt they cancelled. Given this, the default for
    /// [askWalletAgain] is false.
    Iterable<String>? askWalletAgainFor,
  }) async {
    _lastStartRefused = true;
    if (PublicationMode.isOn) return false;
    logger.i('Starting Sync');

    if (state is SyncInProgress) {
      logger.d('Sync state is SyncInProgress, aborting sync...');
      return false;
    }

    _lastStartRefused = false;
    _syncProgress = SyncProgress.initial();
    _syncGeneration++;

    // A sync the person started may ask them to reconnect Wander again after
    // an earlier Cancel.
    if (trigger == SyncTrigger.userInitiated) ArConnectPrompt.personActed();

    // What this run covers, for every surface that has to tell a drive in the
    // run from one merely sitting beside it. Null means all of them.
    _runDriveIds = (onlyDriveIds != null && onlyDriveIds.isNotEmpty)
        ? onlyDriveIds.toSet()
        : null;

    /// How many drives this run was asked to cover, when it was not all of
    /// them, so its history entry says "3 drives" rather than "All drives".
    final scopedDriveCount = _runDriveIds?.length;

    /// Whether this sync actually ran to the end, for a logged-in profile.
    ///
    /// The catch below reports the error and falls through to the block that
    /// decides what to emit, and a sync that threw before any drive query ran
    /// - `updateUserDrives()` failing, say - records no `failedQueries`. Left
    /// to itself that block reads "no errors, nothing synced" and announces
    /// "Up to date - nothing new" beside the snackbar saying the sync failed.
    /// A sync with no logged-in profile behind it reaches the same place with
    /// the same nothing to report.
    var ranToCompletion = false;

    /// Whether this sync ended in the catch below. See [_recordSyncRun].
    var threw = false;

    /// What it threw. `_syncProgress.errorMessages` only carries per-drive
    /// failures, so a sync that died before it reached any drive has none -
    /// and the history entry a user opens Troubleshooting to read would carry
    /// no reason at all, which is the one entry the feature exists for.
    Object? thrownError;

    // Create a new cancellation token for this sync
    _currentSyncToken?.dispose(); // Clean up any previous token
    _currentSyncToken = SyncCancellationToken();
    _stopStatusRefresh();

    /// Set only where the progress stream ran to its natural end. Everything
    /// after the `catch` below runs for a failed sync as well as a successful
    /// one, so this is what tells the two apart. See [_recordExaminedDrives].
    var reachedTheEnd = false;

    /// Whether the drive list was read, so a failure can say which part of
    /// the sync failed. See [SyncFailure.kind].
    var driveListRead = false;

    try {
      final profile = _profileCubit.state;
      Wallet? wallet;
      String? password;
      SecretKey? cipherKey;

      _initSync = DateTime.now();

      // No *single* drive owns this run - which is a different question from
      // which drives it covers. `_runDriveIds` is set above from the ids the
      // caller asked for and must not be cleared here: doing so made a run
      // over four drives indistinguishable from a run over all of them the
      // instant it started, so every row said "Syncing" and the gate held
      // every drive shut.
      _syncingDriveId = null;

      _emitIfOpen(SyncInProgress(trigger: trigger));
      // Emit initial progress AFTER SyncInProgress so the indicator is
      // already listening to the stream when we emit
      _publishProgress();

      // Only sync in drives owned by the user if they're logged in. A visitor
      // has no drive list to read, so any failure is in the drive itself.
      logger.d('Checking if user is logged in...');
      driveListRead = profile is! ProfileLoggedIn;

      if (profile is ProfileLoggedIn) {
        logger.d('User is logged in');

        wallet = profile.user.wallet;
        password = profile.user.password;
        cipherKey = profile.user.cipherKey;

        logger.d('Checking if user is from arconnect...');
        final isArConnect = await _profileCubit.isCurrentProfileArConnect();
        logger.d('User using arconnect: $isArConnect');

        // For ArConnect users, check tab visibility before any operations
        // that require signing. If tab is not focused, skip sync entirely
        // and let the next periodic sync or manual sync handle it.
        // Skip this check for initial sync after login since wallet interaction
        // may momentarily cause the browser to consider the tab unfocused.
        if (isArConnect &&
            !skipTabVisibilityCheck &&
            !_tabVisibility.isTabFocused()) {
          logger.d('Tab hidden for ArConnect user, skipping sync...');
          _lastStartRefused = true;
          _emitIfOpen(SyncIdle());
          return false;
        }

        if (_activityCubit.state is ActivityInProgress) {
          logger.d('Uninterruptible activity in progress, skipping sync...');
          _lastStartRefused = true;
          _emitIfOpen(SyncIdle());
          return false;
        }

        // Update user drives to discover all drives owned by the user.
        // This must complete before syncAllDrives so drives exist in DB.
        // Emit status message so user sees feedback during this phase
        _syncProgress = _syncProgress.copyWith(
          statusMessage: 'Discovering your drives...',
        );
        _publishProgress();

        // One drive's trouble no longer fails this: a cancelled wallet
        // prompt or an unreadable signature leaves that drive locked or
        // skipped and the rest sync. A sync the user started may ask the
        // wallet again for drives whose prompt was cancelled earlier; a
        // background one never brings a dismissed prompt back.
        await _untilStopped(
            _syncRepository.updateUserDrives(
              wallet: wallet,
              password: password,
              cipherKey: profile.user.cipherKey,
              askWalletAgain: askWalletAgain ??
                  (askWalletAgainFor == null &&
                      trigger == SyncTrigger.userInitiated),
              askWalletAgainFor: askWalletAgainFor,
            ),
            _currentSyncToken);
        driveListRead = true;

        // Clear status message after discovery completes
        _syncProgress = _syncProgress.copyWith(
          statusMessage: null,
        );
        _publishProgress();
      }

      _promptToSnapshotBloc.add(const SyncRunning(isRunning: true));

      await for (var syncProgress in _syncRepository.syncAllDrives(
          wallet: wallet,
          password: password,
          cipherKey: cipherKey,
          syncDeep: deepSync,
          onlyDriveIds: onlyDriveIds,
          cancellationToken: _currentSyncToken,
          txFechedCallback: (driveId, txCount) {
            _promptToSnapshotBloc.add(
              CountSyncedTxs(
                driveId: driveId,
                txsSyncedWithGqlCount: txCount,
                wasDeepSync: deepSync,
              ),
            );
          })) {
        _syncProgress = syncProgress;
        _publishProgress();
      }

      // The stream closed without an error, so the sync's final report - the
      // progress carrying `skippedEntityTxIdsByDrive` - has been seen.
      reachedTheEnd = true;
      ranToCompletion = profile is ProfileLoggedIn;

      // Only refresh balance if drives were actually synced (skip after no-op)
      if (profile is ProfileLoggedIn && _syncProgress.drivesSynced > 0) {
        _profileCubit.refreshBalance();
      }

      logger.i('Transaction statuses updated');
    } catch (err, stackTrace) {
      if (err is SyncCancelledException) {
        logger.i('Sync cancelled by user');
        // Clean up the cancellation token
        _currentSyncToken?.dispose();
        _currentSyncToken = null;

        _emitIfOpen(SyncCancelled(
          drivesCompleted: _syncProgress.drivesSynced,
          totalDrives: _syncProgress.drivesCount,
          cancelledAt: DateTime.now(),
          trigger: trigger,
        ));
        // This branch returns before the record below, so it makes its own.
        // A cancelled sync had opened drives and may have advanced their
        // watermarks past entities it never read - it is a sync that stopped
        // early, and the drives it touched must lose their verdict like any
        // other. Cancellation is a *user's* choice, but the state it leaves
        // behind is not.
        _recordExaminedDrives(_syncProgress, reachedTheEnd: false);
        _noteStoppedDrives(_syncProgress, stopped: true);
        unawaited(_recordSyncRun(
          SyncRunOutcome.cancelled,
          trigger,
          scopedDriveCount: scopedDriveCount,
        ));
        _promptToSnapshotBloc.add(const SyncRunning(isRunning: false));
        return false; // Exit early for cancellation - nothing may be reported
      }
      logger.e('Error syncing drives', err, stackTrace);
      // Noted, not handled: `addError` below is still the whole of what
      // happens to this error. The flag only decides which outcome the history
      // entry carries, so a sync that threw is written down as a sync that
      // failed rather than falling through as one that quietly did nothing.
      threw = true;
      thrownError = err;
      // Said to [onError] before it reports the failure: what failed, and
      // what Try again has to repeat.
      final listRead = driveListRead;
      _describeFailure = (error, stackTrace) => SyncFailure(
            error: error,
            stackTrace: stackTrace,
            kind: listRead ? SyncFailureKind.sync : SyncFailureKind.driveList,
            driveIds: onlyDriveIds,
            deep: deepSync,
          );
      addError(err, stackTrace);
    } finally {
      // Clean up the cancellation token (for non-cancellation cases)
      if (_currentSyncToken != null) {
        _currentSyncToken?.dispose();
        _currentSyncToken = null;
      }

      // Released on every path out. A run over a chosen few that left this set
      // behind would scope the *next* run to the same few - so syncing four
      // drives once would quietly narrow every sync after it.
      _runDriveIds = null;
    }
    _lastSync = DateTime.now();

    logger.i(
      'Syncing drives finished. Drives quantity: ${_syncProgress.drivesCount}.'
      ' The total progress was'
      ' ${(_syncProgress.progress * 100).roundToDouble()}%.'
      ' The sync process took:'
      ' ${_lastSync!.difference(_initSync).inMilliseconds}ms to finish',
    );

    _promptToSnapshotBloc.add(const SyncRunning(isRunning: false));

    unawaited(_updateContext());

    // Which drives this sweep examined comes from the sweep itself, not from
    // what it was asked to do: `driveIdsToRetry` is the request, and even a
    // request for every drive is answered by the activity probe with a
    // subset.
    _recordExaminedDrives(_syncProgress, reachedTheEnd: reachedTheEnd);
    _noteStoppedDrives(_syncProgress, stopped: threw);

    unawaited(_recordDrivesSynced(reachedTheEnd: reachedTheEnd));

    // Check if sync completed with errors (only for non-cancelled syncs)
    if (_syncProgress.hasErrors) {
      logger.w('Sync completed with ${_syncProgress.failedQueries} errors');
      _emitIfOpen(SyncCompleteWithErrors(
        failedDrives: _syncProgress.failedQueries,
        totalDrives: _syncProgress.drivesCount,
        failedDriveIds: _syncProgress.failedDriveIds,
        errorMessages: _syncProgress.errorMessages,
        skippedEntityCount: _syncProgress.skippedEntityCount,
        skippedEntityTxIdsByDrive: _syncProgress.skippedEntityTxIdsByDrive,
        trigger: trigger,
      ));
      unawaited(_recordSyncRun(
        SyncRunOutcome.completedWithErrors,
        trigger,
        scopedDriveCount: scopedDriveCount,
      ));
    } else if (ranToCompletion) {
      _forgetUnreadChangesFor(_syncProgress.syncedDriveIds);
      _emitIfOpen(_syncComplete(trigger, deep: deepSync));
      unawaited(_recordSyncRun(
        SyncRunOutcome.completed,
        trigger,
        scopedDriveCount: scopedDriveCount,
      ));
    } else if (threw) {
      // The failure stands. `onError` has already emitted `SyncFailure`, and
      // this used to drop `SyncIdle` on top of it in the same turn - so the
      // ring stopped, the icon went back to idle, and a sync that failed
      // outright was indistinguishable from one that succeeded. The top bar
      // has a failure branch; it was simply never given a state to render.
      //
      // `driveListRefreshFailed` reads this state too, which is what stops the
      // explorer claiming the user has no drives after a failed refresh.
      unawaited(_recordSyncRun(
        SyncRunOutcome.failed,
        trigger,
        error: thrownError,
        scopedDriveCount: scopedDriveCount,
      ));
    } else {
      // Nothing to report, so nothing is claimed - exactly what this path
      // emitted before results existed.
      _emitIfOpen(SyncIdle());
    }

    if (!threw) _finishTimedOutStatusPass();

    // See the single-drive path below: whether a sync actually ran.
    return !threw;
  }

  /// Syncs a single drive by its ID with optional deep sync.
  /// Similar to startSync but only syncs the specified drive.
  ///
  /// Returns whether a sync actually ran for this drive. False means nothing
  /// was fetched and nothing was written - the request was refused because a
  /// sync was already running, or the tab was hidden, or an uninterruptible
  /// activity was in the way. It is returned rather than left to the caller to
  /// infer from the state, because a caller that infers gets it wrong the same
  /// way every time: it reads the drive afterwards, finds it as empty as it
  /// was, and reports that the sync looked and found nothing - see
  /// `DriveDetailCubit.syncCurrentDrive`.
  Future<bool> startSyncForDrive({
    required String driveId,
    bool deepSync = false,
    SyncTrigger trigger = SyncTrigger.userInitiated,
  }) async {
    _lastSingleRefusal = null;
    if (PublicationMode.isOn) {
      _lastSingleRefusal = SyncRefusal.publicationMode;
      return false;
    }
    logger.i('Starting Sync for drive: $driveId, deepSync: $deepSync');

    // One sync at a time, and no queue behind it. This used to await the
    // running sync and then re-check, so a second request either waited
    // invisibly for minutes or was silently discarded depending on what else
    // had started meanwhile - and from the outside those are indistinguishable.
    //
    // The refusal is here rather than at the call sites because this is the
    // one door all of them go through. It is not the whole answer, though: a
    // refusal nobody can see is the same silence in a different place, so
    // every affordance that reaches this is drawn as unavailable while a sync
    // runs - see `_SyncButtonMenu`, `DriveActionsMenu` and the drive detail
    // menus.
    if (state is SyncInProgress) {
      logger.d('A sync is already running; refusing single drive sync');
      _lastSingleRefusal = SyncRefusal.anotherSync;
      return false;
    }

    // Mark as single drive sync from the start so the UI shows the right title
    _syncProgress = SyncProgress.initial().copyWith(
      isSingleDriveSync: true,
      drivesCount: 1,
    );

    /// See [startSync]: the single-drive path falls through to the same
    /// decision after the same catch, and must make the same non-claim.
    var ranToCompletion = false;

    /// Whether this sync ended in the catch below. See [_recordSyncRun].
    var threw = false;

    /// What it threw. `_syncProgress.errorMessages` only carries per-drive
    /// failures, so a sync that died before it reached any drive has none -
    /// and the history entry a user opens Troubleshooting to read would carry
    /// no reason at all, which is the one entry the feature exists for.
    Object? thrownError;

    // Create a new cancellation token for this sync
    _currentSyncToken?.dispose();
    _currentSyncToken = SyncCancellationToken();
    _stopStatusRefresh();

    /// See [_recordExaminedDrives] - the same reason as in [startSync].
    var reachedTheEnd = false;

    try {
      final profile = _profileCubit.state;
      Wallet? wallet;
      String? password;
      SecretKey? cipherKey;

      _initSync = DateTime.now();
      _syncGeneration++;

      // Which drive this sync is for, so a surface listing drives can say
      // "Syncing..." on that row alone.
      _syncingDriveId = driveId;

      _emitIfOpen(SyncInProgress(trigger: trigger));
      // Emit initial progress AFTER SyncInProgress so the indicator is
      // already listening to the stream when we emit
      _publishProgress();

      if (profile is ProfileLoggedIn) {
        wallet = profile.user.wallet;
        password = profile.user.password;
        cipherKey = profile.user.cipherKey;

        final isArConnect = await _profileCubit.isCurrentProfileArConnect();

        // For ArConnect users, check tab visibility
        if (isArConnect && !_tabVisibility.isTabFocused()) {
          logger.d(
              'Tab hidden for ArConnect user, skipping single drive sync...');
          _emitIfOpen(SyncIdle());
          // Skipped, not run: nothing was fetched, so there is no result for
          // anyone to report.
          _lastSingleRefusal = SyncRefusal.tabHidden;
          return false;
        }

        if (_activityCubit.state is ActivityInProgress) {
          logger.d(
              'Uninterruptible activity in progress, skipping single drive sync...');
          _emitIfOpen(SyncIdle());
          _lastSingleRefusal = SyncRefusal.activityInProgress;
          return false;
        }

        // Load drive keys so private drives can be decrypted. The user asked
        // for this drive, so its wallet prompt may come back if it was
        // cancelled - this drive's only.
        await _untilStopped(
            _syncRepository.updateUserDrives(
              wallet: wallet,
              password: password,
              cipherKey: cipherKey,
              askWalletAgainFor:
                  trigger == SyncTrigger.userInitiated ? [driveId] : null,
            ),
            _currentSyncToken);
      }

      _promptToSnapshotBloc.add(const SyncRunning(isRunning: true));

      await for (var syncProgress in _syncRepository.syncSingleDrive(
        driveId: driveId,
        wallet: wallet,
        password: password,
        cipherKey: cipherKey,
        syncDeep: deepSync,
        cancellationToken: _currentSyncToken,
        txFechedCallback: (driveId, txCount) {
          _promptToSnapshotBloc.add(
            CountSyncedTxs(
              driveId: driveId,
              txsSyncedWithGqlCount: txCount,
              wasDeepSync: deepSync,
            ),
          );
        },
      )) {
        _syncProgress = syncProgress;
        _publishProgress();
      }

      // The stream closed without an error, so the sync's final report has
      // been seen.
      reachedTheEnd = true;
      ranToCompletion = profile is ProfileLoggedIn;

      // Only refresh balance if drives were actually synced
      if (profile is ProfileLoggedIn && _syncProgress.drivesSynced > 0) {
        _profileCubit.refreshBalance();
      }

      logger.i('Single drive sync completed');
    } catch (err, stackTrace) {
      if (err is SyncCancelledException) {
        logger.i('Single drive sync cancelled by user');
        _currentSyncToken?.dispose();
        _currentSyncToken = null;

        _emitIfOpen(SyncCancelled(
          drivesCompleted: _syncProgress.drivesSynced,
          totalDrives: _syncProgress.drivesCount,
          cancelledAt: DateTime.now(),
          trigger: trigger,
        ));
        // See the same branch in [startSync] - this one returns early too.
        _recordExaminedDrives(_syncProgress, reachedTheEnd: false);
        _noteStoppedDrives(_syncProgress, stopped: true);
        _promptToSnapshotBloc.add(const SyncRunning(isRunning: false));
        // False, exactly as [startSync] answers the same question. The two
        // used to disagree, and a caller that believed this one emitted a
        // loading state, took `true` for "a sync ran", and then found the
        // state was `SyncCancelled` and returned without emitting anything -
        // leaving the explorer on "Opening Drive X" with a sweeping bar that
        // nothing ever cleared. A cancelled sync started nothing the caller
        // may report, whichever door it came through.
        unawaited(_recordSyncRun(SyncRunOutcome.cancelled, trigger));
        return false;
      }
      logger.e('Error syncing single drive', err, stackTrace);
      // Noted, not handled - see the same line in [startSync].
      threw = true;
      thrownError = err;
      final driveName = _syncProgress.driveName;
      _describeFailure = (error, stackTrace) => SyncFailure(
            error: error,
            stackTrace: stackTrace,
            kind: SyncFailureKind.sync,
            singleDriveId: driveId,
            driveName: driveName,
            deep: deepSync,
          );
      addError(err, stackTrace);
    } finally {
      if (_currentSyncToken != null) {
        _currentSyncToken?.dispose();
        _currentSyncToken = null;
      }

      // Released on every path out, cancellation included: nothing is running
      // for this drive any more.
      _syncingDriveId = null;
      _runDriveIds = null;
    }

    _lastSync = DateTime.now();

    logger.i(
      'Single drive sync finished. Sync took: ${_lastSync!.difference(_initSync).inMilliseconds}ms',
    );

    _promptToSnapshotBloc.add(const SyncRunning(isRunning: false));

    // Not `{driveId}`: a drive that is not in the database is never opened,
    // and the repository's report says so.
    _recordExaminedDrives(_syncProgress, reachedTheEnd: reachedTheEnd);
    _noteStoppedDrives(_syncProgress, stopped: threw);

    unawaited(_recordDrivesSynced(reachedTheEnd: reachedTheEnd));

    // Check if sync completed with errors
    if (_syncProgress.hasErrors) {
      logger.w('Single drive sync completed with errors');
      _emitIfOpen(SyncCompleteWithErrors(
        failedDrives: _syncProgress.failedQueries,
        totalDrives: _syncProgress.drivesCount,
        failedDriveIds: _syncProgress.failedDriveIds,
        errorMessages: _syncProgress.errorMessages,
        skippedEntityCount: _syncProgress.skippedEntityCount,
        skippedEntityTxIdsByDrive: _syncProgress.skippedEntityTxIdsByDrive,
        trigger: trigger,
      ));
      unawaited(_recordSyncRun(SyncRunOutcome.completedWithErrors, trigger));
    } else if (ranToCompletion) {
      _forgetUnreadChangesFor(_syncProgress.syncedDriveIds);
      _emitIfOpen(_syncComplete(trigger, deep: deepSync));
      unawaited(_recordSyncRun(SyncRunOutcome.completed, trigger));
    } else if (threw) {
      // The failure stands - see the same branch in [startSync].
      unawaited(_recordSyncRun(
        SyncRunOutcome.failed,
        trigger,
        error: thrownError,
      ));
    } else {
      _emitIfOpen(SyncIdle());
    }

    if (!threw) _finishTimedOutStatusPass();

    // What the contract says: whether a sync actually ran. A sync that threw
    // before fetching anything did not, and returning true for it told
    // `DriveAttachCubit` its drive was synced when nothing had been read.
    return !threw;
  }

  /// Writes down that the drives this sync walked are current as of now.
  ///
  /// Per drive rather than one global timestamp, because "when did we last
  /// look at this drive" is the only question the drives list can answer
  /// honestly: a single-drive sync leaves every other drive exactly as stale
  /// as it was.
  ///
  /// Fire and forget, and never allowed to take a finished sync down with it.
  /// The sync has already succeeded by the time this runs; a preferences write
  /// that fails is worth a log line and nothing more.
  ///
  /// A sync that ran to the end also vouches for the drives the activity probe
  /// found unchanged: they are as current as the ones it walked. Leaving them
  /// out is how a row read a bare "Synced" straight after Sync all drives.
  Future<void> _recordDrivesSynced({bool reachedTheEnd = false}) async {
    final failed = _syncProgress.failedDriveIds.toSet();
    final syncedDriveIds = {
      ..._syncProgress.syncedDriveIds,
      if (reachedTheEnd)
        ..._syncProgress.unchangedDriveIds.where((id) => !failed.contains(id)),
    }.toList();

    if (syncedDriveIds.isEmpty) {
      return;
    }

    // See [_recordSyncRun]: this lands after logout has cleared the store.
    if (isClosed) {
      return;
    }

    try {
      await _userPreferencesRepository.saveDrivesLastSynced(syncedDriveIds);
    } catch (e, stackTrace) {
      logger.e(
        'Could not record when these drives were last synced',
        e,
        stackTrace,
      );
    }
  }

  /// Writes down what this sync did, for the user to read later.
  ///
  /// Everything here is read off the progress the sync already reported and
  /// the start time it was already counting from: nothing is recounted, no
  /// drive is queried, and no network request is made. It is the same
  /// fire-and-forget contract as [_recordDrivesSynced] - a sync that has
  /// already finished must not be taken down by a preferences write that
  /// failed.
  ///
  /// A sync that was refused before it started - a hidden tab, an
  /// uninterruptible upload, a second request while one was already running -
  /// is deliberately not recorded. Nothing was fetched, so there is nothing to
  /// say about it, and a history full of runs that never happened is a history
  /// nobody can read. `syncMetadataOnly` is not recorded either: it refreshes
  /// the drive list and syncs no drive, and it reports its own failure on the
  /// indicator.
  Future<void> _recordSyncRun(
    SyncRunOutcome outcome,
    SyncTrigger trigger, {
    Object? error,
    int? scopedDriveCount,
  }) async {
    // Every caller fires this `unawaited`, and a sync cancelled by [close] only
    // notices its token at the repository's next checkpoint - a network round
    // trip away. Logging out clears this store (`UserPreferencesRepository`
    // .clear, off `onAuthStateChanged(null)`), so without this guard the write
    // reliably lands afterwards: it reads the emptied history and puts one
    // entry back, carrying the previous wallet's drive name, error messages
    // and timings. The next wallet to log in then reads a sync it never ran.
    if (isClosed) {
      return;
    }

    try {
      await _userPreferencesRepository.recordSyncRun(
        SyncRun(
          startedAt: _initSync,
          took: DateTime.now().difference(_initSync),
          trigger: trigger,
          // Named only when this sync was for one drive. The all-drives case
          // has no drive to name, and the trigger already says what it was.
          driveName:
              _syncProgress.isSingleDriveSync ? _syncProgress.driveName : null,
          scopedDriveCount:
              _syncProgress.isSingleDriveSync ? null : scopedDriveCount,
          outcome: outcome,
          itemsFound: _syncProgress.entitiesSynced,
          skippedEntityCount: _syncProgress.skippedEntityCount,
          failedDrives: _syncProgress.failedQueries,
          totalDrives: _syncProgress.drivesCount,
          // A sync that threw before reaching a drive has no per-drive
          // messages, so its own error is what there is to report, when it
          // says something: in a release build many read only "minified:Xy".
          errorMessages: _syncProgress.errorMessages.isNotEmpty
              ? _syncProgress.errorMessages
              : error != null && !isOpaqueErrorText(error.toString())
                  ? {'': withoutOpaqueParts(error.toString())}
                  : const <String, String>{},
        ),
      );
    } catch (e, stackTrace) {
      logger.e('Could not record what this sync did', e, stackTrace);
    }
  }

  Future<void> _updateContext() async {
    try {
      var context = logger.context;

      final numberOfFiles = await _syncRepository.numberOfFilesInWallet();
      final numberOfFolders = await _syncRepository.numberOfFoldersInWallet();

      logger.setContext(
        context.copyWith(
          numberOfDrives: _syncProgress.drivesCount,
          numberOfFiles: numberOfFiles,
          numberOfFolders: numberOfFolders,
        ),
      );
    } catch (e) {
      logger.w('Error setting context after sync');
    }
  }

  int calculateSyncLastBlockHeight(int lastBlockHeight) {
    if (_lastSync != null) {
      return lastBlockHeight;
    } else {
      return max(lastBlockHeight - kBlockHeightLookBack, 0);
    }
  }

  /// Cancel the current sync operation
  void cancelSync() {
    if (state is SyncInProgress && _currentSyncToken != null) {
      logger.i('Requesting sync cancellation');
      _currentSyncToken!.cancel();
      // Said at once, not when the next report happens to arrive.
      _publishProgress();
    }
  }

  /// Clear the cancelled state and return to rest.
  ///
  /// To [SyncStopped], which is a [SyncIdle] to everything waiting on one, so
  /// the top bar can go on saying the sync was stopped until the next one.
  void clearCancelledState() {
    final state = this.state;
    if (state is SyncCancelled) {
      emit(SyncStopped(
        drivesCompleted: state.drivesCompleted,
        totalDrives: state.totalDrives,
        stoppedAt: state.cancelledAt,
      ));
    }
  }

  List<String> get _drivesWithSkippedItems => [
        for (final entry in _skipsByExaminedDrive.entries)
          if (entry.value.isNotEmpty) entry.key,
      ];

  /// How many drives [retrySkippedItems] would resync, for the confirmation
  /// that asks first.
  int get drivesWithSkippedItemsCount => _drivesWithSkippedItems.length;

  /// Reads again the items the last sync could not read: a full resync of
  /// the drives they are in, and of no other drive.
  ///
  /// Full, which also reads again what a drive state file or snapshot gave.
  /// An ordinary sync reads them too (their drives' positions stay below
  /// them). Returns false when nothing is waiting to be read again.
  Future<bool> retrySkippedItems() async {
    final driveIds = _drivesWithSkippedItems;
    if (driveIds.isEmpty) return false;
    return startSync(onlyDriveIds: driveIds, deepSync: true);
  }

  /// Runs again what the last failed sync was doing, and only that: the
  /// drive-list refresh, the one drive, the chosen drives, or every drive.
  Future<void> retryFailure() async {
    final state = this.state;
    if (state is! SyncFailure) return;

    if (state.wasDriveListRefresh) {
      await syncMetadataOnly();
      return;
    }

    final singleDriveId = state.singleDriveId;
    if (singleDriveId != null) {
      await startSyncForDrive(driveId: singleDriveId, deepSync: state.deep);
      return;
    }

    final driveIds = state.driveIds;
    if (driveIds != null && driveIds.isNotEmpty) {
      await startSync(
        onlyDriveIds: driveIds,
        deepSync: state.deep,
        askWalletAgainFor: driveIds,
      );
      return;
    }

    await startSync(deepSync: state.deep);
  }

  /// Clear the error state and return to idle
  void clearErrorState() {
    if (state is SyncCompleteWithErrors) {
      emit(SyncIdle());
    }
  }

  /// Retry syncing only the drives that failed in the previous sync.
  Future<void> retryFailedDrives(List<String> driveIds) async {
    if (driveIds.isEmpty) return;

    logger.i('Retrying ${driveIds.length} failed drives');
    // A cancelled wallet prompt comes back for these drives only: the user
    // asked to retry what failed, not to be asked about every other drive.
    await startSync(onlyDriveIds: driveIds, askWalletAgainFor: driveIds);
  }

  /// Sync a chosen few drives, in one run.
  ///
  /// The same operation as retrying failures over a different set - the engine
  /// has always been able to walk an arbitrary subset concurrently, and the
  /// only thing missing was a way to say which. One run, not several: the
  /// standing rule that a second sync is refused rather than queued is
  /// unchanged, and four drives in one run is one run.
  Future<bool> syncDrives(
    List<String> driveIds, {
    bool deep = false,

    /// See [startSync]'s `askWalletAgain`.
    bool? askWalletAgain,

    /// See [startSync].
    bool skipTabVisibilityCheck = false,
  }) async {
    if (driveIds.isEmpty) {
      return false;
    }

    logger.i('Syncing ${driveIds.length} chosen drives, deep: $deep');

    // Deep composes with the subset because the two are independent: deep
    // decides *how* a drive is walked - from block one, ignoring snapshots -
    // and the subset decides *which* drives are walked at all. Neither changes
    // the completion bookkeeping, so everything built on syncedDriveIds holds
    // for a deep run too.
    return startSync(
      onlyDriveIds: driveIds,
      deepSync: deep,
      askWalletAgain: askWalletAgain,
      skipTabVisibilityCheck: skipTabVisibilityCheck,
    );
  }

  /// Waits until nothing that refuses a sync is running: another sync, or
  /// an activity a sync may not interrupt (an upload, say). Returns at once
  /// if neither is. Ends early if this cubit closes.
  Future<void> waitUntilSyncCanStart() async {
    while (!isClosed) {
      if (state is SyncInProgress) {
        await waitCurrentSync();
        continue;
      }
      if (_activityCubit.state is ActivityInProgress) {
        try {
          await _activityCubit.stream
              .firstWhere((activity) => activity is! ActivityInProgress);
        } on StateError {
          // The activity cubit closed: nothing more will end.
          return;
        }
        continue;
      }
      return;
    }
  }

  /// Get the current sync progress
  SyncProgress get syncProgress => _syncProgress;

  @override
  void onError(Object error, StackTrace stackTrace) {
    logger.e('An error occured on SyncCubit', error, stackTrace);

    if (isClosed) {
      logger.d('SyncCubit is closed, aborting onError...');
      return;
    }

    // And it stays there. It used to fall straight back to `SyncIdle` in the
    // same turn, which made `driveListRefreshFailed` - defined as `state is
    // SyncFailure` - false by the time anything read it. A drive list that
    // could not be fetched then looked exactly like a wallet with no drives,
    // and the app offered "Getting Started" and two create-a-drive buttons to
    // someone whose drives simply had not loaded.
    //
    // Every waiter uses [syncHasFinished], which counts this as over.
    //
    // Described by the sync that raised it when it was one, so the top bar
    // can say what failed and Try again can repeat it.
    final describe = _describeFailure;
    _describeFailure = null;
    emit(describe != null
        ? describe(error, stackTrace)
        : SyncFailure(error: error, stackTrace: stackTrace));

    super.onError(error, stackTrace);
  }

  /// Shuts the cubit down, and the sync with it.
  ///
  /// The running sync is cancelled here, not merely abandoned. This cubit is
  /// created per session and closed on logout, and `ArDriveAuth.logout()`
  /// empties every table *before* the close reaches here - so a sync left
  /// running spends the following minutes writing the previous wallet's drives
  /// and revisions back into the database the logout just cleared, where
  /// `DrivesCubit` watches an unfiltered `allDrives()` and shows them to
  /// whoever logs in next.
  ///
  /// It was unreachable until this stack: a running sync used to hold a
  /// full-screen scrim over the app, Log Out included. The scrim is gone by
  /// design - a sync reports on the top bar's indicator without taking the
  /// app - so every control is live mid-sync and this is now an ordinary thing
  /// to do.
  ///
  /// The sync does not stop the instant this returns: the repository notices
  /// the cancellation at its next checkpoint. That is why the emits and the
  /// progress publishes are guarded rather than trusted - see [_emitIfOpen]
  /// and [_publishProgress] - and why the repository clears its own per-sync
  /// state at the *start* of every sync rather than at the end, so a straggler
  /// cannot leave its counts behind for the next session's sync to report.
  @override
  Future<void> close() async {
    logger.i('Closing SyncCubit instance');
    _closing = true;

    // A timer that fires after a logout would sync the previous wallet's
    // drives into a database that has just been emptied.
    _pendingConfirmationWatch?.cancel();
    _pendingConfirmationWatch = null;

    // Same argument as the sync token below: logout empties the tables before
    // this runs, so anything still writing has to be told to stop.
    _stopStatusRefresh();

    // First, so the sync begins unwinding while the subscriptions below are
    // being torn down rather than after.
    _currentSyncToken?.cancel();
    _currentSyncToken?.dispose();
    _currentSyncToken = null;

    // The subject outlives no wallet: its ids name drives that are about to be
    // dropped from the database.
    await _unreadChanges.close();

    await _syncSub?.cancel();
    await _arconnectSyncSub?.cancel();
    await _lockedForChangedKeySub?.cancel();
    await _restartOnFocusStreamSubscription?.cancel();
    await _restartArConnectOnFocusStreamSubscription?.cancel();

    _syncSub = null;
    _arconnectSyncSub = null;
    _restartOnFocusStreamSubscription = null;
    _restartArConnectOnFocusStreamSubscription = null;

    // Closed with the cubit that owns it. It is a broadcast controller with no
    // listeners left once the top bar is gone, and leaving it open leaks it
    // along with everything a straggling sync adds to it.
    await syncProgressController.close();

    await super.close();

    logger.i('SyncCubit closed');
  }
}
