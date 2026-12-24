import 'dart:math' as math;

import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';

/// Height of a section's header line.
const double galleryHeaderHeight = 44;

/// Room left under the last row of a section, before the next header.
const double gallerySectionSpacing = ArDriveSpacing.md;

/// One run of tiles in an [ArDriveSectionedGallery]: a month, or the
/// folders. Items are numbered across all sections, in order.
class ArDriveGallerySection {
  const ArDriveGallerySection({
    required this.key,
    required this.itemCount,
    this.header,
    this.targetRowHeight,
    this.gap,
  });

  /// Identifies the section (a month) between rebuilds.
  final Object key;
  final int itemCount;

  /// Shown above the section's rows, [galleryHeaderHeight] tall.
  final Widget? header;

  /// Overrides the default row height, such as for a row of folders.
  final double? targetRowHeight;
  final double? gap;
}

/// Where one row of tiles sits, in scroll coordinates.
class GalleryRowGeometry {
  const GalleryRowGeometry({
    required this.section,
    required this.top,
    required this.height,
    required this.items,
    required this.lefts,
  });

  final int section;
  final double top;
  final double height;

  /// Items with their gallery-wide index.
  final List<JustifiedItem> items;

  /// Each item's left edge within the row.
  final List<double> lefts;

  int get first => items.first.index;
  int get last => items.last.index;
  double centerOf(int position) => lefts[position] + items[position].width / 2;
}

enum GalleryDirection { left, right, up, down }

/// The whole gallery laid out: every row's place and every section's offset.
/// Pure, so keyboard movement and the timeline are tested without a widget.
class ArDriveGalleryGeometry {
  ArDriveGalleryGeometry._({
    required this.rows,
    required this.sectionOffsets,
    required this.contentHeight,
    required this.itemCount,
    required this.lines,
  });

  final List<GalleryRowGeometry> rows;

  /// The scroll offset of each section's top (its header, when it has one).
  final List<double> sectionOffsets;
  final double contentHeight;
  final int itemCount;

  /// What the list builds: header lines and row lines, in order.
  final List<GalleryLine> lines;

  /// Lays [sections] out in [width], tiles sized by [aspectRatioOf] (gallery
  /// wide index).
  static ArDriveGalleryGeometry compute({
    required List<ArDriveGallerySection> sections,
    required double Function(int index) aspectRatioOf,
    required double width,
    required double defaultRowHeight,
    required double defaultGap,
    double paddingTop = 0,
  }) {
    final rows = <GalleryRowGeometry>[];
    final lines = <GalleryLine>[];
    final offsets = <double>[];
    var y = paddingTop;
    var firstIndex = 0;

    for (var s = 0; s < sections.length; s++) {
      final section = sections[s];
      offsets.add(y);
      if (section.header != null) {
        lines.add(GalleryLine.header(s, y, galleryHeaderHeight));
        y += galleryHeaderHeight;
      }
      final gap = sanitizeGap(section.gap ?? defaultGap, width);
      final laid = computeJustifiedLayout(
        aspectRatios: [
          for (var i = 0; i < section.itemCount; i++)
            aspectRatioOf(firstIndex + i),
        ],
        availableWidth: width,
        targetRowHeight: section.targetRowHeight ?? defaultRowHeight,
        gap: gap,
      );
      for (var r = 0; r < laid.length; r++) {
        final row = laid[r];
        final items = [
          for (final item in row.items)
            JustifiedItem(firstIndex + item.index, item.width, item.height),
        ];
        var left = 0.0;
        final lefts = <double>[];
        for (final item in items) {
          lefts.add(left);
          left += item.width + gap;
        }
        final last = r == laid.length - 1;
        final lineHeight = row.height + (last ? gallerySectionSpacing : gap);
        rows.add(GalleryRowGeometry(
          section: s,
          top: y,
          height: row.height,
          items: items,
          lefts: lefts,
        ));
        lines.add(GalleryLine.row(s, rows.length - 1, y, lineHeight, gap));
        y += lineHeight;
      }
      firstIndex += section.itemCount;
    }

    return ArDriveGalleryGeometry._(
      rows: rows,
      sectionOffsets: offsets,
      contentHeight: y,
      itemCount: firstIndex,
      lines: lines,
    );
  }

  /// The row holding [index], or null.
  int? rowOf(int index) {
    var lo = 0, hi = rows.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) ~/ 2;
      final row = rows[mid];
      if (index < row.first) {
        hi = mid - 1;
      } else if (index > row.last) {
        lo = mid + 1;
      } else {
        return mid;
      }
    }
    return null;
  }

  /// Where the tile at [index] is, in the gallery's content: x from the
  /// left of its rows, y from the top of the scroll. Null for no such tile.
  Rect? rectOf(int index) {
    final r = rowOf(index);
    if (r == null) return null;
    final row = rows[r];
    final position = index - row.first;
    final item = row.items[position];
    return Rect.fromLTWH(row.lefts[position], row.top, item.width, item.height);
  }

  /// The tile at [point], in the same coordinates as [rectOf]; null over a
  /// header, a gap or past the last tile.
  int? itemAt(Offset point) {
    var lo = 0, hi = rows.length - 1, found = -1;
    while (lo <= hi) {
      final mid = (lo + hi) ~/ 2;
      if (rows[mid].top <= point.dy) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    if (found < 0) return null;
    final row = rows[found];
    if (point.dy >= row.top + row.height) return null;
    for (var i = 0; i < row.items.length; i++) {
      final left = row.lefts[i];
      if (point.dx >= left && point.dx < left + row.items[i].width) {
        return row.items[i].index;
      }
    }
    return null;
  }

  /// The tile at [point], or the nearest one in the row at that height when
  /// [point] is in a gap or over a header: what a pinch holds in place.
  int? itemNear(Offset point) {
    final hit = itemAt(point);
    if (hit != null || rows.isEmpty) return hit;
    var lo = 0, hi = rows.length - 1, found = 0;
    while (lo <= hi) {
      final mid = (lo + hi) ~/ 2;
      if (rows[mid].top <= point.dy) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    final row = rows[found];
    var best = 0;
    var bestDistance = double.infinity;
    for (var i = 0; i < row.items.length; i++) {
      final d = (row.centerOf(i) - point.dx).abs();
      if (d < bestDistance) {
        bestDistance = d;
        best = i;
      }
    }
    return row.items[best].index;
  }

  /// The section whose top is at or above [offset].
  int sectionAt(double offset) {
    var found = 0;
    for (var i = 0; i < sectionOffsets.length; i++) {
      if (sectionOffsets[i] <= offset + 1) found = i;
    }
    return found;
  }

  /// The tile to move to from [index], or null when there is none that way.
  /// Left and right follow the order; up and down stay as near as they can to
  /// the same place across, in the row above or below, whatever its section.
  int? neighbour(int index, GalleryDirection direction) {
    switch (direction) {
      case GalleryDirection.left:
        return index > 0 ? index - 1 : null;
      case GalleryDirection.right:
        return index < itemCount - 1 ? index + 1 : null;
      case GalleryDirection.up:
      case GalleryDirection.down:
        final r = rowOf(index);
        if (r == null) return null;
        final target = r + (direction == GalleryDirection.down ? 1 : -1);
        if (target < 0 || target >= rows.length) return null;
        final from = rows[r];
        final position = index - from.first;
        final x = from.centerOf(position);
        final row = rows[target];
        var best = 0;
        var bestDistance = double.infinity;
        for (var i = 0; i < row.items.length; i++) {
          final d = (row.centerOf(i) - x).abs();
          if (d < bestDistance) {
            bestDistance = d;
            best = i;
          }
        }
        return row.items[best].index;
    }
  }
}

/// One line of the gallery's list: a section's header, or one of its rows.
class GalleryLine {
  const GalleryLine.header(this.section, this.top, this.extent)
      : row = null,
        gap = 0;
  const GalleryLine.row(
      this.section, int this.row, this.top, this.extent, this.gap);

  final int section;
  final int? row;
  final double top;
  final double extent;
  final double gap;
}

/// Drives an [ArDriveSectionedGallery]: its scroll, and where everything is
/// once laid out, for the timeline and for moving between tiles.
class ArDriveSectionedGalleryController extends ChangeNotifier {
  ArDriveSectionedGalleryController({ScrollController? scroll})
      : scroll = scroll ?? ScrollController(),
        _ownsScroll = scroll == null;

  final ScrollController scroll;
  final bool _ownsScroll;
  ArDriveGalleryGeometry? _geometry;

  ArDriveGalleryGeometry? get geometry => _geometry;

  ({int index, double fraction, double viewportY})? _hold;

  /// Keeps the tile at [index] where it is on screen through the next new
  /// layout (a change of tile size): the point [fraction] of the way down
  /// it stays [viewportY] from the top of the gallery. Applied while the
  /// new layout is made, so no frame shows the old offset with new tiles.
  void holdItem(
    int index, {
    required double fraction,
    required double viewportY,
  }) {
    _hold = (index: index, fraction: fraction, viewportY: viewportY);
  }

  /// The offset that keeps the held tile in place in [geometry], if a hold
  /// is waiting; clears it either way.
  double? _takeHold(ArDriveGalleryGeometry geometry) {
    final hold = _hold;
    _hold = null;
    if (hold == null) return null;
    final rect = geometry.rectOf(hold.index);
    if (rect == null) return null;
    return rect.top + hold.fraction * rect.height - hold.viewportY;
  }

  void setGeometry(ArDriveGalleryGeometry geometry) {
    if (identical(_geometry, geometry)) return;
    _geometry = geometry;
    notifyListeners();
  }

  /// Scrolls just enough for the row holding [index] to be on screen.
  void ensureVisible(int index) {
    final geometry = _geometry;
    if (geometry == null || !scroll.hasClients) return;
    final r = geometry.rowOf(index);
    if (r == null) return;
    final row = geometry.rows[r];
    final position = scroll.position;
    final top = row.top;
    final bottom = row.top + row.height;
    final viewTop = position.pixels;
    final viewBottom = viewTop + position.viewportDimension;
    double? target;
    if (top < viewTop) {
      target = top - ArDriveSpacing.sm;
    } else if (bottom > viewBottom) {
      target = bottom - position.viewportDimension + ArDriveSpacing.sm;
    }
    if (target != null) {
      scroll.jumpTo(target.clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ));
    }
  }

  void jumpToSection(int section) {
    final geometry = _geometry;
    if (geometry == null || !scroll.hasClients) return;
    if (section < 0 || section >= geometry.sectionOffsets.length) return;
    final position = scroll.position;
    // Not clamped to the list's extent: until every row is built that is an
    // estimate, and a short one would stop the jump before the month. The
    // list corrects an offset past its real end when it lays out.
    scroll.jumpTo(
        math.max(position.minScrollExtent, geometry.sectionOffsets[section]));
  }

  @override
  void dispose() {
    if (_ownsScroll) scroll.dispose();
    super.dispose();
  }
}

typedef GallerySectionTileBuilder = Widget Function(
  BuildContext context,
  int index,
  Size size,
);

/// Photos in justified rows, in sections with headers: the months of a
/// folder. Like [ArDriveJustifiedGallery], rows are built lazily, so only
/// what is on screen exists; unlike it, it knows where everything is, which
/// the timeline and arrow-key movement need ([ArDriveSectionedGalleryController]).
class ArDriveSectionedGallery extends StatefulWidget {
  const ArDriveSectionedGallery({
    super.key,
    required this.controller,
    required this.sections,
    required this.aspectRatioOf,
    required this.tileBuilder,
    this.itemKeyOf,
    this.padding = EdgeInsets.zero,
    this.layoutRevision = 0,
    this.targetRowHeight,
    this.isPhone,
    this.animateReflow = false,
  });

  /// Defaults to the screen's width, see [galleryScreenIsPhone].
  final bool? isPhone;

  /// Whether a change of [targetRowHeight] (a pinch between tile sizes)
  /// glides the tiles into their new places, over [galleryReflowDuration],
  /// instead of jumping. Only the tiles built are moved, and nothing moves
  /// when the platform asks for reduced motion. A change of width, of what is
  /// shown or of its order is never animated.
  final bool animateReflow;

  final ArDriveSectionedGalleryController controller;
  final List<ArDriveGallerySection> sections;

  /// width / height for the item at a gallery-wide index, or null if unknown.
  final double? Function(int index) aspectRatioOf;
  final GallerySectionTileBuilder tileBuilder;
  final Key Function(int index)? itemKeyOf;
  final EdgeInsets padding;

  /// Change when ratios or the order change without the counts changing.
  final Object layoutRevision;
  final double? targetRowHeight;

  @override
  State<ArDriveSectionedGallery> createState() =>
      _ArDriveSectionedGalleryState();
}

/// How long the tiles take to glide to their new places when the size changes.
const Duration galleryReflowDuration = Duration(milliseconds: 220);

class _ArDriveSectionedGalleryState extends State<ArDriveSectionedGallery>
    with SingleTickerProviderStateMixin {
  ArDriveGalleryGeometry? _geometry;
  Object? _key;

  late final AnimationController _reflowController = AnimationController(
    vsync: this,
    duration: galleryReflowDuration,
  )..addStatusListener((status) {
      if (status == AnimationStatus.completed && _fromRect != null) {
        // The glide is over: the tiles are where they are drawn again.
        if (mounted) {
          setState(() => _fromRect = null);
        } else {
          _fromRect = null;
        }
      }
    });
  late final Animation<double> _reflow = CurvedAnimation(
    parent: _reflowController,
    curve: Curves.easeOut,
  );

  /// Where each tile was drawn, on screen (from the top of the gallery), when
  /// the size last changed: what the tiles glide from. Null when they are
  /// not gliding. It is the tile as painted, so a size changed again in the
  /// middle of a glide starts from where the tiles are, not from where they
  /// were headed.
  Rect? Function(int index)? _fromRect;

  /// Where the scroll is in the new layout.
  double _toScroll = 0;

  /// The gallery's height, which decides how far from the screen a tile
  /// still glides (see [_glides]).
  double _viewport = 0;

  /// Whether a tile that was drawn at [old] takes part in the glide. One that
  /// was far from the screen just appears where it is headed.
  bool _glides(Rect old) =>
      !(old.top > _viewport * 1.5 || old.bottom < -_viewport * 0.5);

  /// Every tile's painted place, as of now: its laid-out place in [geometry]
  /// at [scroll], moved back along an unfinished glide.
  Rect? Function(int index) _paintedRects(
    ArDriveGalleryGeometry geometry,
    double scroll,
  ) {
    final earlier = _fromRect;
    final t = _reflow.value;
    final gliding = earlier != null && t < 1;
    return (index) {
      final laid = geometry.rectOf(index);
      if (laid == null) return null;
      final now = laid.shift(Offset(0, -scroll));
      final from = gliding ? earlier(index) : null;
      // A tile the glide left alone is drawn where it is laid out.
      if (from == null || !_glides(from)) return now;
      final height = from.height + (now.height - from.height) * t;
      return Rect.fromLTWH(
        from.left + (now.left - from.left) * t,
        from.top + (now.top - from.top) * t,
        now.width * height / now.height,
        height,
      );
    };
  }

  /// What the last layout was made from, to tell a change of size alone.
  double? _lastTarget;
  double? _lastWidth;
  Object? _lastShape;

  @override
  void dispose() {
    _reflowController.dispose();
    super.dispose();
  }

  ArDriveGalleryGeometry _layout(
    double width,
    double target,
    double gap, {
    required bool reduceMotion,
  }) {
    // Reduced motion asked for in the middle of a glide: it ends now, the
    // tiles where they are headed.
    if (reduceMotion && _fromRect != null) {
      _fromRect = null;
      _reflowController.value = 1;
    }
    // Everything but the size of the tiles.
    final shape = Object.hash(
      gap,
      widget.layoutRevision,
      widget.padding.top,
      Object.hashAll([
        for (final s in widget.sections)
          Object.hash(
              s.key, s.itemCount, s.targetRowHeight, s.gap, s.header != null),
      ]),
    );
    final key = Object.hash(width, target, shape);
    if (_key != key || _geometry == null) {
      _key = key;
      final previous = _geometry;
      final scroll = widget.controller.scroll;
      final scrollBefore = scroll.hasClients ? scroll.position.pixels : 0.0;
      final glide = widget.animateReflow &&
          !reduceMotion &&
          previous != null &&
          _lastTarget != target &&
          _lastWidth == width &&
          _lastShape == shape;
      _lastTarget = target;
      _lastWidth = width;
      _lastShape = shape;
      _geometry = ArDriveGalleryGeometry.compute(
        sections: widget.sections,
        aspectRatioOf: (i) => widget.aspectRatioOf(i) ?? 1,
        width: width,
        defaultRowHeight: target,
        defaultGap: gap,
        paddingTop: widget.padding.top,
      );
      final geometry = _geometry!;
      final held = widget.controller._takeHold(geometry);
      if (held != null && scroll.hasClients) {
        // During layout, before the list is laid out at the new size:
        // corrected, not jumped, so nothing is told mid-layout. Kept inside
        // the new content; the list settles any remainder as it lays out.
        final position = scroll.position;
        final end = geometry.contentHeight +
            widget.padding.bottom -
            position.viewportDimension;
        position.correctPixels(held.clamp(0.0, math.max(0.0, end)));
      }
      if (glide) {
        _fromRect = _paintedRects(previous, scrollBefore);
        _toScroll = scroll.hasClients ? scroll.position.pixels : scrollBefore;
        // Drawn where the tiles were for this frame, then let go.
        _reflowController.value = 0;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && identical(_geometry, geometry)) {
            _reflowController.forward();
          }
        });
      } else {
        _fromRect = null;
        _reflowController.value = 1;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(_geometry, geometry)) {
          widget.controller.setGeometry(geometry);
        }
      });
    }
    return _geometry!;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final phone = widget.isPhone ?? galleryScreenIsPhone(context);
      final target = widget.targetRowHeight ??
          galleryTargetRowHeight(MediaQuery.sizeOf(context), isPhone: phone);
      final width =
          math.max(1.0, constraints.maxWidth - widget.padding.horizontal);
      final gap = phone ? galleryPhoneGap : galleryDesktopGap;
      final geometry = _layout(
        width,
        target,
        gap,
        reduceMotion: MediaQuery.maybeDisableAnimationsOf(context) ?? false,
      );
      final animate = widget.animateReflow;
      final gliding = _fromRect != null;
      final viewport = constraints.maxHeight.isFinite
          ? constraints.maxHeight
          : MediaQuery.sizeOf(context).height;
      _viewport = viewport;

      Widget tile(int index, Rect at, Size size) {
        final child = KeyedSubtree(
          key: widget.itemKeyOf?.call(index) ?? ValueKey(index),
          child: widget.tileBuilder(context, index, size),
        );
        // Not asked for: the tile is exactly what the builder made.
        if (!animate) return child;
        return _ReflowTile(
          animation: _reflow,
          from: _glideFrom(index, at, viewport),
          child: child,
        );
      }

      // Tiles do not take taps while they glide: a tap would land where a
      // tile is headed, not where it is drawn. Absorbed here, not ignored, so
      // the pinch's listener above still sees every finger.
      return AbsorbPointer(
        absorbing: gliding,
        child: ListView.custom(
          controller: widget.controller.scroll,
          padding: widget.padding,
          // A little past the screen, so the next row is already built; what
          // loads is decided by the tiles, not by this.
          //
          // While tiles glide it reaches further: a tile headed beyond the
          // screen is still built, so it glides out of sight instead of
          // vanishing as the glide starts. It loads nothing there; what
          // loads is decided by the tiles, from where they are on screen.
          cacheExtent: gliding ? math.max(400, viewport * 2) : 400,
          semanticChildCount: geometry.lines.length,
          // Every line's height is known, so a long seek lays out only where
          // it lands. Flutter 3.19 can ask past the last line while it finds
          // the line at an offset beyond the end; any extent there ends its
          // search.
          itemExtentBuilder: (i, _) => i < geometry.lines.length
              ? geometry.lines[i].extent
              : double.infinity,
          childrenDelegate: _GalleryLinesDelegate(
            childCount: geometry.lines.length,
            extent: geometry.lines.isEmpty
                ? 0
                : geometry.lines.last.top +
                    geometry.lines.last.extent -
                    geometry.lines.first.top,
            builder: (context, i) {
              final line = geometry.lines[i];
              final row = line.row;
              if (row == null) {
                final header = widget.sections[line.section].header!;
                return SizedBox(
                  key: ValueKey(
                      'gallery-header-${widget.sections[line.section].key}'),
                  height: line.extent,
                  child: header,
                );
              }
              final g = geometry.rows[row];
              return Padding(
                padding: EdgeInsets.only(bottom: line.extent - g.height),
                child: SizedBox(
                  height: g.height,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (var k = 0; k < g.items.length; k++) ...[
                        if (k > 0) SizedBox(width: line.gap),
                        SizedBox(
                          width: g.items[k].width,
                          height: g.items[k].height,
                          child: tile(
                            g.items[k].index,
                            Rect.fromLTWH(
                              g.lefts[k],
                              g.top,
                              g.items[k].width,
                              g.items[k].height,
                            ),
                            Size(g.items[k].width, g.items[k].height),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );
    });
  }
}

extension on _ArDriveSectionedGalleryState {
  /// Where the tile at [index], now at [to], was drawn before the size
  /// changed, relative to where it is now; null when it was not near the
  /// screen, so a tile never flies in from far away.
  _Glide? _glideFrom(int index, Rect to, double viewport) {
    final old = _fromRect?.call(index);
    if (old == null || to.height <= 0) return null;
    if (!_glides(old)) return null;
    return _Glide(
      offset: Offset(old.left - to.left, old.top - (to.top - _toScroll)),
      scale: old.height / to.height,
    );
  }
}

class _Glide {
  const _Glide({required this.offset, required this.scale});

  /// Where the tile was drawn, from where it is now.
  final Offset offset;

  /// How big it was drawn, as a multiple of what it is now: one factor for
  /// both directions, so a photo is never stretched.
  final double scale;
}

/// A tile gliding from where it was to where it is: while [animation] runs it
/// is drawn translated and scaled from its old place, and then is not.
/// Layout is not touched, only painting, so it costs one transform per tile.
class _ReflowTile extends StatelessWidget {
  const _ReflowTile({
    required this.animation,
    required this.from,
    required this.child,
  });

  final Animation<double> animation;
  final _Glide? from;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final glide = from;
    // The same widgets whether gliding or not, so a tile that is rebuilt
    // when the glide ends is the same tile: it keeps its image and its state.
    return AnimatedBuilder(
      animation: glide == null ? kAlwaysCompleteAnimation : animation,
      child: child,
      builder: (context, child) {
        final left = glide == null ? 0.0 : 1 - animation.value;
        return Transform(
          transform: glide == null || left <= 0
              ? Matrix4.identity()
              : (Matrix4.identity()
                ..translate(glide.offset.dx * left, glide.offset.dy * left)
                ..scale(1 + (glide.scale - 1) * left)),
          child: child,
        );
      },
    );
  }
}

/// The gallery's lines, with their total height: Flutter 3.19's list
/// otherwise estimates it from the lines built so far, even when every
/// line's height is given, and a jump far down stops short of where it was
/// sent.
class _GalleryLinesDelegate extends SliverChildBuilderDelegate {
  _GalleryLinesDelegate({
    required NullableIndexedWidgetBuilder builder,
    required int childCount,
    required this.extent,
  }) : super(builder, childCount: childCount);

  final double extent;

  @override
  double? estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) =>
      extent;
}
