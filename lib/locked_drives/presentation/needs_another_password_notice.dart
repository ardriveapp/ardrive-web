import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/locked_drives/presentation/unlock_drive_dialog.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Above a drive's contents while some of its files need a password this
/// device hasn't been given (docs/ArweaveFS.md, "Drive key versions"): the
/// password was changed on two devices at once, or someone posted junk with
/// the wallet. The drive is read-only meanwhile ([ReadOnlyDrives]).
///
/// Unlock asks for the other password; Ignore these, once confirmed, stops
/// those files counting on this device. Nothing shows for any other drive.
class NeedsAnotherPasswordNotice extends StatelessWidget {
  const NeedsAnotherPasswordNotice({
    super.key,
    required this.driveId,
    required this.driveName,
  });

  final String driveId;
  final String driveName;

  @override
  Widget build(BuildContext context) {
    final readOnlyDrives = readOnlyDrivesOf(context);
    if (readOnlyDrives == null) return const SizedBox.shrink();

    return StreamBuilder<Set<String>>(
      stream: readOnlyDrives.driveIds,
      initialData: readOnlyDrives.current,
      builder: (context, snapshot) {
        if (!(snapshot.data?.contains(driveId) ?? false)) {
          return const SizedBox.shrink();
        }
        final strings = appLocalizationsOf(context);

        return Padding(
          padding: const EdgeInsets.only(bottom: ArDriveSpacing.md),
          child: ArDriveNotice(
            key: const Key('needsAnotherPasswordNotice'),
            type: ArDriveNoticeType.warning,
            message: strings.someFilesNeedAnotherPassword,
            secondaryActionLabel: strings.ignoreThese,
            onSecondaryAction: () => showIgnoreTheseDialog(
              context,
              driveId: driveId,
            ),
            actionLabel: strings.unlock,
            onAction: () => showUnlockDriveDialog(
              context,
              driveId: driveId,
              driveName: driveName,
            ),
          ),
        );
      },
    );
  }
}

/// Confirms Ignore these for [driveId] (DriveDao.ignoreUnreadKeys).
Future<void> showIgnoreTheseDialog(
  BuildContext context, {
  required String driveId,
}) =>
    showArDriveDialog(
      context,
      content: IgnoreTheseDialog(
        driveId: driveId,
        driveDao: context.read<DriveDao>(),
      ),
    );

class IgnoreTheseDialog extends StatefulWidget {
  const IgnoreTheseDialog({
    super.key,
    required this.driveId,
    required this.driveDao,
  });

  final String driveId;
  final DriveDao driveDao;

  @override
  State<IgnoreTheseDialog> createState() => _IgnoreTheseDialogState();
}

class _IgnoreTheseDialogState extends State<IgnoreTheseDialog> {
  var _working = false;
  var _failed = false;

  Future<void> _ignore() async {
    setState(() {
      _working = true;
      _failed = false;
    });
    try {
      await widget.driveDao.ignoreUnreadKeys(widget.driveId);
    } catch (e, stack) {
      logger.e(
          'Could not ignore the unread keys of ${widget.driveId}', e, stack);
      if (mounted) {
        setState(() {
          _working = false;
          _failed = true;
        });
      }
      return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);

    return ArDriveStandardModalNew(
      key: const Key('ignoreTheseDialog'),
      title: strings.ignoreTheseFilesTitle,
      description: strings.ignoreTheseFilesBody,
      hasCloseButton: true,
      closeLabel: strings.close,
      content: _failed
          ? ArDriveNotice(
              type: ArDriveNoticeType.error,
              message: strings.ignoreTheseFailed,
            )
          : null,
      actions: [
        ModalAction.close(
          action: () {
            if (!_working) Navigator.of(context).pop();
          },
          title: strings.cancel,
        ),
        ModalAction(
          action: _ignore,
          title: strings.ignore,
          isLoading: _working,
          isEnable: !_working,
        ),
      ],
    );
  }
}
