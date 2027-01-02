import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/copyable_share_artifact.dart';
import 'package:ardrive/components/qr_code/qr_code_dialog.dart';
import 'package:ardrive/components/share_warning.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/theme/theme.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// Shares [drive], or - when [folderId] is given - one folder inside it.
///
/// [folderName] is what the dialog shows the sharer they are sharing. Without
/// it a folder share is described by its *drive's* name, which is the wrong
/// thing to confirm before copying a link.
Future<void> promptToShareDrive({
  required BuildContext context,
  required Drive drive,
  String? folderId,
  String? folderName,
}) =>
    showArDriveDialog(
      context,
      content: BlocProvider(
        create: (_) => DriveShareCubit(
          drive: drive,
          folderId: folderId,
          folderName: folderName,
          driveDao: context.read<DriveDao>(),
          profileCubit: context.read<ProfileCubit>(),
        ),
        child: const DriveShareDialog(),
      ),
    );

/// Depends on a provided [DriveShareCubit] for business logic.
class DriveShareDialog extends StatefulWidget {
  const DriveShareDialog({super.key});

  @override
  DriveShareDialogState createState() => DriveShareDialogState();
}

class DriveShareDialogState extends State<DriveShareDialog> {
  /// Copy link and Copy key take one width, so the two rows line up.
  double _copyWidth(BuildContext context) => ArDriveCopyField.labelWidth(
        context,
        [
          appLocalizationsOf(context).copyLink,
          appLocalizationsOf(context).copyAccessKey,
        ],
      );

  @override
  Widget build(BuildContext context) =>
      // The QR code swaps in for the dialog and back; the cubit is untouched.
      QrSwapHost(child: BlocBuilder<DriveShareCubit, DriveShareState>(
        builder: (context, state) {
          final typography = ArDriveTypographyNew.of(context);
          final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

          return ArDriveStandardModalNew(
            width: kLargeDialogWidth,
            // From what was asked for, not from the loaded state: a private
            // folder spends a moment loading its drive's key, and the title
            // said "Share drive" for that moment, or for good if it failed.
            title: context.read<DriveShareCubit>().folderId != null
                ? appLocalizationsOf(context).shareFolderWithOthers
                : appLocalizationsOf(context).shareDriveWithOthers,
            scrollableContent: true,
            // The way out in every state, loading and failing too.
            hasCloseButton: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (state is DriveShareLoadInProgress)
                  const Center(
                      child: ArDriveSpinner(size: ArDriveSpinnerSize.large))
                else if (state is DriveShareLoadSuccess) ...{
                  // What is being shared, confirmed before the sharer copies
                  // anything. Not the modal's `description`, which it only
                  // renders when there is no `content` - so this dialog never
                  // showed one.
                  Padding(
                    padding: const EdgeInsets.only(bottom: ArDriveSpacing.md),
                    child: Text(
                      state.folderName ?? state.drive.name,
                      style: typography.paragraphNormal(
                        fontWeight: ArFontWeight.semiBold,
                        color: colorTokens.textHigh,
                      ),
                    ),
                  ),
                  CopyableShareArtifact(
                    label: appLocalizationsOf(context).shareFileLinkLabel,
                    text: state.driveShareLink.toString(),
                    copyLabel: appLocalizationsOf(context).copyLink,
                    revealLabel:
                        appLocalizationsOf(context).shareDriveRevealLink,
                    // Only a link the sharer chose to embed the key in holds
                    // a secret. A keyless link - the default - is not worth
                    // hiding, and hiding it would suggest it is dangerous to
                    // share, which is the opposite of the point.
                    isSecret: state.keyIsInLink,
                    alignsWithSecret: state.hasSeparateKeyArtifact,
                    // One width for a private drive's Copy whichever way the
                    // key goes, so the QR control stays where it is when it
                    // changes.
                    copyLabelWidth:
                        state.drive.isPrivate ? _copyWidth(context) : null,
                    onShowQrCode: () => QrSwapScope.show(
                      context,
                      QrRequest(
                        link: state.driveShareLink.toString(),
                        title: state.folderName ?? state.drive.name,
                        needsAccessKey: state.hasSeparateKeyArtifact,
                      ),
                    ),
                    qrFocusNode: QrSwapScope.maybeOf(context)?.focusNode,
                    reservesQrSlot: state.hasSeparateKeyArtifact,
                  ),
                  if (state.hasSeparateKeyArtifact) ...{
                    const SizedBox(height: ArDriveSpacing.md),
                    CopyableShareArtifact(
                      label:
                          appLocalizationsOf(context).shareDriveAccessKeyLabel,
                      text: state.driveKeyBase64!,
                      copyLabel: appLocalizationsOf(context).copyAccessKey,
                      revealLabel:
                          appLocalizationsOf(context).shareFileRevealKey,
                      isSecret: true,
                      isKey: true,
                      copyLabelWidth: _copyWidth(context),
                      reservesQrSlot: true,
                    ),
                    _HelperText(
                      appLocalizationsOf(context).shareDriveSendKeySeparately,
                      color: colorTokens.textLow,
                    ),
                  },
                  if (state.drive.isPrivate) ...{
                    const SizedBox(height: ArDriveSpacing.md),
                    ArDriveCheckBox(
                      // Follows the cubit's answer as it changes.
                      checked: state.keyIsInLink,
                      title: state.isFolder
                          ? appLocalizationsOf(context)
                              .shareFolderIncludeKeyInLink
                          : appLocalizationsOf(context)
                              .shareDriveIncludeKeyInLink,
                      titleStyle: typography.paragraphNormal(
                        color: colorTokens.textMid,
                      ),
                      onChange: (value) =>
                          context.read<DriveShareCubit>().setKeyIsInLink(
                                value,
                              ),
                    ),
                    if (state.keyIsInLink)
                      ShareWarning(
                        // There is no folder key: a folder in a private
                        // drive is opened with the drive's key, which opens
                        // the rest of the drive too. A folder share must say
                        // so, or it reads as sharing only the folder.
                        state.isFolder
                            ? appLocalizationsOf(context)
                                .shareFolderKeyInLinkWarning(state.drive.name)
                            : appLocalizationsOf(context)
                                .shareDriveKeyInLinkWarning,
                      ),
                  },
                  // With the key in the link, the warning above already says
                  // what the link opens. A notice under it only repeated it,
                  // and in larger type than the warning itself.
                  if (!state.keyIsInLink) ...{
                    const SizedBox(height: ArDriveSpacing.md),
                    Text(
                      // A keyless private link does *not* grant access on
                      // its own, so it must not be described as though it
                      // does - that copy predates the key ever being
                      // optional.
                      _notice(context, state),
                      // Guidance, not the headline. As `paragraphLarge` it
                      // was the largest text in a dialog whose actual
                      // subject is the two fields above it.
                      style: typography.paragraphNormal(
                        color: colorTokens.textMid,
                      ),
                    ),
                  },
                } else if (state is DriveShareLoadFail)
                  ArDriveNotice(
                    type: ArDriveNoticeType.error,
                    message: appLocalizationsOf(context).shareDriveFailure,
                  ),
              ],
            ),
            actions: [
              if (state is DriveShareLoadFail) ...[
                ModalAction.close(
                  action: () => Navigator.pop(context),
                  title: appLocalizationsOf(context).cancel,
                ),
                ModalAction(
                  action: () =>
                      context.read<DriveShareCubit>().loadDriveShareDetails(),
                  title: appLocalizationsOf(context).tryAgain,
                ),
              ],
              if (state is DriveShareLoadSuccess)
                ModalAction(
                  action: () => Navigator.pop(context),
                  title: appLocalizationsOf(context).doneEmphasized,
                )
            ],
          );
        },
      ));

  /// What the link grants on its own, said of the folder when it names one.
  /// Not shown with the key in the link, where the warning says it.
  String _notice(BuildContext context, DriveShareLoadSuccess state) {
    final l10n = appLocalizationsOf(context);

    if (state.drive.isPublic) {
      return state.isFolder
          ? l10n.shareFolderPublicNotice
          : l10n.anyoneCanAccessThisDrivePublic;
    }
    return state.isFolder
        ? l10n.shareFolderKeylessNotice(state.drive.name)
        : l10n.shareDriveKeylessNotice;
  }
}

/// A line of guidance under the control it belongs to.
///
/// Same treatment as the file share dialog's, so the two dialogs read as one
/// design rather than two.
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
