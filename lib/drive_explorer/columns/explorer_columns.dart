import 'dart:async';

import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/drive_explorer/columns/columns_logic.dart';
import 'package:ardrive/drive_explorer/columns/explorer_column.dart';
import 'package:ardrive/gallery/explorer/gallery_selection.dart';
import 'package:ardrive/gallery/preview/photo_full_screen.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/app_localizations_wrapper.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:ardrive/utils/local_key_value_store.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// The explorer as Finder's column view: each folder opens in a column to the
/// right of the one it is in, so the path stays on screen.
///
/// The deepest column is the current folder, which the URL, the New menu and
/// the sync follow, so what the explorer does is always about the last
/// column. A click on a folder opens it (the list's click only selects, and
/// opens on a double-click); a click on a file selects it and shows it in the
/// details panel. Selecting several keeps to one column.
///
/// [folderIds] is the path from the drive's root to the current folder.
class ExplorerColumns extends StatefulWidget {
  const ExplorerColumns({
    super.key,
    required this.drive,
    required this.folderIds,
    required this.isOwner,
    required this.selectedItem,
    required this.multiSelected,
    required this.hideHidden,
    required this.lockMultiSelect,
    this.stillArriving = false,
    this.store,
    this.now = DateTime.now,
  });

  final Drive drive;
  final List<String> folderIds;
  final bool isOwner;
  final ArDriveDataTableItem? selectedItem;
  final List<ArDriveDataTableItem> multiSelected;
  final bool hideHidden;

  /// A sync is holding multi-select shut: a modifier is then just a click.
  final bool lockMultiSelect;
  final bool stillArriving;

  /// Where column widths are kept; the app's own store when none is given.
  final KeyValueStore? store;

  /// The time, for telling a double-click and a pause in typing; given so a
  /// test does not have to wait.
  final DateTime Function() now;

  @override
  State<ExplorerColumns> createState() => _ExplorerColumnsState();
}

class _ExplorerColumnsState extends State<ExplorerColumns> {
  final _focus = FocusNode(debugLabel: 'explorer columns');
  final _hScroll = ScrollController();
  final _typing = TypeToSelect();

  final _widths = <int, double>{};
  final _offsets = <String, double>{};
  final _visibleByFolder = <String, List<ArDriveDataTableItem>>{};

  /// The folders the view opened with, which do not slide in.
  late final Set<String> _initial = widget.folderIds.toSet();

  /// The column keys act on, and the row in it the keys last moved to.
  int? _focusColumn;
  String? _cursorId;
  ArDriveDataTableItem? _anchor;

  String? _lastTapId;
  DateTime? _lastTapAt;

  bool _animatedFirstFrame = false;

  /// Whether the last thing done here was a key: the focus ring is for the
  /// keyboard, so a click puts it away.
  bool _viaKeyboard = false;

  DriveDetailCubit get _cubit => context.read<DriveDetailCubit>();

  String get _current => widget.folderIds.last;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_redraw);
    _loadWidths();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _animatedFirstFrame = true;
      _jumpToEnd();
    });
  }

  void _redraw() {
    if (mounted) setState(() {});
  }

  Future<void> _loadWidths() async {
    final store = widget.store ?? await LocalKeyValueStore.getInstance();
    final saved = await ColumnWidthsStore(store).read(widget.drive.id);
    if (!mounted) return;
    setState(() => _widths
      ..clear()
      ..addAll(saved));
  }

  @override
  void didUpdateWidget(ExplorerColumns old) {
    super.didUpdateWidget(old);
    if (old.drive.id != widget.drive.id) {
      _widths.clear();
      _offsets.clear();
      _visibleByFolder.clear();
      _focusColumn = null;
      _cursorId = null;
      _anchor = null;
      _loadWidths();
    }
    // A choice made elsewhere - the panel's next and previous, a search - is
    // where the keys go on from.
    final chosenNow = {for (final i in _chosen) i.id};
    final chosenBefore = {
      for (final i in old.multiSelected.isNotEmpty
          ? old.multiSelected
          : [if (old.selectedItem != null) old.selectedItem!])
        i.id,
    };
    if (chosenNow.isNotEmpty &&
        !chosenNow.contains(_cursorId) &&
        chosenNow.difference(chosenBefore).isNotEmpty) {
      _cursorId = null;
    }
    _initial.retainAll(widget.folderIds);
    _visibleByFolder.removeWhere((id, _) => !widget.folderIds.contains(id));
    if (_focusColumn != null && _focusColumn! >= widget.folderIds.length) {
      _focusColumn = widget.folderIds.length - 1;
    }
    if (widget.folderIds.length > old.folderIds.length) _slideToEnd();
  }

  @override
  void dispose() {
    _focus.removeListener(_redraw);
    _focus.dispose();
    _hScroll.dispose();
    super.dispose();
  }

  // Scrolling to the newest column.

  void _jumpToEnd() {
    if (_hScroll.hasClients) {
      _hScroll.jumpTo(_hScroll.position.maxScrollExtent);
    }
  }

  /// Keeps a new column in sight: the extent is only known once it is laid
  /// out, so this waits for the frame.
  void _slideToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_hScroll.hasClients) return;
      final end = _hScroll.position.maxScrollExtent;
      if (MediaQuery.disableAnimationsOf(context)) {
        _hScroll.jumpTo(end);
      } else {
        _hScroll.animateTo(
          end,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
        );
      }
    });
  }

  // What the selection looks like in each column.

  int _columnOf(ArDriveDataTableItem item) {
    final parent = parentFolderOf(item);
    return parent == null ? -1 : widget.folderIds.indexOf(parent);
  }

  List<ArDriveDataTableItem> get _chosen => widget.multiSelected.isNotEmpty
      ? widget.multiSelected
      : [if (widget.selectedItem != null) widget.selectedItem!];

  /// The id the keys act on in column [c]: the one they last moved to, else
  /// what is chosen there, else the folder that opened the next column.
  String? _cursorIn(int c) {
    final folderId = widget.folderIds[c];
    // The row the keys last moved to stands until the state catches up with
    // it: a key pressed before it has would otherwise act on the old choice,
    // and the ring would sit a step behind the tint.
    final visible = _visibleByFolder[folderId];
    if (_cursorId != null &&
        visible != null &&
        visible.any((r) => r.id == _cursorId)) {
      return _cursorId;
    }
    final here = [
      for (final item in _chosen)
        if (parentFolderOf(item) == folderId) item.id,
    ];
    if (here.isNotEmpty) return here.last;
    return c < widget.folderIds.length - 1 ? widget.folderIds[c + 1] : null;
  }

  int get _focusColumnIndex {
    final last = widget.folderIds.length - 1;
    final set = _focusColumn;
    if (set != null && set <= last) return set;
    final selected = widget.selectedItem;
    if (selected != null) {
      final c = _columnOf(selected);
      if (c >= 0) return c;
    }
    return last;
  }

  // Clicks.

  GalleryClickKind _kindOfClick() {
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isMetaPressed) {
      return GalleryClickKind.toggle;
    }
    if (keyboard.isShiftPressed) return GalleryClickKind.range;
    return GalleryClickKind.plain;
  }

  /// Whether this press is the second of a double-click on the same row.
  bool _isDoubleClick(String id) {
    final now = widget.now();
    final last = _lastTapAt;
    final double = _lastTapId == id &&
        last != null &&
        now.difference(last) < kDoubleTapTimeout;
    _lastTapId = double ? null : id;
    _lastTapAt = double ? null : now;
    return double;
  }

  void _onPress(ArDriveDataTableItem item, {required bool mouse}) {
    final c = _columnOf(item);
    if (c < 0) return;
    _focus.requestFocus();
    _focusColumn = c;
    _viaKeyboard = false;
    final kind = _kindOfClick();
    if (kind == GalleryClickKind.plain && _isDoubleClick(item.id)) {
      _open(item);
      return;
    }
    _choose(c, item, kind, openDetails: true);
  }

  void _onMenuRequested(ArDriveDataTableItem item) {
    final c = _columnOf(item);
    if (c < 0) return;
    _focus.requestFocus();
    _focusColumn = c;
    _viaKeyboard = false;
    if (_chosen.any((e) => e.id == item.id)) return;
    _choose(c, item, GalleryClickKind.plain, openDetails: false);
  }

  /// Opens [item] as a double-click does: a photo to full screen, anything
  /// else in the details panel. A folder is open already.
  void _open(ArDriveDataTableItem item) {
    if (item is FolderDataTableItem) return;
    if (!openPhotoFullScreen(_cubit, item)) _cubit.openDataItem(item);
  }

  /// Chooses [item] in column [c] as a click of [kind] would.
  void _choose(
    int c,
    ArDriveDataTableItem item,
    GalleryClickKind kind, {
    required bool openDetails,
  }) {
    final folderId = widget.folderIds[c];
    // A selection never spans columns: what is chosen elsewhere is replaced.
    final alone = _chosen.every((e) => parentFolderOf(e) == folderId);
    final effective =
        widget.lockMultiSelect || !alone ? GalleryClickKind.plain : kind;
    final change = resolveGalleryClick(
      item: item,
      kind: effective,
      ordered: _visibleByFolder[folderId] ?? [item],
      multiSelected: widget.multiSelected,
      selected: widget.selectedItem,
      anchor: _anchor,
    );
    _anchor = change.anchor;
    _cursorId = item.id;
    final many = change.selectMany;
    final one = change.select;
    if (many != null) {
      // Several chosen in a column make it the current folder, closing the
      // columns beyond it.
      if (many.isNotEmpty && folderId != _current) {
        unawaited(_cubit.openFolder(folderId: folderId));
      }
      _cubit.selectItems(many);
    }
    if (one != null) unawaited(_chooseOne(c, one, openDetails: openDetails));
  }

  /// Chooses one item. `openFolder` is not awaited: it holds the folder's
  /// subscription and only returns when that ends, so waiting for it kept the
  /// choice from ever being made. Its start is synchronous - it drops the old
  /// choice before its first await - so the choice made right after stands.
  ///
  /// A folder opens its column; a file makes its own
  /// folder the current one, then shows in the details panel when asked, or
  /// when the panel is open already and follows.
  Future<void> _chooseOne(
    int c,
    ArDriveDataTableItem item, {
    required bool openDetails,
  }) async {
    final cubit = _cubit;
    final state = cubit.state;
    final inView =
        state is DriveDetailLoadSuccess ? state.folderInView.folder.id : null;
    final panelOpen =
        state is DriveDetailLoadSuccess && state.showSelectedItemDetails;

    if (item is FolderDataTableItem) {
      if (item.id != inView) unawaited(cubit.openFolder(folderId: item.id));
      await cubit.selectDataItem(item, openDetails: panelOpen);
    } else {
      final folderId = widget.folderIds[c];
      if (folderId != inView) unawaited(cubit.openFolder(folderId: folderId));
      await cubit.selectDataItem(item, openDetails: openDetails || panelOpen);
    }
  }

  // Keys.

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    _viaKeyboard = true;
    final command = keyboard.isControlPressed || keyboard.isMetaPressed;
    final shift = keyboard.isShiftPressed;
    final key = event.logicalKey;
    final c = _focusColumnIndex;
    final rows = _visibleByFolder[widget.folderIds[c]] ?? const [];
    final cursorId = _cursorIn(c);
    final cursor =
        cursorId == null ? -1 : rows.indexWhere((r) => r.id == cursorId);
    final kind = shift ? GalleryClickKind.range : GalleryClickKind.plain;

    void pick(int i, [GalleryClickKind? k]) {
      _focusColumn = c;
      _choose(c, rows[i], k ?? kind, openDetails: false);
    }

    if (key == LogicalKeyboardKey.arrowDown) {
      if (rows.isNotEmpty) {
        pick(cursor < 0 ? 0 : (cursor + 1).clamp(0, rows.length - 1));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      if (rows.isNotEmpty) {
        pick(cursor < 0
            ? rows.length - 1
            : (cursor - 1).clamp(0, rows.length - 1));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      if (rows.isNotEmpty) pick(0);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      if (rows.isNotEmpty) pick(rows.length - 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _into(c, rows, cursor);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (cursor >= 0) {
        final item = rows[cursor];
        item is FolderDataTableItem ? _into(c, rows, cursor) : _open(item);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      _out(c);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (widget.multiSelected.isEmpty) return KeyEventResult.ignored;
      _anchor = null;
      _cubit.selectItems(const []);
      return KeyEventResult.handled;
    }
    if (command && key == LogicalKeyboardKey.keyA) {
      if (!widget.lockMultiSelect && rows.isNotEmpty) {
        _focusColumn = c;
        if (widget.folderIds[c] != _current) {
          unawaited(_cubit.openFolder(folderId: widget.folderIds[c]));
        }
        _cubit.selectItems(rows);
      }
      return KeyEventResult.handled;
    }

    final character = event.character;
    if (!command &&
        !keyboard.isAltPressed &&
        character != null &&
        character.length == 1 &&
        character.codeUnitAt(0) >= 32 &&
        !(character == ' ' && _typing.typed.isEmpty)) {
      final index = _typing.type(
        character,
        [for (final r in rows) r.name],
        widget.now(),
      );
      if (index != null) pick(index, GalleryClickKind.plain);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Right arrow or Enter on a folder: into the column it opened.
  void _into(int c, List<ArDriveDataTableItem> rows, int cursor) {
    if (cursor < 0) {
      if (rows.isNotEmpty) {
        _focusColumn = c;
        _choose(c, rows.first, GalleryClickKind.plain, openDetails: false);
      }
      return;
    }
    final item = rows[cursor];
    if (item is! FolderDataTableItem) return;
    final next = c + 1;
    // Chosen but not yet open, as after a shift-click range: open it first.
    if (next >= widget.folderIds.length || widget.folderIds[next] != item.id) {
      _focusColumn = c;
      _choose(c, item, GalleryClickKind.plain, openDetails: false);
      return;
    }
    final inside = _visibleByFolder[item.id] ?? const [];
    _focusColumn = next;
    if (inside.isNotEmpty) {
      _choose(next, inside.first, GalleryClickKind.plain, openDetails: false);
    } else {
      setState(() {});
    }
  }

  /// Left arrow: back out to the folder this column shows, which closes the
  /// columns beyond it.
  void _out(int c) {
    if (c == 0) return;
    final parents = _visibleByFolder[widget.folderIds[c - 1]] ?? const [];
    final folder = parents
        .where((r) => r.id == widget.folderIds[c] && r is FolderDataTableItem)
        .firstOrNull;
    if (folder == null) return;
    _focusColumn = c - 1;
    _choose(c - 1, folder, GalleryClickKind.plain, openDetails: false);
  }

  // Layout.

  double _widthOf(int c) => _widths[c] ?? kColumnDefaultWidth;

  void _resize(int c, double width) => setState(() => _widths[c] = width);

  Future<void> _saveWidths() async {
    final store = widget.store ?? await LocalKeyValueStore.getInstance();
    await ColumnWidthsStore(store).write(widget.drive.id, _widths);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = ArDriveTheme.of(context).themeData.colorTokens;
    final l10n = appLocalizationsOf(context);
    final ids = widget.folderIds;
    final strong = strongIdsFor(
      multiSelected: widget.multiSelected,
      selected: widget.selectedItem,
      deepestFolderId: ids.last,
    );
    final keyboardRing = _focus.hasFocus && _viaKeyboard;
    final focusColumn = _focusColumnIndex;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.containerL1,
        borderRadius: BorderRadius.circular(ArDriveRadius.lg),
        border: Border.all(color: tokens.strokeLow),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(ArDriveRadius.lg),
        child: Focus(
          focusNode: _focus,
          onKeyEvent: _onKey,
          child: Semantics(
            container: true,
            label: l10n.explorerColumnsLabel,
            child: SingleChildScrollView(
              controller: _hScroll,
              scrollDirection: Axis.horizontal,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var c = 0; c < ids.length; c++)
                    ExplorerColumn(
                      key: ValueKey('column-${ids[c]}'),
                      folderId: ids[c],
                      position: c + 1,
                      total: ids.length,
                      drive: widget.drive,
                      isOwner: widget.isOwner,
                      hideHidden: widget.hideHidden,
                      width: _widthOf(c),
                      strongIds: strong,
                      pathFolderId: c < ids.length - 1 ? ids[c + 1] : null,
                      ringedId: keyboardRing && c == focusColumn
                          ? _cursorIn(c)
                          : null,
                      revealId: _cursorIn(c),
                      initialOffset: _offsets[ids[c]] ?? 0,
                      animateIn:
                          _animatedFirstFrame && !_initial.contains(ids[c]),
                      stillArriving: widget.stillArriving,
                      onOffset: (id, offset) => _offsets[id] = offset,
                      onVisible: (id, rows) => _visibleByFolder[id] = rows,
                      onPress: _onPress,
                      onMenuRequested: _onMenuRequested,
                      onResize: (w) => _resize(c, w),
                      onResizeEnd: _saveWidths,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
