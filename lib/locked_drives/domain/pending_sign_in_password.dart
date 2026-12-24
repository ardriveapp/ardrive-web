import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/utils/logger.dart';

/// After password changes continued (a sync's resume, or Finish): the
/// other tabs hear of the drives that finished, which lock there until the
/// new password is entered, as when a change finishes at once; then
/// [settlePendingSignInPassword].
Future<void> finishResumedKeyChanges({
  required DriveUnlockSession session,
  required ArDriveAuth auth,
  required DeviceTabs tabs,
  required String ownerAddress,
  required Map<String, DriveKeyChangeResult> results,
  required Future<bool> Function(String driveId) isSaved,
}) async {
  tabs.announceKeyChanged([
    for (final e in results.entries)
      if (e.value == DriveKeyChangeResult.done) e.key
  ]);
  await settlePendingSignInPassword(
    session: session,
    auth: auth,
    ownerAddress: ownerAddress,
    results: results,
    isSaved: isSaved,
  );
}

/// After password changes continued: crosses off the drives a pending
/// sign-in password waits on that have now finished, and replaces the
/// sign-in password once none is left (see
/// [DriveUnlockSession.pendingSignInPassword]).
///
/// A drive still on its way ([DriveKeyChangeResult.waiting], a post or a
/// read that failed and is tried again) stays on the list. A drive not in
/// [results] finished if its change is no longer saved ([isSaved]), as when
/// Try again finished it; otherwise it stays. A drive whose change ended any
/// other way drops the pending password: not every drive changed, so the
/// sign-in password stays.
Future<void> settlePendingSignInPassword({
  required DriveUnlockSession session,
  required ArDriveAuth auth,
  required String ownerAddress,
  required Map<String, DriveKeyChangeResult> results,
  required Future<bool> Function(String driveId) isSaved,
}) async {
  final pending = session.pendingSignInPassword(ownerAddress);
  if (pending == null) return;

  final left = <String>{};
  for (final driveId in pending.driveIds) {
    switch (results[driveId]) {
      case null:
        if (await isSaved(driveId)) left.add(driveId);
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

  // Checked in the same step as the call, which reads the signed-in user
  // before it awaits anything: an account that signed in while this
  // waited keeps its own password.
  bool sameAccount;
  try {
    sameAccount = auth.currentUser.walletAddress == ownerAddress;
  } catch (_) {
    sameAccount = false;
  }
  if (!sameAccount) return;
  try {
    await auth.replaceSignInPassword(pending.password);
  } catch (e) {
    // Not tried again: the next sign-in asks for the password the drives
    // have, which still opens them.
    logger.e('Could not change the sign-in password after the drives: '
        '${e.runtimeType}');
  } finally {
    session.clearPendingSignInPassword(ownerAddress);
  }
}
