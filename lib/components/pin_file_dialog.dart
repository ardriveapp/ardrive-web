import 'package:ardrive/components/payment_required_notice.dart';
import 'package:ardrive/blocs/pin_file/pin_file_bloc.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive/components/upload_review_dialog.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/filesize.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:http/http.dart';

/// Import's step for one file: its bloc, pinning [id] into [parentFolderId]
/// of [driveId], which is called [destinationName]. [onBack] goes back to
/// Import's first screen.
Widget pinFileDialogContent(
  BuildContext context, {
  required String driveId,
  required String parentFolderId,
  required String destinationName,
  required String id,
  required VoidCallback onBack,
  VoidCallback? onPinned,
}) {
  final arweave = context.read<ArweaveService>();
  final driveDao = context.read<DriveDao>();
  final turboService = context.read<TurboUploadService>();
  final profileCubit = context.read<ProfileCubit>();
  final ConfigService configService = context.read<ConfigService>();

  return BlocProvider(
    create: (context) => PinFileBloc(
      fileIdResolver: NetworkFileIdResolver(
        arweave: arweave,
        httpClient: Client(),
        configService: configService,
      ),
      arweave: arweave,
      driveDao: driveDao,
      turboUploadService: turboService,
      profileCubit: profileCubit,
      driveID: driveId,
      parentFolderId: parentFolderId,
      crypto: ArDriveCrypto(),
    ),
    child: PinFileDialog(
      id: id,
      destinationName: destinationName,
      onBack: onBack,
      onPinned: onPinned,
    ),
  );
}

/// Review pin for one file, the way Import reviews a folder or a drive: where
/// it goes, what the file is, the name it gets, and Pin.
///
/// The ID was given on Import's first screen, so it is looked up straight
/// away and not asked for again. Arweave gives an ArDrive file's name, which
/// fills Name; a bare transaction has none, so Name waits for one.
class PinFileDialog extends StatefulWidget {
  const PinFileDialog({
    super.key,
    required this.id,
    required this.destinationName,
    required this.onBack,
    this.onPinned,
  });

  final String id;
  final String destinationName;
  final VoidCallback onBack;

  /// Called once the file is pinned and the dialog is closing.
  final VoidCallback? onPinned;

  @override
  State<PinFileDialog> createState() => _PinFileDialogState();
}

class _PinFileDialogState extends State<PinFileDialog> {
  /// What went wrong when the pin could not be made, until the next try or an
  /// edit. The bloc goes back to its valid state after it, so the fields stay
  /// as they were and the notice carries the retry.
  PinFileError? _createFailure;

  /// Set when Pin is pressed, cleared when the bloc reports an error: a
  /// second press before the bloc is busy would otherwise pin twice.
  bool _submitted = false;

  /// Set once the bloc has been asked to pin. Until then, waiting for the
  /// name's check, Back still works.
  bool _sent = false;

  @override
  void initState() {
    super.initState();
    context.read<PinFileBloc>().add(FieldsChanged(id: widget.id, name: ''));
  }

  bool _canPin(PinFileState state) =>
      state is PinFileFieldsValid &&
      state.nameValidation == NameValidationResult.valid;

  void _submit() {
    final state = context.read<PinFileBloc>().state;
    if (_submitted || !_canPin(state)) return;
    setState(() => _submitted = true);
    _pinOnceChecked(state);
  }

  /// Pins once [state] is about the name in the field. Each keystroke is
  /// checked against the folder in turn, so on a slow device the bloc can
  /// still hold an earlier name, which is the one it would pin for good. The
  /// listener calls this again as it catches up.
  void _pinOnceChecked(PinFileState state) {
    final bloc = context.read<PinFileBloc>();
    if (_sent || state.name != bloc.nameTextController.text) return;
    if (_canPin(state)) {
      setState(() => _sent = true);
      bloc.add(const PinFileSubmit());
    } else {
      setState(() => _submitted = false);
    }
  }

  /// Leaving while Pin waits for the name's check: it must not pin after.
  void _standDown() => setState(() => _submitted = false);

  void _clearCreateFailure() {
    if (_createFailure != null) setState(() => _createFailure = null);
  }

  @override
  Widget build(BuildContext context) {
    final pinFileBloc = context.read<PinFileBloc>();
    final l10n = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    Widget figure(String label, String value) => Padding(
          padding: const EdgeInsets.only(bottom: ArDriveSpacing.xs),
          child: Row(
            children: [
              Expanded(
                child: Text(label,
                    style: typography.paragraphNormal(color: colors.textMid)),
              ),
              Text(value,
                  style: typography.paragraphNormal(color: colors.textHigh)),
            ],
          ),
        );

    return BlocConsumer<PinFileBloc, PinFileState>(
      listener: (context, state) {
        if (state is PinFileAbort || state is PinFileSuccess) {
          Navigator.of(context).pop();
          if (state is PinFileSuccess) widget.onPinned?.call();
        } else if (state is PinFileError) {
          setState(() {
            _createFailure = state;
            _submitted = false;
            _sent = false;
          });
        } else if (state is PinFileCreating) {
          setState(() => _createFailure = null);
        } else if (_submitted && state is PinFileFieldsValid) {
          _pinOnceChecked(state);
        }
      },
      builder: (context, state) {
        final lookingUp =
            state is PinFileNetworkCheckRunning || state is PinFileInitial;
        final lookupError = _lookupError(context, state);
        final nameError = _getNameValidationError(context, state);
        final pinning = _sent || state is PinFileCreating;
        final creating = _submitted || pinning;
        final failure = _createFailure;

        return ArDriveStandardModalNew(
          width: kLargeDialogWidth,
          // The X closes Import, as the folder review's does; Back is the
          // way to the first screen.
          hasCloseButton: !pinning,
          close: () {
            _standDown();
            pinFileBloc.add(const PinFileCancel());
          },
          titleWidget: ReviewHeading(
            title: l10n.pinTreeReviewTitle,
            subtitle: widget.destinationName,
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (lookingUp)
                // A row, not a disabled field: a screen reader reads it.
                Row(
                  children: [
                    const ArDriveSpinner(),
                    const SizedBox(width: ArDriveSpacing.xs),
                    Text(
                      l10n.lookingUpThisId,
                      style: typography.paragraphNormal(color: colors.textMid),
                    ),
                  ],
                )
              else if (lookupError != null)
                // The ID was given on the first screen: Back goes there.
                ArDriveNotice(
                  type: ArDriveNoticeType.error,
                  message: lookupError,
                )
              else ...[
                // As the folder review: the figures, then that nothing is
                // uploaded again, then what to do.
                if (state case final PinFileFieldsValid valid)
                  figure(l10n.size, filesize(valid.size)),
                const SizedBox(height: ArDriveSpacing.xs),
                Text(
                  l10n.pinTreeNoReupload,
                  style: typography.paragraphNormal(color: colors.textMid),
                ),
                const SizedBox(height: ArDriveSpacing.md),
                ArDriveTextFieldNew(
                  key: const Key('pinFileName'),
                  isEnabled: !creating,
                  // Only a name to type is focused: one Arweave filled in
                  // leaves Pin as the next step, and a field focused as its
                  // text is set shows a touch handle on the web.
                  autofocus: state.name.isEmpty,
                  label: l10n.fileName,
                  hintText: l10n.pinFileNameHint,
                  errorMessage: nameError,
                  showErrorMessage: nameError != null,
                  onChanged: (value) {
                    _clearCreateFailure();
                    pinFileBloc.add(FieldsChanged(id: state.id, name: value));
                  },
                  onFieldSubmitted: (_) => _submit(),
                  controller: pinFileBloc.nameTextController,
                ),
              ],
              if (failure != null)
                Padding(
                  padding: const EdgeInsets.only(top: ArDriveSpacing.md),
                  child: failure.isPaymentError
                      ? const PaymentRequiredNotice()
                      : ArDriveNotice(
                          type: ArDriveNoticeType.error,
                          message: l10n.failedToCreatePin,
                          actionLabel: l10n.tryAgain,
                          onAction: creating ? null : _submit,
                        ),
                ),
            ],
          ),
          actions: [
            ModalAction.dismiss(
              action: () {
                _standDown();
                widget.onBack();
              },
              title: l10n.back,
              isEnable: !pinning,
            ),
            ModalAction(
              action: _submit,
              title: l10n.pinTreePin,
              isLoading: creating,
              isEnable: creating || _canPin(state),
            ),
          ],
        );
      },
    );
  }

  /// Why the file can't be pinned, as found by the lookup.
  String? _lookupError(BuildContext context, PinFileState state) {
    final l10n = appLocalizationsOf(context);
    if (state.idValidation == IdValidationResult.invalid) {
      return l10n.theIdProvidedIsNotValid;
    }
    if (state is PinFileFieldsValidationError) {
      if (state.networkError) return l10n.failedToRetrieveFileInfromation;
      if (!state.doesDataTransactionExist) return l10n.theIdProvidedDoesntExist;
      if (!state.isArFsEntityValid) return l10n.fileDoesExistButIsInvalid;
      if (!state.isArFsEntityPublic) return l10n.fileIsNotPublic;
    }
    return null;
  }

  String? _getNameValidationError(BuildContext context, PinFileState state) {
    // An empty name says nothing: Pin waits for one.
    if (state.nameValidation == NameValidationResult.invalid) {
      return appLocalizationsOf(context).validationInvalid;
    } else if (state.nameValidation == NameValidationResult.conflicting) {
      return appLocalizationsOf(context).pinFileNameTaken;
    }
    return null;
  }
}
