import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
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
/// those files counting on this device. Ignore these isn't offered when the
/// files are a finished password change (DriveUnlocker.mayIgnore): only the
/// new password helps then. Nothing shows for any other drive.
class NeedsAnotherPasswordNotice extends StatefulWidget {
  const NeedsAnotherPasswordNotice({
    super.key,
    required this.driveId,
    required this.driveName,
  });

  final String driveId;
  final String driveName;

  @override
  State<NeedsAnotherPasswordNotice> createState() =>
      _NeedsAnotherPasswordNoticeState();
}

class _NeedsAnotherPasswordNoticeState
    extends State<NeedsAnotherPasswordNotice> {
  /// Asked each time the drive becomes read-only; null while it isn't.
  Future<bool>? _mayIgnore;

  Future<bool> _askMayIgnore() {
    final DriveUnlocker unlocker;
    try {
      unlocker = context.read<DriveUnlocker>();
    } on ProviderNotFoundException {
      return Future.value(true);
    }
    return unlocker.mayIgnore(widget.driveId);
  }

  @override
  void didUpdateWidget(NeedsAnotherPasswordNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.driveId != widget.driveId) _mayIgnore = null;
  }

  @override
  Widget build(BuildContext context) {
    final readOnlyDrives = readOnlyDrivesOf(context);
    if (readOnlyDrives == null) return const SizedBox.shrink();

    return StreamBuilder<Set<String>>(
      stream: readOnlyDrives.driveIds,
      initialData: readOnlyDrives.current,
      builder: (context, snapshot) {
        if (!(snapshot.data?.contains(widget.driveId) ?? false)) {
          _mayIgnore = null;
          return const SizedBox.shrink();
        }
        final strings = appLocalizationsOf(context);
        final mayIgnore = _mayIgnore ??= _askMayIgnore();

        return FutureBuilder<bool>(
          future: mayIgnore,
          builder: (context, offered) {
            // Not offered until known.
            final ignoreOffered = offered.data ?? false;
            return Padding(
              padding: const EdgeInsets.only(bottom: ArDriveSpacing.md),
              child: ArDriveNotice(
                key: const Key('needsAnotherPasswordNotice'),
                type: ArDriveNoticeType.warning,
                message: strings.someFilesNeedAnotherPassword,
                secondaryActionLabel:
                    ignoreOffered ? strings.ignoreThese : null,
                onSecondaryAction: ignoreOffered
                    ? () async {
                        await showIgnoreTheseDialog(
                          context,
                          driveId: widget.driveId,
                        );
                        // Asked again: the change may have been found
                        // finished meanwhile.
                        if (mounted) setState(() => _mayIgnore = null);
                      }
                    : null,
                actionLabel: strings.unlock,
                onAction: () => showUnlockDriveDialog(
                  context,
                  driveId: widget.driveId,
                  driveName: widget.driveName,
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// Confirms Ignore these for [driveId] (DriveDao.ignoreUnreadKeys).
Future<void> showIgnoreTheseDialog(
  BuildContext context, {
  required String driveId,
}) {
  DriveUnlocker? unlocker;
  try {
    unlocker = context.read<DriveUnlocker>();
  } on ProviderNotFoundException {
    unlocker = null;
  }
  return showArDriveDialog(
    context,
    content: IgnoreTheseDialog(
      driveId: driveId,
      driveDao: context.read<DriveDao>(),
      mayIgnore: unlocker?.mayIgnore,
    ),
  );
}

class IgnoreTheseDialog extends StatefulWidget {
  const IgnoreTheseDialog({
    super.key,
    required this.driveId,
    required this.driveDao,
    this.mayIgnore,
  });

  final String driveId;
  final DriveDao driveDao;

  /// Asked again on confirm (DriveUnlocker.mayIgnore): a change finished
  /// since the banner offered Ignore these is not ignored, and the dialog
  /// closes.
  final Future<bool> Function(String driveId, {Set<String>? keyIds})? mayIgnore;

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
      // The key ids checked are the ones ignored: any found since stay.
      final keyIds = await widget.driveDao.unreadKeyIds(widget.driveId);
      final mayIgnore = widget.mayIgnore;
      if (mayIgnore != null &&
          !await mayIgnore(widget.driveId, keyIds: keyIds)) {
        logger.i('Not ignoring ${widget.driveId}: its password change is '
            'finished');
        if (mounted) Navigator.of(context).pop();
        return;
      }
      await widget.driveDao.ignoreUnreadKeys(widget.driveId, only: keyIds);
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
