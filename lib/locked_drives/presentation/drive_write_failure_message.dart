import 'package:ardrive/locked_drives/domain/drive_write_failure.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';

extension DriveWriteFailureMessage on DriveWriteFailure {
  /// What to do about it, under a title that says what failed.
  String message(AppLocalizations strings) => switch (this) {
        DriveWriteFailure.passwordChanged => strings.writePasswordChanged,
        DriveWriteFailure.readOnly => strings.someFilesNeedAnotherPassword,
        DriveWriteFailure.other => strings.actionFailedTryAgain,
      };
}
