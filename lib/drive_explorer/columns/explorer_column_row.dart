import 'package:ardrive/drive_explorer/columns/columns_logic.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/publication/presentation/publish_to_web.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// How a row is drawn, in the order of strength: chosen, then on the path to
/// the open folder, then hovered.
enum ColumnRowTone { none, path, chosen }

/// One row of a column: icon, name cut in the middle, the list's badges, a
/// chevron on a folder, and the same menu the list's row has.
///
/// A mouse chooses on press, as Finder does, and a touch on tap, so a touch
/// that turns into a scroll chooses nothing. The double-click is told apart
/// by the column view, which knows the whole view.
class ExplorerColumnRow extends StatefulWidget {
  const ExplorerColumnRow({
    super.key,
    required this.item,
    required this.drive,
    required this.tone,
    required this.ringed,
    required this.onPress,
    required this.onMenuRequested,
  });

  final ArDriveDataTableItem item;
  final Drive drive;
  final ColumnRowTone tone;

  /// Whether the keyboard focus ring is drawn on this row.
  final bool ringed;

  /// A press of the primary button, or a tap.
  final void Function(ArDriveDataTableItem item, {required bool mouse}) onPress;

  /// A right-click: the view chooses the row first when it is not chosen.
  final ValueChanged<ArDriveDataTableItem> onMenuRequested;

  @override
  State<ExplorerColumnRow> createState() => _ExplorerColumnRowState();
}

class _ExplorerColumnRowState extends State<ExplorerColumnRow> {
  final _menu = ArDriveDropdownController();
  bool _hover = false;
  bool _menuOpen = false;
  bool _lastPressWasMouse = false;

  void _rightClick() {
    widget.onMenuRequested(widget.item);
    // The menu is anchored to its button, which is only built while the row
    // is hovered or chosen: open it once this frame has put it there.
    setState(() => _menuOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _menu.open();
    });
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final theme = ArDriveTheme.of(context);
    final tokens = theme.themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);
    final primitives = tokens.primitives;
    final chosen = widget.tone == ColumnRowTone.chosen;
    final onPath = widget.tone == ColumnRowTone.path;

    final Color? fill = chosen
        ? theme.themeData.tableTheme.selectedItemColor
        : onPath
            ? (theme.isDark()
                ? primitives.transparent100_8
                : primitives.transparent900_8)
            : _hover
                ? (theme.isDark()
                    ? primitives.transparent100_4
                    : primitives.transparent900_4)
                : null;

    final isFolder = item is FolderDataTableItem;
    final showMenu = _hover || chosen || _menuOpen;
    final nameStyle = typography.paragraphNormal(
      color: tokens.textHigh,
      // Bold for the choice in the column being worked in, however it was
      // chosen; a path row in an earlier column stays book.
      fontWeight: chosen ? ArFontWeight.semiBold : ArFontWeight.book,
    );

    final content = Row(
      children: [
        _RowIcon(item: item),
        const SizedBox(width: ArDriveSpacing.xs),
        Expanded(
          child: ArDriveTooltip(
            message: item.name,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final scaler = MediaQuery.textScalerOf(context);
                double measure(String text) {
                  final painter = TextPainter(
                    text: TextSpan(text: text, style: nameStyle),
                    textDirection: Directionality.of(context),
                    textScaler: scaler,
                    maxLines: 1,
                  )..layout();
                  final width = painter.width;
                  painter.dispose();
                  return width;
                }

                return Text(
                  fitNameMiddle(
                    item.name,
                    isFile: item is FileDataTableItem,
                    maxWidth: constraints.maxWidth,
                    measure: measure,
                  ),
                  style: nameStyle,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.clip,
                );
              },
            ),
          ),
        ),
        if (item is FolderDataTableItem)
          PublishedToWebMark(
            driveId: item.driveId,
            folderId: item.id,
            leadingGap: ArDriveSpacing.xxs,
          ),
        if (item is FileDataTableItem && item.pinnedDataOwnerAddress != null)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4),
            child: ArDriveIcons.pinNoCircle(size: 14, color: tokens.iconLow),
          ),
        if (isFolder)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4),
            child: ArDriveIcons.carretRight(
              size: 12,
              color: chosen || onPath ? tokens.iconMid : tokens.iconLow,
            ),
          ),
      ],
    );

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Container(
        height: kColumnRowHeight,
        decoration: BoxDecoration(
          color: fill,
          borderRadius: BorderRadius.circular(ArDriveRadius.control),
        ),
        foregroundDecoration: widget.ringed
            ? BoxDecoration(
                borderRadius: BorderRadius.circular(ArDriveRadius.control),
                border: Border.all(color: tokens.textHigh, width: 2),
              )
            : null,
        child: Row(
          children: [
            Expanded(
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (event) {
                  _lastPressWasMouse = event.kind == PointerDeviceKind.mouse;
                  if (!_lastPressWasMouse) return;
                  if (event.buttons == kSecondaryMouseButton) {
                    holdBackBrowserMenu();
                    _rightClick();
                  } else if (event.buttons == kPrimaryMouseButton) {
                    widget.onPress(item, mouse: true);
                  }
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    // A mouse press was handled when it went down.
                    if (!_lastPressWasMouse) {
                      widget.onPress(item, mouse: false);
                    }
                  },
                  child: Semantics(
                    label: item.name,
                    selected: chosen,
                    focused: widget.ringed,
                    button: true,
                    child: ExcludeSemantics(
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(
                          start: ArDriveSpacing.xs,
                        ),
                        child: dimIfHidden(item.isHidden, content),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(
              width: _kMenuSlot,
              child: showMenu
                  ? _RowMenu(
                      item: item,
                      drive: widget.drive,
                      controller: _menu,
                      onOpenChanged: (open) {
                        if (!open && _menuOpen && mounted) {
                          setState(() => _menuOpen = false);
                        }
                      },
                    )
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}

const double _kMenuSlot = 28;

/// A file's or folder's icon: its thumbnail when it has one, as the list's
/// row does, otherwise the icon of its type, with a dot only for an upload
/// still waiting or one that failed.
class _RowIcon extends StatelessWidget {
  const _RowIcon({required this.item});

  final ArDriveDataTableItem item;

  @override
  Widget build(BuildContext context) {
    final tokens = ArDriveTheme.of(context).themeData.colorTokens;
    final item = this.item;
    final hasThumbnail = item is FileDataTableItem &&
        FileTypeHelper.isImage(item.contentType) &&
        item.thumbnail != null;

    if (hasThumbnail) {
      // The list's 30 px tile, scaled to sit in a row of 32.
      return SizedBox.square(
        dimension: 24,
        child: FittedBox(child: DriveExplorerItemTileLeading(item: item)),
      );
    }

    final status = item.fileStatusFromTransactions;
    final dot = status == TransactionStatus.pending ||
        status == TransactionStatus.failed;
    return SizedBox.square(
      dimension: 16,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Center(
            child: item is FolderDataTableItem
                ? ArDriveIcons.folderOutline(size: 16, color: tokens.iconMid)
                : getIconForContentType(item.contentType,
                    size: 16, color: tokens.iconMid),
          ),
          if (dot)
            Positioned(
              right: -2,
              bottom: -2,
              child: FileStatusDot(status: status!),
            ),
        ],
      ),
    );
  }
}

/// The row's menu button: the list's row menu, which the gallery's tile shows
/// too. Built only for a row that shows its button.
class _RowMenu extends StatelessWidget {
  const _RowMenu({
    required this.item,
    required this.drive,
    required this.controller,
    required this.onOpenChanged,
  });

  final ArDriveDataTableItem item;
  final Drive drive;
  final ArDriveDropdownController controller;
  final ValueChanged<bool> onOpenChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = ArDriveTheme.of(context).themeData.colorTokens;
    const height = 48.0;
    return Semantics(
      label: appLocalizationsOf(context).showMenu,
      button: true,
      child: ArDriveDropdown(
        controller: controller,
        onOpenChanged: onOpenChanged,
        height: height,
        anchor: const Aligned(
          follower: Alignment.topRight,
          target: Alignment.bottomRight,
          offset: Offset(0, ArDriveSpacing.xxs),
        ),
        calculateVerticalAlignment: (opensUp) =>
            opensUp ? Alignment.bottomRight : Alignment.topRight,
        items: explorerRowMenuItems(
          context,
          item: item,
          drive: drive,
          height: height,
        ),
        child: Padding(
          padding: const EdgeInsets.all(ArDriveSpacing.xxs),
          child: ArDriveIcons.kebabMenu(size: 16, color: tokens.iconMid),
        ),
      ),
    );
  }
}
