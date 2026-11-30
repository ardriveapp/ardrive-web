import 'package:ardrive/gallery/explorer/media_share.dart';
import 'package:ardrive/gallery/explorer/visitor_album_header.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_test_items.dart';

Widget _host(Widget child, {bool dark = false}) => ArDriveTheme(
      themeData: dark ? null : lightTheme(),
      child: MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: const [Locale('en', '')],
        home: Scaffold(
            body: Padding(padding: const EdgeInsets.all(16), child: child)),
      ),
    );

void main() {
  group('the mostly-media rule', () {
    test('needs five items and four in five of them photos or videos', () {
      expect(isMostlyMediaCount(media: 4, total: 4), isFalse);
      expect(isMostlyMediaCount(media: 5, total: 5), isTrue);
      expect(isMostlyMediaCount(media: 4, total: 5), isTrue);
      expect(isMostlyMediaCount(media: 3, total: 5), isFalse);
      expect(isMostlyMediaCount(media: 8, total: 10), isTrue);
      expect(isMostlyMediaCount(media: 7, total: 10), isFalse);
    });

    test('a folder counts as an item that is not media', () {
      final photos = [for (var i = 0; i < 4; i++) fileItem('p$i')];
      expect(isMostlyMediaItems([...photos, folderItem('f')]), isTrue);
      expect(isMostlyMediaItems([...photos, folderItem('f'), folderItem('g')]),
          isFalse);
    });

    test('videos count, documents and a missing type do not', () {
      expect(isMediaContentType('image/png'), isTrue);
      expect(isMediaContentType('video/mp4'), isTrue);
      expect(isMediaContentType('application/pdf'), isFalse);
      expect(isMediaContentType(null), isFalse);
    });
  });

  group('visitorAlbumCount', () {
    test('counts the photos of a mostly-photo folder', () {
      final items = [
        for (var i = 0; i < 6; i++) fileItem('p$i'),
        fileItem('v', contentType: 'video/mp4'),
        fileItem('d', contentType: 'application/pdf'),
      ];
      final album = visitorAlbumCount(items);
      expect(album.photos, isTrue);
      expect(album.count, 7);
    });

    test('counts the files of a folder that is not mostly photos', () {
      final items = [
        fileItem('a', contentType: 'application/pdf'),
        fileItem('b', contentType: 'application/pdf'),
        fileItem('c'),
        folderItem('f'),
      ];
      final album = visitorAlbumCount(items);
      expect(album.photos, isFalse);
      expect(album.count, 3);
    });

    test('leaves out hidden items', () {
      final items = [
        for (var i = 0; i < 5; i++) fileItem('p$i'),
        fileItem('h', isHidden: true),
      ];
      expect(visitorAlbumCount(items).count, 5);
    });
  });

  group('VisitorAlbumHeader', () {
    Future<void> pump(
      WidgetTester tester, {
      double width = 1000,
      bool dark = false,
      int count = 48,
      bool photos = true,
      VoidCallback? onDownloadAll,
      VoidCallback? onSignIn,
    }) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_host(
        VisitorAlbumHeader(
          title: 'Lisbon, autumn',
          count: count,
          photos: photos,
          onDownloadAll: onDownloadAll ?? () {},
          onSignIn: onSignIn ?? () {},
        ),
        dark: dark,
      ));
    }

    for (final dark in [false, true]) {
      for (final width in [390.0, 1000.0]) {
        testWidgets(
            'shows the name, the count and both actions '
            '(${dark ? 'dark' : 'light'}, ${width.toInt()} px)',
            (tester) async {
          await pump(tester, width: width, dark: dark);

          expect(find.text('Lisbon, autumn'), findsOneWidget);
          expect(
              find.text('48 photos · shared by a public link'), findsOneWidget);
          expect(find.text('Download all'), findsOneWidget);
          expect(find.text('Sign in'), findsOneWidget);
          expect(tester.takeException(), isNull);
        });
      }
    }

    testWidgets('on a phone the buttons are at least 44 px tall',
        (tester) async {
      await pump(tester, width: 390);

      for (final key in ['visitor-album-download', 'visitor-album-sign-in']) {
        expect(tester.getSize(find.byKey(ValueKey(key))).height,
            greaterThanOrEqualTo(44));
      }
    });

    testWidgets('Download all and Sign in call what they were given',
        (tester) async {
      var downloads = 0, signIns = 0;
      await pump(
        tester,
        onDownloadAll: () => downloads++,
        onSignIn: () => signIns++,
      );

      await tester.tap(find.text('Download all'));
      expect(downloads, 1);
      expect(signIns, 0);
      await tester.tap(find.text('Sign in'));
      expect(signIns, 1);
    });

    testWidgets('says files for a folder that is not mostly photos',
        (tester) async {
      await pump(tester, count: 1, photos: false);

      expect(find.text('1 file · shared by a public link'), findsOneWidget);
    });

    testWidgets('leaves the count out for a folder of only folders',
        (tester) async {
      await pump(tester, count: 0);

      expect(find.byKey(const ValueKey('visitor-album-count')), findsNothing);
      expect(find.text('Lisbon, autumn'), findsOneWidget);
    });
  });
}
