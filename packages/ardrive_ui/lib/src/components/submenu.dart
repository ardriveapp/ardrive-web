import 'dart:math' as math;

import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

class ArDriveSubmenuItem {
  final Widget widget;
  final List<ArDriveSubmenuItem>? children;

  /// What the item does, after which the menu closes.
  ///
  /// Without it the item is not an action: a line to read, a rule, or a
  /// control that answers taps itself (a checkbox, a switch). It is drawn as
  /// it is, with no pointer and no tap of the menu's own, so a click on it
  /// neither pretends to do something nor closes the menu. A link or a
  /// control inside it can close the menu with
  /// [ArDriveSubmenu.maybeCloseOf].
  final Function? onClick;
  final bool isDisabled;

  ArDriveSubmenuItem({
    required this.widget,
    this.children,
    this.onClick,
    this.isDisabled = false,
  });
}

/// A menu that opens from [child], and items in it that open menus of their
/// own beside them.
///
/// Drawn and placed as Material's MenuAnchor did, but in the navigator's
/// overlay through [ArDriveOverlay], so that with the browser's accessibility
/// tree on a click on an item lands on the item rather than on the page
/// behind it. A click outside closes it and still reaches what it lands on;
/// Escape closes it too.
class ArDriveSubmenu extends StatefulWidget {
  const ArDriveSubmenu({
    super.key,
    required this.child,
    required this.menuChildren,
    this.alignmentOffset = Offset.zero,
    this.onOpen,
    this.onClose,
  });

  final Widget child;
  final List<ArDriveSubmenuItem> menuChildren;
  final Offset alignmentOffset;
  final Function? onOpen;
  final Function? onClose;

  /// Closes the menu that [context] is in, where it is in one: for a link or
  /// a control inside an item without [ArDriveSubmenuItem.onClick], which
  /// the menu does not close for. Null outside a menu.
  static VoidCallback? maybeCloseOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_MenuItemScope>()?.close;

  @override
  State<ArDriveSubmenu> createState() => _ArDriveSubmenuState();
}

/// Tells an item's content how to close the menu it is in.
class _MenuItemScope extends InheritedWidget {
  const _MenuItemScope({required this.close, required super.child});

  final VoidCallback close;

  @override
  bool updateShouldNotify(_MenuItemScope oldWidget) => false;
}

class _ArDriveSubmenuState extends State<ArDriveSubmenu> {
  final _controller = ArDriveMenuController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_controller.isOpen) {
      _close();
    } else {
      _controller.open();
      widget.onOpen?.call();
    }
  }

  void _close() {
    if (!_controller.isOpen) return;
    _controller.close();
    widget.onClose?.call();
  }

  @override
  Widget build(BuildContext context) {
    return ArDriveMenuAnchor(
      controller: _controller,
      alignmentOffset: widget.alignmentOffset,
      tapRegionGroupId: this,
      onClose: () => widget.onClose?.call(),
      menuChildren: [
        for (final item in widget.menuChildren)
          item.children == null
              ? _MenuItem(item: item, closeAll: _close)
              : _SubmenuItem(item: item, groupId: this, closeAll: _close),
      ],
      // What opens the menu is the caller's own button, which names itself.
      child: GestureDetector(
        onTap: _toggle,
        child: ArDriveClickArea(child: widget.child),
      ),
    );
  }
}

/// Opens and closes an [ArDriveMenuAnchor].
class ArDriveMenuController extends ChangeNotifier {
  bool _isOpen = false;

  bool get isOpen => _isOpen;

  void open() {
    if (_isOpen) return;
    _isOpen = true;
    notifyListeners();
  }

  void close() {
    if (!_isOpen) return;
    _isOpen = false;
    notifyListeners();
  }
}

/// Material's MenuAnchor, drawn and placed as it did, in the navigator's
/// overlay through [ArDriveOverlay]: with the browser's accessibility tree
/// on, a click on an item lands on the item rather than on the page behind
/// it. [controller] opens and closes it; a click outside closes it and still
/// reaches what it lands on, and Escape closes it.
class ArDriveMenuAnchor extends StatefulWidget {
  const ArDriveMenuAnchor({
    super.key,
    required this.controller,
    required this.menuChildren,
    required this.child,
    this.alignmentOffset = Offset.zero,
    this.tapRegionGroupId,
    this.onClose,
  });

  final ArDriveMenuController controller;
  final List<Widget> menuChildren;
  final Widget child;
  final Offset alignmentOffset;

  /// Shared with any menu that opens from this one, so a click in it isn't a
  /// click outside. Defaults to this menu alone.
  final Object? tapRegionGroupId;

  /// Called when it closes itself: on a click outside, or Escape.
  final VoidCallback? onClose;

  @override
  State<ArDriveMenuAnchor> createState() => _ArDriveMenuAnchorState();
}

class _ArDriveMenuAnchorState extends State<ArDriveMenuAnchor> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  @override
  void didUpdateWidget(ArDriveMenuAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  void _changed() => setState(() {});

  void _closeItself() {
    if (!widget.controller.isOpen) return;
    widget.controller.close();
    widget.onClose?.call();
  }

  @override
  Widget build(BuildContext context) {
    final groupId = widget.tapRegionGroupId ?? this;
    // While a dialog covers the page the menu is offstage, and a tap in the
    // dialog is outside it: that must not close it, or it would be gone when
    // the dialog closes.
    final route = ModalRoute.of(context);
    final covered = route != null && !route.isCurrent;

    return ArDriveOverlay(
      animate: true,
      visible: widget.controller.isOpen,
      onVisibleChange: (visible) {
        if (!visible) _closeItself();
      },
      closeOnBarrierTap: false,
      closeOnEscape: true,
      anchor: _MenuPlacement(
        alignment: Alignment.bottomLeft,
        alignmentOffset: widget.alignmentOffset,
        parentOrientation: Axis.horizontal,
      ),
      content: TapRegion(
        groupId: groupId,
        onTapOutside: covered ? null : (_) => _closeItself(),
        child: _MenuPanel(children: widget.menuChildren),
      ),
      child: TapRegion(groupId: groupId, child: widget.child),
    );
  }
}

/// The menu itself, drawn as every other menu in the app is.
class _MenuPanel extends StatelessWidget {
  const _MenuPanel({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // MenuAnchor's padding, 8 above and below, less the visual density: none
    // on a desktop browser, where the density is compact.
    final density = theme.visualDensity.baseSizeAdjustment;
    final padding = EdgeInsets.symmetric(
      horizontal: math.max(0, density.dx),
      vertical: math.max(0, 8 + density.dy),
    );

    final dropdown = ArDriveTheme.of(context).themeData.dropdownTheme;

    // The app's one menu: the card ArDriveDropdown draws, with its corners,
    // shadow and surface. A Material inside it carries the items' ink.
    //
    // The edge is painted over the card, not added to it, so the items sit
    // where Material's MenuAnchor put them.
    return IntrinsicWidth(
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: ArDriveCard.menuEdge(context),
          borderRadius: BorderRadius.circular(ArDriveRadius.md),
        ),
        child: ArDriveCard(
          borderRadius: ArDriveRadius.md,
          boxShadow: BoxShadowCard.shadow80,
          backgroundColor: dropdown.backgroundColor,
          contentPadding: EdgeInsets.zero,
          content: Material(
            type: MaterialType.transparency,
            child: Padding(
              padding: padding,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: children,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// An item that does something, then closes the whole menu; or, without
/// [ArDriveSubmenuItem.onClick], one that is only drawn.
class _MenuItem extends StatelessWidget {
  const _MenuItem({required this.item, required this.closeAll});

  final ArDriveSubmenuItem item;
  final VoidCallback closeAll;

  @override
  Widget build(BuildContext context) {
    final content = _MenuItemScope(close: closeAll, child: item.widget);

    // Not an action: a line to read, a rule, or a control with taps of its
    // own. No pointer, no tap that closes the menu, and not a button to a
    // screen reader. The pointer is set rather than left to whatever is
    // under the menu, and a link or control inside still sets its own.
    if (item.onClick == null) {
      return MouseRegion(cursor: SystemMouseCursors.basic, child: content);
    }

    // A button of its own, named by its text: without the flag the web gave
    // the item no role and no name.
    return Semantics(
      container: true,
      button: true,
      enabled: !item.isDisabled,
      child: GestureDetector(
        onTap: () {
          if (item.isDisabled) return;
          item.onClick?.call();
          closeAll();
        },
        child: ArDriveClickArea(
          showCursor: !item.isDisabled,
          child: content,
        ),
      ),
    );
  }
}

/// An item that opens a menu of its own beside it.
class _SubmenuItem extends StatefulWidget {
  const _SubmenuItem({
    required this.item,
    required this.groupId,
    required this.closeAll,
  });

  final ArDriveSubmenuItem item;
  final Object groupId;
  final VoidCallback closeAll;

  @override
  State<_SubmenuItem> createState() => _SubmenuItemState();
}

class _SubmenuItemState extends State<_SubmenuItem> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final item = widget.item;

    return ArDriveOverlay(
      animate: true,
      visible: _open,
      // Closed with the menu it opens from.
      onVisibleChange: (visible) {
        if (!visible && _open) setState(() => _open = false);
      },
      // The menu it opens from has the click-outside and Escape handling.
      closeOnBarrierTap: false,
      anchor: const _MenuPlacement(
        alignment: Alignment.topRight,
        parentOrientation: Axis.vertical,
      ),
      content: TapRegion(
        groupId: widget.groupId,
        child: _MenuPanel(
          children: [
            for (final child in item.children!)
              child.children == null
                  ? _MenuItem(item: child, closeAll: widget.closeAll)
                  : _SubmenuItem(
                      item: child,
                      groupId: widget.groupId,
                      closeAll: widget.closeAll,
                    ),
          ],
        ),
      ),
      child: Semantics(
        container: true,
        button: true,
        enabled: !item.isDisabled,
        child: GestureDetector(
          onTap: () {
            if (item.isDisabled) return;
            setState(() => _open = !_open);
          },
          child: ArDriveClickArea(
            showCursor: !item.isDisabled,
            child: ArDriveClickArea(child: item.widget),
          ),
        ),
      ),
    );
  }
}

/// Where Material's MenuAnchor put a menu, as an [Anchor]: [alignment] on
/// the button plus [alignmentOffset], moved to the other side of the button
/// when it would leave the screen, and otherwise pushed back onto it. Its
/// size stays 8px inside the screen's edges.
@immutable
class _MenuPlacement implements Anchor {
  const _MenuPlacement({
    required this.alignment,
    this.alignmentOffset = Offset.zero,
    required this.parentOrientation,
  });

  final Alignment alignment;
  final Offset alignmentOffset;

  /// Horizontal for a menu that opens from a button, vertical for one that
  /// opens from an item in another menu. Only the first moves its offset
  /// with it when it flips above the button.
  final Axis parentOrientation;

  static const _screenMargin = 8.0;

  @override
  BoxConstraints getFollowerConstraints({
    required Size targetSize,
    required BoxConstraints theaterConstraints,
  }) {
    return BoxConstraints.loose(theaterConstraints.biggest)
        .deflate(const EdgeInsets.all(_screenMargin));
  }

  @override
  Offset getFollowerOffset({
    required Size followerSize,
    required Size targetSize,
    required Rect theaterRect,
  }) {
    // In the target's coordinates, as the anchor works: the button is at the
    // origin and the screen is theaterRect.
    final anchorRect = Offset.zero & targetSize;
    final allowed = theaterRect;
    final desired = alignment.withinRect(anchorRect) + alignmentOffset;
    var x = desired.dx;
    var y = desired.dy;

    bool offLeft(double x) => x < allowed.left;
    bool offRight(double x) => x + followerSize.width > allowed.right;
    bool offTop(double y) => y < allowed.top;
    bool offBottom(double y) => y + followerSize.height > allowed.bottom;

    // The menu is a vertical list, so a menu opening from a horizontal parent
    // has a different orientation from it and is pushed rather than flipped.
    final flipsSideways = parentOrientation == Axis.vertical;

    if (followerSize.width >= allowed.width) {
      x = allowed.left;
    } else if (offLeft(x)) {
      final newX = anchorRect.right + alignmentOffset.dx;
      x = flipsSideways && !offRight(newX) ? newX : allowed.left;
    } else if (offRight(x)) {
      final newX = anchorRect.left - followerSize.width - alignmentOffset.dx;
      x = flipsSideways && !offLeft(newX)
          ? newX
          : allowed.right - followerSize.width;
    }

    if (followerSize.height >= allowed.height) {
      y = allowed.top;
    } else if (offTop(y)) {
      final newY = anchorRect.bottom;
      y = !offBottom(newY) ? newY : allowed.top;
    } else if (offBottom(y)) {
      final newY = anchorRect.top - followerSize.height;
      if (!offTop(newY)) {
        y = parentOrientation == Axis.horizontal
            ? newY - alignmentOffset.dy
            : newY;
      } else {
        y = allowed.bottom - followerSize.height;
      }
    }
    return Offset(x, y);
  }
}
