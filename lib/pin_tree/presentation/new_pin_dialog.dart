/// "New pin": takes a drive, folder or file ID, a transaction ID or a link,
/// and pins it into the folder in view. A file goes on to the file pin form;
/// a drive or folder to [PinTreeDialog].
library;

import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/components/pin_file_dialog.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/user_interaction_wrapper.dart';
import 'package:ardrive/pin_tree/data/pin_target_resolver.dart';
import 'package:ardrive/pin_tree/data/pin_tree_reader.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_target.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/pin_tree/presentation/pin_tree_dialog.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/turbo/services/payment_service.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Opens New pin for the folder in view of the open drive.
Future<void> showNewPinDialog({required BuildContext context}) async {
  final driveDetail = context.read<DriveDetailCubit>();
  // Offered only once the drive is open.
  if (driveDetail.state case final DriveDetailLoadSuccess loaded) {
    final destination = PinDestinationFolder(
      driveId: loaded.currentDrive.id,
      folderId: loaded.folderInView.folder.id,
      name: loaded.folderInView.folder.name,
    );
    return showModalDialog(
      context,
      () => showArDriveDialog(
        context,
        barrierDismissible: false,
        content: NewPinDialog(
          destination: destination,
          onOpen: (folderId) => driveDetail.openFolder(folderId: folderId),
        ),
      ),
    );
  }
}

/// Where a pin goes: a folder of one of the user's drives.
class PinDestinationFolder {
  const PinDestinationFolder({
    required this.driveId,
    required this.folderId,
    required this.name,
  });

  final String driveId;
  final String folderId;
  final String name;
}

/// A [PinTreeCubit] pinning [target] into [destination], built from what the
/// app provides above [context].
PinTreeCubit pinTreeCubitFor(
  BuildContext context, {
  required PinTreeTarget target,
  required PinDestinationFolder destination,
}) {
  final arweave = context.read<ArweaveService>();
  final turbo = context.read<TurboUploadService>();
  final driveDao = context.read<DriveDao>();
  return PinTreeCubit(
    sourceDriveId: target.driveId,
    sourceFolderId: target.folderId,
    destinationDriveId: destination.driveId,
    destinationFolderId: destination.folderId,
    reader: PinTreeReader(
      arweave: arweave,
      configService: context.read<ConfigService>(),
    ),
    writer: PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: driveDao),
    costReader: MetadataWriteCostReader(
      payments: context.read<PaymentService>(),
      turbo: turbo,
      arweave: arweave,
    ),
    driveDao: driveDao,
    profileCubit: context.read<ProfileCubit>(),
  );
}

class NewPinDialog extends StatefulWidget {
  const NewPinDialog({super.key, required this.destination, this.onOpen});

  final PinDestinationFolder destination;
  final void Function(String folderId)? onOpen;

  @override
  State<NewPinDialog> createState() => _NewPinDialogState();
}

class _NewPinDialogState extends State<NewPinDialog> {
  final _controller = TextEditingController();
  PinInput? _input;
  bool _lookingUp = false;

  /// What the last lookup said, shown under the field until the next edit.
  String? _error;

  /// Once resolved: the dialog becomes the next step's.
  PinTarget? _target;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _continue() async {
    final input = _input;
    if (input == null || _lookingUp) return;
    setState(() {
      _lookingUp = true;
      _error = null;
    });
    final target =
        await PinTargetResolver(context.read<ArweaveService>()).resolve(input);
    if (!mounted) return;
    if (_controller.text.trim().isEmpty) {
      setState(() => _lookingUp = false);
      return;
    }
    final l10n = appLocalizationsOf(context);
    setState(() {
      _lookingUp = false;
      switch (target) {
        case PinTargetNotFound():
          _error = l10n.theIdProvidedDoesntExist;
        case PinTargetPrivate():
          _error = l10n.newPinPrivate;
        case PinTargetUnreachable():
          _error = l10n.newPinLookupFailed;
        case PinTreeTarget() || PinFileTarget():
          _target = target;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final destination = widget.destination;
    switch (_target) {
      case PinFileTarget(:final id):
        return pinFileDialogContent(
          context,
          driveId: destination.driveId,
          parentFolderId: destination.folderId,
          initialId: id,
        );
      case final PinTreeTarget target:
        return BlocProvider(
          create: (context) => pinTreeCubitFor(
            context,
            target: target,
            destination: destination,
          ),
          child: PinTreeDialog(
            destinationName: destination.name,
            isFolder: target.folderId != null,
            onOpen: widget.onOpen,
            onBack: () => setState(() => _target = null),
          ),
        );
      default:
        return _entry(context);
    }
  }

  Widget _entry(BuildContext context) {
    final l10n = appLocalizationsOf(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final text = _controller.text.trim();
    // Said once there's something that can't become an ID or a link.
    final notPinnable = _input == null && text.length >= 36;
    final error = _error ?? (notPinnable ? l10n.newPinNotPinnable : null);

    return ArDriveStandardModalNew(
      title: l10n.newPin,
      content: SizedBox(
        width: kMediumDialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ArDriveTextFieldNew(
              controller: _controller,
              isEnabled: !_lookingUp,
              autofocus: true,
              label: l10n.newPinIdLabel,
              textStyle: ArDriveTypographyNew.of(context).code(),
              errorMessage: error,
              showErrorMessage: error != null,
              onChanged: (value) => setState(() {
                _input = PinInput.parse(value);
                _error = null;
              }),
              onFieldSubmitted: (_) => _continue(),
            ),
            if (_lookingUp)
              Padding(
                padding: const EdgeInsets.only(top: ArDriveSpacing.xs),
                child: Row(
                  children: [
                    const ArDriveSpinner(),
                    const SizedBox(width: ArDriveSpacing.xs),
                    Text(
                      l10n.lookingUpThisId,
                      style: ArDriveTypographyNew.of(context)
                          .paragraphNormal(color: colors.textMid),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        ModalAction(
          action: () => Navigator.of(context).pop(),
          title: l10n.cancel,
        ),
        ModalAction(
          action: _continue,
          title: l10n.newPinContinue,
          isEnable: _input != null && !_lookingUp,
          isLoading: _lookingUp,
        ),
      ],
    );
  }
}
