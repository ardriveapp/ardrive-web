part of 'pin_tree_cubit.dart';

/// Why reading the source stopped.
enum PinTreeReadFailure {
  /// No public drive or folder with this ID.
  notFound,

  /// The drive is private: only public sources are pinned (D3).
  private,

  /// Some items couldn't be read, even after reading again (D18).
  incomplete,

  /// Some items were written too recently to read yet: try again later.
  pending,

  /// The gateway couldn't be reached.
  unreachable,
}

sealed class PinTreeState extends Equatable {
  const PinTreeState();
}

/// Reading the source into a database of its own.
final class PinTreeReading extends PinTreeState {
  const PinTreeReading({
    this.itemsRead = 0,
    this.itemsTotal = 0,
    this.attempt = 1,
  });

  /// Items read so far, and about how many there are (0: not known yet).
  final int itemsRead;
  final int itemsTotal;

  /// More than 1 while reading again what couldn't be read the first time.
  final int attempt;

  @override
  List<Object?> get props => [itemsRead, itemsTotal, attempt];
}

/// The source couldn't be read. Nothing was signed or paid for.
final class PinTreeReadFailed extends PinTreeState {
  const PinTreeReadFailed(this.reason, {this.unreadCount = 0});

  final PinTreeReadFailure reason;

  /// For [PinTreeReadFailure.incomplete]: how many items couldn't be read.
  /// For [PinTreeReadFailure.pending]: how many aren't readable yet.
  final int unreadCount;

  @override
  List<Object?> get props => [reason, unreadCount];
}

/// The source is read and its copy priced: waiting for the user to confirm.
final class PinTreeReview extends PinTreeState {
  const PinTreeReview({
    required this.prepared,
    required this.destination,
    required this.cost,
    this.refused = false,
    this.quote = 0,
  });

  final PreparedPinTree prepared;
  final PinTreeDestination destination;

  /// Null while it's read (again).
  final MetadataWriteCost? cost;

  /// Turbo refused the write as unpaid (402): not free, whatever the
  /// allowance says.
  final bool refused;

  /// Which reading of the cost this is: only the latest one's result is
  /// shown.
  final int quote;

  String get folderName => prepared.plan.root.name!;
  int get fileCount => prepared.plan.files.length;

  /// Not counting the new top folder.
  int get folderCount => prepared.plan.folders.length - 1;

  /// The bytes of data the copy points at, none of them uploaded again.
  int get dataSize =>
      prepared.plan.files.fold(0, (sum, f) => sum + (f.size ?? 0));

  /// Above [PinTreeCubit.largeTreeFileCount] files the user confirms the
  /// count (D16).
  bool get isLarge => fileCount > PinTreeCubit.largeTreeFileCount;

  bool get canConfirm => cost?.summary.isCovered ?? false;

  @override
  List<Object?> get props => [prepared, destination, cost, refused, quote];
}

/// Signing the copy's items. Canceling is free until the first bundle is
/// posted.
final class PinTreeSigning extends PinTreeState {
  const PinTreeSigning({
    required this.review,
    required this.signed,
    required this.total,
  });

  final PinTreeReview review;
  final int signed;
  final int total;

  @override
  List<Object?> get props => [review, signed, total];
}

/// Posting the bundles. Not cancelable: a copy is never left part written
/// on purpose (D18).
final class PinTreeUploading extends PinTreeState {
  const PinTreeUploading({
    required this.review,
    required this.posted,
  });

  final PinTreeReview review;

  /// Bundles posted and recorded so far.
  final int posted;

  int get total => review.prepared.bundles.length;

  @override
  List<Object?> get props => [review, posted];
}

/// The copy is in the drive.
final class PinTreeDone extends PinTreeState {
  const PinTreeDone({
    required this.folderId,
    required this.folderName,
    required this.fileCount,
    this.recorded = true,
  });

  final String folderId;
  final String folderName;
  final int fileCount;

  /// False when part of the copy is on the network but this device couldn't
  /// record it: the drive shows it after its next sync, not now.
  final bool recorded;

  @override
  List<Object?> get props => [folderId, folderName, fileCount, recorded];
}

/// Writing stopped. When [posted] is more than 0, part of the copy is in the
/// drive, and [PinTreeCubit.retry] posts the rest with the same signed items.
final class PinTreeWriteFailed extends PinTreeState {
  const PinTreeWriteFailed({
    required this.review,
    required this.posted,
    required this.reason,
    this.paymentRefused = false,
    this.rateLimited = false,
    this.walletChanged = false,
    this.recorded = true,
    this.headers = const {},
  });

  final PinTreeReview review;
  final int posted;
  final DriveWriteFailure reason;

  /// Turbo refused a bundle after the first as unpaid: trying again reads
  /// the cost of the rest first, and goes on only if it's covered.
  final bool paymentRefused;

  /// Turbo asked for fewer requests: try again in a little while.
  final bool rateLimited;

  /// Signed out, or another wallet signed in, after part of the copy was
  /// posted: the rest is never posted under that session.
  final bool walletChanged;

  /// False once a posted bundle was not recorded on this device: carried
  /// to [PinTreeDone] when trying again finishes the copy.
  final bool recorded;

  /// The payment headers the failed post was sent with: from the latest
  /// quote, which a retry uses again.
  final Map<String, String> headers;

  int get total => review.prepared.bundles.length;

  /// A password changed elsewhere or a read-only drive is not fixed by
  /// trying again.
  bool get canRetry => reason == DriveWriteFailure.other && !walletChanged;

  @override
  List<Object?> get props => [
        review,
        posted,
        reason,
        paymentRefused,
        rateLimited,
        walletChanged,
        recorded,
        headers
      ];
}

/// Canceled before anything was posted.
final class PinTreeCanceled extends PinTreeState {
  const PinTreeCanceled();

  @override
  List<Object?> get props => const [];
}
