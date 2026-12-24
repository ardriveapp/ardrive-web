import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/authentication/password/breached_password.dart';
import 'package:ardrive/components/password_autofill.dart';
import 'package:ardrive/components/reactive_select_field.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/locked_drives/presentation/drive_password_choice.dart';
import 'package:ardrive/locked_drives/presentation/set_drive_password_dialog.dart';
import 'package:ardrive/components/turbo_payment_required_dialog.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart';
import 'package:ardrive/l11n/l11n.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/turbo/topup/views/topup_modal.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive/utils/validate_folder_name.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:reactive_forms/reactive_forms.dart';

/// [onCreated] is called with the drive's ID once it is made and the dialog
/// has closed.
Future<void> promptToCreateDrive(
  BuildContext context, {
  DrivePrivacy? privacy,
  void Function(String driveId)? onCreated,
}) {
  String? created;
  return showArDriveDialog(
    context,
    barrierDismissible: false,
    content: BlocProvider(
      create: (_) => DriveCreateCubit(
        privacy: privacy ?? DrivePrivacy.private,
        arweave: context.read<ArweaveService>(),
        turboUploadService: context.read<TurboUploadService>(),
        driveDao: context.read<DriveDao>(),
        profileCubit: context.read<ProfileCubit>(),
        drivesCubit: context.read<DrivesCubit>(),
        driveUnlocker: context.read<DriveUnlocker>(),
        arDriveAuth: context.read<ArDriveAuth>(),
        argon2idDriveKeys:
            context.read<ConfigService>().config.argon2idDriveKeys,
      ),
      child: BlocListener<DriveCreateCubit, DriveCreateState>(
        listener: (_, state) {
          if (state is DriveCreateSuccess) created = state.driveId;
        },
        child: const DriveCreateForm(),
      ),
    ),
  ).then((_) {
    if (created case final driveId?) onCreated?.call(driveId);
  });
}

class DriveCreateForm extends StatefulWidget {
  const DriveCreateForm({super.key, this.breachCheck});

  /// Asks whether a new password is in a known breach. Replaced in tests.
  final BreachedPasswordCheck? breachCheck;

  @override
  State<DriveCreateForm> createState() => _DriveCreateFormState();
}

class _DriveCreateFormState extends State<DriveCreateForm> {
  final _driveNameController = TextEditingController();
  bool _isDriveNameValid = false;

  // The drive password, when the sign-in one isn't proven - see
  // [DriveCreateCubit.needsDrivePassword]. An existing password, checked by
  // opening one of the user's drives, so no confirmation and no rules.
  final _drivePassword = TextEditingController();
  final _drivePasswordFocus = FocusNode(debugLabel: 'drivePassword');
  bool _checking = false;

  // Typing again clears what the last check said.
  bool _rejectionSeen = false;

  // The failure notice was closed, or the form was changed after it.
  bool _failureDismissed = false;

  // "Drive password": keep the sign-in password, or choose a new one, before
  // the account's first private drive. See
  // [DriveCreateCubit.signInPasswordOffer].
  final _passwordChoice = GlobalKey<DrivePasswordChoiceState>();
  bool _passwordChoiceValid = true;

  @override
  void initState() {
    super.initState();
    // Arweave and the profile are asked once, when the dialog opens; the row
    // keeps its space while they are, so the dialog doesn't move when it
    // shows.
    // Whatever the privacy is now: it may be Private by the time they answer.
    context
        .read<DriveCreateCubit>()
        .checkSignInPasswordOffer()
        .whenComplete(() {
      if (mounted) setState(() {});
    });
  }

  Future<void> _create(DriveCreateCubit cubit) async {
    if (_checking) return;
    setState(() {
      _checking = true;
      // The last failure is out of date once a new try starts; a new failure
      // brings the notice back (see the listener), and a try that ends
      // without one (Cancel at a wallet prompt) leaves it gone.
      _failureDismissed = true;
    });
    try {
      await _createChecked(cubit);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _createChecked(DriveCreateCubit cubit) async {
    // Arweave is asked before a drive password is set: the list here may
    // not show drives the user has. If it finds one, the field to enter the
    // drive password appears instead.
    if (cubit.drivePasswordAsk == DrivePasswordAsk.set) {
      await cubit.confirmDrivePasswordAsk();
      if (!mounted) return;
      if (cubit.drivePasswordAsk == DrivePasswordAsk.enter) return;
    }
    switch (cubit.drivePasswordAsk) {
      case null:
        final choice = _passwordChoice.currentState;
        // Even if the offer has just gone: that is said, rather than making
        // the drive with a password they didn't choose.
        if (choice != null && choice.choosesNew) {
          // Checked for breaches first; a breached one says so in its field.
          final newPassword = await choice.confirmedNewPassword();
          if (!mounted) return;
          if (cubit.signInPasswordOffer != SignInPasswordOffer.offered) {
            cubit.refuseNewSignInPassword();
            return;
          }
          if (newPassword == null) return;
          await cubit.submit(_driveNameController.text,
              newSignInPassword: newPassword);
          return;
        }
        await cubit.submit(_driveNameController.text);
        return;
      case DrivePasswordAsk.set:
        // A browser wallet account's first private drive: it sets the drive
        // password every private drive of theirs will use.
        final profile = context.read<ProfileCubit>().state;
        if (profile is! ProfileLoggedIn) return;
        final password = await showSetDrivePasswordDialog(
          context,
          walletAddress: profile.user.walletAddress,
        );
        if (password == null || !mounted) return;
        await cubit.submit(_driveNameController.text,
            newDrivePassword: password);
        return;
      case DrivePasswordAsk.enter:
        break;
    }

    setState(() => _rejectionSeen = false);
    await cubit.submit(_driveNameController.text,
        drivePassword: _drivePassword.text);
  }

  String? _drivePasswordError(BuildContext context, DriveCreateState state) {
    if (state is! DriveCreateDrivePasswordRejected || _rejectionSeen) {
      return null;
    }
    final s = appLocalizationsOf(context);
    return switch (state.reason) {
      DriveUnlockFailure.wrongPassword => s.drivePasswordOpensNoDrives,
      DriveUnlockFailure.walletFailed => s.unlockWalletFailed,
      _ => s.unlockNetworkError,
    };
  }

  @override
  void dispose() {
    _drivePassword.dispose();
    _drivePasswordFocus.dispose();
    super.dispose();
  }

  /// The drive password, with the wallet address as the username, so a
  /// browser offers to save it for this account and fill it next time.
  Widget _withAutofill(BuildContext context, Widget field) {
    final ProfileState profile;
    try {
      profile = context.read<ProfileCubit>().state;
    } on ProviderNotFoundException {
      return field;
    }
    if (profile is! ProfileLoggedIn) return field;
    return PasswordAutofillGroup(
      username: profile.user.walletAddress,
      child: field,
    );
  }

  @override
  Widget build(BuildContext context) =>
      BlocConsumer<DriveCreateCubit, DriveCreateState>(
        listener: (context, state) {
          if (state is DriveCreateDrivePasswordRejected) {
            // Back to the field, its text selected, so the next attempt is
            // typed straight over the last.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              _drivePasswordFocus.requestFocus();
              _drivePassword.selection = TextSelection(
                  baseOffset: 0, extentOffset: _drivePassword.text.length);
            });
          } else if (state is DriveCreateSuccess) {
            // The drive password worked, or the new one was saved: the
            // browser may save it.
            if (_drivePassword.text.isNotEmpty ||
                (_passwordChoice.currentState?.choosesNew ?? false)) {
              PasswordAutofillGroup.save();
            }
            Navigator.pop(context);
          } else if (state is DriveCreateWalletMismatch) {
            Navigator.pop(context);
          } else if (state is DriveCreateFailure) {
            // The new password replaced the sign-in one before the drive
            // failed: it is the account's now, so the browser may save it.
            if (state.signInPasswordChanged) PasswordAutofillGroup.save();
            // A password that changed first is said in the dialog, even when
            // Turbo wanted Credits: closing it would hide that.
            if (state.isPaymentError && !state.signInPasswordChanged) {
              // Turbo wants Credits: the offer to buy them replaces this
              // dialog, the same as every other payment refusal.
              Navigator.pop(context);
              showTurboPaymentRequiredDialog(context);
            } else {
              // Said in the dialog, which stays open to try again.
              setState(() => _failureDismissed = false);
            }
          }
        },
        builder: (context, state) {
          if (state is DriveCreateZeroBalance) {
            // Cancel was the only way out of this, which made the whole
            // path a dead end: no AR, no Credits, no drive, no next step.
            // The same offer every other payment refusal makes - see
            // [showTurboPaymentRequiredDialog].
            return ArDriveStandardModalNew(
              title: appLocalizationsOf(context).createDriveEmphasized,
              description:
                  appLocalizationsOf(context).insufficientARToCreateDrive,
              actions: [
                ModalAction.close(
                  action: () => Navigator.of(context).pop(),
                  title: appLocalizationsOf(context).cancelEmphasized,
                ),
                ModalAction(
                  action: () {
                    Navigator.of(context).pop();
                    showTurboTopupModal(context);
                  },
                  title: appLocalizationsOf(context).buyCredits,
                ),
              ],
            );
          } else {
            final privacy = state.privacy;
            final typography = ArDriveTypographyNew.of(context);
            final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
            final busy = _checking || state is DriveCreateInProgress;
            final failure = state is DriveCreateFailure &&
                    (!state.isPaymentError || state.signInPasswordChanged) &&
                    !_failureDismissed
                ? state
                : null;
            final cubit = context.read<DriveCreateCubit>();
            // Only an existing drive password is typed here; setting one
            // has its own dialog (see [_create]).
            final needsPassword =
                cubit.drivePasswordAsk == DrivePasswordAsk.enter;
            final offer = cubit.signInPasswordOffer;
            final profile =
                offer == null ? null : context.read<ProfileCubit>().state;

            // Held with Cancel: closed by the browser's back while a new
            // password is being saved, it would hide that it changed.
            return PopScope(
              canPop: !busy,
              child: ArDriveStandardModalNew(
                title: appLocalizationsOf(context).createDriveEmphasized,
                // A new password's fields make it taller than a phone: the
                // form scrolls above the actions.
                scrollableContent: offer != null,
                content: ReactiveForm(
                  formGroup: context.watch<DriveCreateCubit>().form,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ArDriveTextFieldNew(
                        controller: _driveNameController,
                        autofocus: true,
                        label: appLocalizationsOf(context).driveName,
                        isFieldRequired: true,
                        isEnabled: !busy,
                        onFieldSubmitted: (value) {
                          // The same path as the button, and its guard.
                          if (_isDriveNameValid &&
                              (!needsPassword ||
                                  _drivePassword.text.isNotEmpty) &&
                              (offer != SignInPasswordOffer.offered ||
                                  _passwordChoiceValid)) {
                            _create(cubit);
                          }
                        },
                        validator: (value) {
                          final validation = validateEntityName(value, context);

                          if (validation == null) {
                            setState(() => _isDriveNameValid = true);
                          } else {
                            setState(() => _isDriveNameValid = false);
                          }

                          return validation;
                        },
                      ),
                      const SizedBox(height: ArDriveSpacing.md),
                      ExcludeFocus(
                        excluding: busy,
                        child: IgnorePointer(
                          ignoring: busy,
                          child: ReactiveArDriveSelectField<String>(
                            formControlName: 'privacy',
                            label: appLocalizationsOf(context).privacy,
                            showErrors: (control) =>
                                control.dirty && control.invalid,
                            validationMessages: kValidationMessages(
                                appLocalizationsOf(context)),
                            choices: [
                              ArDriveChoice(
                                value: DrivePrivacy.public.name,
                                label: appLocalizationsOf(context).public,
                              ),
                              ArDriveChoice(
                                value: DrivePrivacy.private.name,
                                label: appLocalizationsOf(context).private,
                              ),
                            ],
                            onChanged: (_) {
                              // A failure said about the other kind of drive.
                              // The password choice starts over with its row.
                              setState(() {
                                _failureDismissed = true;
                                _passwordChoiceValid = true;
                              });
                              context
                                  .read<DriveCreateCubit>()
                                  .onPrivacyChanged();
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: ArDriveSpacing.xs),
                      Text(
                        privacy == DrivePrivacy.private
                            ? appLocalizationsOf(context)
                                .drivePrivacyDescriptionPrivate
                            : appLocalizationsOf(context)
                                .drivePrivacyDescriptionPublic,
                        style: typography.paragraphSmall(
                          color: colorTokens.textMid,
                        ),
                      ),
                      if (offer != null && profile is ProfileLoggedIn) ...[
                        const SizedBox(height: ArDriveSpacing.lg),
                        // Its space is kept while it is being checked, so
                        // nothing moves when it shows.
                        Visibility(
                          visible: offer == SignInPasswordOffer.offered,
                          maintainSize: true,
                          maintainAnimation: true,
                          maintainState: true,
                          child: DrivePasswordChoice(
                            key: _passwordChoice,
                            walletAddress: profile.user.walletAddress,
                            enabled: !busy,
                            breachCheck: widget.breachCheck,
                            onChanged: (valid) =>
                                setState(() => _passwordChoiceValid = valid),
                            onSubmitted: () {
                              if (_isDriveNameValid) _create(cubit);
                            },
                          ),
                        ),
                      ],
                      if (needsPassword) ...[
                        const SizedBox(height: ArDriveSpacing.md),
                        _withAutofill(
                          context,
                          ArDriveTextFieldNew(
                            key: const Key('drivePassword'),
                            controller: _drivePassword,
                            focusNode: _drivePasswordFocus,
                            label: appLocalizationsOf(context)
                                .enterYourDrivePassword,
                            obscureText: true,
                            showObfuscationToggle: true,
                            autocorrect: false,
                            enableSuggestions: false,
                            autofillHints: const [AutofillHints.password],
                            isEnabled: !busy,
                            errorMessage: _drivePasswordError(context, state),
                            showErrorMessage:
                                _drivePasswordError(context, state) != null,
                            onChanged: (_) => setState(() {
                              _rejectionSeen = true;
                            }),
                          ),
                        ),
                      ],
                      if (failure != null) ...[
                        const SizedBox(height: ArDriveSpacing.md),
                        ArDriveNotice(
                          type: ArDriveNoticeType.error,
                          message: failure.walletCantMakeDriveKeys
                              ? appLocalizationsOf(context)
                                  .walletCantCreatePrivateDrives
                              : failure.signInPasswordNotReplaced
                                  ? appLocalizationsOf(context)
                                      .drivePasswordChangeFailed
                                  : failure.signInPasswordChanged
                                      ? appLocalizationsOf(context)
                                          .drivePasswordChangedDriveFailed
                                      : failure.signInPasswordOfferWithdrawn
                                          ? appLocalizationsOf(context)
                                              .drivePasswordCantChangeNow
                                          : appLocalizationsOf(context)
                                              .actionFailedTryAgain,
                          // Not offered with no name to create the drive under.
                          actionLabel: failure.walletCantMakeDriveKeys ||
                                  // Not a retry that would quietly use the
                                  // sign-in password instead of theirs.
                                  failure.signInPasswordOfferWithdrawn ||
                                  !_isDriveNameValid
                              ? null
                              : appLocalizationsOf(context).tryAgain,
                          onAction: failure.walletCantMakeDriveKeys ||
                                  // Not a retry that would quietly use the
                                  // sign-in password instead of theirs.
                                  failure.signInPasswordOfferWithdrawn ||
                                  !_isDriveNameValid
                              ? null
                              : () => _create(cubit),
                          onDismiss: () =>
                              setState(() => _failureDismissed = true),
                          dismissLabel: appLocalizationsOf(context).close,
                        ),
                      ],
                    ],
                  ),
                ),
                actions: [
                  ModalAction.close(
                    action: () => Navigator.of(context).pop(),
                    title: appLocalizationsOf(context).cancelEmphasized,
                    isEnable: !busy,
                  ),
                  ModalAction(
                    isEnable: _isDriveNameValid &&
                        (!needsPassword || _drivePassword.text.isNotEmpty) &&
                        (offer != SignInPasswordOffer.offered ||
                            _passwordChoiceValid),
                    isLoading: busy,
                    action: () => _create(cubit),
                    title: appLocalizationsOf(context).createDriveEmphasized,
                  ),
                ],
              ),
            );
          }
        },
      );
}
