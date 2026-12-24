import 'dart:async';
import 'dart:math';

import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

class TableColumn {
  TableColumn(
    this.title,
    this.size, {
    required this.index,
    this.isVisible = true,
    this.canHide = true,
    this.textStyle,
  });

  final String title;
  final int size;
  final bool isVisible;
  final int index;
  final bool canHide;
  final TextStyle? textStyle;
}

class TableRowWidget {
  TableRowWidget(this.row);

  final List<Widget> row;
}

/// The table's side margin, inside which the header, the rows' content and
/// the page indicator sit. A row's fill reaches past it to the card's edges.
const double _tablePadding = 16;

class ArDriveDataTable<T extends IndexedItem> extends StatefulWidget {
  final List<TableColumn> columns;
  final List<T> rows;
  final TableRowWidget Function(T row) buildRow;
  final Widget Function(T row)? leading;
  final Widget Function(T row)? trailing;

  /// The width [trailing] needs for [row]. The table reserves the widest of
  /// all rows, so every row and the header keep their columns aligned. Absent,
  /// the slot is [defaultTrailingWidth] wide.
  final double Function(T row)? trailingWidth;

  /// The width of the [trailing] slot when [trailingWidth] is absent.
  static const double defaultTrailingWidth = 100;

  /// A row's height: the list pages' (`ListTableRow`), 14 above and below a
  /// 21 px line, so a row reads the same in the explorer as on Your drives.
  static const double rowHeight = 49;
  final int Function(T a, T b) Function(int columnIndex)? sort;
  final List<T> Function(List<T> rows, int columnIndex, TableSort sortOrder)?
      sortRows;

  /// Called with the zero-based page whenever the page on screen changes,
  /// including the page a [revealRow] lands on when the table is built.
  final Function(int page)? onChangePage;

  /// How many rows a page holds. Defaults to the first of
  /// [rowsPerPageOptions]. The table applies a choice from its own picker at
  /// once and reports it with [onRowsPerPageChanged]; a new value passed in
  /// later is applied too, keeping the first row on screen in view.
  final int? rowsPerPage;

  /// The sizes the rows-per-page picker offers, smallest first. The footer is
  /// only shown when there are more rows than the smallest of them.
  final List<int> rowsPerPageOptions;
  final void Function(int rowsPerPage)? onRowsPerPageChanged;
  final String rowsPerPageText;

  /// The footer's "1-25 of 312". Given the one-based first and last row on
  /// screen and the total.
  final String Function(int first, int last, int total)? pageRangeText;
  final String previousPageText;
  final String nextPageText;

  /// The name of the button that chooses which columns show, for its
  /// tooltip and a screen reader.
  final String columnsText;

  /// View options listed under the columns in that same menu, such as
  /// showing hidden items: Finder's view menu, one place for how the table
  /// looks.
  final List<ViewOption> viewOptions;

  /// What a screen reader says for a page button, given the one-based page.
  final String Function(int page)? pageText;
  final Function(List<MultiSelectBox<T>> selectedRows)? onSelectedRows;
  final Function(T row)? onRowTap;

  /// Opening a row, as a file manager means it: a double-click, a single tap
  /// on a touch screen, or Enter on the selected row.
  ///
  /// When this is given, a click only selects - [onRowTap] - and opening is a
  /// separate act. Without it the table behaves as it always has, so the
  /// dialogs that draw one to pick a row are unaffected.
  final void Function(T row)? onRowOpen;

  /// Whether a mouse click opens a row, as a tap on a touch screen does,
  /// rather than only selecting it. For a page people browse rather than a
  /// file manager. Needs [onRowOpen].
  ///
  /// The second click of a habitual double-click opens nothing: not the row
  /// again, and not whatever row it lands on in the table that opening a
  /// folder put in this one's place.
  final bool clickOpens;
  final Function(bool onChangeMultiSelecting)? onChangeMultiSelecting;
  final bool forceDisableMultiSelect;
  final bool lockMultiSelect;

  /// A hairline under the column headings, so rows scrolling up beneath
  /// them are seen to pass under an edge rather than being cut short.
  final bool headerDivider;

  /// With one page there are no pages to choose, and the footer is left out,
  /// so the last row met the table's edge with nothing under it. This keeps
  /// the footer's range ("1-15 of 15") there instead.
  final bool countOnOnePage;
  final T? selectedRow;
  final Function(TableColumn)? onChangeColumnVisibility;

  /// The zero-based page to open on, clamped to the pages there are.
  final int? initialPage;

  /// A row to open on: when the table is built, the page holding it is shown
  /// instead of [initialPage], and reported through [onChangePage].
  final T? revealRow;

  /// Where the list starts scrolled to when the table is built, for a table
  /// rebuilt in place. Applied only to the page [initialPage] chose.
  final double? initialScrollOffset;

  /// Called as the list scrolls with how far it is scrolled, so the next
  /// table built for the same rows can be given it back. Reported as it
  /// happens rather than as the table is taken down, because a table rebuilt
  /// in place - after a sync - is built before the old one is taken down.
  final void Function(double offset)? onScrollOffsetSaved;

  /// The column sort to open with, for a table rebuilt in place. Both or
  /// neither: a column with no order is not a sort.
  final int? initialSortColumn;
  final TableSort? initialSortOrder;

  /// Called when the reader picks a sort from a column header, so the next
  /// table built for the same rows can be given it back. The sort lives in
  /// this table's state, and a rename, an upload or a hide rebuilds the
  /// table - which put the list back in the order it was handed over in.
  final void Function(int column, TableSort order)? onSortChanged;

  /// Slivers placed above the table, in the table's own scroll, so that what
  /// they hold moves with the rows. With these the table is one scroll view:
  /// they come first, then the column headings, pinned, under whatever
  /// [pinnedInset] the leading slivers keep at the top, then the rows and the
  /// page indicator, in the same card.
  ///
  /// The first of them must be a [SliverCollapsingHeader] given
  /// [leadingExtent], which lets a list shorter than the window still scroll
  /// far enough to collapse it.
  final List<Widget>? leadingSlivers;
  final CollapsingHeaderExtent? leadingExtent;

  /// What the leading slivers pin over the top of the window.
  final double pinnedInset;

  /// Scrollable room after the last row, for something floating over the
  /// table's foot. Always the same, so the viewport never jumps.
  final double bottomPadding;

  /// Wraps the scrolling rows, and only them, in the layout with no leading
  /// slivers: the page controls under the rows stay outside it. For
  /// something that floats over the rows' foot, such as a notice, which must
  /// not cover the page buttons. With leading slivers the footer scrolls with
  /// the rows, and the caller wraps the whole table.
  final Widget Function(Widget body)? wrapBody;

  const ArDriveDataTable({
    super.key,
    required this.columns,
    required this.buildRow,
    required this.rows,
    this.leading,
    this.trailing,
    this.trailingWidth,
    this.sort,
    this.onChangePage,
    this.rowsPerPage,
    this.rowsPerPageOptions = const [25, 50, 100],
    this.onRowsPerPageChanged,
    required this.rowsPerPageText,
    this.pageRangeText,
    this.previousPageText = 'Previous page',
    this.nextPageText = 'Next page',
    this.columnsText = 'Columns',
    this.viewOptions = const [],
    this.pageText,
    this.sortRows,
    this.onSelectedRows,
    this.onRowTap,
    this.onRowOpen,
    this.clickOpens = false,
    this.onChangeMultiSelecting,
    this.forceDisableMultiSelect = false,
    this.lockMultiSelect = false,
    this.headerDivider = false,
    this.countOnOnePage = false,
    this.selectedRow,
    this.onChangeColumnVisibility,
    this.initialPage,
    this.revealRow,
    this.initialScrollOffset,
    this.onScrollOffsetSaved,
    this.initialSortColumn,
    this.initialSortOrder,
    this.onSortChanged,
    this.leadingSlivers,
    this.leadingExtent,
    this.pinnedInset = 0,
    this.bottomPadding = 0,
    this.wrapBody,
  }) : assert(leadingSlivers == null || leadingExtent != null);

  @override
  State<ArDriveDataTable> createState() => _ArDriveDataTableState<T>();
}

enum TableSort { asc, desc }

/// A checkbox in a table's columns menu that is not a column. See
/// [ArDriveDataTable.viewOptions].
class ViewOption {
  const ViewOption({
    required this.label,
    required this.checked,
    required this.onChanged,
    this.key,
  });

  final String label;
  final bool checked;
  final ValueChanged<bool> onChanged;
  final Key? key;
}

abstract class IndexedItem extends Equatable {
  const IndexedItem(this.index);

  final int index;
}

class _ArDriveDataTableState<T extends IndexedItem>
    extends State<ArDriveDataTable<T>> {
  late List<T> _cachedRows;
  late List<T> _currentPage;
  final List<MultiSelectBox<T>> _multiSelectBoxes = [];
  T? _selectedItem;
  List<TableColumn> _columns = [];

  /// A copy of the columns the caller last passed. A copy, because a caller
  /// that changes its list in place passes the same list again, and the old
  /// widget's list would already hold the change.
  List<TableColumn> _callerColumns = [];

  late final ScrollController _scrollController;

  /// A row [ArDriveDataTable.revealRow] opened on, until it is scrolled into
  /// view: its page is shown from the top, and the row can be below the fold.
  T? _scrollToRow;
  final _scrollToRowKey = GlobalKey(debugLabel: 'revealed row');

  late int _selectedPage;
  late int _numberOfItemsPerPage;
  int? _sortedColumn;
  bool _isMultiSelectingWithLongPress = false;

  TableSort? _tableSort;

  bool _isCtrlPressed = false;

  /// The pointer behind the tap being handled, read on the way down. Null
  /// when the tap came from no pointer at all - Enter or Space on a focused
  /// row, or a screen reader - and those open, since opening is what they ask
  /// for.
  PointerDeviceKind? _tapKind;

  final _doubleClick = ArDriveDoubleClick<T>();

  /// Running for a double-click's length after this table is built, when a
  /// click opens. A click that opened a folder replaced the table it landed
  /// on with this one, so a second click this soon finished that double-click
  /// and is not a click of its own.
  Timer? _justBuilt;

  /// Where Enter is heard. A click on a row puts focus here, so Enter opens
  /// the row just clicked even if the search box had focus a moment before,
  /// and a button focused anywhere else keeps Enter for itself.
  final _focusNode = FocusNode(debugLabel: 'ArDriveDataTable');
  int? _shiftSelectionStartIndex;

  bool get _isMultiSelecting => ArDriveMultiSelect.isSelecting(
        longPressed: _isMultiSelectingWithLongPress,
        anyTicked: _multiSelectBoxes
            .any((element) => element.selectedItems.isNotEmpty),
        keyHeld: _isCtrlPressed,
      );

  @override
  void initState() {
    super.initState();
    _cachedRows = widget.rows;
    _numberOfItemsPerPage = _validRowsPerPage(widget.rowsPerPage);

    // Sorted before the page is chosen, so [initialPage] and [revealRow] count
    // against the order the reader will see.
    if (widget.initialSortColumn != null && widget.initialSortOrder != null) {
      _sortedColumn = widget.initialSortColumn;
      _tableSort = widget.initialSortOrder;
      _cachedRows = _sorted(_cachedRows, _sortedColumn!);
    }

    // The page to open on: the one holding [revealRow] if there is one,
    // otherwise [initialPage]. Clamped, because a page number outlives the
    // rows it was counted against: a folder can shrink between visits.
    final revealIndex =
        widget.revealRow == null ? -1 : _cachedRows.indexOf(widget.revealRow!);
    final revealing = revealIndex >= 0;
    _selectedPage = _clampPage(
      revealing
          ? revealIndex ~/ _numberOfItemsPerPage
          : widget.initialPage ?? 0,
    );

    _scrollController = ScrollController(
      initialScrollOffset: !revealing && widget.initialScrollOffset != null
          ? widget.initialScrollOffset!
          : 0,
    )..addListener(_reportScrollOffset);

    _currentPage = _rowsOfPage(_selectedPage);

    if (widget.revealRow != null) {
      // Told even when the row was not found, so a caller waiting to hear
      // that the reveal was handled is never left waiting.
      final page = _selectedPage;
      _scrollToRow = revealing ? widget.revealRow : null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.onChangePage?.call(page);
        _scrollRevealedRowIntoView();
      });
    }

    if (widget.clickOpens) {
      _justBuilt = Timer(kDoubleTapTimeout, () {});
    }

    HardwareKeyboard.instance.addHandler(_handleKeyDownEvent);
    HardwareKeyboard.instance.addHandler(_handleEscapeKey);
    HardwareKeyboard.instance.addHandler(_handleSelectAllShortcut);

    _columns = List.of(widget.columns);
    _callerColumns = List.of(widget.columns);
  }

  // These handlers are global, so without this they outlived the table: the
  // select-all shortcut would go on calling setState on a table the reader had
  // already left.
  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleKeyDownEvent);
    HardwareKeyboard.instance.removeHandler(_handleEscapeKey);
    HardwareKeyboard.instance.removeHandler(_handleSelectAllShortcut);
    _scrollController
      ..removeListener(_reportScrollOffset)
      ..dispose();
    _doubleClick.dispose();
    _justBuilt?.cancel();
    _focusNode.dispose();
    super.dispose();
  }

  void _reportScrollOffset() {
    if (_scrollController.hasClients) {
      widget.onScrollOffsetSaved?.call(_scrollController.offset);
    }
  }

  /// Enter opens the selected row, as it does in any file manager.
  ///
  /// Heard only while focus is in the table, which a click on a row puts it.
  /// That rules out, without listing them, every place Enter means something
  /// else: a text field, a dialog, a button focused elsewhere. The table's
  /// other shortcuts are global handlers; this one is not, because Enter is
  /// the key everything else also wants.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final onRowOpen = widget.onRowOpen;
    final selected = _selectedItem;

    // Space ticks the chosen row's box, as a file manager's does: the table is
    // the Tab stop, not a box per row. Only when the table itself has focus,
    // so Space on select-all still ticks select-all.
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.space &&
        node.hasPrimaryFocus &&
        selected != null &&
        _currentPage.contains(selected) &&
        !widget.lockMultiSelect) {
      _onChangeItemCheck(
        row: selected,
        index: selected.index,
        value: !getMultiSelectBox()
            .selectedItems
            .any((r) => r.index == selected.index),
      );
      return KeyEventResult.handled;
    }

    // Like Space, only when the table itself has focus: a button inside it,
    // such as one in a collapsing header, takes its own Enter.
    if (onRowOpen == null ||
        selected == null ||
        _isMultiSelecting ||
        !node.hasPrimaryFocus ||
        event is! KeyDownEvent ||
        (event.logicalKey != LogicalKeyboardKey.enter &&
            event.logicalKey != LogicalKeyboardKey.numpadEnter)) {
      return KeyEventResult.ignored;
    }

    // Only a row that is on screen, which means on this page. Entering a
    // folder leaves it as the explorer's selection, so without this Enter
    // would enter the folder the reader is already in, again; and a row
    // chosen on one page is still selected after the reader moves to another.
    if (!_currentPage.contains(selected)) {
      return KeyEventResult.ignored;
    }

    onRowOpen(selected);
    return KeyEventResult.handled;
  }

  /// A plain tap on a row: select it, or open it, or both.
  void _onRowTapped(T row) {
    final kind = _tapKind;
    _tapKind = null;

    final onRowOpen = widget.onRowOpen;
    final clickOpens = onRowOpen != null && widget.clickOpens;

    // A second click on the row a first one just selected: that is a
    // double-click, and it opens. It does not select again on the way. Where
    // a click opens, the first click already did.
    if (onRowOpen != null && _doubleClick.completes(row)) {
      if (!clickOpens) onRowOpen(row);
      return;
    }

    if (clickOpens && (_justBuilt?.isActive ?? false)) {
      return;
    }

    setState(() {
      _selectedItem = row;
    });
    widget.onRowTap?.call(row);

    if (onRowOpen == null) {
      return;
    }

    _focusNode.requestFocus();

    if (clickOpens) {
      // Armed, not reset, so a second click on this row opens nothing more.
      _doubleClick.arm(row);
      onRowOpen(row);
      return;
    }

    if (ArDriveDoubleClick.tapOpens(kind)) {
      _doubleClick.reset();
      onRowOpen(row);
      return;
    }

    _doubleClick.arm(row);
  }

  void openMultiSelectBox() {
    if (!_multiSelectBoxes.any((element) => element.page == _selectedPage)) {
      _multiSelectBoxes.add(
        MultiSelectBox(
          selectedItems: [],
          page: _selectedPage,
        ),
      );
    }
  }

  MultiSelectBox<T> getMultiSelectBox() {
    if (!_multiSelectBoxes.any((element) => element.page == _selectedPage)) {
      openMultiSelectBox();
    }

    return _multiSelectBoxes.firstWhere(
      (element) => element.page == _selectedPage,
    );
  }

  static bool _sameColumns(List<TableColumn> a, List<TableColumn> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i].title != b[i].title ||
          a[i].isVisible != b[i].isVisible ||
          a[i].index != b[i].index ||
          a[i].size != b[i].size) {
        return false;
      }
    }
    return true;
  }

  int _validRowsPerPage(int? rowsPerPage) {
    if (rowsPerPage != null && rowsPerPage > 0) {
      return rowsPerPage;
    }
    return widget.rowsPerPageOptions.isEmpty
        ? 25
        : widget.rowsPerPageOptions.first;
  }

  /// Applies a new page size, keeping the first row on screen in view.
  void _applyRowsPerPage(int newItemsPerPage) {
    if (newItemsPerPage == _numberOfItemsPerPage) {
      return;
    }

    final firstRowOnScreen = _selectedPage * _numberOfItemsPerPage;
    final hadSelection =
        _multiSelectBoxes.any((box) => box.selectedItems.isNotEmpty);

    setState(() {
      _numberOfItemsPerPage = newItemsPerPage;

      // Selections are kept per page, and every page has just changed.
      _multiSelectBoxes.clear();
      _isMultiSelectingWithLongPress = false;
      _shiftSelectionStartIndex = null;
    });

    if (hadSelection) {
      _afterBuild(() => widget.onSelectedRows?.call([]));
    }

    selectPage(firstRowOnScreen ~/ newItemsPerPage);
  }

  /// A size chosen from the footer's picker.
  ///
  /// Reported before it is applied, so a listener that counts pages in rows
  /// already knows the new size when it hears the page that follows.
  void _onRowsPerPageChosen(int newItemsPerPage) {
    widget.onRowsPerPageChanged?.call(newItemsPerPage);
    _applyRowsPerPage(newItemsPerPage);
  }

  void _toggleColumnVisibility(int index) {
    setState(() {
      final column = TableColumn(
        _columns[index].title,
        _columns[index].size,
        isVisible: !_columns[index].isVisible,
        index: _columns[index].index,
      );
      _columns[index] = column;
      widget.onChangeColumnVisibility?.call(column);
    });
  }

  int get _pageCount => _cachedRows.isEmpty
      ? 1
      : (_cachedRows.length / _numberOfItemsPerPage).ceil();

  int _clampPage(int page) => page.clamp(0, _pageCount - 1);

  List<T> _rowsOfPage(int page) {
    final start = page * _numberOfItemsPerPage;
    final end = start + _numberOfItemsPerPage;
    return _cachedRows.sublist(
      start.clamp(0, _cachedRows.length),
      end.clamp(0, _cachedRows.length),
    );
  }

  void clearSelection() {
    widget.onSelectedRows?.call([]);
    _multiSelectBoxes.clear();
    _isMultiSelectingWithLongPress = false;
    _isCtrlPressed = false;
    _shiftSelectionStartIndex = null;
  }

  @override
  void didChangeDependencies() {
    if (mounted) {
      if (getMultiSelectBox().selectedItems.isEmpty) {
        widget.onChangeMultiSelecting!(false);
      }
    }

    super.didChangeDependencies();
  }

  @override
  void didUpdateWidget(oldWidget) {
    super.didUpdateWidget(oldWidget);

    // The columns follow the caller. They were read once, when the table was
    // built, so a column the caller hid as the table narrowed - opening the
    // details panel, or a smaller window - stayed in every row, and the rows
    // squeezed their cells into a letter's width while the header hid it.
    // Only a change in what the caller passes counts: a column the reader
    // hid from the table's own menu stays hidden for a caller that does not
    // pass it back.
    if (!_sameColumns(widget.columns, _callerColumns)) {
      _columns = List.of(widget.columns);
      _callerColumns = List.of(widget.columns);
    }

    if (widget.rowsPerPage != oldWidget.rowsPerPage &&
        widget.rowsPerPage != null) {
      _applyRowsPerPage(_validRowsPerPage(widget.rowsPerPage));
    }

    if (oldWidget != widget) {
      if (widget.selectedRow != _selectedItem) {
        setState(() {
          _selectedItem = widget.selectedRow;
        });
      }

      if (widget.forceDisableMultiSelect && _isMultiSelecting) {
        clearSelection();
      }

      // The caller's rows, whenever they are new rows. This used to wait for
      // the number of rows to change, and a row can change without that: a
      // new version of a file is the same row with a new size, and the table
      // went on drawing the old one until something was added or removed.
      //
      // New rows, not a new list: the file list copies its rows into a new
      // list on every build, and a rebuild that changed nothing has no work
      // to do here beyond what it always did.
      final rowsChanged = !_sameRowObjects(widget.rows, oldWidget.rows);

      if (rowsChanged) {
        final currentMultiSelectBox = getMultiSelectBox();

        // Rows compare by id, so a selection carries over to the new copies
        // of the same rows. One that is gone is dropped from it: looking it
        // up threw.
        if (currentMultiSelectBox.selectedItems.isNotEmpty &&
            !widget.lockMultiSelect) {
          final temp = <T>[];

          for (final row in currentMultiSelectBox.selectedItems) {
            final index = widget.rows.indexWhere((element) => element == row);
            if (index >= 0) {
              temp.add(widget.rows[index]);
            }
          }

          final dropped =
              temp.length != currentMultiSelectBox.selectedItems.length;
          currentMultiSelectBox.clear();
          currentMultiSelectBox.addAll(temp);
          // A ticked row that left the list (moved, hidden) leaves the
          // caller's selection too, or its bulk actions would act on it.
          if (dropped) {
            _afterBuild(() => widget.onSelectedRows?.call(_multiSelectBoxes));
          }
        }

        // The selected row too, or Enter opens the copy it replaced: a file
        // at its old version.
        final selected = _selectedItem;
        if (selected != null) {
          final index = widget.rows.indexWhere((row) => row == selected);
          _selectedItem = index >= 0 ? widget.rows[index] : null;
        }

        _cachedRows = widget.rows;
      }

      // In the order the reader picked from a column header, not the order
      // the rows were handed over in. A folder filling during a sync passes
      // through here on every batch that adds a row, and taking the rows as
      // given flipped the list between the two orders under the pointer.
      if (_sortedColumn != null) {
        _sortRows(_sortedColumn!);
      } else if (rowsChanged) {
        // The same page, or the last one if the rows it showed are gone.
        selectPage(_selectedPage);
      }
    }
  }

  /// Whether [a] and [b] hold the very same row objects, in the same order.
  ///
  /// Not `==`: rows compare by id, so a row that changed is equal to the one
  /// it replaces.
  static bool _sameRowObjects<R>(List<R> a, List<R> b) {
    if (identical(a, b)) {
      return true;
    }
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) {
        return false;
      }
    }
    return true;
  }

  /// Whether a key is the table's to take: not while a dialog is on top, nor
  /// while a text field has focus, where Esc and select all mean its own.
  bool get _keysAreTables {
    if (!mounted) return false;
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    final focus = FocusManager.instance.primaryFocus?.context;
    return focus == null ||
        focus.findAncestorWidgetOfExactType<EditableText>() == null &&
            focus.widget is! EditableText;
  }

  bool _handleEscapeKey(KeyEvent event) {
    if (_keysAreTables) {
      if (HardwareKeyboard.instance
          .isLogicalKeyPressed(LogicalKeyboardKey.escape)) {
        setState(() {
          clearSelection();

          if (widget.onChangeMultiSelecting != null) {
            widget.onChangeMultiSelecting!(false);
          }
        });
        return true;
      }
    }
    return false;
  }

  /// Selects all items c=with ctrl / command + a
  bool _handleSelectAllShortcut(KeyEvent event) {
    if (_keysAreTables &&
        HardwareKeyboard.instance
            .isLogicalKeyPressed(LogicalKeyboardKey.keyA) &&
        _isCtrlPressed) {
      _selectAllItemsInPage();
      return true;
    }
    return false;
  }

  bool _handleKeyDownEvent(KeyEvent event) {
    if (mounted &&
        !widget.lockMultiSelect &&
        (AppPlatform.isWindows() || widget.onChangeMultiSelecting != null)) {
      setState(() {
        _isCtrlPressed = ArDriveMultiSelect.keyPressed;
        widget.onChangeMultiSelecting!(_isMultiSelecting);
      });
    }
    return false;
  }

  void _selectMultiSelectItem(T item, int index, bool select) {
    if (widget.lockMultiSelect) {
      return;
    }

    setState(() {
      if (!_multiSelectBoxes.any((element) => element.page == _selectedPage)) {
        _multiSelectBoxes.add(
          MultiSelectBox(
            selectedItems: [],
            page: _selectedPage,
          ),
        );
      }

      final multiselectBox = getMultiSelectBox();

      if (_isCtrlPressed) {
        if (multiselectBox.selectedItems.contains(item)) {
          multiselectBox.remove(item);
        } else {
          multiselectBox.add(item);
        }
      } else if (HardwareKeyboard.instance.logicalKeysPressed
          .contains(LogicalKeyboardKey.shiftLeft)) {
        if (_shiftSelectionStartIndex != null) {
          final startIndex = _shiftSelectionStartIndex!;
          final endIndex = index;
          final start = startIndex < endIndex ? startIndex : endIndex;
          final end = startIndex > endIndex ? startIndex : endIndex;
          multiselectBox.selectedItems.clear();

          for (int i = start; i <= end; i++) {
            multiselectBox.add(_currentPage[i]);
          }
        } else {
          _shiftSelectionStartIndex = index;
          multiselectBox.selectedItems.clear();
          multiselectBox.add(item);
        }
      } else {
        _shiftSelectionStartIndex = null;
        if (select) {
          multiselectBox.add(item);
        } else {
          multiselectBox.remove(item);
        }
      }
    });

    widget.onSelectedRows?.call(_multiSelectBoxes);
  }

  void _selectAllItemsInPage() {
    if (widget.lockMultiSelect) {
      return;
    }

    final multiselectPage = getMultiSelectBox();

    setState(() {
      multiselectPage.addAll(_currentPage);
    });

    widget.onSelectedRows?.call(_multiSelectBoxes);
  }

  @override
  Widget build(BuildContext context) {
    // Once per build, for the header and every row to read the same value.
    final trailingSlot = _trailingSlotWidth();

    final columns = List.generate(
      _columns.length,
      (index) => _buildSingleColumn(
        column: _columns[index],
        index: index,
      ),
      growable: false,
    );

    EdgeInsets getPadding() {
      double rightPadding = 0;
      double leftPadding = 0;

      if (widget.leading != null) {
        leftPadding = 45;
      } else {
        leftPadding = 5;
      }
      if (widget.trailing != null) {
        rightPadding = 20;
      } else {
        rightPadding = 20;
      }

      return EdgeInsets.only(left: leftPadding, right: rightPadding);
    }

    final headerRow = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: _tablePadding,
      ),
      child: Row(
        children: [
          _masterMultiselectCheckBox(),
          Flexible(
            child: AnimatedPadding(
              duration: const Duration(milliseconds: 300),
              padding: getPadding(),
              child: Row(
                children: [
                  ...columns,
                  // 10 less than the trailing slot, as the 90 was
                  // beside its 100.
                  SizedBox(
                    width: trailingSlot - 10,
                  ),
                  ArDriveSubmenu(
                    alignmentOffset: const Offset(-150, 10),
                    menuChildren: [
                      for (int i = 0; i < _columns.length; i++)
                        ArDriveSubmenuItem(
                            widget: Padding(
                          padding: EdgeInsets.only(
                              top: (i == 0) ? 16 : 8,
                              left: 16,
                              right: 16,
                              bottom: (i == _columns.length - 1) ? 16 : 8),
                          child: ArDriveCheckBox(
                            isDisabled: !_columns[i].canHide,
                            title: _columns[i].title,
                            checked: _columns[i].isVisible,
                            titleStyle:
                                ArDriveTypographyNew.of(context).paragraphLarge(
                              fontWeight: ArFontWeight.bold,
                            ),
                            onChange: (value) {
                              _toggleColumnVisibility(i);
                            },
                          ),
                        )),
                      for (final option in widget.viewOptions)
                        ArDriveSubmenuItem(
                          widget: Container(
                            // A line above, as between a menu's
                            // groups: these are not columns.
                            decoration: BoxDecoration(
                              border: Border(
                                top: BorderSide(
                                  color: ArDriveTheme.of(context)
                                      .themeData
                                      .colorTokens
                                      .strokeLow,
                                ),
                              ),
                            ),
                            padding: const EdgeInsets.all(16),
                            child: ArDriveCheckBox(
                              key: option.key,
                              title: option.label,
                              checked: option.checked,
                              titleStyle: ArDriveTypographyNew.of(context)
                                  .paragraphLarge(
                                fontWeight: ArFontWeight.bold,
                              ),
                              onChange: option.onChanged,
                            ),
                          ),
                        ),
                    ],
                    // Sliders, named: a bare plus with no tooltip read as
                    // "add an item", and the columns glyph is the columns
                    // view beside it.
                    child: Semantics(
                      button: true,
                      label: widget.columnsText,
                      excludeSemantics: true,
                      child: ArDriveTooltip(
                        message: widget.columnsText,
                        child: ArDriveIcons.tableColumns(),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    if (widget.leadingSlivers != null) {
      return _buildCollapsing(headerRow, trailingSlot);
    }

    // Focus lives on the whole table, not a row: a click on any row brings
    // Enter here, and the row it opens is whichever one is selected.
    return Focus(
        focusNode: _focusNode,
        onKeyEvent: _onKey,
        // The selected row shows its checkbox while the table has focus:
        // the row's keyboard focus, see [_multiSelectColumn].
        onFocusChange: (_) => setState(() {}),
        child: ArDriveCard(
          backgroundColor:
              ArDriveTheme.of(context).themeData.tableTheme.backgroundColor,
          // No side padding of its own: the rows reach the card's edges, so
          // a highlighted row is as wide as the list pages' are. The header
          // and the page indicator keep their 16.
          contentPadding: EdgeInsets.zero,
          key: widget.key,
          content: Column(
            children: [
              // The same air the drives list puts above its headings: 8 of
              // panel padding and 6 of the header's own. It was 28 here, which
              // is why one table looked roomier than the other on screens a
              // reader moves between.
              const SizedBox(
                height: 14,
              ),
              headerRow,
              // And the same 6 beneath them before the first row, where the
              // gap was 25: four times the drives list, and the half of it a
              // reader actually notices.
              const SizedBox(
                height: 6,
              ),
              if (widget.headerDivider)
                Container(
                  height: 1,
                  margin: const EdgeInsets.symmetric(horizontal: _tablePadding),
                  color:
                      ArDriveTheme.of(context).themeData.colorTokens.strokeLow,
                ),
              Expanded(
                child: (widget.wrapBody ?? (body) => body)(
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height,
                    ),
                    child: ArDriveScrollBar(
                      controller: _scrollController,
                      child: ListView.builder(
                        controller: _scrollController,
                        padding: EdgeInsets.only(bottom: widget.bottomPadding),
                        itemCount: _currentPage.length,
                        itemBuilder: (context, index) =>
                            _buildRowItem(index, trailingSlot),
                      ),
                    ),
                  ),
                ),
              ),
              // The rows scroll and the pages don't: a line says where the
              // rows end, so a row cut by the edge reads as more to come.
              if (_hasPages)
                Container(
                  height: 1,
                  margin: const EdgeInsets.symmetric(horizontal: _tablePadding),
                  color:
                      ArDriveTheme.of(context).themeData.colorTokens.strokeLow,
                ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: _tablePadding,
                ),
                // However little the indicator has to say, the card ends a
                // corner's radius under the last row, so a row never meets
                // the rounded corners.
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: cardDefaultBorderRadius,
                  ),
                  child: _pageIndicator(),
                ),
              ),
            ],
          ),
        ));
  }

  /// Whether the rows are split into pages, with the pages' controls under
  /// them.
  bool get _hasPages {
    final options =
        {...widget.rowsPerPageOptions, _numberOfItemsPerPage}.toList()..sort();
    return _cachedRows.length > options.first;
  }

  /// A row of the current page, as the list draws it.
  Widget _buildRowItem(int index, double trailingSlot) {
    return ArDriveClickArea(
      key: ValueKey(_currentPage[index]),
      child: _HoverableRow(
        key: _currentPage[index] == _scrollToRow ? _scrollToRowKey : null,
        child: _buildRowSpacing(
          _columns,
          widget.buildRow(_currentPage[index]).row,
          _currentPage[index],
          index,
          trailingSlot,
        ),
      ),
    );
  }

  /// The column headings' height in the collapsing layout: the air above
  /// them, the row, the air below and the hairline, which the card has.
  double get _headingsExtent => 14 + _headingsRowHeight + 6 + 1;

  /// The headings' row: a column's title at the reader's text size, and no
  /// less than the checkbox or the sort arrow that can sit in it.
  double get _headingsRowHeight {
    final scaler = MediaQuery.textScalerOf(context);
    var text = 0.0;
    for (final column in _columns) {
      if (!column.isVisible) continue;
      final painter = TextPainter(
        text: TextSpan(
          text: column.title,
          style: column.textStyle ??
              ArDriveTypographyNew.of(context)
                  .paragraphNormal(fontWeight: ArFontWeight.bold),
        ),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1,
      )..layout();
      text = max(text, painter.height);
      painter.dispose();
    }
    return max(24, text + 4);
  }

  /// The table as one scroll view, with [ArDriveDataTable.leadingSlivers]
  /// first. The card is a decoration behind its slivers, so its corners are
  /// where the card really begins and ends however far it is scrolled, and
  /// the headings are pinned inside it, under what the leading slivers pin.
  Widget _buildCollapsing(Widget headerRow, double trailingSlot) {
    final tableTheme = ArDriveTheme.of(context).themeData.tableTheme;
    final cardColor = tableTheme.backgroundColor;
    final radius = BorderRadius.circular(cardDefaultBorderRadius);
    final stroke = ArDriveTheme.of(context).themeData.colorTokens.strokeLow;

    final headingsExtent = _headingsExtent;
    final headings = Column(
      children: [
        const SizedBox(height: 14),
        SizedBox(height: _headingsRowHeight, child: headerRow),
        const SizedBox(height: 6),
        if (widget.headerDivider)
          Container(
            height: 1,
            margin: const EdgeInsets.symmetric(horizontal: _tablePadding),
            color: stroke,
          )
        else
          const SizedBox(height: 1),
      ],
    );

    return Focus(
      focusNode: _focusNode,
      onKeyEvent: _onKey,
      onFocusChange: (_) => setState(() {}),
      child: ArDriveScrollBar(
        controller: _scrollController,
        child: CustomScrollView(
          controller: _scrollController,
          // The scroll range is the header's and the rows', never more: no
          // bounce past either end, where a short list would otherwise
          // rubber-band by itself.
          physics: const ClampingScrollPhysics(),
          slivers: [
            ...widget.leadingSlivers!,
            // The headings are a pinned sliver of their own: inside a group
            // they did not stay under the bar.
            SliverPersistentHeader(
              pinned: true,
              delegate: _PinnedHeadingsDelegate(
                extent: headingsExtent,
                color: cardColor,
                radius: cardDefaultBorderRadius,
                child: headings,
              ),
            ),
            DecoratedSliver(
              decoration: BoxDecoration(
                color: cardColor,
                borderRadius: BorderRadius.vertical(bottom: radius.bottomLeft),
              ),
              sliver: SliverMainAxisGroup(
                slivers: [
                  SliverList.builder(
                    itemCount: _currentPage.length,
                    itemBuilder: (context, index) =>
                        _buildRowItem(index, trailingSlot),
                  ),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: _tablePadding),
                      // However little the indicator has to say, the card
                      // ends a corner's radius under the last row, so a
                      // highlighted row never meets the rounded corners.
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: cardDefaultBorderRadius,
                        ),
                        child: _pageIndicator(),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (widget.bottomPadding > 0)
              SliverToBoxAdapter(child: SizedBox(height: widget.bottomPadding)),
            SliverCollapseTail(
              extent: widget.leadingExtent!,
              pinnedInset: widget.pinnedInset,
              minHeight: 16,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSingleColumn({required TableColumn column, required int index}) {
    if (!column.isVisible) {
      return const SizedBox();
    }
    return Flexible(
      flex: column.size,
      child: ArDriveClickArea(
        child: Align(
          alignment: Alignment.centerLeft,
          child: GestureDetector(
            onTap: () {
              setState(() {
                if (_sortedColumn == index) {
                  _tableSort = _tableSort == TableSort.asc
                      ? TableSort.desc
                      : TableSort.asc;
                } else {
                  _sortedColumn = index;
                  _tableSort = TableSort.asc;
                }
              });

              _sortRows(index);
              widget.onSortChanged?.call(index, _tableSort!);

              // A new order is a new list, read from its start.
              selectPage(0);
            },
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Text(
                      column.title,
                      style: column.textStyle ??
                          ArDriveTypographyNew.of(context).paragraphNormal(
                            fontWeight: ArFontWeight.bold,
                          ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (_sortedColumn == index)
                  _tableSort == TableSort.asc
                      ? ArDriveIcons.carretUp(
                          color: ArDriveTheme.of(context)
                              .themeData
                              .colorTokens
                              .textHigh)
                      : ArDriveIcons.carretDown(
                          color: ArDriveTheme.of(context)
                              .themeData
                              .colorTokens
                              .textHigh,
                        ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _masterMultiselectCheckBox() {
    final multiselectPage = getMultiSelectBox();

    final isMasterCheckBoxChecked = multiselectPage.page == _selectedPage &&
        multiselectPage.selectedItems.length == _currentPage.length;

    // Reserved whether or not it shows, so the headings never move.
    // None while multi-select is locked (a sync reading the drive, say): a
    // box that ticks and selects nothing is worse than no box.
    return ArDriveMultiSelectBox(
      visible: _isMultiSelecting && !widget.lockMultiSelect,
      width: checkboxSize + 14,
      // Not keyed by its state: the box follows `checked`, and a key that
      // changed with every tick threw away its focus.
      child: ArDriveCheckBox(
        // A Tab stop only while there is a selection to act on.
        inTabOrder: _isMultiSelecting && !widget.lockMultiSelect,
        checked: isMasterCheckBoxChecked,
        isIndeterminate: multiselectPage.selectedItems.isNotEmpty &&
            multiselectPage.selectedItems.length != _currentPage.length,
        onChange: (value) {
          setState(() {
            if (value) {
              _selectAllItemsInPage();
            } else {
              multiselectPage.clear();
            }

            if (widget.onChangeMultiSelecting != null) {
              widget.onChangeMultiSelecting!(_isMultiSelecting);
            }
          });
        },
      ),
    );
  }

  Widget _multiSelectColumn(bool selectAll, {required T row, int? index}) {
    final multiselectPage = getMultiSelectBox();

    final isSelected = multiselectPage.selectedItems.any(
      (element) => element.index == row.index,
    );

    // The row's own hover, so a Builder: this method's context is the
    // table's. Reserved whether or not it shows, so the row's content never
    // moves under the pointer.
    return Builder(
      builder: (context) => ArDriveMultiSelectBox(
        visible: !widget.lockMultiSelect &&
            ArDriveMultiSelect.showsRowCheckbox(
              selecting: _isMultiSelecting,
              hovered: _RowHover.of(context),
              focused: _focusNode.hasFocus && _selectedItem == row,
            ),
        width: checkboxSize + 14,
        child: ArDriveCheckBox(
          // The table is the Tab stop and Space ticks the chosen row's box,
          // as in a file manager; a box per row would be a stop per row.
          inTabOrder: false,
          checked: isSelected,
          onChange: (value) {
            _onChangeItemCheck(
              row: row,
              index: index,
              value: value,
            );
          },
        ),
      ),
    );
  }

  void _onChangeItemCheck({
    T? row,
    int? index,
    required bool value,
  }) {
    setState(
      () {
        final wasMultiSelecting = _isMultiSelecting;
        if (row != null && index != null) {
          _selectMultiSelectItem(row, index, value);
        }

        if (_isMultiSelectingWithLongPress &&
            !value &&
            getMultiSelectBox().selectedItems.isEmpty) {
          _isMultiSelectingWithLongPress = false;
        }

        if (wasMultiSelecting != _isMultiSelecting &&
            widget.onChangeMultiSelecting != null) {
          widget.onChangeMultiSelecting!(_isMultiSelecting);
        }
      },
    );
  }

  /// The footer: rows per page, the pages, and which rows are on screen.
  ///
  /// Absent when every row fits on a page of the smallest size, where it
  /// would offer nothing to do.
  Widget _pageIndicator() {
    final total = _cachedRows.length;
    final options =
        {...widget.rowsPerPageOptions, _numberOfItemsPerPage}.toList()..sort();

    if (total <= options.first) {
      if (!widget.countOnOnePage || total == 0) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Align(
          alignment: Alignment.centerRight,
          child: Text(
            (widget.pageRangeText ?? _defaultPageRangeText)(1, total, total),
            key: const ValueKey('pagination-range'),
            style: ArDriveTypographyNew.of(context).paragraphNormal(
              color: ArDriveTheme.of(context).themeData.colorTokens.textMid,
            ),
          ),
        ),
      );
    }

    final firstRow = _selectedPage * _numberOfItemsPerPage + 1;
    final lastRow = min(firstRow + _numberOfItemsPerPage - 1, total);

    return PaginationFooter(
      page: _selectedPage,
      pageCount: _pageCount,
      rangeText: (widget.pageRangeText ?? _defaultPageRangeText)(
        firstRow,
        lastRow,
        total,
      ),
      rowsPerPage: _numberOfItemsPerPage,
      rowsPerPageOptions: options,
      rowsPerPageText: widget.rowsPerPageText,
      previousPageText: widget.previousPageText,
      nextPageText: widget.nextPageText,
      pageText: widget.pageText ?? _defaultPageText,
      onPageSelected: selectPage,
      onRowsPerPageSelected: _onRowsPerPageChosen,
    );
  }

  /// A row's fill: selected, under the pointer, or none. The list pages'
  /// rule: a row at rest is flat on the table, so only the rows that mean
  /// something are filled. A selected row keeps its colour under the
  /// pointer.
  Color _rowColour(BuildContext context, {required bool selected}) {
    final table = ArDriveTheme.of(context).themeData.tableTheme;
    if (selected) return table.selectedItemColor;
    return _RowHover.of(context) || _RowHover.menuOpenOf(context)
        ? table.hoverItemColor
        : Colors.transparent;
  }

  /// The widest [ArDriveDataTable.trailingWidth] over every row, so the
  /// header and all rows reserve the same space.
  double _trailingSlotWidth() {
    final widthOf = widget.trailingWidth;
    if (widthOf == null || _cachedRows.isEmpty) {
      return ArDriveDataTable.defaultTrailingWidth;
    }
    return _cachedRows.map(widthOf).reduce(max);
  }

  Widget _buildRowSpacing(
    List<TableColumn> columns,
    List<Widget> buildRow,
    T row,
    int index,
    double trailingSlot,
  ) {
    final multiselect = getMultiSelectBox();

    return GestureDetector(
      onTapDown: (details) => _tapKind = details.kind,
      onTapCancel: () => _tapKind = null,
      onTap: () {
        if (_isMultiSelecting) {
          _tapKind = null;
          _onChangeItemCheck(
            value: !multiselect.selectedItems.any((r) => r.index == row.index),
            row: row,
            index: row.index,
          );
        } else {
          _onRowTapped(row);
        }
      },
      // Ignored while multi-select is locked: it put the table into
      // selecting with no boxes to show for it, and every tap on a row then
      // went to a tick that was refused.
      onLongPress: widget.lockMultiSelect
          ? null
          : () {
              setState(() {
                _isMultiSelectingWithLongPress =
                    !_isMultiSelectingWithLongPress;
              });

              if (widget.onChangeMultiSelecting != null) {
                widget.onChangeMultiSelecting!(_isMultiSelecting);
              }
            },
      behavior: HitTestBehavior.opaque,
      // The row's long press starts selecting; a tooltip in a cell leaves it
      // to the row.
      child: ArDriveTooltipLongPressYields(
        // A Builder, so the fill reads the hover of the row it is in: this
        // method's own context is the table's.
        child: Builder(
          builder: (context) => Container(
            key: ValueKey(row),
            constraints:
                const BoxConstraints(minHeight: ArDriveDataTable.rowHeight),
            padding: const EdgeInsets.symmetric(horizontal: _tablePadding),
            color: _rowColour(
              context,
              selected: (!_isMultiSelecting && _selectedItem == row) ||
                  multiselect.selectedItems.contains(row),
            ),
            child: Row(
              children: [
                _multiSelectColumn(false, index: index, row: row),
                Flexible(
                  child: Padding(
                    // Nothing on the left: the checkbox column ends 14 from
                    // its glyph, which is the gap to the content.
                    padding: const EdgeInsets.only(right: 15),
                    child: Row(
                      children: [
                        if (widget.leading != null)
                          Padding(
                            padding: const EdgeInsets.only(right: 16),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: 40,
                                maxHeight: 40,
                              ),
                              child: widget.leading!.call(row),
                            ),
                          ),
                        ...List.generate(
                          columns.length,
                          (index) {
                            if (!columns[index].isVisible) {
                              return const SizedBox();
                            }
                            return Flexible(
                              flex: columns[columns[index].index].size,
                              child: ArDriveClickArea(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: buildRow[columns[index].index],
                                ),
                              ),
                            );
                          },
                          growable: false,
                        ),
                        if (widget.trailing != null)
                          Padding(
                            padding: const EdgeInsets.only(left: 20),
                            child: Container(
                              alignment: Alignment.center,
                              height: 44,
                              width: trailingSlot,
                              child: widget.trailing!.call(row),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void selectPage(int page) {
    final target = _clampPage(page);
    final changed = target != _selectedPage;

    setState(() {
      _selectedPage = target;
      _currentPage = _rowsOfPage(target);
    });

    if (!changed) {
      return;
    }

    // A new page starts at its top, as a new page of anything does. Now when
    // a click asked for it, so no frame shows the new rows at the old offset;
    // after the frame when the rows changed during a build.
    _afterBuild(() {
      if (!_scrollController.hasClients) return;
      final leading = widget.leadingExtent;
      if (leading == null) {
        _scrollController.jumpTo(0);
        return;
      }
      // With a header above the rows, the new page starts at its top, under
      // the bar: no further than the header collapsed.
      final top = max(0.0, leading.value - widget.pinnedInset);
      if (_scrollController.offset > top) _scrollController.jumpTo(top);
    });
    _afterBuild(() => widget.onChangePage?.call(target));
  }

  /// Brings [_scrollToRow] on screen, moving as little as it can.
  ///
  /// The list only builds the rows it shows, so a row further down has no
  /// context to scroll to yet: the list jumps to about where it will be, and
  /// looks again once that frame has built it.
  void _scrollRevealedRowIntoView([int attempt = 0]) {
    final row = _scrollToRow;
    if (!mounted || row == null || !_scrollController.hasClients) {
      return;
    }

    final rowContext = _scrollToRowKey.currentContext;
    if (rowContext != null) {
      _scrollToRow = null;
      Scrollable.ensureVisible(
        rowContext,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
      Scrollable.ensureVisible(
        rowContext,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
      return;
    }

    final index = _currentPage.indexOf(row);
    if (index < 0 || attempt >= (widget.leadingExtent == null ? 3 : 40)) {
      _scrollToRow = null;
      return;
    }

    final position = _scrollController.position;
    final leading = widget.leadingExtent;
    final double target;
    if (leading == null) {
      target =
          position.maxScrollExtent * index / max(1, _currentPage.length - 1);
    } else {
      // The rows start after the header and the headings; the row's top goes
      // just under the bar and the pinned headings. A row is at least
      // [ArDriveDataTable.rowHeight] tall, and the list's own estimate of its
      // length (the rows it has built, averaged) takes over from the first
      // guess as it learns how tall they are.
      final start = leading.value - widget.pinnedInset;
      var guess = start + index * ArDriveDataTable.rowHeight;
      if (attempt > 0) {
        final rows = position.maxScrollExtent +
            position.viewportDimension -
            leading.value -
            _headingsExtent;
        guess = max(guess, start + rows * index / max(1, _currentPage.length));
      }
      // Each try goes on from the last: a row not built yet is further down.
      target = attempt == 0
          ? guess
          : max(guess, position.pixels + position.viewportDimension * 0.9);
    }
    _scrollController.jumpTo(target.clamp(0.0, position.maxScrollExtent));
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scrollRevealedRowIntoView(attempt + 1),
    );
  }

  /// Runs [action] now, or after this frame when called during one: a
  /// listener told of a page change mid-build must not rebuild in it.
  void _afterBuild(VoidCallback action) {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) action();
      });
    } else {
      action();
    }
  }

  void goToNextPage() {
    selectPage(_selectedPage + 1);
  }

  void goToLastPage() {
    selectPage(_pageCount - 1);
  }

  void goToFirstPage() {
    selectPage(0);
  }

  void goToPreviousPage() {
    selectPage(_selectedPage - 1);
  }

  List<T> _sorted(List<T> rows, int index) {
    if (widget.sortRows != null) {
      return widget.sortRows!(rows, index, _tableSort!);
    }

    if (widget.sort != null) {
      int sort(a, b) {
        if (_tableSort == TableSort.asc) {
          return widget.sort!.call(index)(a, b);
        } else {
          return widget.sort!.call(index)(b, a);
        }
      }

      return rows..sort(sort);
    }

    return rows;
  }

  void _sortRows(int index) {
    final stopwatch = Stopwatch()..start();

    _cachedRows = _sorted(_cachedRows, index);

    selectPage(_selectedPage);

    stopwatch.stop();

    debugPrint(
      'TABLE SORT - Elapsed time: ${stopwatch.elapsedMilliseconds}ms',
    );
  }
}

String _defaultPageRangeText(int first, int last, int total) =>
    '$first-$last of $total';

String _defaultPageText(int page) => 'Page $page';

/// Which pages the pager shows, zero-based, with null for an ellipsis.
///
/// Always the first and last page, the current one and [siblings] either
/// side of it, with an ellipsis for each gap. A gap of one page shows that
/// page instead, so there are always the same number of slots: the buttons
/// do not move under the pointer as the reader pages through.
@visibleForTesting
List<int?> paginationSlots(int page, int pageCount, {int siblings = 1}) {
  final slots = 2 * siblings + 5;
  if (pageCount <= slots) {
    return List.generate(pageCount, (i) => i);
  }

  final last = pageCount - 1;
  final left = max(page - siblings, 1);
  final right = min(page + siblings, last - 1);
  final gapBefore = left > 2;
  final gapAfter = right < last - 2;
  final run = slots - 2;

  if (!gapBefore) {
    return [...List.generate(run, (i) => i), null, last];
  }
  if (!gapAfter) {
    return [0, null, ...List.generate(run, (i) => pageCount - run + i)];
  }
  return [0, null, for (var i = left; i <= right; i++) i, null, last];
}

/// The table's footer: rows per page on the left, the pages in the middle,
/// and which rows are on screen on the right.
///
/// It gives way as the table narrows, most useful last: first the pager
/// drops to fewer numbers, then the rows-per-page picker goes and the range
/// moves left, and at the narrowest the pager is its two arrows.
@visibleForTesting
class PaginationFooter extends StatelessWidget {
  const PaginationFooter({
    super.key,
    required this.page,
    required this.pageCount,
    required this.rangeText,
    required this.rowsPerPage,
    required this.rowsPerPageOptions,
    required this.rowsPerPageText,
    required this.previousPageText,
    required this.nextPageText,
    required this.pageText,
    required this.onPageSelected,
    required this.onRowsPerPageSelected,
  });

  final int page;
  final int pageCount;
  final String rangeText;
  final int rowsPerPage;
  final List<int> rowsPerPageOptions;
  final String rowsPerPageText;
  final String previousPageText;
  final String nextPageText;
  final String Function(int page) pageText;
  final void Function(int page) onPageSelected;
  final void Function(int rowsPerPage) onRowsPerPageSelected;

  /// Below this, the picker goes and the range moves left.
  static const double pickerMinWidth = 640;

  /// At or above this, the pager shows a page either side of the current.
  static const double fullPagerMinWidth = 720;

  /// Below this, the pager is its two arrows.
  static const double numbersMinWidth = 460;

  @override
  Widget build(BuildContext context) {
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;
    final typography = ArDriveTypographyNew.of(context);
    final hasPages = pageCount > 1;

    Widget range(TextAlign align) => Text(
          rangeText,
          key: const ValueKey('pagination-range'),
          style: typography.paragraphNormal(color: colorTokens.textMid),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: align,
        );

    Widget pager({required int siblings, bool numbers = true}) => _Pager(
          page: page,
          pageCount: pageCount,
          siblings: siblings,
          showNumbers: numbers,
          previousPageText: previousPageText,
          nextPageText: nextPageText,
          pageText: pageText,
          onPageSelected: onPageSelected,
        );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // In unscaled pixels, so large text reaches the compact layouts
          // sooner rather than overflowing the roomy ones.
          final width =
              constraints.maxWidth / MediaQuery.textScalerOf(context).scale(1);

          if (width >= pickerMinWidth) {
            return Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _RowsPerPagePicker(
                      rowsPerPage: rowsPerPage,
                      options: rowsPerPageOptions,
                      label: rowsPerPageText,
                      onSelected: onRowsPerPageSelected,
                    ),
                  ),
                ),
                if (hasPages)
                  pager(siblings: width >= fullPagerMinWidth ? 1 : 0),
                Expanded(child: range(TextAlign.right)),
              ],
            );
          }

          return Row(
            children: [
              Expanded(child: range(TextAlign.left)),
              if (hasPages)
                pager(siblings: 0, numbers: width >= numbersMinWidth),
            ],
          );
        },
      ),
    );
  }
}

class _Pager extends StatelessWidget {
  const _Pager({
    required this.page,
    required this.pageCount,
    required this.siblings,
    required this.showNumbers,
    required this.previousPageText,
    required this.nextPageText,
    required this.pageText,
    required this.onPageSelected,
  });

  final int page;
  final int pageCount;
  final int siblings;
  final bool showNumbers;
  final String previousPageText;
  final String nextPageText;
  final String Function(int page) pageText;
  final void Function(int page) onPageSelected;

  @override
  Widget build(BuildContext context) {
    final hasPrevious = page > 0;
    final hasNext = page < pageCount - 1;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _PagerButton(
          key: const ValueKey('pagination-previous'),
          label: previousPageText,
          onPressed: hasPrevious ? () => onPageSelected(page - 1) : null,
          builder: (context, hovered) => _ArrowFace(
            icon: ArDriveIcons.carretLeft,
            enabled: hasPrevious,
            hovered: hovered,
          ),
        ),
        if (showNumbers)
          for (final slot
              in paginationSlots(page, pageCount, siblings: siblings))
            if (slot == null)
              const _Ellipsis()
            else
              _PagerButton(
                key: ValueKey('pagination-page-$slot'),
                label: pageText(slot + 1),
                selected: slot == page,
                onPressed: () => onPageSelected(slot),
                builder: (context, hovered) => _PageFace(
                  number: slot + 1,
                  selected: slot == page,
                  hovered: hovered,
                ),
              ),
        _PagerButton(
          key: const ValueKey('pagination-next'),
          label: nextPageText,
          onPressed: hasNext ? () => onPageSelected(page + 1) : null,
          builder: (context, hovered) => _ArrowFace(
            icon: ArDriveIcons.carretRight,
            enabled: hasNext,
            hovered: hovered,
          ),
        ),
      ],
    );
  }
}

/// One of the footer's controls, as a button rather than a tap target: it
/// is reached with Tab, pressed with Enter or Space, shows a ring while
/// focused, and tells a screen reader what it is.
///
/// Enter is bound here rather than left to the app's shortcuts because the
/// table around it already listens for Enter, to open the selected row, and
/// would hear it first.
class _PagerButton extends StatefulWidget {
  const _PagerButton({
    super.key,
    required this.label,
    required this.onPressed,
    required this.builder,
    this.selected = false,
    this.onKeyboardPressed,
  });

  final String label;
  final VoidCallback? onPressed;

  /// Pressed with Enter or Space rather than the pointer, when that should
  /// do more: a menu opened from the keyboard puts focus in itself.
  final VoidCallback? onKeyboardPressed;
  final bool selected;
  final Widget Function(BuildContext context, bool hovered) builder;

  @override
  State<_PagerButton> createState() => _PagerButtonState();
}

class _PagerButtonState extends State<_PagerButton> {
  bool _hovered = false;
  bool _focused = false;

  static const _activators = <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
    SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
  };

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final colorTokens = ArDriveTheme.of(context).themeData.colorTokens;

    return Semantics(
      button: true,
      enabled: enabled,
      selected: widget.selected,
      label: widget.label,
      onTap: widget.onPressed,
      excludeSemantics: true,
      child: FocusableActionDetector(
        enabled: enabled,
        shortcuts: _activators,
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              (widget.onKeyboardPressed ?? widget.onPressed)?.call();
              return null;
            },
          ),
        },
        mouseCursor: enabled && !widget.selected
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onShowHoverHighlight: (value) => setState(() => _hovered = value),
        onShowFocusHighlight: (value) => setState(() => _focused = value),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onPressed,
          child: Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(ArDriveRadius.control),
              border: Border.all(
                width: 2,
                color: _focused ? colorTokens.strokeHigh : Colors.transparent,
              ),
            ),
            child: widget.builder(
              context,
              _hovered && enabled && !widget.selected,
            ),
          ),
        ),
      ),
    );
  }
}

class _ArrowFace extends StatelessWidget {
  const _ArrowFace({
    required this.icon,
    required this.enabled,
    required this.hovered,
  });

  final ArDriveIcon Function({double? size, Color? color}) icon;
  final bool enabled;
  final bool hovered;

  @override
  Widget build(BuildContext context) {
    final theme = ArDriveTheme.of(context).themeData;

    return Container(
      width: 32,
      height: 32,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: hovered ? theme.colorTokens.containerL1 : null,
        borderRadius: BorderRadius.circular(4),
      ),
      child: icon(
        color:
            enabled ? theme.colorTokens.textHigh : theme.colorTokens.textXLow,
      ),
    );
  }
}

class _PageFace extends StatelessWidget {
  const _PageFace({
    required this.number,
    required this.selected,
    required this.hovered,
  });

  final int number;
  final bool selected;
  final bool hovered;

  @override
  Widget build(BuildContext context) {
    final theme = ArDriveTheme.of(context).themeData;

    return Container(
      height: 32,
      constraints: const BoxConstraints(minWidth: 32),
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        border: Border.all(
          width: 2,
          color: selected
              ? theme.colorTokens.textHigh
              : theme.colorTokens.strokeMid,
        ),
        borderRadius: BorderRadius.circular(4),
        color: selected
            ? theme.colorTokens.textHigh
            : hovered
                ? theme.colorTokens.containerL1
                : null,
      ),
      child: Text(
        '$number',
        style: ArDriveTypographyNew.of(context).paragraphNormal(
          fontWeight: ArFontWeight.bold,
          color: selected
              ? theme.tableTheme.backgroundColor
              : theme.colorTokens.textHigh,
        ),
      ),
    );
  }
}

class _Ellipsis extends StatelessWidget {
  const _Ellipsis();

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      // A page button's width - its face and the room around it for a focus
      // ring - so the pager is the same width whichever pages it shows.
      child: SizedBox(
        width: 40,
        height: 40,
        child: Center(
          child: ArDriveIcons.dots(
            size: 20,
            color: ArDriveTheme.of(context).themeData.colorTokens.textLow,
          ),
        ),
      ),
    );
  }
}

/// "Rows per page" and its menu.
///
/// A `MenuAnchor` rather than the app's `ArDriveDropdown`, which only hears
/// the pointer: here the trigger opens on Enter, the open menu puts focus on
/// the current size, the arrows move between sizes and Escape closes it.
class _RowsPerPagePicker extends StatefulWidget {
  const _RowsPerPagePicker({
    required this.rowsPerPage,
    required this.options,
    required this.label,
    required this.onSelected,
  });

  final int rowsPerPage;
  final List<int> options;
  final String label;
  final void Function(int rowsPerPage) onSelected;

  @override
  State<_RowsPerPagePicker> createState() => _RowsPerPagePickerState();
}

class _RowsPerPagePickerState extends State<_RowsPerPagePicker> {
  @override
  Widget build(BuildContext context) {
    final theme = ArDriveTheme.of(context).themeData;
    final typography = ArDriveTypographyNew.of(context);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: ExcludeSemantics(
            child: Text(
              widget.label,
              style: typography.paragraphNormal(
                color: theme.colorTokens.textMid,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        const SizedBox(width: 6),
        ArDriveChoiceMenu<int>(
          // The menu lines up with the button's face, inside the room its
          // focus ring keeps.
          alignmentOffset: const Offset(4, 0),
          debugLabel: 'rows per page',
          value: widget.rowsPerPage,
          onSelected: widget.onSelected,
          choices: [
            for (final option in widget.options)
              ArDriveChoice(
                key: ValueKey('rows-per-page-$option'),
                value: option,
                label: '$option',
              ),
          ],
          builder: (context, isOpen, toggle) => _PagerButton(
            key: const ValueKey('rows-per-page'),
            label: '${widget.label}: ${widget.rowsPerPage}',
            onPressed: () => toggle(),
            onKeyboardPressed: () => toggle(fromKeyboard: true),
            builder: (context, hovered) => Container(
              height: 32,
              padding: const EdgeInsets.only(left: 10, right: 6),
              decoration: BoxDecoration(
                border:
                    Border.all(width: 2, color: theme.colorTokens.strokeMid),
                borderRadius: BorderRadius.circular(4),
                color: hovered ? theme.colorTokens.containerL1 : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${widget.rowsPerPage}',
                    style: ArDriveTypographyNew.of(context).paragraphNormal(
                      fontWeight: ArFontWeight.bold,
                      color: theme.colorTokens.textHigh,
                    ),
                  ),
                  const SizedBox(width: 2),
                  ArDriveIcons.carretDown(
                    size: 20,
                    color: theme.colorTokens.textHigh,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class MultiSelectBox<T> {
  final int page;
  final List<T> selectedItems;

  MultiSelectBox({
    required this.page,
    required this.selectedItems,
  });

  void add(T item) {
    selectedItems.add(item);
  }

  void addAll(List<T> items) {
    selectedItems.clear();
    selectedItems.addAll(items);
  }

  void remove(T item) {
    selectedItems.remove(item);
  }

  void clear() {
    selectedItems.clear();
  }
}

/// Paints a table row's hover state.
///
/// Rows here are clickable and did not look it: the table hands row building to
/// its caller, so nothing owned the hover and no caller drew one. Every table in
/// the app was affected, which is why this belongs here rather than in any one
/// of them.
class _HoverableRow extends StatefulWidget {
  const _HoverableRow({super.key, required this.child});

  final Widget child;

  @override
  State<_HoverableRow> createState() => _HoverableRowState();
}

class _HoverableRowState extends State<_HoverableRow> {
  final _menu = ArDriveDropdownController();
  bool _isHovering = false;

  /// A menu in the row is open: the row stays marked while the pointer is on
  /// the menu. Visual only; the selection is the table's.
  bool _menuOpen = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _isHovering = true),
      onExit: (_) => setState(() => _isHovering = false),
      child: ArDriveRowMenuScope(
        onOpenChanged: (open) {
          if (mounted && open != _menuOpen) setState(() => _menuOpen = open);
        },
        controller: _menu,
        child: ArDriveRowRightClick(
          menu: _menu,
          child: _RowHover(
            hovered: _isHovering,
            menuOpen: _menuOpen,
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// Whether the pointer is on the row: the row's card paints the hover, see
/// [_ArDriveDataTableState._rowColour].
class _RowHover extends InheritedWidget {
  const _RowHover({
    required this.hovered,
    required super.child,
    this.menuOpen = false,
  });

  final bool hovered;
  final bool menuOpen;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_RowHover>()?.hovered ?? false;

  static bool menuOpenOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_RowHover>()?.menuOpen ??
      false;

  @override
  bool updateShouldNotify(_RowHover oldWidget) =>
      hovered != oldWidget.hovered || menuOpen != oldWidget.menuOpen;
}

/// Tells the second click of a double-click from a click, without holding
/// the first one back.
///
/// `onDoubleTap` would do the telling, but a detector listening for a double
/// tap delays every single tap until the window closes, and a click that
/// takes a third of a second to select anything feels broken. So the first
/// click acts at once and arms this; a second click on the same thing inside
/// the platform's double-tap window completes it.
class ArDriveDoubleClick<T> {
  T? _armed;
  Timer? _timer;

  /// Whether a tap from [kind] opens a thing rather than selecting it.
  ///
  /// The file manager's rule, as Google Drive keeps it: a mouse click selects
  /// and a double-click opens, but a finger has no double-click and no hover
  /// to show what is chosen, so a tap opens. So does a tap with no pointer
  /// behind it at all - Enter or Space on something focused, or a screen
  /// reader's activate - because opening is what those ask for.
  static bool tapOpens(PointerDeviceKind? kind) =>
      kind == null ||
      kind == PointerDeviceKind.touch ||
      kind == PointerDeviceKind.stylus ||
      kind == PointerDeviceKind.invertedStylus;

  /// Whether a click on [target] completes a double-click. Either way the
  /// window is spent.
  bool completes(T target) {
    final completes = _armed == target && (_timer?.isActive ?? false);
    reset();
    return completes;
  }

  /// A first click landed on [target].
  void arm(T target) {
    _timer?.cancel();
    _armed = target;
    _timer = Timer(kDoubleTapTimeout, reset);
  }

  void reset() {
    _timer?.cancel();
    _timer = null;
    _armed = null;
  }

  void dispose() => reset();
}

/// The column headings, pinned: the card's top, [extent] tall, with its
/// rounded corners while it is where the card begins and square once it is
/// over rows scrolling under it.
class _PinnedHeadingsDelegate extends SliverPersistentHeaderDelegate {
  _PinnedHeadingsDelegate({
    required this.extent,
    required this.color,
    required this.radius,
    required this.child,
  });

  final double extent;
  final Color color;
  final double radius;
  final Widget child;

  @override
  double get minExtent => extent;

  @override
  double get maxExtent => extent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: color,
              borderRadius: overlapsContent
                  ? BorderRadius.zero
                  : BorderRadius.vertical(top: Radius.circular(radius)),
            ),
          ),
        ),
        // A pixel under, over the rows' first: where two edges meet at a
        // fraction of a pixel there is no seam.
        Positioned(
          left: 0,
          right: 0,
          bottom: -1,
          height: 1,
          child: ColoredBox(color: color),
        ),
        Positioned.fill(child: child),
      ],
    );
  }

  @override
  bool shouldRebuild(_PinnedHeadingsDelegate old) =>
      old.extent != extent ||
      old.color != color ||
      old.radius != radius ||
      old.child != child;
}
