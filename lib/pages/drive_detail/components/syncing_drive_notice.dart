import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Says that selecting several items is off while a sync is running, for as
/// long as it is, and nothing at all the rest of the time.
///
/// The lock itself predates this widget: multi-select is held shut while a sync
/// runs because the actions behind it would act on rows the sync is rewriting
/// underneath them, and that is worth keeping. What changed is that a
/// background sync no longer scrims the app, so the user is browsing for the
/// whole of it - minutes, on a large wallet - and ctrl/cmd-click and ctrl-A
/// were hard no-ops with nothing disabled and nothing said. That reads as the
/// app being broken rather than as the app being busy.
///
/// One quiet line floating over the list, and no dialog: nothing is wrong and nothing
/// is being asked, the app is briefly not offering something it usually does.
/// What is true of the file list while a sync is walking this drive.
///
/// Two facts, and they hold for exactly the same span, so they are said once:
/// the list is still filling, and selecting several items is paused.
///
/// The first used to be unsayable because it was unreachable - a drive being
/// synced could not be opened at all, so there was no partial list to warn
/// about. Now that one can be read as it fills, a reader looking at four files
/// has no way to tell four from four-so-far unless this says so, and a file
/// list that quietly understates itself is the worst thing this surface could
/// do.
class SyncingDriveNotice extends StatefulWidget {
  const SyncingDriveNotice({
    super.key,
    required this.driveId,
    required this.child,
  });

  /// The explorer's content (the table, the gallery or the list), which the
  /// notice floats over without moving.
  final Widget child;

  /// Room a scrolling list keeps below its last row, so that row can always be
  /// scrolled clear of the notice: the notice's tallest reading on a phone
  /// (four lines at 390 px: 128, measured) and its inset of 16, with room over for a longer translation. Kept
  /// whether or not the notice is showing, so the list never jumps when a
  /// sync starts or ends.
  static const double clearance = 168;

  /// The drive on screen, so the notice appears only when the sync running is
  /// one that actually holds this drive's selection shut.
  final String driveId;

  /// Whether a running sync is holding multi-select shut.
  ///
  /// The single source of truth for both halves of this: the flag the data
  /// table is locked with, and whether this notice appears. Deriving them
  /// separately is how the two drift apart and the lock goes quiet again.
  /// Only a sync that could be writing *this* drive holds it shut.
  ///
  /// This used to be `state is SyncInProgress`, so syncing one drive disabled
  /// selection in every other one - including drives that sync was never going
  /// to touch. The rule the explorer already uses to decide whether a drive
  /// can be opened at all is the right rule here too: the reason to hold
  /// selection is that the rows under it are being rewritten, which is only
  /// true of the drive being written.
  ///
  /// An all-drives sync still holds everything, because it really is writing
  /// everything.
  ///
  /// Deliberately *not* [SyncCubit.syncTouchesDrive], though the drive half is
  /// the same test. That one also counts `SyncLoadingDrives`, because a drive
  /// list being rewritten is a reason to wait before opening a drive - but it
  /// rewrites no rows inside an open folder, so it is not a reason to hold a
  /// selection in one.
  static bool locksMultiSelect(
    SyncState state, {
    required String? syncingDriveId,
    required String driveId,
    Set<String>? syncingDriveIds,
  }) {
    if (state is! SyncInProgress) {
      return false;
    }

    // A run over a chosen few also has no single drive id, so a null
    // `syncingDriveId` means "every drive" only when the run has no scope
    // either. Without this, syncing four drives told the other thirteen they
    // were being written - the same mistake the rows made, in the one place
    // that says so in words.
    if (syncingDriveIds != null) {
      return syncingDriveIds.contains(driveId);
    }

    return syncingDriveId == null || syncingDriveId == driveId;
  }

  @override
  State<SyncingDriveNotice> createState() => _SyncingDriveNoticeState();
}

/// Drawn over the explorer, not in its flow.
///
/// It used to sit above the table and grow open, which moved the whole table
/// down by a notice's height when a sync began and back up when it ended: a
/// jump under the pointer, on a re-sync the person asked for. Nothing here
/// takes an action, so it is a status on the surface, like a toast: a pill
/// floating at the bottom of the explorer, taking no room and no clicks.
/// Notices that ask for something (a form's error, a dialog's warning) stay in
/// the flow of what they are about.
///
/// It is a [Stack] around the explorer's own content, not an entry in the
/// app's overlay, so it follows the explorer's real bounds as the details
/// panel opens or the sidebar collapses, and never reaches the bottom bar.
class _SyncingDriveNoticeState extends State<SyncingDriveNotice> {
  /// Wide enough to read on one or two lines, no wider.
  static const double _maxWidth = 560;

  @override
  Widget build(BuildContext context) {
    final sync = context.watch<SyncCubit>();
    final shown = SyncingDriveNotice.locksMultiSelect(
      sync.state,
      syncingDriveId: sync.syncingDriveId,
      syncingDriveIds: sync.syncingDriveIds,
      driveId: widget.driveId,
    );

    // The content keeps one place in the tree whether or not the notice is
    // there, so showing it rebuilds nothing under it.
    return Stack(
      fit: StackFit.passthrough,
      children: [
        // Ordered after the notice: Flutter sorts keyed and unkeyed siblings
        // apart, so the content needs a key of its own for the notice's -1 to
        // put it first.
        Semantics(
          sortKey: const OrdinalSortKey(0),
          container: true,
          child: widget.child,
        ),
        if (shown)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            // Painted on top, but read first: a screen reader should hear that
            // the list is still filling before it reads the list.
            child: Semantics(
              sortKey: const OrdinalSortKey(-1),
              container: true,
              child: IgnorePointer(
                child: Padding(
                  padding: const EdgeInsets.all(ArDriveSpacing.md),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: _maxWidth),
                      child: ArDriveNotice(
                        type: ArDriveNoticeType.info,
                        message: appLocalizationsOf(context)
                            .syncStillReadingThisDrive,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
