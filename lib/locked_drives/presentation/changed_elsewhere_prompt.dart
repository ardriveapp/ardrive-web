import 'dart:async';

import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/locked_drives/presentation/unlock_drive_dialog.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Asks for a drive's new password when a write to it was refused because
/// its password was changed on another device
/// ([DriveUnlocker.changedElsewhere]).
///
/// Around the app's pages, so it answers every write there is. One dialog at
/// a time: a write of many items is refused once for each.
class ChangedElsewherePrompt extends StatefulWidget {
  const ChangedElsewherePrompt({super.key, required this.child});

  final Widget child;

  @override
  State<ChangedElsewherePrompt> createState() => _ChangedElsewherePromptState();
}

class _ChangedElsewherePromptState extends State<ChangedElsewherePrompt> {
  StreamSubscription<String>? _subscription;
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    _subscription = context.read<DriveUnlocker>().changedElsewhere.listen(_ask);
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  Future<void> _ask(String driveId) async {
    if (_asking) return;
    _asking = true;
    try {
      final drive = await context
          .read<DriveDao>()
          .driveById(driveId: driveId)
          .getSingleOrNull();
      if (!mounted) return;
      await showUnlockDriveDialog(
        context,
        driveId: driveId,
        driveName: drive?.name,
        passwordChanged: true,
      );
    } catch (e, stackTrace) {
      // The drive is locked all the same, and listed with Unlock.
      logger.e('Could not ask for a drive\'s new password', e, stackTrace);
    } finally {
      _asking = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
