import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/components/drive_fingerprint.dart';
import 'package:ardrive/components/password_autofill.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/locked_drives/presentation/unlock_drive_cubit.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive/utils/truncate_string.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Opens the unlock dialog for the locked drive [driveId].
///
/// Everything it needs is read here, from the caller's context, because the
/// dialog is built in the root navigator's overlay, above the page's
/// providers.
Future<void> showUnlockDriveDialog(
  BuildContext context, {
  required String driveId,

  /// The drive's name, when it is open and only some of its files wait for
  /// another password. A locked drive's name is inside what the password
  /// opens.
  String? driveName,

  /// Says from the start that the drive's password was changed: it was open
  /// here until a write found that out.
  bool passwordChanged = false,
}) {
  final user = context.read<ArDriveAuth>().currentUser;
  final syncCubit = context.read<SyncCubit>();
  final messenger = ScaffoldMessenger.maybeOf(context);

  return showArDriveDialog(
    context,
    content: BlocProvider(
      create: (_) => UnlockDriveCubit(
        driveId: driveId,
        unlocker: context.read<DriveUnlocker>(),
        wallet: user.wallet,
        profileKey: user.cipherKey,
        syncDrives: (driveIds) => syncUnlockedDrives(syncCubit, driveIds),
        signInPassword: user.password,
        passwordChanged: passwordChanged,
      ),
      child: UnlockDriveDialog(
        walletAddress: user.walletAddress,
        driveName: driveName,
        onUnlocked: (openedDriveIds) =>
            _sayHowManyOpened(messenger, openedDriveIds.length),
      ),
    ),
  );
}

/// Syncs drives that were just unlocked: they have a row and a key now, and
/// nothing else under them.
///
/// The person just acted, so the tab counts as focused, as for the sync
/// after signing in: Wander's window in front of it takes the focus away.
///
/// A sync is refused while another runs - one at a time, never queued - or
/// while an upload or the like runs. This waits for whichever it was and
/// asks again, a few times, and says in the log if the drives stay unsynced.
/// A sync that ran and was stopped or failed is not started again.
///
/// It never asks the wallet again for other drives whose prompt was
/// cancelled: unlocking one drive is not a request to be prompted for the
/// rest.
Future<void> syncUnlockedDrives(
  SyncCubit syncCubit,
  List<String> driveIds, {
  int attempts = 3,
}) async {
  for (var attempt = 0; attempt < attempts; attempt++) {
    if (attempt > 0) await syncCubit.waitUntilSyncCanStart();
    if (syncCubit.isClosed) return;
    if (await syncCubit.syncDrives(
      driveIds,
      askWalletAgain: false,
      skipTabVisibilityCheck: true,
    )) {
      return;
    }
    // It ran, and was stopped or failed: that is the person's answer, or
    // the sync's own to report. Starting it again would override Stop.
    if (!syncCubit.lastStartWasRefused) return;
  }

  logger.w('${driveIds.length} drive(s) just unlocked were not synced: '
      'every sync was refused. The next sync picks them up.');
}

void _sayHowManyOpened(ScaffoldMessengerState? messenger, int count) {
  // One drive opening is visible in the list itself. More than one opening
  // from one password is the surprise worth a line.
  if (count < 2 || messenger == null || !messenger.mounted) {
    return;
  }

  final context = messenger.context;

  showArDriveToast(
    messenger,
    text: appLocalizationsOf(context).unlockedDrives(count),
    type: ArDriveStatusType.success,
  );
}

/// Asks for a locked drive's password.
///
/// The drive is named by its emoji and its shortened ID, because its name is
/// inside the metadata the password decrypts. "Wrong password" is said only
/// when decryption proves it; anything else that stops the check says the
/// network couldn't be reached; a wallet prompt that is cancelled says
/// nothing at all.
class UnlockDriveDialog extends StatefulWidget {
  const UnlockDriveDialog({
    super.key,
    this.onUnlocked,
    this.walletAddress,
    this.driveName,
  });

  /// Shown in place of "Locked drive" when the drive's name is known.
  final String? driveName;

  /// The account the drive password belongs to, for the browser's password
  /// manager. See [PasswordAutofillGroup].
  final String? walletAddress;

  /// Called once the drive opens, with every drive that opened.
  final void Function(List<String> openedDriveIds)? onUnlocked;

  @override
  State<UnlockDriveDialog> createState() => _UnlockDriveDialogState();
}

class _UnlockDriveDialogState extends State<UnlockDriveDialog> {
  final _password = TextEditingController();
  final _focus = FocusNode(debugLabel: 'unlockDrivePassword');
  bool _tryOthers = true;

  /// "Remember on this device", on by default (3.0 password design, D4).
  bool _remember = true;

  @override
  void dispose() {
    _password.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    if (_password.text.isEmpty) {
      return;
    }

    context.read<UnlockDriveCubit>().submit(
          password: _password.text,
          tryOthers: _tryOthers,
          remember: _remember,
        );
  }

  /// Back to the field, its text selected, so the next attempt is typed
  /// straight over the last.
  void _refocus() {
    _focus.requestFocus();
    _password.selection =
        TextSelection(baseOffset: 0, extentOffset: _password.text.length);
  }

  Widget _withAutofill(Widget field) {
    final address = widget.walletAddress;
    if (address == null) return field;
    return PasswordAutofillGroup(username: address, child: field);
  }

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final cubit = context.read<UnlockDriveCubit>();

    return BlocConsumer<UnlockDriveCubit, UnlockDriveState>(
      // Back to idle because the user typed: nothing to do, and selecting the
      // field would make the next keystroke replace what they typed. Only a
      // status that follows a submit refocuses it.
      listenWhen: (previous, current) =>
          current.status != UnlockDriveStatus.idle ||
          previous.status == UnlockDriveStatus.working,
      listener: (context, state) {
        switch (state.status) {
          case UnlockDriveStatus.unlocked:
            if (widget.walletAddress != null) PasswordAutofillGroup.save();
            widget.onUnlocked?.call(state.openedDriveIds);
            Navigator.of(context).pop();
          case UnlockDriveStatus.wrongPassword:
          case UnlockDriveStatus.passwordChanged:
          case UnlockDriveStatus.networkError:
          case UnlockDriveStatus.walletFailed:
          case UnlockDriveStatus.idle:
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _refocus();
            });
          case UnlockDriveStatus.working:
            break;
        }
      },
      builder: (context, state) {
        final working = state.status == UnlockDriveStatus.working;

        return ArDriveStandardModalNew(
          key: const Key('unlockDriveDialog'),
          title: strings.unlockDriveTitle,
          // Leaves like Cancel, which works while an unlock runs too.
          hasCloseButton: true,
          closeLabel: strings.close,
          content: SizedBox(
            width: kMediumDialogWidth,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DriveFingerprint(driveId: cubit.driveId, size: 40),
                const SizedBox(height: ArDriveSpacing.xs),
                Text.rich(
                  TextSpan(
                    style: typography.paragraphNormal(color: colors.textMid),
                    children: ArDriveIdText.spansIn(
                      '${widget.driveName ?? strings.lockedDriveName} · '
                      '${shortenId(cubit.driveId)}',
                      shortenId(cubit.driveId),
                      idStyle: typography.code(color: colors.textMid),
                    ),
                  ),
                ),
                const SizedBox(height: ArDriveSpacing.lg),
                _withAutofill(ArDriveTextFieldNew(
                  key: const Key('unlockDrivePassword'),
                  controller: _password,
                  focusNode: _focus,
                  label: strings.drivePasswordLabel,
                  // Unlock waits for it, so the label says so.
                  isFieldRequired: true,
                  obscureText: true,
                  showObfuscationToggle: true,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  autofillHints: const [AutofillHints.password],
                  isEnabled: !working,
                  errorMessage: switch (state.status) {
                    UnlockDriveStatus.wrongPassword =>
                      strings.unlockWrongPassword,
                    UnlockDriveStatus.passwordChanged =>
                      strings.unlockPasswordChanged,
                    _ => null,
                  },
                  showErrorMessage:
                      state.status == UnlockDriveStatus.wrongPassword ||
                          state.status == UnlockDriveStatus.passwordChanged,
                  onChanged: (_) {
                    cubit.edited();
                    // The Unlock button follows whether there is anything
                    // to try.
                    setState(() {});
                  },
                  onFieldSubmitted: (_) => _submit(),
                )),
                // A drive from before 3.0 opens with the password the user
                // had then, which a wallet account no longer types to sign in.
                if (cubit.madeBeforeThisRelease) ...[
                  const SizedBox(height: ArDriveSpacing.xs),
                  Text(
                    strings.unlockOldDrivePasswordHint,
                    key: const Key('unlockDriveOldPasswordHint'),
                    style: typography.paragraphSmall(color: colors.textLow),
                  ),
                ],
                if (state.status == UnlockDriveStatus.networkError ||
                    state.status == UnlockDriveStatus.walletFailed) ...[
                  const SizedBox(height: ArDriveSpacing.md),
                  // Read out when it appears: a failed unlock was silent.
                  Semantics(
                    liveRegion: true,
                    child: ArDriveNotice(
                      key: const Key('unlockDriveNetworkError'),
                      type: ArDriveNoticeType.error,
                      message: state.status == UnlockDriveStatus.walletFailed
                          ? strings.unlockWalletFailed
                          : strings.unlockNetworkError,
                    ),
                  ),
                ],
                if (cubit.hasOtherLockedDrives) ...[
                  const SizedBox(height: ArDriveSpacing.md),
                  ArDriveCheckBox(
                    key: const Key('unlockDriveTryOthers'),
                    title: strings.tryOnOtherLockedDrives,
                    checked: _tryOthers,
                    isDisabled: working,
                    onChange: (value) => setState(() => _tryOthers = value),
                  ),
                ],
                SizedBox(
                  height: cubit.hasOtherLockedDrives
                      ? ArDriveSpacing.xs
                      : ArDriveSpacing.md,
                ),
                ArDriveCheckBox(
                  key: const Key('unlockDriveRemember'),
                  title: strings.rememberOnThisDevice,
                  checked: _remember,
                  isDisabled: working,
                  onChange: (value) => setState(() => _remember = value),
                ),
              ],
            ),
          ),
          actions: [
            ModalAction.dismiss(
              action: () => Navigator.of(context).pop(),
              title: strings.cancelEmphasized,
            ),
            ModalAction(
              action: _submit,
              title: strings.unlock,
              isEnable: _password.text.isNotEmpty,
              isLoading: working,
            ),
          ],
        );
      },
    );
  }
}
