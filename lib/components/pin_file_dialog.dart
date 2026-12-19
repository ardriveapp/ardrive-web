import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/components/payment_required_notice.dart';
import 'package:ardrive/blocs/pin_file/pin_file_bloc.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive/pages/user_interaction_wrapper.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:http/http.dart';

Future<void> showPinFileDialog({
  required BuildContext context,
}) {
  final stateAsLoggedIn =
      context.read<DriveDetailCubit>().state as DriveDetailLoadSuccess;
  final content = pinFileDialogContent(
    context,
    driveId: stateAsLoggedIn.currentDrive.id,
    parentFolderId: stateAsLoggedIn.folderInView.folder.id,
  );

  return showModalDialog(
    context,
    () => showArDriveDialog(
      context,
      barrierDismissible: false,
      content: content,
    ),
  );
}

/// The file pin form with its bloc, pinning into [parentFolderId]: in its
/// own dialog, or in New pin's once the ID turns out to be a file's.
/// [initialId] fills the ID field and looks it up.
Widget pinFileDialogContent(
  BuildContext context, {
  required String driveId,
  required String parentFolderId,
  String? initialId,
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
    child: PinFileDialog(initialId: initialId),
  );
}

/// Whether the ID field says its text is not a valid ID.
///
/// Not while it is still being typed: every ID starts out as an incomplete
/// one, and the field said so from the first character. It says so once the
/// text is as long as the longest ID, holds a character no ID has, or is
/// [settled]: pasted, or left.
@visibleForTesting
bool showsInvalidIdError(String id, {required bool settled}) {
  const transactionIdLength = 43;
  final couldStillBecomeAnId = RegExp(r'^[\w\-+]*$').hasMatch(id);

  return settled || id.length >= transactionIdLength || !couldStillBecomeAnId;
}

/// How many characters an edit from [before] to [after] put in: what is left
/// of [after] once the text the two share at each end is taken away.
///
/// Typing puts in one, wherever the cursor is and whatever it replaces. A
/// paste puts in many, even when it replaces text as long as itself.
@visibleForTesting
int insertedLength(String before, String after) {
  var prefix = 0;
  while (prefix < before.length &&
      prefix < after.length &&
      before[prefix] == after[prefix]) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < before.length - prefix &&
      suffix < after.length - prefix &&
      before[before.length - 1 - suffix] == after[after.length - 1 - suffix]) {
    suffix++;
  }
  return after.length - prefix - suffix;
}

class PinFileDialog extends StatefulWidget {
  const PinFileDialog({super.key, this.initialId, this.title});

  /// Given already, by New pin: looked up straight away.
  final String? initialId;

  /// In place of "New file pin".
  final String? title;

  @override
  State<PinFileDialog> createState() => _PinFileDialogState();
}

class _PinFileDialogState extends State<PinFileDialog> {
  final _idFocusNode = FocusNode();
  late final _idController = TextEditingController(text: widget.initialId);

  /// Whether the reader is done with the ID: they pasted it, or left the
  /// field. From then on an invalid ID is said to be one, until the field is
  /// emptied and a new one is started.
  bool _idSettled = false;
  String _lastId = '';

  /// The field is disabled while the ID is looked up, which takes its focus.
  /// That is not the reader leaving it.
  bool _lookupRunning = false;

  /// What went wrong when the pin could not be made, until the next try or an
  /// edit. The bloc goes back to its valid state after it, so the fields stay
  /// as they were and the notice carries the retry.
  PinFileError? _createFailure;

  /// Set when Create pin is pressed, cleared when the bloc reports an error:
  /// a second press before the bloc is busy would otherwise pin twice.
  bool _submitted = false;

  void _submit() {
    if (_submitted) return;
    setState(() => _submitted = true);
    context.read<PinFileBloc>().add(const PinFileSubmit());
  }

  @override
  void initState() {
    super.initState();
    final initialId = widget.initialId;
    if (initialId != null && initialId.isNotEmpty) {
      // Given whole, as a paste is.
      _idSettled = true;
      _lastId = initialId;
      context.read<PinFileBloc>().add(FieldsChanged(id: initialId, name: ''));
    }
    _idFocusNode.addListener(() {
      if (!_idFocusNode.hasFocus && _lastId.isNotEmpty && !_lookupRunning) {
        setState(() => _idSettled = true);
      }
    });
  }

  void _clearCreateFailure() {
    if (_createFailure != null) setState(() => _createFailure = null);
  }

  @override
  void dispose() {
    _idFocusNode.dispose();
    _idController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pinFileBloc = context.read<PinFileBloc>();

    return BlocConsumer<PinFileBloc, PinFileState>(
      listener: (context, state) {
        if (state is PinFileAbort || state is PinFileSuccess) {
          Navigator.of(context).pop();
        } else if (state is PinFileError) {
          setState(() {
            _createFailure = state;
            _submitted = false;
          });
        } else if (state is PinFileCreating) {
          setState(() => _createFailure = null);
        }
      },
      builder: (context, state) {
        _lookupRunning = state is PinFileNetworkCheckRunning;
        final idValidationError = _getIdValidationError(context, state);
        final nameValidationError = _getNameValidationError(context, state);
        final creating = _submitted || state is PinFileCreating;
        final failure = _createFailure;

        return ArDriveStandardModalNew(
          title: widget.title ?? appLocalizationsOf(context).newFilePin,
          content: SizedBox(
            width: kMediumDialogWidth,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ArDriveTextFieldNew(
                  isEnabled: state is! PinFileNetworkCheckRunning && !creating,
                  label: appLocalizationsOf(context).enterTxIdOrFileId,
                  textStyle: ArDriveTypographyNew.of(context).code(),
                  isFieldRequired: true,
                  errorMessage: idValidationError,
                  showErrorMessage: idValidationError != null,
                  focusNode: _idFocusNode,
                  controller: _idController,
                  onChanged: (value) {
                    _clearCreateFailure();
                    if (value.isEmpty) {
                      // A new ID is being started.
                      _idSettled = false;
                    } else if (insertedLength(_lastId, value) > 1) {
                      // More than one character at once is a paste: the
                      // reader has given the whole ID.
                      _idSettled = true;
                    }
                    _lastId = value;
                    pinFileBloc.add(
                      FieldsChanged(id: value, name: state.name),
                    );
                  },
                ),
                // The field is disabled while the ID is looked up, which
                // otherwise reads as the dialog having frozen. Beside the
                // field, not in it: a label put inside the disabled field did
                // not reach the semantics tree, so a screen reader missed it.
                if (state is PinFileNetworkCheckRunning)
                  Padding(
                    padding: const EdgeInsets.only(top: ArDriveSpacing.xs),
                    child: Row(
                      children: [
                        const ArDriveSpinner(),
                        const SizedBox(width: ArDriveSpacing.xs),
                        Text(
                          appLocalizationsOf(context).lookingUpThisId,
                          style:
                              ArDriveTypographyNew.of(context).paragraphNormal(
                            color: ArDriveTheme.of(context)
                                .themeData
                                .colorTokens
                                .textMid,
                          ),
                        ),
                      ],
                    ),
                  ),
                ArDriveTextFieldNew(
                  isEnabled: !creating,
                  label: appLocalizationsOf(context).enterFileName,
                  isFieldRequired: true,
                  errorMessage: nameValidationError,
                  showErrorMessage: nameValidationError != null,
                  onChanged: (value) {
                    _clearCreateFailure();
                    pinFileBloc.add(
                      FieldsChanged(id: state.id, name: value),
                    );
                  },
                  controller: pinFileBloc.nameTextController,
                ),
                if (failure != null)
                  Padding(
                    padding: const EdgeInsets.only(top: ArDriveSpacing.md),
                    child: failure.isPaymentError
                        ? const PaymentRequiredNotice()
                        : ArDriveNotice(
                            type: ArDriveNoticeType.error,
                            message:
                                appLocalizationsOf(context).failedToCreatePin,
                            actionLabel: appLocalizationsOf(context).tryAgain,
                            onAction: creating ? null : _submit,
                          ),
                  ),
              ],
            ),
          ),
          actions: [
            ModalAction.close(
              action: () => pinFileBloc.add(const PinFileCancel()),
              title: appLocalizationsOf(context).cancel,
              isEnable: !creating,
            ),
            ModalAction(
              action: _submit,
              title: appLocalizationsOf(context).createPin,
              isLoading: creating,
              isEnable: creating ||
                  (state is PinFileFieldsValid &&
                      state.nameValidation == NameValidationResult.valid),
            ),
          ],
        );
      },
    );
  }

  String? _getIdValidationError(BuildContext context, PinFileState state) {
    if (state.idValidation == IdValidationResult.invalid) {
      return showsInvalidIdError(state.id, settled: _idSettled)
          ? appLocalizationsOf(context).theIdProvidedIsNotValid
          : null;
    } else if (state.idValidation == IdValidationResult.required) {
      return appLocalizationsOf(context).validationRequired;
    }

    if (state is PinFileFieldsValidationError) {
      if (state.networkError) {
        return appLocalizationsOf(context).failedToRetrieveFileInfromation;
      } else if (!state.doesDataTransactionExist) {
        return appLocalizationsOf(context).theIdProvidedDoesntExist;
      }
      // TODO: refactor the arweave method to let it distinguish between
      /// these other cases
      else if (!state.isArFsEntityValid) {
        return appLocalizationsOf(context).fileDoesExistButIsInvalid;
      } else if (!state.isArFsEntityPublic) {
        return appLocalizationsOf(context).fileIsNotPublic;
      }
    }

    return null;
  }

  String? _getNameValidationError(BuildContext context, PinFileState state) {
    if (state.nameValidation == NameValidationResult.invalid) {
      return appLocalizationsOf(context).validationInvalid;
    } else if (state.nameValidation == NameValidationResult.required) {
      return appLocalizationsOf(context).validationRequired;
    } else if (state.nameValidation == NameValidationResult.conflicting) {
      return appLocalizationsOf(context).conflictingNameFound;
    }
    return null;
  }
}
