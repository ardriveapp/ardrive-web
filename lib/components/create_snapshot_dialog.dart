import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/drive_state/presentation/drive_state_creation_modal.dart';
import 'package:ardrive/drive_state/presentation/drive_state_publish_offer.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/config/config_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Whether "Create snapshot" makes a drive state artifact for [drive] rather
/// than the older kind of snapshot.
///
/// Users see one word for both. Wherever publishing an artifact is offered for
/// this drive ([driveStatePublishOffer]: the flag, ownership, write access and
/// a drive with something in it), a snapshot is an artifact. Anywhere else it
/// is the older snapshot, as before.
///
/// Every condition is read from [drive] itself, never from the drive or folder
/// on screen. "Create snapshot" is offered from the list of drives, where no
/// drive is open, and from inside a drive, where the folder in view can be an
/// empty subfolder of a full one. Reading `DriveDetailCubit` answered for the
/// wrong thing in both: the list always got the older snapshot, and so did an
/// empty subfolder.
Future<bool> createsDriveStateSnapshot(BuildContext context, Drive drive) {
  final ConfigService configService;
  final ProfileState profile;
  final DriveDao driveDao;
  try {
    configService = context.read<ConfigService>();
    profile = context.read<ProfileCubit>().state;
    driveDao = context.read<DriveDao>();
  } on ProviderNotFoundException {
    return Future.value(false);
  }

  return drivePublishesStateSnapshot(
    drive: drive,
    publishingEnabled: configService.config.enableDriveStatePublishing,
    walletAddress:
        profile is ProfileLoggedIn ? profile.user.walletAddress : null,
    driveDao: driveDao,
    readOnly: readOnlyDrivesOf(context)?.isReadOnly(drive.id) ?? false,
  );
}

/// [createsDriveStateSnapshot] without a [BuildContext].
///
/// [walletAddress] is the logged-in wallet, or null when nobody is logged in.
Future<bool> drivePublishesStateSnapshot({
  required Drive drive,
  required bool publishingEnabled,
  required String? walletAddress,
  required DriveDao driveDao,

  /// [ReadOnlyDrives]: the owner may not write to it for now.
  bool readOnly = false,
}) async {
  final isDriveOwner =
      walletAddress != null && drive.ownerAddress == walletAddress;
  final mayWrite = isDriveOwner && !readOnly;

  // Nothing the database says can make an offer of these, so it isn't asked.
  if (!publishingEnabled || !mayWrite) {
    return false;
  }

  final hasEntries = await driveDao.driveHasEntries(
    driveId: drive.id,
    rootFolderId: drive.rootFolderId,
  );

  return driveStatePublishOffer(
        publishingEnabled: publishingEnabled,
        isDriveOwner: isDriveOwner,
        // As `DriveDetailCubit` grants write access: to a logged-in wallet
        // that owns the drive, while it isn't read-only.
        hasWritePermissions: mayWrite,
        driveIsEmpty: !hasEntries,
      ) ==
      DriveStatePublishOffer.offered;
}

/// Opens whichever snapshot [drive] gets - see [createsDriveStateSnapshot].
Future<void> promptToCreateSnapshot(
  BuildContext context,
  Drive drive, {
  /// Already looked up, by a caller that closes its own dialog first and so
  /// can't wait on the lookup with that dialog's context.
  bool? createsDriveState,
}) async {
  // Offered nowhere for a read-only drive; refused here too, should a path
  // to it be missed.
  if (readOnlyDrivesOf(context)?.isReadOnly(drive.id) ?? false) {
    return;
  }
  createsDriveState ??= await createsDriveStateSnapshot(context, drive);
  if (!context.mounted ||
      (readOnlyDrivesOf(context)?.isReadOnly(drive.id) ?? false)) {
    return;
  }

  if (createsDriveState) {
    return promptToCreateDriveState(context, drive: drive);
  }

  // No client makes the older JSON snapshot any more (D21): a drive that
  // can't have a drive state snapshot says why. In practice that is a drive
  // with no files yet.
  return showArDriveDialog(
    context,
    content: Builder(builder: (context) {
      final l10n = appLocalizationsOf(context);
      return ArDriveStandardModalNew(
        title: l10n.snapshotNothingYetTitle,
        description: l10n.snapshotNothingYetBody,
        actions: [
          ModalAction.close(
            title: l10n.ok,
            action: () => Navigator.of(context).pop(),
          ),
        ],
      );
    }),
  );
}
