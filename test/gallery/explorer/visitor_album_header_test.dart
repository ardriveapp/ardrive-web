import 'package:ardrive/gallery/explorer/media_share.dart';
import 'package:ardrive/gallery/explorer/visitor_album_header.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'gallery_test_items.dart';

Widget _host(Widget child,
        {bool dark = false, Locale locale = const Locale('en', '')}) =>
    ArDriveTheme(
      themeData: dark ? null : lightTheme(),
      child: MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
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
    test('counts every visible item, folders and videos included', () {
      final items = [
        for (var i = 0; i < 6; i++) fileItem('p$i'),
        fileItem('v', contentType: 'video/mp4'),
        fileItem('d', contentType: 'application/pdf'),
        folderItem('f'),
      ];
      expect(visitorAlbumCount(items), 9);
    });

    test('leaves out hidden items', () {
      final items = [
        for (var i = 0; i < 5; i++) fileItem('p$i'),
        fileItem('h', isHidden: true),
      ];
      expect(visitorAlbumCount(items), 5);
    });
  });

  group('VisitorAlbumHeader', () {
    Future<void> pump(
      WidgetTester tester, {
      double width = 1000,
      bool dark = false,
      int count = 48,
      String title = 'Lisbon, autumn',
      Locale locale = const Locale('en', ''),
      VoidCallback? onDownloadAll,
      VoidCallback? onSignIn,
    }) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_host(
        VisitorAlbumHeader(
          title: title,
          count: count,
          onDownloadAll: onDownloadAll ?? () {},
          onSignIn: onSignIn ?? () {},
        ),
        dark: dark,
        locale: locale,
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
              find.text('48 items · shared by a public link'), findsOneWidget);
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

    testWidgets('says item for a folder of one', (tester) async {
      await pump(tester, count: 1);

      expect(find.text('1 item · shared by a public link'), findsOneWidget);
    });

    testWidgets('at 320 px a long drive name is cut, not overflowed',
        (tester) async {
      await pump(
        tester,
        width: 320,
        title: 'A very long drive name that goes on and on ' * 4,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('Download all'), findsOneWidget);
      expect(find.text('Sign in'), findsOneWidget);
      final title =
          tester.getSize(find.byKey(const ValueKey('visitor-album-title')));
      expect(title.width, lessThanOrEqualTo(320));
      // One line, cut with an ellipsis, not a tall wrapped name.
      expect(title.height, lessThan(48));
    });

    testWidgets('speaks the reader\'s language', (tester) async {
      await pump(tester, locale: const Locale('es'));

      expect(find.text('48 elementos · compartido con un enlace público'),
          findsOneWidget);
      expect(find.text('Descargar todo'), findsOneWidget);
      expect(find.text('Iniciar sesión'), findsOneWidget);
      expect(find.text('Sign in'), findsNothing);
    });

    testWidgets('leaves the count out for a folder of only folders',
        (tester) async {
      await pump(tester, count: 0);

      expect(find.byKey(const ValueKey('visitor-album-count')), findsNothing);
      expect(find.text('Lisbon, autumn'), findsOneWidget);
    });
  });
}
