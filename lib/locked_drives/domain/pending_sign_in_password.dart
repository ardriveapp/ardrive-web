import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/utils/logger.dart';

/// After password changes continued: crosses off the drives a pending
/// sign-in password waits on that have now finished, and replaces the
/// sign-in password once none is left (see
/// [DriveUnlockSession.pendingSignInPassword]).
///
/// A drive still on its way ([DriveKeyChangeResult.waiting], a post or a
/// read that failed and is tried again) stays on the list. A drive whose
/// change ended any other way, or is no longer saved, drops the pending
/// password: not every drive changed, so the sign-in password stays.
Future<void> settlePendingSignInPassword({
  required DriveUnlockSession session,
  required ArDriveAuth auth,
  required String ownerAddress,
  required Map<String, DriveKeyChangeResult> results,
}) async {
  final pending = session.pendingSignInPassword(ownerAddress);
  if (pending == null) return;

  final left = <String>{};
  for (final driveId in pending.driveIds) {
    switch (results[driveId]) {
      case DriveKeyChangeResult.done:
        break;
      case DriveKeyChangeResult.waiting ||
            DriveKeyChangeResult.notPosted ||
            DriveKeyChangeResult.unavailable:
        left.add(driveId);
      case _:
        logger.w('A drive password change did not finish; the sign-in '
            'password stays');
        session.clearPendingSignInPassword(ownerAddress);
        return;
    }
  }

  if (left.isNotEmpty) {
    session.setPendingSignInPassword(
      ownerAddress,
      password: pending.password,
      driveIds: left,
    );
    return;
  }

  session.clearPendingSignInPassword(ownerAddress);
  try {
    await auth.replaceSignInPassword(pending.password);
  } catch (e) {
    logger.w('Could not change the sign-in password after the drives: '
        '${e.runtimeType}');
  }
}
