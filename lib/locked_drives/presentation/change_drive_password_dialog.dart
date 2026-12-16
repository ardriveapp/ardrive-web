import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/authentication/password/breached_password.dart';
import 'package:ardrive/authentication/password/new_password_fields.dart';
import 'package:ardrive/components/password_autofill.dart';
import 'package:ardrive/components/turbo_credits_funding.dart';
import 'package:ardrive/components/upload_review_dialog.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/locked_drives/domain/drive_key_change_follow_up.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/presentation/change_drive_password_cubit.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/turbo/services/payment_service.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Change drive password, from Account and security.
Future<void> showChangeDrivePasswordDialog(
  BuildContext context, {
  BreachedPasswordCheck? breachCheck,
}) {
  final cubit = ChangeDrivePasswordCubit(
    change: context.read<DrivePasswordChange>(),
    driveDao: context.read<DriveDao>(),
    session: context.read<DriveUnlockSession>(),
    auth: context.read<ArDriveAuth>(),
    costReader: MetadataWriteCostReader(
      payments: context.read<PaymentService>(),
      turbo: context.read<TurboUploadService>(),
      arweave: context.read<ArweaveService>(),
    ),
    tabs: DeviceTabs.instance,
    ownsDatabase: () => Database.ownsDatabase,
    onFinishing: context.read<DriveKeyChangeFollowUp>().start,
  );
  return showArDriveDialogWithBuilder<void>(
    context,
    barrierDismissible: false,
    builder: (_) => BlocProvider.value(
      value: cubit,
      child: ChangeDrivePasswordDialog(breachCheck: breachCheck),
    ),
  ).whenComplete(cubit.close);
}

class ChangeDrivePasswordDialog extends StatefulWidget {
  const ChangeDrivePasswordDialog({super.key, this.breachCheck});

  final BreachedPasswordCheck? breachCheck;

  @override
  State<ChangeDrivePasswordDialog> createState() =>
      _ChangeDrivePasswordDialogState();
}

class _ChangeDrivePasswordDialogState extends State<ChangeDrivePasswordDialog> {
  final _current = TextEditingController();
  final _fields = GlobalKey<NewPasswordFieldsState>();
  bool _currentObscured = true;
  bool _valid = false;
  bool _confirming = false;
  bool _saved = false;

  @override
  void dispose() {
    _current.dispose();
    super.dispose();
  }

  bool get _canSubmit => _valid && _saved && _current.text.isNotEmpty;

  Future<void> _submit() async {
    final cubit = context.read<ChangeDrivePasswordCubit>();
    final fields = _fields.currentState;
    if (fields == null || !_canSubmit || _confirming) return;
    if (cubit.state.step != ChangeDrivePasswordStep.editing) return;
    setState(() => _confirming = true);
    final password = await fields.confirmedPassword();
    if (!mounted) return;
    setState(() => _confirming = false);
    if (password == null) return;
    await cubit.submit(currentPassword: _current.text, newPassword: password);
  }

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<ChangeDrivePasswordCubit, ChangeDrivePasswordState>(
      listenWhen: (before, now) =>
          before.step != now.step &&
          now.step == ChangeDrivePasswordStep.finished,
      listener: (context, state) {
        // Offered to the password manager once it is the password, or will
        // be when the drives still finishing do.
        final finishing =
            state.results.values.contains(DrivePasswordOutcome.finishing);
        if (state.allChanged || finishing) PasswordAutofillGroup.save();
      },
      builder: (context, state) {
        final onForm = state.step == ChangeDrivePasswordStep.editing ||
            state.step == ChangeDrivePasswordStep.checking;
        // The form stays mounted, hidden, until the dialog closes: the
        // browser offers to save the new password only after it worked.
        return Stack(
          children: [
            Offstage(
              offstage: !onForm,
              child: ExcludeSemantics(
                excluding: !onForm,
                // Nor can it hold the keyboard while hidden.
                child: ExcludeFocus(
                  excluding: !onForm,
                  child: _form(context, state),
                ),
              ),
            ),
            if (!onForm)
              switch (state.step) {
                ChangeDrivePasswordStep.reviewing => _review(context, state),
                ChangeDrivePasswordStep.changing => _changing(context),
                _ => _finished(context, state),
              },
          ],
        );
      },
    );
  }

  Widget _form(BuildContext context, ChangeDrivePasswordState state) {
    final s = appLocalizationsOf(context);
    final type = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final cubit = context.read<ChangeDrivePasswordCubit>();
    final busy = state.step == ChangeDrivePasswordStep.checking || _confirming;
    final wrongCurrent =
        state.problem == ChangeDrivePasswordProblem.wrongCurrentPassword;
    final notice = switch (state.problem) {
      ChangeDrivePasswordProblem.samePassword => s.changeDrivePasswordSame,
      ChangeDrivePasswordProblem.otherTab => s.changeDrivePasswordOtherTab,
      ChangeDrivePasswordProblem.signInAgain =>
        s.changeDrivePasswordSignInAgain,
      ChangeDrivePasswordProblem.costUnavailable =>
        s.changeDrivePasswordCostUnavailable,
      ChangeDrivePasswordProblem.earlierChange =>
        s.changeDrivePasswordEarlierChange,
      ChangeDrivePasswordProblem.stillFinishing =>
        s.accountDrivePasswordFinishing,
      ChangeDrivePasswordProblem.unavailable => s.unlockNetworkError,
      _ => null,
    };
    String address;
    try {
      address = context.read<ArDriveAuth>().currentUser.walletAddress;
    } catch (_) {
      address = '';
    }

    return ArDriveStandardModalNew(
      key: const Key('changeDrivePasswordDialog'),
      title: s.changeDrivePasswordTitle,
      // Three fields, guidance and a checkbox: a short window scrolls.
      scrollableContent: true,
      content: SizedBox(
        width: kMediumDialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              s.changeDrivePasswordCurrent,
              style: type.paragraphNormal(
                color: colors.textLow,
                fontWeight: ArFontWeight.semiBold,
              ),
            ),
            const SizedBox(height: ArDriveSpacing.xs),
            ArDriveTextFieldNew(
              key: const Key('changeDrivePasswordCurrent'),
              controller: _current,
              obscureText: _currentObscured,
              suffixIcon: PasswordRevealToggle(
                key: const Key('changeDrivePasswordCurrentReveal'),
                obscured: _currentObscured,
                onToggle: () =>
                    setState(() => _currentObscured = !_currentObscured),
              ),
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              autofillHints: const [AutofillHints.password],
              textInputAction: TextInputAction.next,
              isEnabled: !busy,
              errorMessage: wrongCurrent ? s.unlockWrongPassword : null,
              showErrorMessage: wrongCurrent,
              onChanged: (_) {
                cubit.edited();
                setState(() {});
              },
            ),
            const SizedBox(height: ArDriveSpacing.lg),
            NewPasswordFields(
              key: _fields,
              username: address,
              passwordLabel: s.changeDrivePasswordNew,
              autofocus: false,
              enabled: !busy,
              breachCheck: widget.breachCheck,
              onChanged: (valid) => setState(() => _valid = valid),
              // A different new password hasn't been saved yet: the
              // acknowledgement is asked for again.
              onPasswordChanged: () {
                setState(() => _saved = false);
                cubit.edited();
              },
              onSubmitted: _submit,
            ),
            if (notice != null) ...[
              const SizedBox(height: ArDriveSpacing.md),
              ArDriveNotice(
                key: const Key('changeDrivePasswordProblem'),
                type: ArDriveNoticeType.error,
                message: notice,
              ),
            ],
            const SizedBox(height: ArDriveSpacing.lg),
            Text(
              s.changeDrivePasswordNote,
              style: type.paragraphNormal(color: colors.textMid),
            ),
            if (context.read<ChangeDrivePasswordCubit>().changesSignInPassword)
              Padding(
                padding: const EdgeInsets.only(top: ArDriveSpacing.sm),
                child: Text(
                  s.changeDrivePasswordAlsoSignIn,
                  style: type.paragraphNormal(color: colors.textMid),
                ),
              ),
            const SizedBox(height: ArDriveSpacing.lg),
            // Nothing recovers a forgotten new password: every file needs it.
            ArDriveCheckBox(
              key: const Key('changeDrivePasswordSaved'),
              checked: _saved,
              isDisabled: busy,
              title: keepLastWordsTogether(s.drivePasswordSavedConfirm),
              semanticLabel: s.drivePasswordSavedConfirm,
              onChange: (value) => setState(() => _saved = value),
            ),
          ],
        ),
      ),
      actions: [
        ModalAction.dismiss(
          action: () => Navigator.of(context).pop(),
          title: s.cancelEmphasized,
          // Not while the passwords are checked: it may already be changing.
          isEnable: !busy,
        ),
        ModalAction(
          action: _submit,
          title: s.changeDrivePasswordAction,
          isEnable: _canSubmit && !busy,
          isLoading: busy,
        ),
      ],
    );
  }

  Widget _review(BuildContext context, ChangeDrivePasswordState state) {
    final s = appLocalizationsOf(context);
    final cubit = context.read<ChangeDrivePasswordCubit>();
    return UploadReviewDialog(
      title: s.changeDrivePasswordTitle,
      destination: s.changeDrivePasswordDrives(
          context.read<ChangeDrivePasswordCubit>().reviewedDriveCount),
      destinationIsPrivate: true,
      files: const [],
      summary: state.refreshingCost ? null : state.cost!.summary,
      primaryLabel: s.changeDrivePasswordAction,
      subject: ReviewCostSubject.change,
      onUpload: (_) => cubit.confirm(),
      onCancel: () => Navigator.of(context).pop(),
      onBack: cubit.back,
      funding: TurboCreditsFunding(context, onRefresh: cubit.refreshCost),
    );
  }

  Widget _changing(BuildContext context) {
    final s = appLocalizationsOf(context);
    final type = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    return ArDriveStandardModalNew(
      key: const Key('changeDrivePasswordChanging'),
      title: s.changeDrivePasswordChanging,
      content: SizedBox(
        width: kMediumDialogWidth,
        child: Row(
          children: [
            ArDriveSpinner(semanticsLabel: s.changeDrivePasswordChanging),
            const SizedBox(width: ArDriveSpacing.md),
            Expanded(
              child: Text(
                s.changeDrivePasswordKeepOpen,
                style: type.paragraphNormal(color: colors.textMid),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _finished(BuildContext context, ChangeDrivePasswordState state) {
    final s = appLocalizationsOf(context);
    final type = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    final cubit = context.read<ChangeDrivePasswordCubit>();

    final unfinished = state.results.values
        .where((o) =>
            o != DrivePasswordOutcome.changed &&
            o != DrivePasswordOutcome.otherPassword)
        .toSet();
    final onlyFinishing = unfinished.isNotEmpty &&
        unfinished.every((o) => o == DrivePasswordOutcome.finishing);

    final title = state.allChanged
        ? s.changeDrivePasswordDone
        : onlyFinishing
            ? s.changeDrivePasswordFinishingTitle
            : s.changeDrivePasswordPartTitle;

    // Only the drives with something to say: the changed ones are the rest.
    final listed = [
      for (final drive in state.drives)
        if (state.results[drive.id] case final outcome?
            when outcome != DrivePasswordOutcome.changed)
          (drive: drive, outcome: outcome),
    ];

    final anyChanged =
        state.results.values.contains(DrivePasswordOutcome.changed);
    // A browser wallet signs only when asked here: what's finishing finishes
    // with Try again, not on its own.
    final finishHere = onlyFinishing && cubit.finishesOnlyHere;
    final lines = <String>[
      if (state.allChanged && state.signInPasswordChanged == true)
        s.changeDrivePasswordSignInWithIt,
      if (state.signInPasswordFailed)
        state.allChanged
            ? s.changeDrivePasswordSignInNotChanged
            : s.changeDrivePasswordSignInFailed,
      if (state.allChanged && listed.isNotEmpty) s.changeDrivePasswordLeftAlone,
      if (onlyFinishing && !finishHere)
        cubit.finishesOnItsOwn
            ? s.changeDrivePasswordFinishingOnItsOwn
            : s.changeDrivePasswordFinishingBody,
      if (finishHere) s.changeDrivePasswordFinishingHere,
      if (!state.allChanged && state.signInPasswordChanged == true)
        s.changeDrivePasswordSignInWithIt,
      if (!state.allChanged && !onlyFinishing && anyChanged)
        s.changeDrivePasswordOthersUseIt,
      if (!state.allChanged &&
          !onlyFinishing &&
          state.signInPasswordChanged == false)
        s.changeDrivePasswordSignInStays,
    ];

    return ArDriveStandardModalNew(
      key: const Key('changeDrivePasswordFinished'),
      title: title,
      content: SizedBox(
        width: kMediumDialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final line in lines) ...[
              Text(line, style: type.paragraphNormal(color: colors.textMid)),
              const SizedBox(height: ArDriveSpacing.md),
            ],
            if (listed.isNotEmpty)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 240),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final row in listed)
                      _DriveOutcomeRow(
                        name: row.drive.name ?? s.lockedDriveName,
                        status: switch (row.outcome) {
                          DrivePasswordOutcome.changed =>
                            s.changeDrivePasswordChanged,
                          DrivePasswordOutcome.finishing =>
                            s.changeDrivePasswordFinishing,
                          DrivePasswordOutcome.otherPassword =>
                            s.changeDrivePasswordUsesOther,
                          DrivePasswordOutcome.usedBefore =>
                            s.changeDrivePasswordUsedBefore,
                          DrivePasswordOutcome.notChanged =>
                            s.changeDrivePasswordNotChanged,
                          DrivePasswordOutcome.needsUnlock =>
                            s.changeDrivePasswordNeedsUnlock,
                          DrivePasswordOutcome.changedElsewhere =>
                            s.changeDrivePasswordChangedElsewhere,
                        },
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        // A record that didn't post goes now when asked: nothing is on its
        // way. One posted is only read back, so that waits.
        if (state.canRetry &&
            (!onlyFinishing ||
                finishHere ||
                state.postFailed.any(state.results.containsKey))) ...[
          ModalAction.dismiss(
            action: () => Navigator.of(context).pop(),
            title: s.close,
          ),
          ModalAction(action: cubit.retry, title: s.tryAgain),
        ] else
          ModalAction(
            action: () => Navigator.of(context).pop(),
            title: s.ok,
          ),
      ],
    );
  }
}

class _DriveOutcomeRow extends StatelessWidget {
  const _DriveOutcomeRow({required this.name, required this.status});

  final String name;
  final String status;

  @override
  Widget build(BuildContext context) {
    final type = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: ArDriveSpacing.xs),
      child: Row(
        children: [
          Expanded(
            child: Text(
              name,
              overflow: TextOverflow.ellipsis,
              style: type.paragraphNormal(color: colors.textHigh),
            ),
          ),
          const SizedBox(width: ArDriveSpacing.md),
          Text(status, style: type.paragraphNormal(color: colors.textLow)),
        ],
      ),
    );
  }
}
