import 'package:equatable/equatable.dart';

/// One row of the drives list: everything the page knows about a drive,
/// resolved once so the widget only has to draw.
///
/// Every field is either a fact or explicitly absent. There is no field here
/// whose zero doubles as "we do not know" - that distinction is what
/// [hasBeenWalked] carries, and it is why [fileCount] and [totalSize] are
/// nullable rather than defaulted.
class DriveListItem extends Equatable {
  const DriveListItem({
    required this.id,
    required this.name,
    required this.isPrivate,
    required this.isSharedWithMe,
    required this.isHidden,
    required this.dateCreated,
    required this.hasBeenWalked,
    this.hasUnreadChanges = false,
    required this.fileCount,
    required this.totalSize,
    required this.lastSyncedAt,
    required this.isSyncing,
    required this.lastSyncFailed,
    this.lastSyncStopped = false,
    this.isLocked = false,
  });

  /// A private drive of the user's that this session can't open.
  ///
  /// Its name is encrypted, so [name] is empty and the row says "Private
  /// drive" with the drive's emoji; nothing about its contents is known, so
  /// every figure is withheld. Opening it opens the unlock dialog. See
  /// `LockedDrive`.
  const DriveListItem.locked({
    required this.id,
    required this.dateCreated,
  })  : name = '',
        isPrivate = true,
        isSharedWithMe = false,
        isHidden = false,
        hasBeenWalked = false,
        hasUnreadChanges = false,
        fileCount = null,
        totalSize = null,
        lastSyncedAt = null,
        isSyncing = false,
        lastSyncFailed = false,
        lastSyncStopped = false,
        isLocked = true;

  final String id;
  final String name;

  /// Public or private. Drawn as a marker rather than a column: it is the one
  /// property of a drive that changes what the user may do with it.
  final bool isPrivate;

  /// A drive owned by somebody else and attached by this user.
  ///
  /// Marked in place rather than split into a second list. Two sections put
  /// the smaller group below the fold, and the smaller group here is the one
  /// with the surprising behaviour.
  final bool isSharedWithMe;

  /// Whether the user has hidden this drive.
  ///
  /// The sidebar has always dimmed and filtered these; the list showed them
  /// unmarked beside everything else while its own menu offered "Unhide" on a
  /// row that looked like every other row.
  final bool isHidden;

  final DateTime dateCreated;

  /// Whether this drive's history has actually been read on this device.
  ///
  /// The local tables answer instantly and answer zero for a drive nothing has
  /// looked at, which is indistinguishable from an empty drive. This is the
  /// flag that tells the two apart, and everything derived from row counts is
  /// withheld when it is false.
  final bool hasBeenWalked;

  /// Whether the network has activity for this drive that the device has not
  /// read.
  ///
  /// Only ever true of a drive that *has* been walked: an unread drive is
  /// already described by [hasBeenWalked], and one row cannot usefully say both
  /// "never read" and "changed since it was read".
  ///
  /// False until the probe answers, and false forever if it never does, so this
  /// only ever adds a claim - it never withdraws one the row was already
  /// making.
  final bool hasUnreadChanges;

  /// Files stored locally for this drive, or null when the drive has never
  /// been walked and the number would therefore be a guess dressed as a count.
  ///
  /// Files, not items: a sync counts folders as items too, and one word over
  /// two different numbers on one page is what this name used to be.
  final int? fileCount;

  /// The sum of those files' sizes in bytes, on the same terms as [fileCount].
  /// A pin adds nothing: it points at data that is already stored.
  final int? totalSize;

  /// When this device last finished a sync covering this drive.
  ///
  /// Null has two meanings, separated by [hasBeenWalked]: never synced at all,
  /// or synced by a build that did not yet write this down. The row says
  /// "Not synced on this device" for the first and a bare "Synced" for the
  /// second, because claiming a time we do not have is the failure this whole
  /// series is about.
  final DateTime? lastSyncedAt;

  /// Whether a sync covering this drive is running right now.
  final bool isSyncing;

  /// Whether the most recent sync tried this drive and could not read it.
  ///
  /// Its own fact, because none of the others can stand in for it: a drive
  /// that failed keeps whatever [lastSyncedAt] it had, so without this the row
  /// reporting "1 of 5 drives failed" in the top bar looked exactly like the
  /// four that succeeded - and a drive that failed on a first sync was
  /// indistinguishable from one nobody had opened yet.
  final bool lastSyncFailed;

  /// Whether the last sync that opened this drive stopped before it had read
  /// it to the end: it was cancelled, or ended with an error, part way.
  ///
  /// The drive's figures are then a part of it, stated as if they were the
  /// whole, so the row says the sync stopped until a sync reads it to the end.
  final bool lastSyncStopped;

  final bool isLocked;

  @override
  List<Object?> get props => [
        id,
        name,
        isPrivate,
        isSharedWithMe,
        isHidden,
        dateCreated,
        hasBeenWalked,
        hasUnreadChanges,
        fileCount,
        totalSize,
        lastSyncedAt,
        isSyncing,
        lastSyncFailed,
        lastSyncStopped,
        isLocked,
      ];
}
