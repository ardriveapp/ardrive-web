import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// What the header counts for the [items] of a folder: every item the list
/// shows, folders included. Hidden ones count only while Show hidden items is
/// on ([showHidden]), as the list does. From rows already loaded; nothing is
/// fetched to count.
int visitorAlbumCount(
  Iterable<ArDriveDataTableItem> items, {
  bool showHidden = false,
}) =>
    items.where((i) => showHidden || !i.isHidden).length;

/// The header of a shared public folder opened by someone who is not signed
/// in, on a wide screen: its name, what is in it, and Download all. Signing in
/// is the top bar's Log in; there is one way in.
///
/// Everything it shows is already loaded; it fetches nothing and calls
/// nothing that needs a wallet. What Download all zips is handed in.
class VisitorAlbumHeader extends StatelessWidget {
  const VisitorAlbumHeader({
    super.key,
    required this.title,
    required this.count,
    required this.onDownloadAll,
  });

  /// The drive's name at its root, the folder's name below it.
  final String title;

  /// The items in the folder; nothing is said when it is 0.
  final int count;
  final VoidCallback onDownloadAll;

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    final colors = ArDriveTheme.of(context).themeData.colorTokens;

    return Row(
      children: [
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
              if (count > 0) _CountLine(count: count),
            ],
          ),
        ),
        const SizedBox(width: ArDriveSpacing.md),
        ArDriveButtonNew(
          key: const ValueKey('visitor-album-download'),
          text: strings.visitorAlbumDownloadAll,
          typography: typography,
          variant: ButtonVariant.secondary,
          onPressed: onDownloadAll,
        ),
      ],
    );
  }
}

/// A phone's share of the album header: the count line under the folder's
/// own title, and Download all full width below it. The title is the folder
/// title row's, so it is not said twice.
class VisitorAlbumStrip extends StatelessWidget {
  const VisitorAlbumStrip({
    super.key,
    required this.count,
    required this.onDownloadAll,
  });

  final int count;
  final VoidCallback onDownloadAll;

  @override
  Widget build(BuildContext context) {
    final strings = appLocalizationsOf(context);
    final typography = ArDriveTypographyNew.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ArDriveSpacing.md,
        0,
        ArDriveSpacing.md,
        ArDriveSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (count > 0) ...[
            _CountLine(count: count),
            const SizedBox(height: ArDriveSpacing.sm),
          ],
          ArDriveButtonNew(
            key: const ValueKey('visitor-album-download'),
            text: strings.visitorAlbumDownloadAll,
            typography: typography,
            variant: ButtonVariant.secondary,
            size: ArDriveButtonSize.large,
            onPressed: onDownloadAll,
          ),
        ],
      ),
    );
  }
}

class _CountLine extends StatelessWidget {
  const _CountLine({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) => Text(
        appLocalizationsOf(context).visitorAlbumItems(count),
        key: const ValueKey('visitor-album-count'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: ArDriveTypographyNew.of(context).paragraphNormal(
          color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
        ),
      );
}
