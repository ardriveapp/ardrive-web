/// "Pin to my drive", on a public drive or folder of someone else's: the
/// drive picker chooses a folder of one of your drives, then
/// [PinTreeDialog] pins it there.
library;

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/drive_picker/drive_picker_cubit.dart';
import 'package:ardrive/components/drive_picker/drive_picker_dialog.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/user_interaction_wrapper.dart';
import 'package:ardrive/pin_tree/data/pin_target_resolver.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/pin_tree/presentation/new_pin_dialog.dart';
import 'package:ardrive/pin_tree/presentation/pin_tree_dialog.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/upload_entry/domain/upload_destinations.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Whether "Pin to my drive" is offered on [drive]: signed in, someone
/// else's, and public.
bool offersPinToMyDrive(BuildContext context, Drive drive) {
  final profile = context.read<ProfileCubit>().state;
  return profile is ProfileLoggedIn &&
      profile.user.walletAddress != drive.ownerAddress &&
      drive.isPublic;
}

/// Pins [folderId] of [driveId] (the whole drive when null), named [name],
/// into a folder the user picks among the drives they can upload to.
Future<void> showPinToMyDriveDialog(
  BuildContext context, {
  required String driveId,
  String? folderId,
  required String name,
}) async {
  final drivesCubit = context.read<DrivesCubit>();
  final drivesState = drivesCubit.state;
  if (drivesState is! DrivesLoadSuccess) return;
  final strings = appLocalizationsOf(context);
  final syncCubit = context.read<SyncCubit>();
  final driveDetail = context.read<DriveDetailCubit>();
  final target = PinTreeTarget(driveId: driveId, folderId: folderId);

  await showDrivePicker(
    context,
    title: strings.pinTreeChooseFolder(name),
    purpose: DrivePickerPurpose.upload,
    // The drives an upload could go to: yours, writable on this device.
    drives: uploadDestinations(
      ownedDrives: drivesState.userDrives,
      readOnlyDriveIds: readOnlyDrivesOf(context)?.current ?? const {},
    ),
    showsPrivacy: true,
    // A drive this device has not read is synced here, as for an upload.
    sync: (drive) => syncCubit.startSyncForDrive(driveId: drive.id),
    syncRefusal: () => syncCubit.lastSingleSyncRefusal,
    actionLabel: (_) => strings.pinTreePinHere,
    onChoose: (choice) {
      if (!context.mounted) return;
      final destination = PinDestinationFolder(
        driveId: choice.drive.id,
        folderId: choice.folder.id,
        name: choice.folder.parentFolderId == null
            ? choice.drive.name
            : choice.folder.name,
      );
      showModalDialog(
        context,
        () => showArDriveDialog(
          context,
          barrierDismissible: false,
          content: BlocProvider<PinTreeCubit>(
            create: (context) => pinTreeCubitFor(
              context,
              target: target,
              destination: destination,
            ),
            child: PinTreeDialog(
              destinationName: destination.name,
              isFolder: folderId != null,
              // Another drive: the folder is held, then the drive selected,
              // as a link to it is followed.
              onOpen: (folderId) {
                driveDetail.followLink(
                  driveId: destination.driveId,
                  folderId: folderId,
                );
                drivesCubit.selectDrive(destination.driveId);
              },
            ),
          ),
        ),
      );
    },
  );
}
