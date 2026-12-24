import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';

export 'package:flutter_portal/flutter_portal.dart'
    show Anchor, Aligned, AxisFlag, Filled;

/// Tells a list row that a menu inside it is open, so the row can stay
/// highlighted while the pointer is on the menu, as Google Drive and Finder
/// do. An [ArDriveDropdown] below it reports on its own, and takes the
/// scope's [controller] when it has none of its own.
class ArDriveRowMenuScope extends InheritedWidget {
  const ArDriveRowMenuScope({
    super.key,
    required this.onOpenChanged,
    this.controller,
    required super.child,
  });

  final ValueChanged<bool> onOpenChanged;

  /// Opens the row's menu from the row, as [ArDriveRowRightClick] does.
  final ArDriveDropdownController? controller;

  static ValueChanged<bool>? maybeOf(BuildContext context) => context
      .getInheritedWidgetOfExactType<ArDriveRowMenuScope>()
      ?.onOpenChanged;

  @override
  bool updateShouldNotify(ArDriveRowMenuScope oldWidget) => false;
}

/// Opens [menu] on a right-click anywhere on [child], a row that holds it.
class ArDriveRowRightClick extends StatelessWidget {
  const ArDriveRowRightClick({
    super.key,
    required this.menu,
    required this.child,
  });

  final ArDriveDropdownController menu;
  final Widget child;

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (event) {
          if (event.kind == PointerDeviceKind.mouse &&
              event.buttons == kSecondaryMouseButton) {
            if (menu.open()) holdBackBrowserMenu();
          }
        },
        child: child,
      );
}

/// Opens an [ArDriveDropdown] from code, such as a right-click on the row or
/// tile the menu belongs to. Give the same controller to the dropdown.
class ArDriveDropdownController {
  _ArDriveDropdownState? _state;

  bool get isOpen => _state?.visible ?? false;

  /// Opens the menu where its button is, and returns whether it did. Does
  /// nothing if it is open already or no dropdown is attached.
  bool open() {
    final state = _state;
    if (state == null || !state.mounted || state.visible) return false;
    state._toggle();
    return true;
  }
}

class ArDriveDropdown extends StatefulWidget {
  const ArDriveDropdown({
    super.key,
    required this.items,
    required this.child,
    this.contentPadding,
    this.height = 48,
    this.anchor = const Aligned(
      follower: Alignment.topLeft,
      target: Alignment.bottomLeft,
      offset: Offset(0, 4),
    ),
    this.dividerThickness,
    this.calculateVerticalAlignment,
    this.maxHeight,
    this.showScrollbars = false,
    this.onClick,
    this.hasDivider = true,
    this.hasBorder = true,
    this.header,
    this.fitContent = false,
    this.onOpenChanged,
    this.controller,
  });

  /// Lets the caller open the menu from code.
  final ArDriveDropdownController? controller;

  final double height;
  final List<ArDriveDropdownItem> items;
  final Widget child;
  final EdgeInsets? contentPadding;
  final double? dividerThickness;
  final Anchor anchor;
  final double? maxHeight;
  final bool showScrollbars;
  final Function? onClick;
  final bool hasDivider;
  final bool hasBorder;

  /// Sits above the items and outside their hover wrapper, for a menu that
  /// needs to state something rather than offer it. It does not highlight like
  /// an action; it is still dismissed by the overlay's barrier like the rest of
  /// the menu.
  final Widget? header;

  /// Whether the menu is as tall as what is in it, up to [maxHeight], rather
  /// than exactly the height it is given. For a menu whose [header] is as tall
  /// as its text, which a fixed height either cuts off or pads out.
  final bool fitContent;

  /// Called with whether the menu is open, after each change. A row of a list
  /// hears it too through [ArDriveRowMenuScope], without being given it.
  final ValueChanged<bool>? onOpenChanged;

  /// The menu's follower alignment, given whether it opens up: in the lower
  /// half of the screen, or when it fits better above (see `_placeMenu`).
  final Alignment Function(bool)? calculateVerticalAlignment;

  @override
  State<ArDriveDropdown> createState() => _ArDriveDropdownState();
}

class _ArDriveDropdownState extends State<ArDriveDropdown> {
  bool visible = false;

  /// What [ArDriveDropdown.onOpenChanged] and the row's scope last heard.
  bool _reportedOpen = false;

  /// The row that heard it, kept so a menu removed while open can still say
  /// it closed: its context can't be read once it is being disposed.
  ValueChanged<bool>? _reportedTo;
  late Anchor _anchor;

  /// The menu's button, which takes focus back when a menu opened from the
  /// keyboard closes; and the first item, which takes it when one opens
  /// (README, Menus).
  final _triggerFocus = FocusNode(debugLabel: 'menu button');
  final _itemFocus = <FocusNode>[];
  bool _openedByKeyboard = false;

  /// One focus node per item, so Up and Down can move to the next one
  /// directly.
  FocusNode _focusFor(int index) {
    while (_itemFocus.length <= index) {
      _itemFocus.add(FocusNode(debugLabel: 'menu item ${_itemFocus.length}'));
    }
    return _itemFocus[index];
  }

  /// The items that can be picked, in order.
  List<int> get _pickable => [
        for (var i = 0; i < widget.items.length; i++)
          if (!widget.items[i].isDivider && widget.items[i].onClick != null) i,
      ];

  /// Moves focus [step] items from [index], wrapping round.
  void _move(int index, int step) {
    final pickable = _pickable;
    if (pickable.isEmpty) return;
    final at = pickable.indexOf(index);
    final next = pickable[(at + step) % pickable.length];
    _focusFor(next).requestFocus();
  }

  @override
  void dispose() {
    // Removed while open, as when a menu action deletes its own row's item:
    // without this the row stayed highlighted for good.
    if (_reportedOpen) {
      final row = _reportedTo;
      final onOpenChanged = widget.onOpenChanged;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        onOpenChanged?.call(false);
        row?.call(false);
      });
    }
    if (_controller?._state == this) _controller?._state = null;
    _triggerFocus.dispose();
    for (final node in _itemFocus) {
      node.dispose();
    }
    super.dispose();
  }

  double dropdownHeight = 0;

  @override
  void initState() {
    super.initState();
    _anchor = widget.anchor;
    _attach();
  }

  /// The caller's controller, or the row's.
  ArDriveDropdownController? _controller;

  void _attach() {
    _controller = widget.controller ??
        context
            .getInheritedWidgetOfExactType<ArDriveRowMenuScope>()
            ?.controller;
    _controller?._state = this;
  }

  @override
  void didUpdateWidget(ArDriveDropdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      if (_controller?._state == this) _controller?._state = null;
      _attach();
    }
  }

  /// The menu's height once [_placeMenu] fitted it to the screen, when the
  /// whole of it fits on neither side of its button.
  double? _fittedHeight;

  @override
  void didChangeDependencies() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && visible) setState(_placeMenu);
    });

    super.didChangeDependencies();
  }

  /// Chooses whether the menu opens up or down from where its button is now,
  /// not where it was first laid out: up in the lower half of the screen, as
  /// before, and also from higher up when the menu would run off the bottom
  /// and there is more room above. When it fits on neither side, it takes the
  /// roomier one and scrolls, so every item stays in reach.
  void _placeMenu() {
    final calculate = widget.calculateVerticalAlignment;
    if (calculate == null) return;

    final renderBox = context.findRenderObject() as RenderBox?;
    if (renderBox == null || !renderBox.hasSize) return;

    final top = renderBox.localToGlobal(Offset.zero).dy;
    final screenHeight = MediaQuery.sizeOf(context).height;
    // The menu's near edge sits at the anchor's target point, not at the
    // button's top: a menu hanging from the button's bottom has that much
    // less room below.
    final base = widget.anchor;
    final anchorY = base is Aligned
        ? top + renderBox.size.height * (base.target.y + 1) / 2 + base.offset.dy
        : top + renderBox.size.height;
    // A menu hanging from its button's bottom that opens up hangs from the
    // button's top instead (below), so it has the room above the button.
    final hangsBelow = base is! Aligned || base.target.y > 0;
    final roomBelow = screenHeight - anchorY - _screenMargin;
    // Flipped, the offset is mirrored too: hanging 32 below becomes 32 above.
    final flippedTop =
        top - (base is Aligned && hangsBelow ? base.offset.dy : 0);
    final roomAbove = (hangsBelow ? flippedTop : anchorY) - _screenMargin;
    final menuHeight = dropdownHeight;

    final opensUp = top > screenHeight / 2 ||
        (menuHeight > roomBelow && roomAbove > roomBelow);
    final room = opensUp ? roomAbove : roomBelow;
    _fittedHeight = menuHeight > room && room > 0 ? room : null;

    final alignment = calculate(opensUp);

    // Only the follower is the calculation's to decide. Everything else
    // belongs to the caller and used to be discarded with it: a menu that
    // asked to hang from its button's bottom-*right*, and to be shifted
    // back inside the screen, got neither - it was re-anchored to
    // bottom-left with no shifting, and on a 320px phone it opened 51px
    // off the left edge with every item's icon outside the viewport.
    //
    // Opening up from a button's bottom, it takes the button's top edge (and
    // the mirrored offset): left on the bottom, the menu's lower edge sat on
    // the button's and covered it and whatever was beside it, such as the
    // Sync button under a drive's menu near the foot of the list.
    final flip = opensUp && hangsBelow;
    _anchor = base is Aligned
        ? Aligned(
            follower: alignment,
            target:
                flip ? Alignment(base.target.x, -base.target.y) : base.target,
            offset:
                flip ? Offset(base.offset.dx, -base.offset.dy) : base.offset,
            widthFactor: base.widthFactor,
            heightFactor: base.heightFactor,
            shiftToWithinBound: base.shiftToWithinBound,
            backup: base.backup,
          )
        : Aligned(
            follower: alignment,
            target: opensUp ? Alignment.topLeft : Alignment.bottomLeft,
          );
  }

  /// Kept clear between a placed menu and the screen's edge.
  static const _screenMargin = 8.0;

  void _toggle({bool fromKeyboard = false}) {
    widget.onClick?.call();
    setState(() {
      visible = !visible;
      if (visible) _placeMenu();
    });
    _openedByKeyboard = visible && fromKeyboard;
    if (_openedByKeyboard) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final pickable = _pickable;
        if (mounted && visible && pickable.isNotEmpty) {
          _focusFor(pickable.first).requestFocus();
        }
      });
    }
  }

  /// Closed; from the keyboard, focus goes back to the menu's button, unless
  /// what was picked put it somewhere else, such as the dialog it opened.
  void _closed() {
    if (_openedByKeyboard) {
      _openedByKeyboard = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // A dialog the pick opened is on top now, and takes focus a moment
        // later: the button under it must not take it back.
        if (ModalRoute.of(context)?.isCurrent == false) return;
        final focus = FocusManager.instance.primaryFocus;
        final fellBack = focus == null ||
            _itemFocus.contains(focus) ||
            (focus is FocusScopeNode &&
                _triggerFocus.ancestors.contains(focus));
        if (fellBack) _triggerFocus.requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // The rows grow with the reader's text scale (see ArDriveDropdownItemTile),
    // so the box that holds them has to as well or it clips them.
    final dividers = widget.items.where((item) => item.isDivider).length;
    dropdownHeight = widget.maxHeight ??
        (widget.items.length - dividers) *
                widget.height *
                MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0) +
            dividers * ArDriveDropdownItem.dividerHeight;

    final dropdownTheme = ArDriveTheme.of(context).themeData.dropdownTheme;

    if (visible != _reportedOpen) {
      final rowScope = ArDriveRowMenuScope.maybeOf(context);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || visible == _reportedOpen) return;
        _reportedOpen = visible;
        _reportedTo = rowScope;
        widget.onOpenChanged?.call(visible);
        rowScope?.call(visible);
      });
    }

    // An open menu is placed again when the window changes size. Only an
    // open one depends on it, so closed rows don't rebuild on a resize.
    if (visible) MediaQuery.sizeOf(context);

    return ArDriveOverlay(
      onVisibleChange: (value) {
        setState(() {
          visible = value;
        });
        if (!value) _closed();
      },
      visible: visible,
      anchor: _anchor,
      animate: true,
      content: _ArDriveDropdownContent(
        height: _fittedHeight ?? dropdownHeight,
        fitContent: widget.fitContent,
        child: ArDriveCard(
          border: widget.hasBorder ? ArDriveCard.menuEdge(context) : null,
          boxShadow: BoxShadowCard.shadow80,
          elevation: 5,
          contentPadding: widget.contentPadding ?? EdgeInsets.zero,
          content: SingleChildScrollView(
            child: Container(
              color: ArDriveTheme.of(context)
                  .themeData
                  .dropdownTheme
                  .backgroundColor,
              child: IntrinsicWidth(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.start,
                  children: [
                    if (widget.header != null) widget.header!,
                    Column(
                      children: List.generate(widget.items.length, (index) {
                        if (widget.items[index].isDivider) {
                          return const _DropdownDivider();
                        }
                        // A button of its own, named by its text, and
                        // disabled when it has nothing to do: without the
                        // flag the web gave it no role and no name.
                        final item = widget.items[index];
                        void pick() {
                          // A row with nothing to do keeps the menu open,
                          // so a tap can show why (its tooltip).
                          if (item.onClick == null) return;
                          item.onClick?.call();
                          // Closes, never toggles: a second press while the
                          // menu fades out must not open it again.
                          setState(() {
                            visible = false;
                          });
                          _closed();
                        }

                        return Semantics(
                          container: true,
                          button: true,
                          enabled: item.onClick != null,
                          // Tab, or Up and Down, reach it; Enter or Space
                          // picks it.
                          child: CallbackShortcuts(
                            bindings: {
                              const SingleActivator(
                                      LogicalKeyboardKey.arrowDown):
                                  () => _move(index, 1),
                              const SingleActivator(LogicalKeyboardKey.arrowUp):
                                  () => _move(index, -1),
                            },
                            child: ArDriveFocusable(
                              focusNode: _focusFor(index),
                              onActivate: item.onClick == null ? null : pick,
                              radius: 0,
                              inflate: -2,
                              child: GestureDetector(
                                onTap: pick,
                                child: ArDriveHoverWidget(
                                  hoverColor: dropdownTheme.hoverColor,
                                  defaultColor: dropdownTheme.backgroundColor,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.max,
                                    children: [
                                      // Expanded, so the item is laid out to the
                                      // menu's width. A Row hands its non-flexible
                                      // children an unbounded main axis, so an item
                                      // used to measure itself at whatever width its
                                      // longest word wanted and the menu overflowed
                                      // by the difference - which on a 320px phone
                                      // at text scale 2.0 was 58 pixels off the
                                      // right edge of every menu in the app. A
                                      // bounded width is also what lets a label
                                      // inside the item give at all.
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [widget.items[index]],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      }),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      // Tab reaches the menu's button and Enter or Space opens it, as a click
      // does; every row's menu and the page's were out of reach.
      child: ArDriveFocusable(
        focusNode: _triggerFocus,
        onActivate: () => _toggle(fromKeyboard: true),
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () => _toggle(),
          child: IgnorePointer(ignoring: visible, child: widget.child),
        ),
      ),
    );
  }
}

class _ArDriveDropdownContent extends StatelessWidget {
  const _ArDriveDropdownContent({
    required this.child,
    this.height = 200,
    this.fitContent = false,
  });

  final Widget child;
  final double height;

  /// See [ArDriveDropdown.fitContent]: [height] is then a cap.
  final bool fitContent;

  // The menu appears by fading and settling in (see ArDriveOverlay.animate),
  // at its full size. It used to grow from nothing in height, which the page
  // behind it cut off before it read as motion, and which made a menu that
  // was resized while open take a tween's worth of frames to catch up.
  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        return ArDriveScrollBar(
          isVisible: false,
          child: SingleChildScrollView(
            child: Builder(
              builder: (context) {
                final currentHeight = height.clamp(0.0, constraints.maxHeight);
                if (fitContent) {
                  return ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: currentHeight),
                    child: child,
                  );
                }
                return SizedBox(height: currentHeight, child: child);
              },
            ),
          ),
        );
      },
    );
  }
}

/// Shows [content] next to [child], placed by [anchor], while [visible].
///
/// The content goes in an [OverlayEntry] in the navigator's overlay, after the
/// page, rather than in a portal under [child]. With the browser's
/// accessibility tree on, the web engine stacks semantics nodes in tree
/// order, and a portal's content sat in the tree where its button is: every
/// row and panel after the button was stacked on top of the menu, so a mouse
/// click on an item landed on what was behind it. In the overlay, the menu's
/// nodes come last and so lie on top.
///
/// The content is built in the overlay, so it can read what's provided above
/// the navigator but not a page's own providers; pass values in instead.
class ArDriveOverlay extends StatefulWidget {
  const ArDriveOverlay({
    super.key,
    required this.content,
    this.contentPadding = const EdgeInsets.all(16),
    required this.child,
    required this.anchor,
    this.visible,
    this.onVisibleChange,
    this.closeOnBarrierTap = true,
    this.closeOnEscape,
    this.barrierColor,
    this.animate = false,
  });

  final Widget child;
  final Widget content;

  /// Whether the content fades and settles in on opening, and out on closing,
  /// as a menu does: [menuOpenDuration] and [menuCloseDuration], ease-out.
  /// Closing keeps the content in the overlay until it has gone. Skipped when
  /// the system asks for reduced motion.
  final bool animate;

  static const menuOpenDuration = Duration(milliseconds: 150);
  static const menuCloseDuration = Duration(milliseconds: 110);
  final EdgeInsets contentPadding;
  final Anchor anchor;
  final bool? visible;
  final Function(bool)? onVisibleChange;

  /// Whether a click anywhere else closes it, through a barrier that takes
  /// the click. Off for a menu that closes on its own terms, or a submenu
  /// inside a menu that already has one.
  final bool closeOnBarrierTap;

  /// Whether Escape closes it. Follows [closeOnBarrierTap] when not given.
  final bool? closeOnEscape;

  /// Fills the barrier behind the content: the scrim, for content that is a
  /// sheet over the page rather than a menu beside its button. Menus leave
  /// it clear.
  final Color? barrierColor;

  @override
  State<ArDriveOverlay> createState() => _ArDriveOverlayState();
}

class _ArDriveOverlayState extends State<ArDriveOverlay>
    with SingleTickerProviderStateMixin {
  final _link = LayerLink();
  OverlayEntry? _entry;
  late bool _visible;

  /// 0 while the content is not shown, 1 when it is; an animated overlay's
  /// entry stays in the overlay while this runs back to 0.
  late final AnimationController _motion;
  late final CurvedAnimation _curved;
  AnimationController _makeMotion() => AnimationController(
        vsync: this,
        duration: ArDriveOverlay.menuOpenDuration,
        reverseDuration: ArDriveOverlay.menuCloseDuration,
      );
  bool _closing = false;

  /// [_closing], for the overlays opened from this one's content.
  final _closingNotifier = ValueNotifier<bool>(false);

  void _setClosing(bool closing) {
    _closing = closing;
    _closingNotifier.value = closing;
  }

  /// The overlay this one was opened from, when it was opened from one's
  /// content: it closes, fades and stops taking input along with it.
  _OverlayParentScope? _parent;

  bool get _reducedMotion =>
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  /// Whether another route, such as a dialog, is open over this one's page.
  /// The entry belongs to no route, so the navigator would leave it above
  /// the dialog, and its barrier would take the dialog's clicks: it goes
  /// offstage, keeping its state, until the page is on top again.
  bool _covered = false;

  @override
  void initState() {
    super.initState();
    _visible = widget.visible ?? false;
    _motion = _makeMotion();
    _curved = CurvedAnimation(
      parent: _motion,
      curve: Curves.easeOut,
      reverseCurve: Curves.easeOut,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    _covered = route != null && !route.isCurrent;
    _sync();
    // A menu opened from a menu goes when that one starts to go. It is in its
    // own overlay entry, which the closing menu's IgnorePointer can't reach.
    final parent = _OverlayParentScope.maybeOf(context);
    if (parent?.closing != _parent?.closing) {
      _parent?.closing.removeListener(_parentClosingChanged);
      parent?.closing.addListener(_parentClosingChanged);
    }
    _parent = parent;
  }

  void _parentClosingChanged() {
    if (mounted && _parent?.closing.value == true && _visible) _close();
  }

  @override
  void didUpdateWidget(ArDriveOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible != oldWidget.visible) {
      _visible = widget.visible ?? false;
    }
    _sync();
  }

  /// Shows or hides the entry to match. It is built in another part of the
  /// tree, which can't be marked dirty while this one builds, so it catches
  /// up after the frame. A closed menu with no entry has nothing to catch up.
  void _sync() {
    if (_visible || _entry != null) {
      _afterFrame(_visible ? _show : _hide);
    }
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _parent?.closing.removeListener(_parentClosingChanged);
    _remove();
    _closingNotifier.dispose();
    _curved.dispose();
    _motion.dispose();
    super.dispose();
  }

  void _afterFrame(VoidCallback callback) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) callback();
    });
  }

  void _show() {
    final entry = _entry;
    if (entry != null) {
      if (_closing) {
        // Opened again while it was going.
        _setClosing(false);
        _motion.forward();
        if (widget.closeOnEscape ?? widget.closeOnBarrierTap) {
          HardwareKeyboard.instance.addHandler(_onKey);
        }
      }
      entry.markNeedsBuild();
      return;
    }
    if (widget.closeOnEscape ?? widget.closeOnBarrierTap) {
      HardwareKeyboard.instance.addHandler(_onKey);
    }
    final newEntry = OverlayEntry(builder: _buildEntry);
    _entry = newEntry;
    Overlay.of(context).insert(newEntry);
    if (widget.animate && !_reducedMotion) {
      _motion.forward(from: 0);
    } else {
      _motion.value = 1;
    }
  }

  /// Takes the content out: after it has faded out, for an animated one.
  void _hide({bool immediately = false}) {
    HardwareKeyboard.instance.removeHandler(_onKey);
    if (_entry == null || _closing) return;
    if (!immediately && widget.animate && !_reducedMotion) {
      _setClosing(true);
      _motion.reverse().whenComplete(() {
        if (_closing) _remove();
      });
      _entry?.markNeedsBuild();
      return;
    }
    _remove();
  }

  void _remove() {
    _setClosing(false);
    _entry?.remove();
    _entry?.dispose();
    _entry = null;
  }

  void _close() {
    setState(() => _visible = false);
    _hide();
    widget.onVisibleChange?.call(false);
  }

  /// The way out for a keyboard, and for a screen reader, which has no
  /// barrier to press.
  bool _onKey(KeyEvent event) {
    if (_covered) return false;
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _close();
      return true;
    }
    return false;
  }

  /// Where [ArDriveOverlay.child] is, in the overlay's coordinates.
  Rect? _targetRect() {
    final target = context.findRenderObject();
    final overlayBox = Overlay.of(context).context.findRenderObject();
    if (target is! RenderBox ||
        !target.hasSize ||
        !target.attached ||
        overlayBox is! RenderBox) {
      return null;
    }
    return target.localToGlobal(Offset.zero, ancestor: overlayBox) &
        target.size;
  }

  Widget _buildEntry(BuildContext overlayContext) {
    // Offstage while another route covers the page: not drawn, not clicked,
    // not read by a screen reader, and back as it was when the page returns.
    // A closing menu is already closed to the page: it takes no clicks. One
    // opened from it starts closing in the same frame (see
    // [_parentClosingChanged]), so neither does that.
    final layers = ExcludeFocus(
      excluding: _closing,
      child: IgnorePointer(ignoring: _closing, child: _buildLayers()),
    );
    return _OverlayParentScope(
      motion: _curved,
      closing: _closingNotifier,
      child: Offstage(offstage: _covered, child: layers),
    );
  }

  Widget _buildLayers() {
    return Stack(
      children: [
        if (widget.closeOnBarrierTap)
          // Out of the accessibility tree: it covers the whole screen, and
          // with the tree on the browser would put it over the menu.
          Positioned.fill(
            child: ExcludeSemantics(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _close,
                child: widget.barrierColor == null
                    ? null
                    : ColoredBox(color: widget.barrierColor!),
              ),
            ),
          ),
        // Painted where the target is painted, so the menu moves with it when
        // the page scrolls; placed within that by the anchor.
        CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          child: _AnchoredFollower(
            anchor: widget.anchor,
            // Read here rather than while laying out, where another box's
            // size can't be read. A resize or a new text scale rebuilds the
            // entry, and the link above follows a scroll.
            target: _targetRect(),
            // Built in the overlay, the content would lose the text style,
            // icon theme and Material it had under its button: the themes
            // between the button and the overlay come with it, over a
            // transparent Material for ink and expansion tiles.
            child: _wrapParentFade(_wrapMotion(
              Material(
                type: MaterialType.transparency,
                child: InheritedTheme.captureAll(
                  context,
                  widget.content,
                  to: Overlay.of(context).context,
                ),
              ),
            )),
          ),
        ),
      ],
    );
  }

  /// Faded with the overlay this one was opened from, so the two go
  /// together. That one is fully shown while this one is open.
  Widget _wrapParentFade(Widget content) {
    final parent = _parent;
    if (parent == null) return content;
    return FadeTransition(
      opacity: parent.motion,
      alwaysIncludeSemantics: true,
      child: content,
    );
  }

  /// The fade, and a settle from 96% of its size at the corner that meets the
  /// button. The barrier stays out of it: it is not part of the menu.
  Widget _wrapMotion(Widget content) {
    if (!widget.animate) return content;
    final curved = _curved;
    final anchor = widget.anchor;
    final origin = anchor is Aligned ? anchor.follower : Alignment.topLeft;
    return FadeTransition(
      opacity: curved,
      // Read by a screen reader from the first frame: it should not have to
      // wait for the fade to start.
      alwaysIncludeSemantics: true,
      child: ScaleTransition(
        scale: Tween<double>(begin: 0.96, end: 1).animate(curved),
        alignment: origin,
        child: content,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return CompositedTransformTarget(link: _link, child: widget.child);
  }
}

/// Lays out its child by an [Anchor], relative to a target whose top-left is
/// this box's origin (the [CompositedTransformFollower] above puts it there).
class _AnchoredFollower extends SingleChildRenderObjectWidget {
  const _AnchoredFollower({
    required this.anchor,
    required this.target,
    required Widget child,
  }) : super(child: child);

  final Anchor anchor;

  /// Where the target is in the overlay; null before it has been laid out.
  final Rect? target;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderAnchoredFollower(anchor: anchor, target: target);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderAnchoredFollower renderObject,
  ) {
    renderObject
      ..anchor = anchor
      ..target = target;
  }
}

class _RenderAnchoredFollower extends RenderShiftedBox {
  _RenderAnchoredFollower({
    required Anchor anchor,
    required Rect? target,
  })  : _anchor = anchor,
        _target = target,
        super(null);

  Anchor _anchor;
  set anchor(Anchor value) {
    if (value == _anchor) return;
    _anchor = value;
    markNeedsLayout();
  }

  Rect? _target;
  set target(Rect? value) {
    if (value == _target) return;
    _target = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    // As big as the overlay, which is the space the anchor places within.
    size = constraints.biggest;
    final child = this.child;
    if (child == null) return;

    final target = _target;
    final targetSize = target?.size ?? Size.zero;
    final targetTopLeft = target?.topLeft ?? Offset.zero;

    child.layout(
      _anchor.getFollowerConstraints(
        targetSize: targetSize,
        theaterConstraints: BoxConstraints.loose(size),
      ),
      parentUsesSize: true,
    );
    (child.parentData! as BoxParentData).offset = _anchor.getFollowerOffset(
      followerSize: child.size,
      targetSize: targetSize,
      // The overlay, relative to the target's top-left.
      theaterRect: (Offset.zero & size).shift(-targetTopLeft),
    );
  }

  // The menu can sit above or left of the target, outside this box's own
  // bounds, so a click is tested against the child alone.
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      hitTestChildren(result, position: position);
}

class ArDriveDropdownItem extends StatefulWidget {
  const ArDriveDropdownItem({
    super.key,
    required this.content,
    this.onClick,
  }) : isDivider = false;

  /// A line between two groups of items. Not a button: it takes no tap, no
  /// hover and no focus, and a screen reader skips it.
  const ArDriveDropdownItem.divider({super.key})
      : content = const SizedBox.shrink(),
        onClick = null,
        isDivider = true;

  final Widget content;
  final Function()? onClick;
  final bool isDivider;

  /// A divider's height: its line and the space either side.
  static const double dividerHeight = 1 + 2 * ArDriveSpacing.xxs;

  @override
  State<ArDriveDropdownItem> createState() => _ArDriveDropdownItemState();
}

class _ArDriveDropdownItemState extends State<ArDriveDropdownItem> {
  bool hovering = false;
  @override
  Widget build(BuildContext context) {
    return widget.content;
  }
}

class ArDriveHoverWidget extends StatefulWidget {
  const ArDriveHoverWidget({
    super.key,
    required this.child,
    this.showMouseCursor = true,
    required this.hoverColor,
    required this.defaultColor,
  });

  final Widget child;
  final bool showMouseCursor;
  final Color? hoverColor;
  final Color? defaultColor;

  @override
  State<ArDriveHoverWidget> createState() => _ArDriveHoverWidgetState();
}

class _ArDriveHoverWidgetState extends State<ArDriveHoverWidget> {
  bool hovering = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: widget.showMouseCursor
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onHover: (event) {
        if (widget.showMouseCursor) {
          setState(() {
            hovering = true;
          });
        }
      },
      onExit: (event) {
        if (widget.showMouseCursor) {
          setState(() {
            hovering = false;
          });
        }
      },
      child: Container(
        color: hovering ? widget.hoverColor : widget.defaultColor,
        child: widget.child,
      ),
    );
  }
}

/// The line [ArDriveDropdownItem.divider] draws between two groups.
class _DropdownDivider extends StatelessWidget {
  const _DropdownDivider();

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: ArDriveSpacing.xxs),
        child: Container(
          height: 1,
          color: ArDriveTheme.of(context).themeData.colorTokens.strokeLow,
        ),
      ),
    );
  }
}

/// What the overlays opened from an overlay's content follow: its motion,
/// to fade with it, and whether it is closing, to close with it.
class _OverlayParentScope extends InheritedWidget {
  const _OverlayParentScope({
    required this.motion,
    required this.closing,
    required super.child,
  });

  final Animation<double> motion;
  final ValueListenable<bool> closing;

  static _OverlayParentScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_OverlayParentScope>();

  @override
  bool updateShouldNotify(_OverlayParentScope oldWidget) =>
      motion != oldWidget.motion || closing != oldWidget.closing;
}
