import 'package:ardrive/authentication/password/breached_password.dart';
import 'package:ardrive/blocs/drive_create/drive_create_cubit.dart'
    show SignInPasswordReplacement;
import 'package:ardrive/authentication/password/new_password_fields.dart';
import 'package:ardrive/components/password_autofill.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// "Drive password": before an account that signed in with a password makes
/// its first private drive, it says the sign-in password is the drive
/// password, with a "Choose a new one" link. A new one replaces the sign-in
/// password too, so the user still has one password.
///
/// "Choose a new one" opens [NewPasswordFields], under the new-account rules;
/// "Keep my sign-in password" closes them again, dropping what was typed.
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

  /// Told whenever the choice changes, becomes usable or stops being so: the
  /// sign-in password always is; a new one once both fields are.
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
  final _chooseNewFocus = FocusNode(debugLabel: 'chooseNewDrivePassword');
  bool _new = false;
  bool _fieldsValid = false;

  /// "I've saved this password": required before a new one is used, as the
  /// recovery phrase's is at sign-up.
  bool _saved = false;

  /// Whether "Choose a new one" is open.
  bool get choosesNew => _new;

  /// Whether the choice can be acted on: the sign-in password always; a new
  /// one once both fields are and the user says it is saved.
  bool get isValid => !_new || (_fieldsValid && _saved);

  /// The new password, once it passes the breach check; null for the sign-in
  /// password, or when it fails the check (the field then says why).
  Future<String?> confirmedNewPassword() async {
    if (!_new || !_saved) return null;
    final password = await _fields.currentState?.confirmedPassword();
    // Changed while the breach check ran: not the one they said is saved.
    return _new && _saved ? password : null;
  }

  /// Opens the new-password fields, whose Password field takes the focus;
  /// or closes them, dropping what was typed, and gives the focus back to
  /// "Choose a new one".
  void _choose(bool chooseNew) {
    if (chooseNew == _new) return;
    setState(() {
      _new = chooseNew;
      _fieldsValid = false;
      _saved = false;
    });
    widget.onChanged?.call(isValid);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (chooseNew) {
        _fields.currentState?.focusPassword();
      } else {
        _chooseNewFocus.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _chooseNewFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = appLocalizationsOf(context);
    final type = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;
    // As the privacy hint above it in Create drive.
    final hint = type.paragraphSmall(color: colors.textMid);

    // Styled as the form's field labels ("Drive name", "Privacy").
    final title = Text(
      s.drivePasswordChoiceTitle,
      style: type.paragraphNormal(
        color: colors.textLow,
        fontWeight: ArFontWeight.semiBold,
      ),
    );

    if (!_new) {
      return Column(
        key: const Key('drivePasswordChoice'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.showTitle) ...[
            title,
            const SizedBox(height: ArDriveSpacing.xs),
          ],
          // The link on the sentence's row, under it only where the two
          // don't fit (a narrow phone). Not a span inside the sentence: a
          // screen reader would then read it as part of the text rather than
          // as a button of its own.
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.end,
            spacing: ArDriveSpacing.xs,
            children: [
              Text(s.drivePasswordChoiceShort, style: hint),
              ArDriveLink(
                key: const Key('chooseNewDrivePassword'),
                text: s.drivePasswordChoiceNew,
                onTap: widget.enabled ? () => _choose(true) : null,
                style: type.paragraphSmall(fontWeight: ArFontWeight.semiBold),
                isAction: true,
                focusNode: _chooseNewFocus,
              ),
            ],
          ),
        ],
      );
    }

    final keep = ArDriveLink(
      key: const Key('keepSignInPassword'),
      text: s.drivePasswordChoiceKeep,
      onTap: widget.enabled ? () => _choose(false) : null,
      isAction: true,
    );

    return Column(
      key: const Key('drivePasswordChoice'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The link on the heading's row, at its end; under the heading when
        // the two don't fit side by side (a narrow phone). In the dialog,
        // whose title already says "Drive password", the row is the field's
        // own "Password" label, so the link never floats on a row alone.
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: ArDriveSpacing.md,
          runSpacing: ArDriveSpacing.xs,
          children: [
            if (widget.showTitle)
              title
            else
              // The field itself says "Password" to a screen reader.
              ExcludeSemantics(child: Text(s.password, style: title.style)),
            keep,
          ],
        ),
        const SizedBox(height: ArDriveSpacing.xs),
        NewPasswordFields(
          key: _fields,
          username: widget.walletAddress,
          enabled: widget.enabled,
          breachCheck: widget.breachCheck,
          // The "Drive password" heading or title above says it.
          showPasswordLabel: false,
          onChanged: (valid) {
            setState(() => _fieldsValid = valid);
            widget.onChanged?.call(isValid);
          },
          // "I've saved this password" is about the one typed when it was
          // ticked: another one, typed or suggested, needs it again.
          onPasswordChanged: () {
            if (!_saved) return;
            setState(() => _saved = false);
            widget.onChanged?.call(isValid);
          },
          onSubmitted: () {
            if (isValid) widget.onSubmitted?.call();
          },
        ),
        const SizedBox(height: ArDriveSpacing.lg),
        ArDriveCheckBox(
          key: const Key('drivePasswordSaved'),
          checked: _saved,
          isDisabled: !widget.enabled,
          // As sign-up's "I've saved my recovery phrase": the last two words
          // wrap together, and a screen reader gets plain spaces.
          title: keepLastWordsTogether(s.drivePasswordSavedConfirm),
          semanticLabel: s.drivePasswordSavedConfirm,
          onChange: (value) {
            setState(() => _saved = value);
            widget.onChanged?.call(isValid);
          },
        ),
      ],
    );
  }
}

/// What [showDrivePasswordChoiceDialog] returns: [newPassword] once "Choose
/// a new one" has replaced the sign-in password, null to keep it.
typedef DrivePasswordChosen = ({String? newPassword});

/// Replaces the sign-in password with the one given, and says how it went.
typedef ReplaceSignInPassword = Future<SignInPasswordReplacement> Function(
    String newPassword);

/// [DrivePasswordChoice] on its own, for a first private drive made without
/// Create drive's dialog (the first upload's "My files"). Returns the choice,
/// or null for Cancel.
///
/// A new password is handed to [replace] before the dialog closes, so a
/// failure is said here and the browser is asked to save the password only
/// once it is the account's. Nothing else is changed, and nothing is made.
Future<DrivePasswordChosen?> showDrivePasswordChoiceDialog(
  BuildContext context, {
  required String walletAddress,
  required ReplaceSignInPassword replace,
  BreachedPasswordCheck? breachCheck,
}) {
  return showArDriveDialogWithBuilder<DrivePasswordChosen>(
    context,
    barrierDismissible: false,
    builder: (_) => DrivePasswordChoiceDialog(
      walletAddress: walletAddress,
      replace: replace,
      breachCheck: breachCheck,
    ),
  );
}

class DrivePasswordChoiceDialog extends StatefulWidget {
  const DrivePasswordChoiceDialog({
    super.key,
    required this.walletAddress,
    required this.replace,
    this.breachCheck,
  });

  final String walletAddress;
  final ReplaceSignInPassword replace;
  final BreachedPasswordCheck? breachCheck;

  @override
  State<DrivePasswordChoiceDialog> createState() =>
      _DrivePasswordChoiceDialogState();
}

class _DrivePasswordChoiceDialogState extends State<DrivePasswordChoiceDialog> {
  final _choice = GlobalKey<DrivePasswordChoiceState>();
  bool _valid = true;
  bool _checking = false;

  /// Why the last new password wasn't taken, until the notice is closed.
  SignInPasswordReplacement? _refused;

  /// A new password can't be chosen any more: only keeping the sign-in one,
  /// or Cancel, is left.
  bool _withdrawn = false;

  bool get _canContinue =>
      _valid && !(_withdrawn && (_choice.currentState?.choosesNew ?? false));

  Future<void> _submit() async {
    final choice = _choice.currentState;
    if (choice == null || !_canContinue || _checking) return;
    if (!choice.choosesNew) {
      Navigator.of(context).pop((newPassword: null));
      return;
    }
    setState(() {
      _checking = true;
      _refused = null;
    });
    String? password;
    SignInPasswordReplacement? outcome;
    try {
      password = await choice.confirmedNewPassword();
      if (!mounted) return;
      if (password != null) outcome = await widget.replace(password);
    } catch (e) {
      // Never left held open with nothing to press.
      logger.e('Could not replace the sign-in password: ${e.runtimeType}');
      outcome = SignInPasswordReplacement.failed;
    }
    if (!mounted) return;
    setState(() {
      _checking = false;
      if (outcome != SignInPasswordReplacement.replaced) _refused = outcome;
      if (outcome == SignInPasswordReplacement.withdrawn) _withdrawn = true;
    });
    if (outcome != SignInPasswordReplacement.replaced) return;
    // The account's password now: the browser may save it.
    PasswordAutofillGroup.save();
    Navigator.of(context).pop((newPassword: password));
  }

  @override
  Widget build(BuildContext context) {
    final s = appLocalizationsOf(context);
    // Held while the password is being replaced: closed then, it would say
    // "cancelled" over a password that did change.
    return PopScope(
      canPop: !_checking,
      child: ArDriveStandardModalNew(
        key: const Key('drivePasswordChoiceDialog'),
        title: s.drivePasswordChoiceTitle,
        scrollableContent: true,
        content: SizedBox(
          width: kMediumDialogWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DrivePasswordChoice(
                key: _choice,
                walletAddress: widget.walletAddress,
                showTitle: false,
                enabled: !_checking,
                breachCheck: widget.breachCheck,
                onChanged: (valid) => setState(() => _valid = valid),
                onSubmitted: _submit,
              ),
              if (_refused != null) ...[
                const SizedBox(height: ArDriveSpacing.md),
                ArDriveNotice(
                  key: const Key('drivePasswordChoiceRefused'),
                  type: ArDriveNoticeType.error,
                  message: _refused == SignInPasswordReplacement.withdrawn
                      ? s.drivePasswordCantChangeNow
                      : s.drivePasswordChangeFailed,
                  onDismiss: () => setState(() => _refused = null),
                  dismissLabel: s.close,
                ),
              ],
            ],
          ),
        ),
        actions: [
          ModalAction.dismiss(
            action: () => Navigator.of(context).pop(),
            title: s.cancelEmphasized,
            isEnable: !_checking,
          ),
          ModalAction(
            action: _submit,
            title: s.continueEmphasized,
            isEnable: _canContinue,
            isLoading: _checking,
          ),
        ],
      ),
    );
  }
}
