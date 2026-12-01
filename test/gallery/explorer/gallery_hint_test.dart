import 'package:ardrive/gallery/explorer/gallery_hint.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/locked_drive_fixtures.dart';
import 'gallery_test_items.dart';

void main() {
  List<ArDriveDataTableItem> mix({int photos = 0, int others = 0}) => [
        for (var i = 0; i < photos; i++) fileItem('p$i'),
        for (var i = 0; i < others; i++)
          fileItem('o$i', contentType: 'application/pdf', name: 'o$i.pdf'),
      ];

  group('isMostlyMedia', () {
    test('four in five is enough, three in five is not', () {
      expect(isMostlyMedia(mix(photos: 4, others: 1)), isTrue);
      expect(isMostlyMedia(mix(photos: 3, others: 2)), isFalse);
      expect(isMostlyMedia(mix(photos: 40, others: 11)), isFalse);
      expect(isMostlyMedia(mix(photos: 40, others: 10)), isTrue);
    });

    test('needs a few items to be worth saying', () {
      expect(isMostlyMedia(mix(photos: 4)), isFalse);
      expect(isMostlyMedia(mix(photos: 5)), isTrue);
    });

    test('videos count, and folders are items that are not media', () {
      expect(
          isMostlyMedia([
            fileItem('a'),
            fileItem('b'),
            fileItem('c'),
            fileItem('v', contentType: 'video/mp4', name: 'v.mp4'),
            fileItem('d'),
          ]),
          isTrue);
      expect(
          isMostlyMedia([
            ...mix(photos: 5),
            folderItem('f1'),
            folderItem('f2'),
          ]),
          isFalse);
    });
  });

  group('GalleryHint', () {
    Future<void> pump(
      WidgetTester tester,
      List<ArDriveDataTableItem> items,
      MemoryKeyValueStore store,
      VoidCallback onTry,
    ) async {
      await tester.pumpWidget(ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: GalleryHint(
                key: UniqueKey(), items: items, onTry: onTry, store: store),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    final hint = find.byKey(const ValueKey('gallery-hint'));

    testWidgets('shows for a folder of photos, with Try it and a close',
        (tester) async {
      await pump(tester, mix(photos: 8), MemoryKeyValueStore(), () {});
      expect(hint, findsOneWidget);
      expect(find.text('Mostly photos? Try gallery view.'), findsOneWidget);
      expect(find.text('Try it'), findsOneWidget);
      expect(find.byTooltip('Close'), findsOneWidget);
    });

    testWidgets('a folder of documents does not get it', (tester) async {
      await pump(
          tester, mix(photos: 2, others: 8), MemoryKeyValueStore(), () {});
      expect(hint, findsNothing);
    });

    testWidgets('Try it switches the view, and it never shows again',
        (tester) async {
      final store = MemoryKeyValueStore();
      var tried = 0;
      await pump(tester, mix(photos: 8), store, () => tried++);
      await tester.tap(find.text('Try it'));
      await tester.pumpAndSettle();
      expect(tried, 1);
      expect(hint, findsNothing);

      // A later visit, to this or another folder.
      await pump(tester, mix(photos: 20), store, () => tried++);
      expect(hint, findsNothing);
    });

    testWidgets('the close ends it for good, without switching',
        (tester) async {
      final store = MemoryKeyValueStore();
      var tried = 0;
      await pump(tester, mix(photos: 8), store, () => tried++);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(tried, 0);
      expect(hint, findsNothing);

      await pump(tester, mix(photos: 20), store, () => tried++);
      expect(hint, findsNothing);
    });
  });
}
