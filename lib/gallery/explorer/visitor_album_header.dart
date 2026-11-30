import 'package:ardrive/misc/resources.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// What the header counts for the visible [items] of a folder: every item in
/// it, folders included, as the list does. From rows already loaded; nothing
/// is fetched to count.
int visitorAlbumCount(Iterable<ArDriveDataTableItem> items) =>
    items.where((i) => !i.isHidden).length;

/// The header of a shared public folder opened by someone who is not signed
/// in: its name, what is in it, Download all and Sign in.
///
/// Everything it shows is already loaded; it fetches nothing and calls
/// nothing that needs a wallet. What to do is handed in, so the explorer
/// decides where Sign in goes and what Download all zips.
class VisitorAlbumHeader extends StatelessWidget {
  const VisitorAlbumHeader({
    super.key,
    required this.title,
    required this.count,
    required this.onDownloadAll,
    required this.onSignIn,
  });

  /// The drive's name at its root, the folder's name below it.
  final String title;

  /// The items in the folder; nothing is said when it is 0.
  final int count;
  final VoidCallback onDownloadAll;
  final VoidCallback onSignIn;

  /// Below this width the buttons go under the title, side by side.
  static const double stackBelow = 560;

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    return LayoutBuilder(builder: (context, constraints) {
      final narrow = constraints.maxWidth < stackBelow;
      final size = narrow ? ArDriveButtonSize.large : ArDriveButtonSize.regular;

      final heading = Row(
        children: [
          Image.asset(
            Resources.images.brand.logo1,
            width: 32,
            height: 32,
            excludeFromSemantics: true,
          ),
          const SizedBox(width: ArDriveSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  key: const ValueKey('visitor-album-title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: typography.heading3(
                    color: colors.textHigh,
                    fontWeight: ArFontWeight.bold,
                  ),
                ),
                // A folder of only folders has nothing to count.
                if (count > 0)
                  Text(
                    strings.visitorAlbumItems(count),
                    key: const ValueKey('visitor-album-count'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: typography.paragraphNormal(color: colors.textMid),
                  ),
              ],
            ),
          ),
        ],
      );

      final download = ArDriveButtonNew(
        key: const ValueKey('visitor-album-download'),
        text: strings.visitorAlbumDownloadAll,
        typography: typography,
        variant: ButtonVariant.secondary,
        size: size,
        onPressed: onDownloadAll,
      );
      final signIn = ArDriveButtonNew(
        key: const ValueKey('visitor-album-sign-in'),
        text: strings.visitorAlbumSignIn,
        typography: typography,
        variant: ButtonVariant.primary,
        size: size,
        onPressed: onSignIn,
      );

      if (narrow) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            heading,
            const SizedBox(height: ArDriveSpacing.md),
            Row(
              children: [
                Expanded(child: download),
                const SizedBox(width: ArDriveSpacing.xs),
                Expanded(child: signIn),
              ],
            ),
          ],
        );
      }

      return Row(
        children: [
          Expanded(child: heading),
          const SizedBox(width: ArDriveSpacing.md),
          download,
          const SizedBox(width: ArDriveSpacing.xs),
          signIn,
        ],
      );
    });
  }
}
