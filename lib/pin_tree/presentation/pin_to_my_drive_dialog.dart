/// "Pin to my drive", on a public drive or folder of someone else's: pick a
/// folder of one of your drives, then [PinTreeDialog] pins it there.
library;

import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/components/folder_picker_body.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/user_interaction_wrapper.dart';
import 'package:ardrive/pin_tree/data/pin_target_resolver.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/pin_tree/presentation/new_pin_dialog.dart';
import 'package:ardrive/pin_tree/presentation/pin_tree_dialog.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Whether "Pin to my drive" is offered on [drive]: signed in, someone
/// else's, and public. Never on a publication's page.
bool offersPinToMyDrive(BuildContext context, Drive drive) {
  final profile = context.read<ProfileCubit>().state;
  return profile is ProfileLoggedIn &&
      profile.user.walletAddress != drive.ownerAddress &&
      drive.isPublic;
}

/// Opens the picker for pinning [folderId] of [driveId] (the whole drive
/// when null), named [name].
Future<void> showPinToMyDriveDialog(
  BuildContext context, {
  required String driveId,
  String? folderId,
  required String name,
}) {
  final driveDetail = context.read<DriveDetailCubit>();
  return showModalDialog(
    context,
    () => showArDriveDialog(
      context,
      barrierDismissible: false,
      content: PinToMyDriveDialog(
        target: PinTreeTarget(driveId: driveId, folderId: folderId),
        name: name,
        onOpen: (driveId, folderId) =>
            driveDetail.openFolder(otherDriveId: driveId, folderId: folderId),
      ),
    ),
  );
}

class PinToMyDriveDialog extends StatefulWidget {
  const PinToMyDriveDialog({
    super.key,
    required this.target,
    required this.name,
    this.onOpen,
  });

  final PinTreeTarget target;
  final String name;
  final void Function(String driveId, String folderId)? onOpen;

  @override
  State<PinToMyDriveDialog> createState() => _PinToMyDriveDialogState();
}

class _PinToMyDriveDialogState extends State<PinToMyDriveDialog> {
  /// The drive picked, and the folder of it in view; null while the user's
  /// drives are listed.
  Drive? _drive;
  String? _folderId;

  /// Picked: the dialog becomes [PinTreeDialog]'s.
  PinDestinationFolder? _destination;

  late final Future<List<(Drive, FolderEntry)>> _drives = _myDrives();

  /// The user's drives they can write to, each with its root folder, which
  /// the picker shows under the drive's name.
  Future<List<(Drive, FolderEntry)>> _myDrives() async {
    final dao = context.read<DriveDao>();
    final address = switch (context.read<ProfileCubit>().state) {
      ProfileLoggedIn(:final user) => user.walletAddress,
      _ => null,
    };
    if (address == null) return const [];
    final readOnly = readOnlyDrivesOf(context);
    final drives = await dao.allDrives().get();
    final mine = <(Drive, FolderEntry)>[];
    for (final drive in drives) {
      if (drive.ownerAddress != address) continue;
      if (readOnly?.isReadOnly(drive.id) ?? false) continue;
      final root =
          await dao.folderById(folderId: drive.rootFolderId).getSingleOrNull();
      if (root != null) mine.add((drive, root.copyWith(name: drive.name)));
    }
    mine.sort(
        (a, b) => a.$1.name.toLowerCase().compareTo(b.$1.name.toLowerCase()));
    return mine;
  }

  void _close() => Navigator.of(context).pop();

  @override
  Widget build(BuildContext context) {
    final destination = _destination;
    if (destination != null) {
      return BlocProvider<PinTreeCubit>(
        create: (context) => pinTreeCubitFor(
          context,
          target: widget.target,
          destination: destination,
        ),
        child: PinTreeDialog(
          destinationName: destination.name,
          isFolder: widget.target.folderId != null,
          onOpen: widget.onOpen == null
              ? null
              : (folderId) => widget.onOpen!(destination.driveId, folderId),
        ),
      );
    }
    final l10n = appLocalizationsOf(context);
    final drive = _drive;

    return ArDriveStandardModalNew(
      title: l10n.pinTreeChooseFolder(widget.name),
      content: SizedBox(
        width: kMediumDialogWidth,
        child: drive == null ? _driveList() : _folderList(drive),
      ),
      actions: [
        ModalAction(action: _close, title: l10n.cancel),
        ModalAction(
          action: () async {
            final dao = context.read<DriveDao>();
            final folder = await dao
                .folderById(folderId: _folderId ?? drive!.rootFolderId)
                .getSingle();
            if (!mounted) return;
            setState(() => _destination = PinDestinationFolder(
                  driveId: drive!.id,
                  folderId: folder.id,
                  name:
                      folder.parentFolderId == null ? drive.name : folder.name,
                ));
          },
          title: l10n.pinTreePinHere,
          isEnable: drive != null,
        ),
      ],
    );
  }

  Widget _driveList() => FutureBuilder<List<(Drive, FolderEntry)>>(
        future: _drives,
        builder: (context, snapshot) {
          final drives = snapshot.data;
          if (drives == null) {
            return const Center(child: ArDriveSpinner());
          }
          return FolderPickerBody(
            folders: [for (final (_, root) in drives) root],
            fileNames: const [],
            atRoot: true,
            isFolderEnabled: (_) => true,
            onOpenFolder: (rootId) => setState(() {
              _drive = drives.firstWhere((d) => d.$2.id == rootId).$1;
              _folderId = null;
            }),
            onBack: () {},
          );
        },
      );

  Widget _folderList(Drive drive) => StreamBuilder<FolderWithContents>(
        key: ValueKey(_folderId ?? drive.rootFolderId),
        stream: context
            .read<DriveDao>()
            .watchFolderContents(drive.id, folderId: _folderId),
        builder: (context, snapshot) {
          final contents = snapshot.data;
          if (contents == null) {
            return const Center(child: ArDriveSpinner());
          }
          return FolderPickerBody(
            folders: contents.subfolders.where((f) => !f.isHidden).toList(),
            fileNames: [for (final f in contents.files) f.name],
            // Back from a drive's root goes to the list of drives.
            atRoot: false,
            isFolderEnabled: (_) => true,
            onOpenFolder: (id) => setState(() => _folderId = id),
            onBack: () => setState(() {
              final parent = contents.folder.parentFolderId;
              if (parent == null) {
                _drive = null;
              }
              _folderId = parent;
            }),
          );
        },
      );
}
