import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ArDriveGalleryGeometry geometry(
  List<int> counts, {
  double width = 400,
  double ratio = 1,
  double rowHeight = 100,
}) =>
    ArDriveGalleryGeometry.compute(
      sections: [
        for (var i = 0; i < counts.length; i++)
          ArDriveGallerySection(
            key: 's$i',
            itemCount: counts[i],
            header: const SizedBox(),
          ),
      ],
      aspectRatioOf: (_) => ratio,
      width: width,
      defaultRowHeight: rowHeight,
      defaultGap: 4,
    );

void main() {
  group('ArDriveGalleryGeometry', () {
    test('a tile\'s rect and the tile at a point agree, gaps hit nothing', () {
      final g = geometry([5, 3]);
      for (var i = 0; i < g.itemCount; i++) {
        final rect = g.rectOf(i)!;
        expect(g.itemAt(rect.center), i, reason: 'tile $i');
        expect(g.itemAt(rect.topLeft), i, reason: 'tile $i top left');
        // The gap after a tile, and the one under its row.
        expect(g.itemAt(Offset(rect.right + 1, rect.center.dy)), isNull);
        expect(g.itemAt(Offset(rect.center.dx, rect.bottom + 1)), isNull);
      }
      // A header and past the end.
      expect(g.itemAt(const Offset(10, 10)), isNull);
      expect(g.itemAt(Offset(10, g.contentHeight + 10)), isNull);
      expect(g.rectOf(g.itemCount), isNull);
    });

    test('the tile near a gap or a header is the nearest in that row', () {
      final g = geometry([5, 3]);
      final rect = g.rectOf(1)!;
      expect(g.itemNear(Offset(rect.right + 1, rect.center.dy)), 1);
      expect(g.itemNear(rect.center), 1);
      // Over the first header: the first row's nearest tile.
      expect(g.itemNear(const Offset(1, 1)), 0);
    });

    test('numbers items across sections and records each section\'s top', () {
      final g = geometry([5, 3]);
      expect(g.itemCount, 8);
      expect(g.sectionOffsets.first, 0);
      expect(g.sectionOffsets[1], greaterThan(galleryHeaderHeight));
      // Every item sits in exactly one row.
      final seen = [for (final r in g.rows) ...r.items.map((i) => i.index)];
      expect(seen, [0, 1, 2, 3, 4, 5, 6, 7]);
      // The second section's first row starts after its header.
      final first = g.rows.firstWhere((r) => r.section == 1);
      expect(first.top, g.sectionOffsets[1] + galleryHeaderHeight);
    });

    test('left and right follow the order across a section edge', () {
      final g = geometry([2, 2]);
      expect(g.neighbour(0, GalleryDirection.left), isNull);
      expect(g.neighbour(1, GalleryDirection.right), 2);
      expect(g.neighbour(2, GalleryDirection.left), 1);
      expect(g.neighbour(3, GalleryDirection.right), isNull);
    });

    test('up and down stay as near the same place across as they can', () {
      // 400 px wide, square tiles of about 100 px: four to a row.
      final g = geometry([10]);
      expect(g.rows.first.items.length, greaterThan(2));
      final perRow = g.rows.first.items.length;
      // Directly below.
      expect(g.neighbour(1, GalleryDirection.down), perRow + 1);
      expect(g.neighbour(perRow + 1, GalleryDirection.up), 1);
      // Nothing above the first row or below the last.
      expect(g.neighbour(0, GalleryDirection.up), isNull);
      expect(g.neighbour(9, GalleryDirection.down), isNull);
    });

    test('down from a short last row lands on the nearest tile below', () {
      final g = geometry([5, 6]);
      // Row 0 of section 0 is full (4), its second row holds one tile (4),
      // and going down from it crosses into the next month's first row.
      final lastOfFirstSection = g.rowOf(4)!;
      final below = g.neighbour(4, GalleryDirection.down)!;
      expect(g.rows[g.rowOf(below)!].section, 1);
      expect(g.rowOf(below), lastOfFirstSection + 1);
    });

    test('sectionAt finds the month an offset is in', () {
      final g = geometry([8, 8, 8]);
      expect(g.sectionAt(0), 0);
      expect(g.sectionAt(g.sectionOffsets[1]), 1);
      expect(g.sectionAt(g.sectionOffsets[2] + 10), 2);
    });
  });

  group('ArDriveSectionedGallery', () {
    Widget app(
      ArDriveSectionedGalleryController controller,
      List<int> counts, {
      double width = 400,
      double height = 300,
    }) =>
        ArDriveApp(
          builder: (context) => MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: width,
                  height: height,
                  child: Stack(children: [
                    Positioned.fill(
                      child: ArDriveSectionedGallery(
                        controller: controller,
                        targetRowHeight: 100,
                        sections: [
                          for (var i = 0; i < counts.length; i++)
                            ArDriveGallerySection(
                              key: 's$i',
                              itemCount: counts[i],
                              header: Text('Month $i'),
                            ),
                        ],
                        aspectRatioOf: (_) => 1,
                        tileBuilder: (context, index, size) =>
                            Text('tile $index'),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      bottom: 0,
                      right: 0,
                      child: ArDriveGalleryScrubber(
                        controller: controller,
                        semanticLabel: 'Timeline',
                        entries: [
                          for (var i = 0; i < counts.length; i++)
                            ArDriveGalleryScrubberEntry(
                              section: i,
                              title: 'Month $i',
                              tick: '${2020 + i}',
                            ),
                        ],
                      ),
                    ),
                  ]),
                ),
              ),
            ),
          ),
        );

    testWidgets('builds only the rows near the screen and reports geometry',
        (tester) async {
      final controller = ArDriveSectionedGalleryController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, [40, 40, 40]));
      await tester.pump();

      expect(find.byKey(const ValueKey('gallery-header-s0')), findsOneWidget);
      expect(find.text('tile 0'), findsOneWidget);
      // Far below: not built.
      expect(find.text('tile 100'), findsNothing);
      expect(controller.geometry!.itemCount, 120);
    });

    testWidgets('jumpToSection scrolls a month\'s header to the top',
        (tester) async {
      final controller = ArDriveSectionedGalleryController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, [40, 40, 40]));
      await tester.pump();

      controller.jumpToSection(2);
      await tester.pump();
      expect(find.byKey(const ValueKey('gallery-header-s2')), findsOneWidget);
      expect(controller.scroll.offset,
          closeTo(controller.geometry!.sectionOffsets[2], 1));
    });

    testWidgets('ensureVisible scrolls just enough to show a tile\'s row',
        (tester) async {
      final controller = ArDriveSectionedGalleryController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, [40, 40]));
      await tester.pump();

      controller.ensureVisible(30);
      await tester.pump();
      expect(find.text('tile 30'), findsOneWidget);
    });

    testWidgets(
        'the list knows its whole height before it is scrolled, so the '
        'last tile is one jump away', (tester) async {
      final controller = ArDriveSectionedGalleryController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, [3, 1, 2, 1, 600]));
      await tester.pump();

      final g = controller.geometry!;
      final last = g.lines.last;
      final position = controller.scroll.position;
      expect(
        position.maxScrollExtent,
        closeTo(last.top + last.extent - position.viewportDimension, 1),
      );

      controller.ensureVisible(g.itemCount - 1);
      await tester.pump();
      expect(find.text('tile ${g.itemCount - 1}'), findsOneWidget);
    });

    testWidgets('the timeline is for a long folder only', (tester) async {
      tester.view.physicalSize = const Size(1000, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final short = ArDriveSectionedGalleryController();
      addTearDown(short.dispose);
      await tester.pumpWidget(app(short, [3]));
      await tester.pump();
      await tester.pump();
      expect(
          find.byKey(const ValueKey('gallery-scrubber-thumb')), findsNothing);

      final long = ArDriveSectionedGalleryController();
      addTearDown(long.dispose);
      await tester.pumpWidget(app(long, [60, 60, 60]));
      await tester.pump();
      await tester.pump();
      expect(
          find.byKey(const ValueKey('gallery-scrubber-thumb')), findsOneWidget);
      // Year ticks at rest on a wide screen.
      expect(find.text('2020'), findsOneWidget);
    });

    testWidgets(
        'dragging the timeline jumps through the folder and names '
        'the month', (tester) async {
      tester.view.physicalSize = const Size(1000, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final controller = ArDriveSectionedGalleryController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(app(controller, [60, 60, 60]));
      await tester.pump();
      await tester.pump();

      final track = tester.getRect(find.byType(ArDriveGalleryScrubber));
      final gesture = await tester.startGesture(
        Offset(track.center.dx, track.top + 2),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await gesture.moveTo(Offset(track.center.dx, track.center.dy));
      await gesture.moveTo(Offset(track.center.dx, track.bottom - 1));
      await tester.pump();
      // Near the end of the content: the last month.
      expect(controller.scroll.offset,
          closeTo(controller.geometry!.contentHeight - 300, 200));
      final bubble = tester.widget<AnimatedOpacity>(
          find.byKey(const ValueKey('gallery-scrubber-bubble')));
      expect(bubble.opacity, 1);
      expect(find.text('Month 2'), findsWidgets);
      await gesture.up();
      await tester.pump();
    });

    group('when the tile size changes', () {
      Widget sized(
        ArDriveSectionedGalleryController controller, {
        required double row,
        bool animate = true,
        bool reduceMotion = false,
        double width = 400,
        void Function(int index)? onTap,
      }) =>
          ArDriveApp(
            builder: (context) => MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(disableAnimations: reduceMotion),
                child: child!,
              ),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: width,
                    height: 600,
                    child: ArDriveSectionedGallery(
                      controller: controller,
                      isPhone: true,
                      animateReflow: animate,
                      targetRowHeight: row,
                      sections: const [
                        ArDriveGallerySection(key: 's', itemCount: 30),
                      ],
                      aspectRatioOf: (_) => 1,
                      tileBuilder: (context, index, size) => GestureDetector(
                        key: ValueKey('box-$index'),
                        behavior: HitTestBehavior.opaque,
                        onTap: onTap == null ? null : () => onTap(index),
                        child: Text('tile $index'),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );

      Offset at(WidgetTester tester, int index) =>
          tester.getTopLeft(find.text('tile $index'));

      testWidgets('the tiles glide to their new places, then rest there',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(sized(controller, row: 100));
        await tester.pumpAndSettle();
        final before = at(tester, 5);

        await tester.pumpWidget(sized(controller, row: 160));
        // The first frame still has the tile where it was.
        expect(at(tester, 5), before);
        // The glide starts after that frame, and runs for a fixed time.
        await tester.pump();
        await tester.pump(galleryReflowDuration ~/ 2);
        final middle = at(tester, 5);
        await tester.pumpAndSettle();
        final after = at(tester, 5);

        final rect = controller.geometry!.rectOf(5)!;
        expect(after, rect.topLeft);
        expect(after, isNot(before));
        // Part of the way there, on the way.
        expect(middle, isNot(before));
        expect(middle, isNot(after));
        expect((middle - after).distance, lessThan((before - after).distance));
      });

      testWidgets('a photo is never stretched on the way', (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(sized(controller, row: 100));
        await tester.pumpAndSettle();

        await tester.pumpWidget(sized(controller, row: 160));
        await tester.pump();
        await tester.pump(galleryReflowDuration ~/ 3);
        final box = find.byKey(const ValueKey('box-1'));
        final w = tester.getTopRight(box).dx - tester.getTopLeft(box).dx;
        final h = tester.getBottomLeft(box).dy - tester.getTopLeft(box).dy;
        // Square tiles stay square, whatever the size they are drawn at.
        expect(w / h, closeTo(1, 0.05));
        await tester.pumpAndSettle();
      });

      testWidgets('a size changed mid-glide starts from where the tiles are',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(sized(controller, row: 100));
        await tester.pumpAndSettle();

        await tester.pumpWidget(sized(controller, row: 160));
        await tester.pump();
        await tester.pump(galleryReflowDuration ~/ 2);
        final painted = at(tester, 1);
        final headed = controller.geometry!.rectOf(1)!.topLeft;
        expect(painted, isNot(headed), reason: 'still on the way');

        // Another size, in the same frame as nothing has moved: no snap.
        await tester.pumpWidget(sized(controller, row: 130));
        expect((at(tester, 1) - painted).distance, lessThan(1));
        await tester.pumpAndSettle();
        expect(at(tester, 1), controller.geometry!.rectOf(1)!.topLeft);
      });

      testWidgets('a tap during the glide hits nothing, after it hits the tile',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        final taps = <int>[];
        await tester.pumpWidget(sized(controller, row: 100, onTap: taps.add));
        await tester.pumpAndSettle();

        await tester.pumpWidget(sized(controller, row: 160, onTap: taps.add));
        await tester.pump();
        await tester.pump(galleryReflowDuration ~/ 2);
        await tester.tapAt(const Offset(150, 150));
        await tester.pump();
        expect(taps, isEmpty);

        await tester.pumpAndSettle();
        await tester.tap(find.text('tile 1'));
        expect(taps, [1]);
      });

      testWidgets('not asked to glide, tiles are not wrapped at all',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        Finder wrappers() => find.descendant(
            of: find.byType(ArDriveSectionedGallery),
            matching: find.byType(Transform));

        await tester.pumpWidget(sized(controller, row: 100, animate: false));
        await tester.pumpAndSettle();
        // One Transform is the list's own; the tiles add none.
        final own = wrappers().evaluate().length;
        final tiles = find.byType(GestureDetector).evaluate().length;
        expect(tiles, greaterThan(3));

        await tester.pumpWidget(sized(controller, row: 100));
        await tester.pumpAndSettle();
        expect(wrappers().evaluate().length, own + tiles);
      });

      testWidgets('reduced motion asked for mid-glide ends the glide now',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        final taps = <int>[];
        await tester.pumpWidget(sized(controller, row: 100, onTap: taps.add));
        await tester.pumpAndSettle();

        await tester.pumpWidget(sized(controller, row: 160, onTap: taps.add));
        await tester.pump();
        await tester.pump(galleryReflowDuration ~/ 3);
        expect(at(tester, 1), isNot(controller.geometry!.rectOf(1)!.topLeft));

        await tester.pumpWidget(
            sized(controller, row: 160, reduceMotion: true, onTap: taps.add));
        expect(at(tester, 1), controller.geometry!.rectOf(1)!.topLeft);
        // And it takes taps again at once.
        await tester.tap(find.text('tile 1'));
        expect(taps, [1]);
        await tester.pumpAndSettle();
      });

      testWidgets('a tile the glide left alone is not moved by a retarget',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        Finder any(int i) => find.text('tile $i', skipOffstage: false);
        await tester.pumpWidget(sized(controller, row: 160));
        await tester.pumpAndSettle();
        // Tiles at 160 that are too far below the screen to glide, yet near
        // enough at 100 to be built.
        final far = <int>[
          for (var i = 0; i < 30; i++)
            if (controller.geometry!.rectOf(i)!.top > 950 &&
                controller.geometry!.rectOf(i)!.top < 1100)
              i,
        ];
        expect(far, isNotEmpty);

        await tester.pumpWidget(sized(controller, row: 100));
        await tester.pump();
        await tester.pump(galleryReflowDuration ~/ 3);
        final built = far.firstWhere((i) => any(i).evaluate().isNotEmpty);
        final painted = tester.getTopLeft(any(built));
        expect(painted, controller.geometry!.rectOf(built)!.topLeft,
            reason: 'drawn where it is laid out');

        await tester.pumpWidget(sized(controller, row: 130));
        expect((tester.getTopLeft(any(built)) - painted).distance, lessThan(1),
            reason: 'no jump when the size changes again');
        await tester.pumpAndSettle();
      });

      testWidgets('a tile headed off screen is built, so it glides out',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(sized(controller, row: 100));
        await tester.pumpAndSettle();
        // On screen now.
        final visible = [
          for (var i = 0; i < 30; i++)
            if (controller.geometry!.rectOf(i)!.bottom < 600) i,
        ];

        await tester.pumpWidget(sized(controller, row: 220));
        // Where each is headed: past what the list builds at rest.
        final leaving = [
          for (final i in visible)
            if (controller.geometry!.rectOf(i)!.top > 600 + 400 &&
                controller.geometry!.rectOf(i)!.top < 600 + 1100)
              i,
        ];
        expect(leaving, isNotEmpty);
        await tester.pump();
        for (final i in leaving) {
          expect(find.text('tile $i', skipOffstage: false), findsOneWidget,
              reason: 'tile $i is still there to glide out');
        }
        await tester.pumpAndSettle();
        for (final i in leaving) {
          expect(find.text('tile $i', skipOffstage: false), findsNothing);
        }
      });

      testWidgets('reduced motion jumps', (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        await tester
            .pumpWidget(sized(controller, row: 100, reduceMotion: true));
        await tester.pumpAndSettle();

        await tester
            .pumpWidget(sized(controller, row: 160, reduceMotion: true));
        await tester.pump();
        await tester.pump();
        expect(at(tester, 5), controller.geometry!.rectOf(5)!.topLeft);
      });

      testWidgets('without asking for it, it jumps as it always did',
          (tester) async {
        tester.view.physicalSize = const Size(400, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(sized(controller, row: 100, animate: false));
        await tester.pumpAndSettle();

        await tester.pumpWidget(sized(controller, row: 160, animate: false));
        await tester.pump();
        await tester.pump();
        expect(at(tester, 5), controller.geometry!.rectOf(5)!.topLeft);
      });

      testWidgets('a change of width is not a glide', (tester) async {
        tester.view.physicalSize = const Size(600, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final controller = ArDriveSectionedGalleryController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(sized(controller, row: 100));
        await tester.pumpAndSettle();

        await tester.pumpWidget(sized(controller, row: 160, width: 500));
        await tester.pump();
        await tester.pump();
        expect(at(tester, 5), controller.geometry!.rectOf(5)!.topLeft);
      });
    });
  });
}
