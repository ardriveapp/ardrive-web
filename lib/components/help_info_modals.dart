import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/show_general_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// Shows a modal with licensing information
Future<void> showLicensingInfoModal({
  required BuildContext context,
}) async {
  final typography = ArDriveTypographyNew.of(context);
  final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
  final l10n = appLocalizationsOf(context);

  showArDriveDialog(
    context,
    content: ArDriveStandardModalNew(
      title: l10n.licensingInfoTitle,
      content: SizedBox(
        width: 450,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.licensingInfoIntro,
              style: typography.paragraphNormal(
                color: colorTokens.textMid,
              ),
            ),
            const SizedBox(height: ArDriveSpacing.lg),
            Text(
              l10n.licensingInfoOptions,
              style: typography.paragraphNormal(
                fontWeight: ArFontWeight.bold,
                color: colorTokens.textHigh,
              ),
            ),
            const SizedBox(height: ArDriveSpacing.sm),
            _buildBulletPoint(
              context,
              'Universal Data License (UDL)',
              l10n.licensingInfoUdl,
            ),
            const SizedBox(height: ArDriveSpacing.xs),
            _buildBulletPoint(
              context,
              'Creative Commons',
              l10n.licensingInfoCreativeCommons,
            ),
            const SizedBox(height: ArDriveSpacing.lg),
            ArDriveNotice(
              type: ArDriveNoticeType.info,
              message: l10n.licensingInfoNotice,
            ),
          ],
        ),
      ),
      actions: [
        ModalAction.close(
          title: l10n.close,
          action: () => Navigator.of(context).pop(),
        ),
      ],
    ),
  );
}

/// Shows a modal explaining keyfile and seed phrase login
Future<void> showKeyfileInfoModal({
  required BuildContext context,
}) async {
  final typography = ArDriveTypographyNew.of(context);
  final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
  final l10n = appLocalizationsOf(context);

  showArDriveDialog(
    context,
    content: ArDriveStandardModalNew(
      title: l10n.keyfileInfoTitle,
      content: SizedBox(
        width: 450,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.keyfileInfoKeyfiles,
              style: typography.paragraphNormal(
                fontWeight: ArFontWeight.bold,
                color: colorTokens.textHigh,
              ),
            ),
            const SizedBox(height: ArDriveSpacing.xs),
            Text(
              l10n.keyfileInfoKeyfilesBody,
              style: typography.paragraphNormal(
                color: colorTokens.textMid,
              ),
            ),
            const SizedBox(height: ArDriveSpacing.md),
            Text(
              l10n.keyfileInfoSeedPhrases,
              style: typography.paragraphNormal(
                fontWeight: ArFontWeight.bold,
                color: colorTokens.textHigh,
              ),
            ),
            const SizedBox(height: ArDriveSpacing.xs),
            Text(
              l10n.keyfileInfoSeedPhrasesBody,
              style: typography.paragraphNormal(
                color: colorTokens.textMid,
              ),
            ),
            const SizedBox(height: ArDriveSpacing.lg),
            ArDriveNotice(
              type: ArDriveNoticeType.warning,
              message: l10n.keyfileInfoWarning,
            ),
          ],
        ),
      ),
      actions: [
        ModalAction.close(
          title: l10n.close,
          action: () => Navigator.of(context).pop(),
        ),
      ],
    ),
  );
}

// Helper widget for bullet points
Widget _buildBulletPoint(
    BuildContext context, String title, String description) {
  final typography = ArDriveTypographyNew.of(context);
  final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

  return Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Container(
          width: 4,
          height: 4,
          decoration: BoxDecoration(
            color: colorTokens.textMid,
            shape: BoxShape.circle,
          ),
        ),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: RichText(
          text: TextSpan(
            children: [
              TextSpan(
                text: '$title: ',
                style: typography.paragraphNormal(
                  fontWeight: ArFontWeight.semiBold,
                  color: colorTokens.textHigh,
                ),
              ),
              TextSpan(
                text: description,
                style: typography.paragraphNormal(
                  color: colorTokens.textMid,
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  );
}
