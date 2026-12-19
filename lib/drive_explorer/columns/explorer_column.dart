import 'dart:async';

import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/drive_explorer/columns/columns_logic.dart';
import 'package:ardrive/drive_explorer/columns/explorer_column_row.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/item_menus.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/pages/drive_detail/models/drive_table_columns.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// One folder's column: its rows, read from the local database as the list
/// reads them, in a virtualized list that keeps its own scroll.
///
/// A column is kept by the folder it shows, so a column that stays open
/// through a click in another keeps its rows, its scroll and its stream.
class ExplorerColumn extends StatefulWidget {
  const ExplorerColumn({
    super.key,
    required this.folderId,
    required this.position,
    required this.total,
    required this.drive,
    required this.isOwner,
    required this.hideHidden,
    required this.width,
    required this.strongIds,
    required this.pathFolderId,
    required this.ringedId,
    required this.revealId,
    required this.initialOffset,
    required this.animateIn,
    required this.stillArriving,
    required this.onOffset,
    required this.onVisible,
    required this.onPress,
    required this.onMenuRequested,
    required this.onResize,
    required this.onResizeEnd,
  });

  final String folderId;

  /// Which column this is, from 1, and how many there are: said to a screen
  /// reader with the folder's name.
  final int position;
  final int total;
  final Drive drive;
  final bool isOwner;

  /// Hidden items are left out, as the list leaves them out.
  final bool hideHidden;
  final double width;

  /// Rows drawn as chosen.
  final Set<String> strongIds;

  /// The row that opened the next column, drawn quieter than a chosen one.
  final String? pathFolderId;

  /// The row the keyboard focus ring is drawn on, when it is in this column.
  final String? ringedId;

  /// A row to bring into view when it changes: the one the keyboard moved to.
  final String? revealId;
  final double initialOffset;

  /// Slides in, for a column opened by a click rather than one laid out with
  /// the view.
  final bool animateIn;

  /// The drive is still being read, so an empty folder may be empty only so
  /// far: nothing is said about it.
  final bool stillArriving;

  final void Function(String folderId, double offset) onOffset;

  /// The rows as shown, in order, for the keyboard.
  final void Function(String folderId, List<ArDriveDataTableItem> items)
      onVisible;
  final void Function(ArDriveDataTableItem item, {required bool mouse}) onPress;
  final ValueChanged<ArDriveDataTableItem> onMenuRequested;
  final ValueChanged<double> onResize;
  final VoidCallback onResizeEnd;

  @override
  State<ExplorerColumn> createState() => _ExplorerColumnState();
}

class _ExplorerColumnState extends State<ExplorerColumn>
    with SingleTickerProviderStateMixin {
  StreamSubscription<FolderWithContents>? _subscription;
  FolderWithContents? _contents;
  List<ArDriveDataTableItem> _items = const [];
  bool _failed = false;

  late final ScrollController _scroll;
  late final AnimationController _in;
  Timer? _skeletonTimer;
  bool _showSkeleton = false;
  bool _hover = false;
  bool _dragging = false;
  double _dragStartX = 0;
  double _dragStartWidth = 0;
  bool _revealed = false;

  // What the visible rows were worked out from, so a redraw that changes
  // none of it does not sort again.
  List<ArDriveDataTableItem>? _memoItems;
  bool? _memoHide;
  ({int column, TableSort order})? _memoSort;
  List<ArDriveDataTableItem> _visible = const [];

  @override
  void initState() {
    super.initState();
    _scroll = ScrollController(initialScrollOffset: widget.initialOffset)
      ..addListener(() {
        if (_scroll.hasClients) {
          widget.onOffset(widget.folderId, _scroll.offset);
        }
      });
    _in = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 160),
      value: 1,
    );
    _subscribe();
    // Nothing for the first moments, then quiet placeholder rows: a column
    // that opens from the local database is usually there before they are.
    _skeletonTimer = Timer(const Duration(milliseconds: 150), () {
      if (mounted && _contents == null) setState(() => _showSkeleton = true);
    });
  }

  bool _animationsChecked = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_animationsChecked) return;
    _animationsChecked = true;
    if (widget.animateIn && !MediaQuery.disableAnimationsOf(context)) {
      _in.forward(from: 0);
    }
  }

  void _subscribe() {
    _subscription?.cancel();
    _contents = null;
    _items = const [];
    _failed = false;
    final dao = context.read<DriveDao>();
    _subscription = dao
        .watchFolderContents(widget.drive.id, folderId: widget.folderId)
        .listen(
      (contents) {
        if (!mounted) return;
        _skeletonTimer?.cancel();
        setState(() {
          _contents = contents;
          _items = columnItemsFrom(contents, isOwner: widget.isOwner);
          _failed = false;
        });
      },
      onError: (Object error, StackTrace stack) {
        logger.e('A column could not read its folder', error, stack);
        if (mounted) setState(() => _failed = true);
      },
    );
  }

  @override
  void didUpdateWidget(ExplorerColumn old) {
    super.didUpdateWidget(old);
    if (old.folderId != widget.folderId || old.drive.id != widget.drive.id) {
      _subscribe();
    } else if (old.isOwner != widget.isOwner && _contents != null) {
      _items = columnItemsFrom(_contents!, isOwner: widget.isOwner);
    }
    if (old.revealId != widget.revealId) _revealed = false;
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _skeletonTimer?.cancel();
    _in.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<ArDriveDataTableItem> _visibleRows(BuildContext context) {
    final cubit = context.read<DriveDetailCubit>();
    final sort = cubit.sortForFolder(widget.folderId);
    if (identical(_memoItems, _items) &&
        _memoHide == widget.hideHidden &&
        _memoSort == sort) {
      return _visible;
    }
    var rows = widget.hideHidden
        ? _items.where((i) => !i.isHidden).toList()
        : _items.toList();
    if (sort != null) {
      final l10n = appLocalizationsOf(context);
      rows = sortExplorerRows(
        rows,
        sort.column,
        sort.order,
        typeLabel: (item) => driveTableTypeLabel(
          l10n,
          driveTableType(contentType: item.contentType, name: item.name),
        ),
      );
    }
    _memoItems = _items;
    _memoHide = widget.hideHidden;
    _memoSort = sort;
    return _visible = rows;
  }

  void _revealRow(List<ArDriveDataTableItem> rows) {
    final id = widget.revealId;
    if (_revealed || id == null) return;
    final index = rows.indexWhere((r) => r.id == id);
    if (index < 0) return;
    _revealed = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final position = _scroll.position;
      final top = kColumnListPadding + index * kColumnRowHeight;
      final bottom = top + kColumnRowHeight;
      final viewTop = position.pixels;
      final viewBottom = viewTop + position.viewportDimension;
      double? target;
      if (top < viewTop + kColumnListPadding) {
        target = top - kColumnListPadding;
      } else if (bottom > viewBottom - kColumnListPadding) {
        target = bottom + kColumnListPadding - position.viewportDimension;
      }
      if (target != null) {
        _scroll.jumpTo(target.clamp(0, position.maxScrollExtent));
      }
    });
  }

  /// The width that shows the longest name whole, from what is in the
  /// column, as double-clicking the edge does in Finder.
  double _fitWidth(BuildContext context) {
    final typography = ArDriveTypographyNew.of(context);
    final style = typography.paragraphNormal(fontWeight: ArFontWeight.semiBold);
    var widest = 0.0;
    // A folder of tens of thousands is measured by its first rows: this is
    // done by a double-click, and has to stay quick.
    final names = _visible.length > 2000 ? _visible.sublist(0, 2000) : _visible;
    for (final item in names) {
      final painter = TextPainter(
        text: TextSpan(text: item.name, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      if (painter.width > widest) widest = painter.width;
      painter.dispose();
    }
    return clampColumnWidth(widest.ceilToDouble() + kColumnFitExtra);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = ArDriveTheme.of(context).themeData.colorTokens;
    final rows = _visibleRows(context);
    widget.onVisible(widget.folderId, rows);
    _revealRow(rows);

    final body = _body(context, rows);

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Semantics(
        container: true,
        label: appLocalizationsOf(context).explorerColumnPosition(
          _contents?.folder.name ?? '',
          widget.position,
          widget.total,
        ),
        child: AnimatedBuilder(
          animation: _in,
          builder: (context, child) => Opacity(
            opacity: _in.value,
            child: Transform.translate(
              offset: Offset(-6 * (1 - _in.value), 0),
              child: child,
            ),
          ),
          child: SizedBox(
            width: widget.width,
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border(right: BorderSide(color: tokens.strokeLow)),
              ),
              child: Stack(
                children: [
                  Positioned.fill(child: body),
                  Positioned(
                    top: 0,
                    bottom: 0,
                    right: 0,
                    width: 8,
                    child: KeyedSubtree(
                      key: ValueKey('column-grip-${widget.folderId}'),
                      child: _grip(context, tokens),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, List<ArDriveDataTableItem> rows) {
    final tokens = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);
    final l10n = appLocalizationsOf(context);

    if (_failed) return const SizedBox.shrink();

    if (_contents == null) {
      return _showSkeleton
          ? _Skeleton(color: tokens.strokeLow)
          : const SizedBox.shrink();
    }

    if (rows.isEmpty) {
      // Reading the drive is still going on: this may not be empty yet, and
      // saying so would be a claim.
      if (widget.stillArriving) return const SizedBox.shrink();
      final allHidden = _items.isNotEmpty;
      return Center(
        child: allHidden
            ? TextButton(
                onPressed: () => setShowHiddenItems(context, true),
                child: Text(
                  l10n.showHiddenItems,
                  style: typography.paragraphNormal(color: tokens.textLow),
                ),
              )
            : Text(
                l10n.explorerColumnsEmpty,
                style: typography.paragraphNormal(color: tokens.textLow),
              ),
      );
    }

    return Scrollbar(
      controller: _scroll,
      child: ListView.builder(
        controller: _scroll,
        padding: const EdgeInsets.all(kColumnListPadding),
        itemExtent: kColumnRowHeight,
        itemCount: rows.length,
        itemBuilder: (context, i) {
          final item = rows[i];
          final tone = widget.strongIds.contains(item.id)
              ? ColumnRowTone.chosen
              : item.id == widget.pathFolderId
                  ? ColumnRowTone.path
                  : ColumnRowTone.none;
          return ExplorerColumnRow(
            key: ValueKey(item.id),
            item: item,
            drive: widget.drive,
            tone: tone,
            ringed: widget.ringedId == item.id,
            onPress: widget.onPress,
            onMenuRequested: widget.onMenuRequested,
          );
        },
      ),
    );
  }

  Widget _grip(BuildContext context, ArDriveColorTokens tokens) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: ArDriveTooltip(
        message: appLocalizationsOf(context).explorerColumnsResizeHint,
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          // From where the edge was taken, not from where the slop ended.
          dragStartBehavior: DragStartBehavior.down,
          onHorizontalDragStart: (d) {
            _dragStartX = d.globalPosition.dx;
            _dragStartWidth = widget.width;
            setState(() => _dragging = true);
          },
          onHorizontalDragUpdate: (d) => widget.onResize(
            clampColumnWidth(
                _dragStartWidth + d.globalPosition.dx - _dragStartX),
          ),
          onHorizontalDragEnd: (_) {
            setState(() => _dragging = false);
            widget.onResizeEnd();
          },
          onHorizontalDragCancel: () {
            setState(() => _dragging = false);
            widget.onResizeEnd();
          },
          onDoubleTap: () {
            widget.onResize(_fitWidth(context));
            widget.onResizeEnd();
          },
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: AnimatedOpacity(
                opacity: _hover || _dragging ? 1 : 0,
                duration: const Duration(milliseconds: 120),
                child: Container(
                  width: 4,
                  height: 14,
                  decoration: BoxDecoration(
                    color: tokens.strokeMid,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Quiet placeholder rows, for a column that is taking a moment.
class _Skeleton extends StatelessWidget {
  const _Skeleton({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    const widths = [0.7, 0.5, 0.8, 0.6, 0.45, 0.75, 0.55];
    return Padding(
      padding: const EdgeInsets.all(kColumnListPadding),
      child: Column(
        children: [
          for (final w in widths)
            SizedBox(
              height: kColumnRowHeight,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: FractionallySizedBox(
                    widthFactor: w,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: color,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const SizedBox(height: 12),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
