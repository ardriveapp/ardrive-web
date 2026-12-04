import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/copyable_share_artifact.dart';
import 'package:ardrive/components/qr_code/qr_code_dialog.dart';
import 'package:ardrive/components/share_warning.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

Future<void> promptToShareFile({
  required BuildContext context,
  required String driveId,
  required String fileId,
}) =>
    showArDriveDialog(
      context,
      content: BlocProvider<FileShareCubit>(
        create: (_) => FileShareCubit(
          driveId: driveId,
          fileId: fileId,
          profileCubit: context.read<ProfileCubit>(),
          driveDao: context.read<DriveDao>(),
          fileKeys: context.read<FileKeys>(),
          arweave: context.read<ArweaveService>(),
        ),
        child: const FileShareDialog(),
      ),
    );

/// Depends on a provided [FileShareCubit] for business logic.
///
/// A private file is shared as *two* artifacts: the link, and the access key
/// that opens it. They are copied separately and meant to travel through
/// different channels - see `docs/FILE_SHARING_REDESIGN_PLAN.md` decision 4.
/// A public file has a single artifact and none of the key affordances.
class FileShareDialog extends StatefulWidget {
  const FileShareDialog({super.key});

  @override
  FileShareDialogState createState() => FileShareDialogState();
}

class FileShareDialogState extends State<FileShareDialog> {
  /// Copy link and Copy key take one width, so the two rows line up.
  double _copyWidth(BuildContext context) => ArDriveCopyField.labelWidth(
        context,
        [
          appLocalizationsOf(context).copyLink,
          appLocalizationsOf(context).copyAccessKey,
        ],
      );

  @override
  Widget build(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    // The QR code swaps in for the dialog and back; the cubit is untouched.
    return QrSwapHost(child: BlocBuilder<FileShareCubit, FileShareState>(
      builder: (context, state) {
        return ArDriveStandardModalNew(
          width: kLargeDialogWidth,
          hasCloseButton: true,
          scrollableContent: true,
          title: appLocalizationsOf(context).shareFileWithOthers,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (state is FileShareLoadSuccess)
                Padding(
                  padding: const EdgeInsets.only(bottom: ArDriveSpacing.md),
                  child: Text(
                    state.fileName,
                    style: typography.paragraphNormal(
                      fontWeight: ArFontWeight.semiBold,
                      color: colorTokens.textHigh,
                    ),
                  ),
                ),
              if (state is FileShareLoadInProgress)
                const Center(
                    child: ArDriveSpinner(size: ArDriveSpinnerSize.large))
              else if (state is FileShareLoadedFailedFile)
                ArDriveNotice(
                  type: ArDriveNoticeType.error,
                  message: appLocalizationsOf(context).shareFailedFile,
                )
              else if (state is FileShareLoadedPendingFile)
                ArDriveNotice(
                  type: ArDriveNoticeType.info,
                  message: appLocalizationsOf(context).sharePendingFile,
                )
              // A list spread, not a set: the same `const SizedBox` appears more
              // than once below, and a set literal would silently collapse them
              // into one.
              else if (state is FileShareLoadSuccess) ...[
                if (state.isPending)
                  ShareWarning(
                    appLocalizationsOf(context).shareFilePendingWarning,
                    margin: const EdgeInsets.only(bottom: ArDriveSpacing.md),
                  ),
                CopyableShareArtifact(
                  label: appLocalizationsOf(context).shareFileLinkLabel,
                  text: state.fileShareLink.toString(),
                  copyLabel: appLocalizationsOf(context).copyLink,
                  revealLabel: appLocalizationsOf(context).shareDriveRevealLink,
                  // A link only holds a secret when the sharer chose to embed
                  // the key in it. A keyless link is not worth hiding.
                  isSecret: state.keyIsInLink,
                  alignsWithSecret: state.hasSeparateKeyArtifact,
                  // One width for a private file's Copy whichever way the key
                  // goes, so the QR control stays where it is when it changes.
                  copyLabelWidth:
                      state.isPublicFile ? null : _copyWidth(context),
                  // Not while the link is unfinished or could not be: the code
                  // would freeze a link that cannot yet say the file is
                  // encrypted, and hand it over.
                  onShowQrCode:
                      state.cipherDetailsFailed || state.isLoadingCipherDetails
                          ? null
                          : () => QrSwapScope.show(
                                context,
                                QrRequest(
                                  link: state.fileShareLink.toString(),
                                  title: state.fileName,
                                  needsAccessKey: state.hasSeparateKeyArtifact,
                                  titleIsFileName: true,
                                  isPending: state.isPending,
                                ),
                              ),
                  qrFocusNode: QrSwapScope.maybeOf(context)?.focusNode,
                  // A private file keeps the room while its link is finished, or if it
                  // cannot be: nothing shifts when the control comes or goes.
                  reservesQrSlot: !state.isPublicFile,
                ),
                if (state.isLoadingCipherDetails)
                  _HelperText(
                    appLocalizationsOf(context).shareFileFinishingLink,
                    color: colorTokens.textLow,
                  ),
                // Said out loud, because the link looks finished either way.
                //
                // Without `c` a recipient holding no key cannot tell the file is
                // encrypted: the page reads it as public and the download writes
                // ciphertext to disk under the file's own name. Handing this link
                // over quietly is how that happens, so the sharer is told and
                // given the one action that fixes it.
                if (state.cipherDetailsFailed)
                  Padding(
                    padding: const EdgeInsets.only(top: ArDriveSpacing.xs),
                    child: ArDriveNotice(
                      type: ArDriveNoticeType.error,
                      message:
                          appLocalizationsOf(context).shareFileLinkIncomplete,
                    ),
                  ),
                if (state.isPublicFile)
                  _HelperText(
                    appLocalizationsOf(context).anyoneCanAccessThisFile,
                    color: colorTokens.textLow,
                  ),
                if (state.hasSeparateKeyArtifact) ...[
                  const SizedBox(height: ArDriveSpacing.md),
                  CopyableShareArtifact(
                    label: appLocalizationsOf(context).shareFileAccessKeyLabel,
                    text: state.fileKeyBase64!,
                    copyLabel: appLocalizationsOf(context).copyAccessKey,
                    revealLabel: appLocalizationsOf(context).shareFileRevealKey,
                    isSecret: true,
                    isKey: true,
                    copyLabelWidth: _copyWidth(context),
                    reservesQrSlot: true,
                  ),
                  _HelperText(
                    appLocalizationsOf(context).shareFileSendKeySeparately,
                    color: colorTokens.textLow,
                  ),
                ],
                if (!state.isPublicFile) ...[
                  const SizedBox(height: ArDriveSpacing.md),
                  ArDriveToggleSwitch(
                    wrapsLabel: true,
                    text: appLocalizationsOf(context).shareFileIncludeKeyInLink,
                    textStyle: typography.paragraphSmall(
                      color: colorTokens.textMid,
                    ),
                    value: state.keyIsInLink,
                    onChanged: (value) =>
                        context.read<FileShareCubit>().setKeyIsInLink(value),
                  ),
                  if (state.keyIsInLink)
                    ShareWarning(
                      appLocalizationsOf(context).shareFileKeyInLinkWarning,
                    ),
                  const SizedBox(height: ArDriveSpacing.md),
                  ArDriveToggleSwitch(
                    wrapsLabel: true,
                    text: appLocalizationsOf(context).shareFileHideDetails,
                    textStyle: typography.paragraphSmall(
                      color: colorTokens.textMid,
                    ),
                    value: state.detailsAreHidden,
                    onChanged: (value) => context
                        .read<FileShareCubit>()
                        .setDetailsAreHidden(value),
                  ),
                  _HelperText(
                    appLocalizationsOf(context).shareFileHideDetailsDescription,
                    color: colorTokens.textLow,
                  ),
                ],
                const SizedBox(height: ArDriveSpacing.md),
                ArDriveToggleSwitch(
                  wrapsLabel: true,
                  text: appLocalizationsOf(context).shareFilePinToThisVersion,
                  textStyle: typography.paragraphSmall(
                    color: colorTokens.textMid,
                  ),
                  value: state.isPinned,
                  onChanged: (value) => context
                      .read<FileShareCubit>()
                      .setPinnedToCurrentVersion(value),
                ),
                _HelperText(
                  appLocalizationsOf(context)
                      .shareFilePinToThisVersionDescription,
                  color: colorTokens.textLow,
                ),
              ],
            ],
          ),
          actions: [
            ModalAction.close(
              action: () => Navigator.pop(context),
              title: appLocalizationsOf(context).close,
            ),
            // Offered only when the link is the incomplete one, and beside Close
            // rather than instead of it: the sharer may still choose to hand over
            // a link that cannot announce itself, and that is their call to make.
            if (state is FileShareLoadSuccess && state.cipherDetailsFailed)
              ModalAction(
                action: () =>
                    context.read<FileShareCubit>().retryCipherDetails(),
                title: appLocalizationsOf(context).tryAgain,
              ),
          ],
        );
      },
    ));
  }
}

class _HelperText extends StatelessWidget {
  const _HelperText(this.text, {required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: ArDriveSpacing.xs),
        child: Text(
          text,
          style: ArDriveTypographyNew.of(context).paragraphSmall(color: color),
        ),
      );
}
