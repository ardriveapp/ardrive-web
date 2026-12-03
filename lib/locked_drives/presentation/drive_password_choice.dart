import 'package:ardrive/authentication/password/breached_password.dart';
import 'package:ardrive/authentication/password/new_password_fields.dart';
import 'package:ardrive/components/password_autofill.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// "Drive password": before an account that signed in with a password makes
/// its first private drive, the choice to keep that password as the drive
/// password ("Use it", the default) or to choose a new one, which then
/// replaces the sign-in password too, so the user still has one password.
///
/// "Choose a new one" opens [NewPasswordFields], under the new-account rules.
/// Read the choice with [DrivePasswordChoiceState.choosesNew] and
/// [DrivePasswordChoiceState.confirmedNewPassword].
class DrivePasswordChoice extends StatefulWidget {
  const DrivePasswordChoice({
    super.key,
    required this.walletAddress,
    this.enabled = true,
    this.onChanged,
    this.onSubmitted,
    this.breachCheck,
    this.showTitle = true,
  });

  final String walletAddress;
  final bool enabled;

  /// Told whenever the choice becomes usable or stops being so: "Use it"
  /// always is; a new password once both fields are.
  final ValueChanged<bool>? onChanged;

  /// Enter in the confirm field, when the new password is usable.
  final VoidCallback? onSubmitted;

  /// Asks whether a typed password is in a known breach. Replaced in tests.
  final BreachedPasswordCheck? breachCheck;

  /// Whether to show the "Drive password" heading: not when it is a
  /// dialog's title already.
  final bool showTitle;

  @override
  State<DrivePasswordChoice> createState() => DrivePasswordChoiceState();
}

class DrivePasswordChoiceState extends State<DrivePasswordChoice> {
  final _fields = GlobalKey<NewPasswordFieldsState>();
  bool _new = false;
  bool _fieldsValid = false;

  /// Whether "Choose a new one" is selected.
  bool get choosesNew => _new;

  /// Whether the choice can be acted on.
  bool get isValid => !_new || _fieldsValid;

  /// The new password, once it passes the breach check; null for "Use it",
  /// or when it fails the check (the field then says why).
  Future<String?> confirmedNewPassword() async {
    if (!_new) return null;
    return _fields.currentState?.confirmedPassword();
  }

  void _choose(bool chooseNew) {
    if (chooseNew == _new) return;
    final wasValid = isValid;
    setState(() {
      _new = chooseNew;
      _fieldsValid = false;
    });
    if (isValid != wasValid) widget.onChanged?.call(isValid);
  }

  @override
  Widget build(BuildContext context) {
    final s = appLocalizationsOf(context);
    final type = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    return Column(
      key: const Key('drivePasswordChoice'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.showTitle) ...[
          // Styled as the form's field labels ("Drive name", "Privacy").
          Text(
            s.drivePasswordChoiceTitle,
            style: type.paragraphNormal(
              color: colors.textLow,
              fontWeight: ArFontWeight.semiBold,
            ),
          ),
          const SizedBox(height: ArDriveSpacing.xs),
        ],
        // As the privacy hint above it in Create drive.
        Text(
          s.drivePasswordChoiceBody,
          style: type.paragraphSmall(color: colors.textMid),
        ),
        const SizedBox(height: ArDriveSpacing.sm),
        ExcludeFocus(
          excluding: !widget.enabled,
          child: IgnorePointer(
            ignoring: !widget.enabled,
            child: ArDriveSegmentedControl<bool>(
              key: const Key('drivePasswordChoiceControl'),
              expand: true,
              selected: _new,
              onSelected: _choose,
              segments: [
                ArDriveSegment(value: false, label: s.drivePasswordChoiceUseIt),
                ArDriveSegment(value: true, label: s.drivePasswordChoiceNew),
              ],
            ),
          ),
        ),
        if (_new) ...[
          const SizedBox(height: ArDriveSpacing.md),
          NewPasswordFields(
            key: _fields,
            username: widget.walletAddress,
            enabled: widget.enabled,
            breachCheck: widget.breachCheck,
            onChanged: (valid) {
              setState(() => _fieldsValid = valid);
              widget.onChanged?.call(isValid);
            },
            onSubmitted: widget.onSubmitted,
          ),
        ],
      ],
    );
  }
}

/// What [showDrivePasswordChoiceDialog] returns: [newPassword] for "Choose a
/// new one", null for "Use it".
typedef DrivePasswordChosen = ({String? newPassword});

/// [DrivePasswordChoice] on its own, for a first private drive made without
/// Create drive's dialog (the first upload's "My files"). Returns the choice,
/// or null for Cancel. Nothing is changed or made here.
Future<DrivePasswordChosen?> showDrivePasswordChoiceDialog(
  BuildContext context, {
  required String walletAddress,
  BreachedPasswordCheck? breachCheck,
}) {
  return showArDriveDialogWithBuilder<DrivePasswordChosen>(
    context,
    barrierDismissible: false,
    builder: (_) => DrivePasswordChoiceDialog(
      walletAddress: walletAddress,
      breachCheck: breachCheck,
    ),
  );
}

class DrivePasswordChoiceDialog extends StatefulWidget {
  const DrivePasswordChoiceDialog({
    super.key,
    required this.walletAddress,
    this.breachCheck,
  });

  final String walletAddress;
  final BreachedPasswordCheck? breachCheck;

  @override
  State<DrivePasswordChoiceDialog> createState() =>
      _DrivePasswordChoiceDialogState();
}

class _DrivePasswordChoiceDialogState extends State<DrivePasswordChoiceDialog> {
  final _choice = GlobalKey<DrivePasswordChoiceState>();
  bool _valid = true;
  bool _checking = false;

  Future<void> _submit() async {
    final choice = _choice.currentState;
    if (choice == null || !_valid || _checking) return;
    if (!choice.choosesNew) {
      Navigator.of(context).pop((newPassword: null));
      return;
    }
    setState(() => _checking = true);
    final password = await choice.confirmedNewPassword();
    if (!mounted) return;
    setState(() => _checking = false);
    if (password == null) return;
    PasswordAutofillGroup.save();
    Navigator.of(context).pop((newPassword: password));
  }

  @override
  Widget build(BuildContext context) {
    final s = appLocalizationsOf(context);
    return ArDriveStandardModalNew(
      key: const Key('drivePasswordChoiceDialog'),
      title: s.drivePasswordChoiceTitle,
      scrollableContent: true,
      content: SizedBox(
        width: kMediumDialogWidth,
        child: DrivePasswordChoice(
          key: _choice,
          walletAddress: widget.walletAddress,
          showTitle: false,
          enabled: !_checking,
          breachCheck: widget.breachCheck,
          onChanged: (valid) => setState(() => _valid = valid),
          onSubmitted: _submit,
        ),
      ),
      actions: [
        ModalAction.dismiss(
          action: () => Navigator.of(context).pop(),
          title: s.cancelEmphasized,
        ),
        ModalAction(
          action: _submit,
          title: s.continueEmphasized,
          isEnable: _valid,
          isLoading: _checking,
        ),
      ],
    );
  }
}
