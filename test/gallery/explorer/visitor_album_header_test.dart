import 'package:ardrive/blocs/drive_detail/drive_detail_cubit.dart';
import 'package:ardrive/gallery/explorer/media_share.dart';
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart'
    show MobileFolderNavigation;
import 'package:ardrive/gallery/explorer/visitor_album_header.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';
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

    test('counts hidden items only while Show hidden items is on', () {
      final items = [
        for (var i = 0; i < 5; i++) fileItem('p$i'),
        fileItem('h', isHidden: true),
      ];
      expect(visitorAlbumCount(items, showHidden: true), 6);
      expect(visitorAlbumCount(items, showHidden: false), 5);
    });

    test('leaves out hidden items', () {
      final items = [
        for (var i = 0; i < 5; i++) fileItem('p$i'),
        fileItem('h', isHidden: true),
      ];
      expect(visitorAlbumCount(items), 5);
    });
  });

  group('VisitorAlbumHeader (wide screens)', () {
    Future<void> pump(
      WidgetTester tester, {
      double width = 1280,
      bool dark = false,
      int count = 48,
      String title = 'Lisbon, autumn',
      Locale locale = const Locale('en', ''),
      VoidCallback? onDownloadAll,
    }) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_host(
        VisitorAlbumHeader(
          title: title,
          count: count,
          onDownloadAll: onDownloadAll ?? () {},
        ),
        dark: dark,
        locale: locale,
      ));
    }

    for (final dark in [false, true]) {
      testWidgets(
          'shows the name, the count and Download all only '
          '(${dark ? 'dark' : 'light'})', (tester) async {
        await pump(tester, dark: dark);

        expect(find.text('Lisbon, autumn'), findsOneWidget);
        expect(find.text('48 items • shared by a public link'), findsOneWidget);
        expect(find.text('Download all'), findsOneWidget);
        // One way in: the top bar's Log in.
        expect(find.text('Sign in'), findsNothing);
        expect(
            find.byKey(const ValueKey('visitor-album-sign-in')), findsNothing);
        expect(find.byType(Image), findsNothing, reason: 'no second logo');
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('Download all calls what it was given', (tester) async {
      var downloads = 0;
      await pump(tester, onDownloadAll: () => downloads++);

      await tester.tap(find.text('Download all'));
      expect(downloads, 1);
    });

    testWidgets('says item for a folder of one, with a bullet not a period',
        (tester) async {
      await pump(tester, count: 1);

      expect(find.text('1 item • shared by a public link'), findsOneWidget);
    });

    testWidgets('a long drive name is cut to one line', (tester) async {
      await pump(
        tester,
        width: 600,
        title: 'A very long drive name that goes on and on ' * 4,
      );

      expect(tester.takeException(), isNull);
      final title =
          tester.getSize(find.byKey(const ValueKey('visitor-album-title')));
      expect(title.height, lessThan(48));
    });

    testWidgets('speaks the reader\'s language', (tester) async {
      await pump(tester, locale: const Locale('es'));

      expect(find.text('48 elementos • compartido con un enlace público'),
          findsOneWidget);
      expect(find.text('Descargar todo'), findsOneWidget);
    });

    testWidgets('leaves the count out for a folder of only folders',
        (tester) async {
      await pump(tester, count: 0);

      expect(find.byKey(const ValueKey('visitor-album-count')), findsNothing);
      expect(find.text('Lisbon, autumn'), findsOneWidget);
    });
  });

  group('on a phone the title is said once', () {
    for (final width in [320.0, 390.0]) {
      for (final dark in [false, true]) {
        testWidgets(
            'the folder title row carries the count and Download all '
            '(${width.toInt()} px, ${dark ? 'dark' : 'light'})',
            (tester) async {
          tester.view.physicalSize = Size(width, 800);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final cubit = MockDriveDetailCubit();
          when(() => cubit.state).thenReturn(DriveDetailLoadInProgress());
          var downloads = 0;
          await tester.pumpWidget(_host(
            BlocProvider<DriveDetailCubit>.value(
              value: cubit,
              child: MobileFolderNavigation(
                path: const [],
                driveName: 'Sample Pics with a rather long name indeed',
                isShowingHiddenFiles: false,
                isPrivate: false,
                albumStrip: VisitorAlbumStrip(
                  count: 77,
                  onDownloadAll: () => downloads++,
                ),
              ),
            ),
            dark: dark,
          ));

          expect(find.textContaining('Sample Pics', findRichText: true),
              findsOneWidget,
              reason: 'one title');
          expect(
              find.byKey(const ValueKey('visitor-album-title')), findsNothing);
          expect(find.byType(Image), findsNothing);
          expect(
              find.text('77 items • shared by a public link'), findsOneWidget);
          expect(find.text('Sign in'), findsNothing);

          final button = find.byKey(const ValueKey('visitor-album-download'));
          expect(tester.getSize(button).height, greaterThanOrEqualTo(44));
          expect(tester.getSize(button).width, width - 64,
              reason:
                  'full width inside the 16 px gutters and the test host padding');
          await tester.tap(button);
          expect(downloads, 1);
          expect(tester.takeException(), isNull);
        });
      }
    }
  });
}
