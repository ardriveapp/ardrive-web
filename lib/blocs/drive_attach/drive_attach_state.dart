part of 'drive_attach_cubit.dart';

@immutable
abstract class DriveAttachState extends Equatable {
  @override
  List<Object> get props => [];
}

class DriveAttachInitial extends DriveAttachState {}

class DriveAttachPrivate extends DriveAttachState {}

class DriveAttachDriveNotFound extends DriveAttachState {}

class DriveAttachInProgress extends DriveAttachState {}

class DriveAttachSuccess extends DriveAttachState {}

class DriveAttachFailure extends DriveAttachState {}

class DriveAttachInvalidDriveKey extends DriveAttachState {}

/// The key opens the drive as it was before its password changed: the link
/// it came from is an old one.
class DriveAttachKeyFromBeforeChange extends DriveAttachInvalidDriveKey {}

/// Why the drive export file handed to Import was not used.
enum DriveAttachExportProblem {
  /// The key doesn't open it, or the file was changed after it was sealed.
  cannotOpen,

  /// Anything else: not this drive, not this owner's, unreadable, or from a
  /// newer version.
  unusable,
}

/// The drive export file couldn't be imported. The form it came from is as it
/// was, and nothing was attached by this attempt.
class DriveAttachExportRefused extends DriveAttachState {
  DriveAttachExportRefused(this.problem);

  final DriveAttachExportProblem problem;

  @override
  List<Object> get props => [problem];
}
