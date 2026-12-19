import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/pages/drive_detail/components/hover_widget.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// The List, Gallery and Columns switch in a folder's bar.
///
/// Joined icon buttons on a wide screen (list, photo grid, columns), as Google
/// Drive has them; on a phone, one icon button that switches between the list
/// and the gallery, since columns do not fit there. The views are named for
/// tooltips and screen readers.
class ExplorerViewSwitch extends StatelessWidget {
  const ExplorerViewSwitch({
    super.key,
    required this.mode,
    required this.onChanged,
    this.compact = false,
    this.offersColumns = true,
  });

  final ExplorerViewMode mode;
  final ValueChanged<ExplorerViewMode> onChanged;
  final bool compact;

  /// Whether the Columns segment is there. Off where the view is not offered,
  /// such as a published page.
  final bool offersColumns;

  @override
  Widget build(BuildContext context) {
    final l10n = appLocalizationsOf(context);
    // A phone draws columns as the list, so that is what it switches from.
    final list = mode.onPhone == ExplorerViewMode.list;

    if (compact) {
      // Shows the view it switches to, labelled as that view.
      return ArDriveIconButton(
        key: const ValueKey('explorer-view-switch-compact'),
        tooltip: list ? l10n.explorerViewGallery : l10n.explorerViewList,
        icon: list ? ArDriveIcons.galleryGrid() : ArDriveIcons.listView(),
        onPressed: () => onChanged(
          list ? ExplorerViewMode.gallery : ExplorerViewMode.list,
        ),
      );
    }

    return ArDriveIconSegmentedControl<ExplorerViewMode>(
      key: const ValueKey('explorer-view-switch'),
      selected: mode,
      onSelected: onChanged,
      segments: [
        ArDriveIconSegment(
          value: ExplorerViewMode.list,
          icon: ArDriveIcons.listView().icon,
          label: l10n.explorerViewList,
        ),
        ArDriveIconSegment(
          value: ExplorerViewMode.gallery,
          icon: ArDriveIcons.galleryGrid().icon,
          label: l10n.explorerViewGallery,
        ),
        if (offersColumns)
          ArDriveIconSegment(
            value: ExplorerViewMode.columns,
            icon: ArDriveIcons.columns().icon,
            label: l10n.explorerViewColumns,
          ),
      ],
    );
  }
}
