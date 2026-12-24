import 'dart:async';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/hide/global_hide_bloc.dart';
import 'package:ardrive/entities/file_entity.dart' show Variant;
import 'package:ardrive/gallery/explorer/explorer_gallery.dart';
import 'package:ardrive/gallery/explorer/gallery_tile_size.dart';
import 'package:ardrive/gallery/image_loader/gallery_image_loader.dart';
import 'package:ardrive/pages/drive_detail/components/full_screen_preview_request.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart'
    show DriveExplorerItemTileTrailing;
import 'package:ardrive/pages/drive_detail/components/dropdown_item.dart';
import 'package:ardrive/pages/drive_detail/components/syncing_drive_notice.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/pages/drive_detail/models/drive_table_columns.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_portal/flutter_portal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../../test_utils/utils.dart';
import 'gallery_test_items.dart';

class _MockSyncCubit extends MockCubit<SyncState> implements SyncCubit {}

class _MockGlobalHideBloc extends MockBloc<GlobalHideEvent, GlobalHideState>
    implements GlobalHideBloc {}

/// Answers every fetch with a pixel, and keeps the log of what was asked.
class _FakeFetcher implements GalleryImageFetcher {
  final fetched = <String>[];

  /// Transactions the gateways answer are not there.
  final missing = <String>{};

  @override
  Future<Uint8List> fetch(
    GalleryFetchTarget target, {
    required Future<void> cancelWhen,
  }) async {
    fetched.add(target.variant.txId);
    if (missing.contains(target.variant.txId)) throw const GalleryNotFound();
    return Uint8List.fromList(const [0]);
  }
}

class _MemoryStore implements KeyValueStore {
  final values = <String, Object>{};

  @override
  Future<bool> putBool(String key, bool value) async {
    values[key] = value;
    return true;
  }

  @override
  bool? getBool(String key) => values[key] as bool?;

  @override
  Future<bool> putString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  String? getString(String key) => values[key] as String?;

  @override
  Future<bool> remove(String key) async => values.remove(key) != null;

  @override
  Set<String> getKeys() => values.keys.toSet();
}

void main() {
  late MockProfileCubit profileCubit;
  late MockDriveDetailCubit detailCubit;
  late _MockSyncCubit syncCubit;
  late MockArDriveAuth auth;
  late _MockGlobalHideBloc hideBloc;
  late _FakeFetcher fetcher;
  late GalleryImageLoader loader;

  final drive = Drive(
    id: 'drive',
    rootFolderId: 'root',
    name: 'Photos',
    ownerAddress: getTestUser().walletAddress,
    dateCreated: DateTime(2026, 1, 1),
    lastUpdated: DateTime(2026, 1, 1),
    privacy: 'public',
    isHidden: false,
  );

  final oct = DateTime(2026, 10, 15);
  final sep = DateTime(2026, 9, 15);

  List<Variant> wide(String id) => [variant('thumb-$id', 800, 400)];

  setUpAll(() {
    registerFallbackValue(fileItem('fallback'));
    registerFallbackValue(<ArDriveDataTableItem>[]);
  });

  setUp(() {
    profileCubit = MockProfileCubit();
    detailCubit = MockDriveDetailCubit();
    syncCubit = _MockSyncCubit();
    auth = MockArDriveAuth();
    hideBloc = _MockGlobalHideBloc();
    fetcher = _FakeFetcher();
    loader = GalleryImageLoader(
      fetcher: fetcher,
      config: const GalleryLoaderConfig(idleDelay: Duration.zero),
    );
    whenListen(hideBloc, const Stream<GlobalHideState>.empty(),
        initialState: const HiddingItems(userHasHiddenDrive: false));
    when(() => auth.currentUser).thenReturn(getTestUser());
    whenListen(profileCubit, const Stream<ProfileState>.empty(),
        initialState: ProfileLoggedIn(user: getTestUser(), useTurbo: false));
    whenListen(syncCubit, const Stream<SyncState>.empty(),
        initialState: SyncIdle());
    when(() => detailCubit.selectedItems).thenReturn(const []);
    when(() => detailCubit.selectedItem).thenReturn(null);
    when(() => detailCubit.selectDataItem(any(),
            openDetails: any(named: 'openDetails'),
            openSelectedPage: any(named: 'openSelectedPage')))
        .thenAnswer((_) async {});
    when(() => detailCubit.openDataItem(any())).thenAnswer((_) async {});
    when(() => detailCubit.selectItems(any())).thenAnswer((_) async {});
  });

  tearDown(() {
    loader.dispose();
    FullScreenPreviewRequest.cancel();
  });

  /// The gallery in the explorer's providers, as a widget the test can
  /// rebuild with new props.
  Widget app(
    List<ArDriveDataTableItem> items, {
    ArDriveDataTableItem? selected,
    List<ArDriveDataTableItem> multi = const [],
    bool dark = false,
    bool lock = false,
    int? sortColumn,
    TableSort? sortOrder,
    ScrollController? scroll,
    double clearance = 0,
    Widget? above,
  }) =>
      ArDriveTheme(
        themeData: dark
            ? ArDriveThemeData(colorTokens: ArDriveColorTokens.darkMode())
            : lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: Provider<ArDriveAuth>.value(
            value: auth,
            child: RepositoryProvider<GalleryImageLoader>.value(
              value: loader,
              child: MultiBlocProvider(
                providers: [
                  BlocProvider<ProfileCubit>.value(value: profileCubit),
                  BlocProvider<DriveDetailCubit>.value(value: detailCubit),
                  BlocProvider<SyncCubit>.value(value: syncCubit),
                  BlocProvider<GlobalHideBloc>.value(value: hideBloc),
                ],
                child: Portal(
                  child: Scaffold(
                    body: Column(children: [
                      if (above != null) above,
                      Expanded(
                        child: SyncingDriveNotice(
                          driveId: 'drive',
                          child: ExplorerGallery(
                            scrollController: scroll,
                            bottomClearance: clearance,
                            items: items,
                            drive: drive,
                            folderId: 'root',
                            selectedItem: selected,
                            multiSelected: multi,
                            sortColumn: sortColumn,
                            sortOrder: sortOrder,
                            lockMultiSelect: lock,
                          ),
                        ),
                      ),
                    ]),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Future<void> pump(
    WidgetTester tester,
    Widget widget, {
    Size size = const Size(1000, 800),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(widget);
    await tester.pump();
    await tester.pump();
  }

  Finder tileOf(String name) =>
      find.byWidgetPredicate((w) => w is ArDriveGalleryTile && w.name == name,
          description: 'tile $name');

  Future<void> mouseTap(WidgetTester tester, Finder tile,
      {int buttons = kPrimaryButton}) async {
    await tester.tap(tile, kind: PointerDeviceKind.mouse, buttons: buttons);
    await tester.pump();
  }

  final a =
      fileItem('a', name: 'Alfama.jpg', created: oct, variants: wide('a'));
  final b = fileItem('b', name: 'Pier.jpg', created: oct, variants: wide('b'));
  final c = fileItem('c', name: 'Dunes.jpg', created: oct, variants: wide('c'));
  final d = fileItem('d', name: 'Snow.jpg', created: sep, variants: wide('d'));
  final doc = fileItem('doc',
      name: 'Itinerary.pdf', contentType: 'application/pdf', created: sep);
  final trips = folderItem('trips', name: 'Trips');
  final all = <ArDriveDataTableItem>[a, b, c, d, doc, trips];

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';

    testWidgets('folders first, then months with their counts ($mode)',
        (tester) async {
      await pump(tester, app(all, dark: dark));

      expect(find.text('October 2026'), findsOneWidget);
      expect(find.text('September 2026'), findsOneWidget);
      expect(find.text('3 items'), findsOneWidget);
      expect(find.text('2 items'), findsOneWidget);

      // The folder is above the first month's header, which is above its
      // photos; the document is a quiet type tile.
      final folderY = tester.getTopLeft(tileOf('Trips')).dy;
      final headerY = tester.getTopLeft(find.text('October 2026')).dy;
      final photoY = tester.getTopLeft(tileOf('Alfama.jpg')).dy;
      expect(folderY, lessThan(headerY));
      expect(headerY, lessThan(photoY));
      expect(find.byKey(const ValueKey('gallery-folder-tile')), findsOneWidget);
      expect(find.byKey(const ValueKey('gallery-type-tile')), findsOneWidget);
    });
  }

  testWidgets('a photo is as wide as its thumbnail\'s shape says',
      (tester) async {
    await pump(tester, app([a]));
    final size = tester.getSize(tileOf('Alfama.jpg'));
    expect(size.width / size.height, closeTo(2, 0.02));
  });

  testWidgets('on a phone the rows are about 86 px', (tester) async {
    await pump(tester, app([a, b, c, d]), size: const Size(390, 800));
    // Rows fill the width, so a row is about, not exactly, the target.
    final height = tester.getSize(tileOf('Alfama.jpg')).height;
    expect(height, closeTo(galleryPhoneRowHeight, 15));
    expect(height, lessThan(galleryDesktopRowHeight));
  });

  testWidgets('on a phone two folders share a row, each about 48 px tall',
      (tester) async {
    final more = folderItem('more', name: 'More trips');
    await pump(tester, app([trips, more, a]), size: const Size(390, 800));
    final one = tester.getRect(tileOf('Trips'));
    final two = tester.getRect(tileOf('More trips'));
    expect(one.top, two.top);
    expect(one.height, closeTo(48, 3));
  });

  group('the foot', () {
    final many = [
      for (var i = 0; i < 60; i++)
        fileItem('g$i',
            name: 'q${i.toString().padLeft(2, '0')}.jpg',
            created: oct,
            variants: wide('g$i')),
    ];

    Future<ScrollController> pumpFoot(
      WidgetTester tester, {
      double clearance = SyncingDriveNotice.clearance,
    }) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await pump(
        tester,
        app(many, scroll: controller, clearance: clearance),
        size: const Size(1000, 800),
      );
      return controller;
    }

    testWidgets('the last row scrolls fully clear of the notice',
        (tester) async {
      whenListen(syncCubit, const Stream<SyncState>.empty(),
          initialState: SyncInProgress(trigger: SyncTrigger.background));
      final controller = await pumpFoot(tester);
      expect(find.byType(ArDriveNotice), findsOneWidget);

      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();

      final last = tester.getRect(tileOf('q59.jpg'));
      final notice = tester.getRect(find.byType(ArDriveNotice));
      expect(last.bottom, lessThanOrEqualTo(notice.top));
      // The loader's scroll timer ends once the scrolling has.
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('the room is the same idle and syncing', (tester) async {
      final idleController = await pumpFoot(tester);
      final idle = idleController.position.maxScrollExtent;
      await tester.pumpWidget(Container());

      whenListen(syncCubit, const Stream<SyncState>.empty(),
          initialState: SyncInProgress(trigger: SyncTrigger.background));
      final syncingController = await pumpFoot(tester);

      expect(syncingController.position.maxScrollExtent, idle);
    });

    testWidgets('without the clearance the last row sits under the notice',
        (tester) async {
      whenListen(syncCubit, const Stream<SyncState>.empty(),
          initialState: SyncInProgress(trigger: SyncTrigger.background));
      final controller = await pumpFoot(tester, clearance: 0);

      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pump();
      await tester.pump();

      final last = tester.getRect(tileOf('q59.jpg'));
      final notice = tester.getRect(find.byType(ArDriveNotice));
      expect(last.bottom, greaterThan(notice.top));
      await tester.pump(const Duration(seconds: 5));
    });
  });

  group('the loader', () {
    testWidgets('fetches only what is on screen', (tester) async {
      final many = [
        for (var i = 0; i < 150; i++)
          fileItem('f$i', name: 'p$i.jpg', created: oct, variants: wide('f$i')),
      ];
      await pump(tester, app(many));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();

      expect(fetcher.fetched, isNotEmpty);
      expect(fetcher.fetched, contains('thumb-f0'));
      expect(fetcher.fetched, isNot(contains('thumb-f149')));

      // Everything asked for is on screen. The list builds a little past the
      // screen, and those tiles must wait until they are seen.
      final viewport = tester.view.physicalSize.height;
      for (final txId in fetcher.fetched) {
        final name = 'p${txId.substring('thumb-f'.length)}.jpg';
        final rect = tester.getRect(tileOf(name));
        expect(rect.top, lessThan(viewport), reason: '$name was fetched');
        expect(rect.bottom, greaterThan(0), reason: '$name was fetched');
      }
      // And the built-but-below-the-fold ones really exist: the list builds
      // a little past the screen, which finders count as offstage.
      Finder anyTile(String name) => find.byWidgetPredicate(
          (w) => w is ArDriveGalleryTile && w.name == name,
          skipOffstage: false);
      final below = [
        for (var i = 0; i < 150; i++)
          if (anyTile('p$i.jpg').evaluate().isNotEmpty &&
              tester.getRect(anyTile('p$i.jpg')).top >= viewport)
            i,
      ];
      expect(below, isNotEmpty);
      for (final i in below) {
        expect(fetcher.fetched, isNot(contains('thumb-f$i')));
      }
    });
  });

  group('the loader, when a thumbnail never landed', () {
    testWidgets('the tile falls back to the small one', (tester) async {
      // Too big for the original to stand in.
      final photo = fileItem('p',
          name: 'p.jpg',
          created: oct,
          size: 8 * 1024 * 1024,
          variants: [
            variant('thumb-small', 100, 50),
            variant('thumb-large', 512, 256),
          ]);
      fetcher.missing.add('thumb-large');
      await pump(tester, app([photo]));
      for (var i = 0; i < 3; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(fetcher.fetched, ['thumb-large', 'thumb-small']);
    });
  });

  group('the loader, when the gallery grows', () {
    testWidgets(
        'tiles that come into view without a scroll load too, as when a '
        'notice above the gallery goes away', (tester) async {
      final many = [
        for (var i = 0; i < 150; i++)
          fileItem('f$i', name: 'p$i.jpg', created: oct, variants: wide('f$i')),
      ];
      final height = ValueNotifier<double>(400);
      addTearDown(height.dispose);
      await pump(
        tester,
        Align(
          alignment: Alignment.topLeft,
          child: ValueListenableBuilder<double>(
            valueListenable: height,
            builder: (_, h, child) => SizedBox(height: h, child: child),
            child: app(many),
          ),
        ),
      );
      Future<void> settle() async {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }

      await settle();
      final before = fetcher.fetched.toSet();
      expect(before, isNotEmpty);

      height.value = 800;
      await tester.pump();
      await tester.pump();
      await settle();
      final later = fetcher.fetched.toSet().difference(before);
      expect(later, isNotEmpty);
      for (final txId in later) {
        final name = 'p${txId.substring('thumb-f'.length)}.jpg';
        expect(tester.getRect(tileOf(name)).top, lessThan(800));
      }
    });
  });

  group('the row model', () {
    testWidgets('a click selects and does not open', (tester) async {
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await tester.pump(const Duration(seconds: 1));

      verify(() => detailCubit.selectDataItem(b, openDetails: false)).called(1);
      verifyNever(() => detailCubit.openDataItem(any()));
    });

    testWidgets('a double-click opens', (tester) async {
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await tester.pump(const Duration(seconds: 1));

      verify(() => detailCubit.openDataItem(b)).called(1);
    });

    testWidgets('a photo opens to full screen; a document does not',
        (tester) async {
      addTearDown(FullScreenPreviewRequest.cancel);
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await tester.pump(const Duration(seconds: 1));
      expect(FullScreenPreviewRequest.take('b'), isNotNull);

      await mouseTap(tester, tileOf('Itinerary.pdf'));
      await mouseTap(tester, tileOf('Itinerary.pdf'));
      await tester.pump(const Duration(seconds: 1));
      expect(FullScreenPreviewRequest.take('doc'), isNull);
    });

    testWidgets(
        'closing the photo goes back to the folder, even after the gallery '
        'made way for it, as on a phone', (tester) async {
      addTearDown(FullScreenPreviewRequest.cancel);
      when(() => detailCubit.isClosed).thenReturn(false);
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await tester.pump(const Duration(seconds: 1));
      final request = FullScreenPreviewRequest.take('b')!;

      await tester.pumpWidget(const SizedBox());
      request.onClosed!();
      verify(() => detailCubit.closeDetails()).called(1);
    });

    testWidgets('a touch tap opens, as it does in the list', (tester) async {
      await pump(tester, app(all));
      await tester.tap(tileOf('Pier.jpg')); // touch by default
      await tester.pump(const Duration(seconds: 1));

      verify(() => detailCubit.openDataItem(b)).called(1);
      verifyNever(() => detailCubit.selectDataItem(any(),
          openDetails: any(named: 'openDetails')));
    });

    testWidgets('Enter opens the tile with focus', (tester) async {
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      verify(() => detailCubit.openDataItem(b)).called(1);
    });

    testWidgets('Space opens the focused photo in the full-screen preview',
        (tester) async {
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Pier.jpg'));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      verify(() => detailCubit.openDataItem(b)).called(1);
      expect(FullScreenPreviewRequest.take('b'), isNotNull);
    });

    testWidgets('Space typed in a text field opens nothing', (tester) async {
      final field = FocusNode();
      addTearDown(field.dispose);
      await pump(
        tester,
        app(all, above: TextField(focusNode: field)),
      );
      await mouseTap(tester, tileOf('Pier.jpg'));
      field.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      verifyNever(() => detailCubit.openDataItem(any()));
      expect(FullScreenPreviewRequest.take('b'), isNull);
    });

    testWidgets('Shift selects the range from the last click', (tester) async {
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Alfama.jpg'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await mouseTap(tester, tileOf('Dunes.jpg'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['a', 'b', 'c']);
    });

    testWidgets('Ctrl adds to the selection and takes from it', (tester) async {
      await pump(tester, app(all, selected: a));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await mouseTap(tester, tileOf('Dunes.jpg'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

      var chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['a', 'c']);

      // Now two are chosen; Ctrl on one of them takes it out.
      clearInteractions(detailCubit);
      when(() => detailCubit.selectedItems).thenReturn([a, c]);
      await tester.pumpWidget(app(all, multi: [a, c]));
      // Past the double-click window, so this is a second click, not a
      // double-click.
      await tester.pump(const Duration(seconds: 1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await mouseTap(tester, tileOf('Dunes.jpg'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      chosen = verify(() => detailCubit.selectItems(captureAny())).captured.last
          as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['a']);
    });

    testWidgets('a plain click after a multi-selection ends it',
        (tester) async {
      await pump(tester, app(all, multi: [a, b]));
      await mouseTap(tester, tileOf('Dunes.jpg'));
      verify(() => detailCubit.selectItems(const [])).called(1);
      verify(() => detailCubit.selectDataItem(c, openDetails: false)).called(1);
    });

    testWidgets('Escape clears a multi-selection', (tester) async {
      await pump(tester, app(all, multi: [a, b]));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      verify(() => detailCubit.selectItems(const [])).called(1);
    });

    testWidgets('Escape with nothing chosen does nothing', (tester) async {
      await pump(tester, app(all));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      verifyNever(() => detailCubit.selectItems(any()));
    });

    testWidgets('a sync holding multi-select shut makes Shift a plain click',
        (tester) async {
      await pump(tester, app(all, lock: true));
      await mouseTap(tester, tileOf('Alfama.jpg'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await mouseTap(tester, tileOf('Dunes.jpg'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      verifyNever(() => detailCubit.selectItems(any()));
      verify(() => detailCubit.selectDataItem(c, openDetails: false)).called(1);
    });

    testWidgets('selected tiles are marked, the selection is the multi one',
        (tester) async {
      await pump(tester, app(all, selected: d, multi: [a, b]));
      expect(find.byKey(const ValueKey('gallery-tile-selected')),
          findsNWidgets(2));
    });

    testWidgets('on a phone, a long press starts selecting and taps then add',
        (tester) async {
      await pump(tester, app(all), size: const Size(390, 800));
      await tester.longPress(tileOf('Pier.jpg'));
      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['b']);

      clearInteractions(detailCubit);
      when(() => detailCubit.selectedItems).thenReturn([b]);
      await tester.pumpWidget(app(all, multi: [b]));
      await tester.pump();
      await tester.tap(tileOf('Dunes.jpg'));
      await tester.pump(const Duration(seconds: 1));
      verifyNever(() => detailCubit.openDataItem(any()));
      final next = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(next.map((e) => e.id), ['b', 'c']);
    });
  });

  group('the menu', () {
    Future<List<String>> openedMenu(WidgetTester tester) async {
      await tester.pumpAndSettle();
      return tester
          .widgetList<ArDriveDropdownItemTile>(
              find.byType(ArDriveDropdownItemTile))
          .map((t) => t.name)
          .toList();
    }

    testWidgets('a right-click chooses the tile and opens the list row\'s menu',
        (tester) async {
      // The list's row menu for the same file.
      await pump(
        tester,
        ArDriveTheme(
          themeData: lightTheme(),
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: MultiBlocProvider(
              providers: [
                BlocProvider<ProfileCubit>.value(value: profileCubit),
                BlocProvider<DriveDetailCubit>.value(value: detailCubit),
                BlocProvider<SyncCubit>.value(value: syncCubit),
                BlocProvider<GlobalHideBloc>.value(value: hideBloc),
              ],
              child: Portal(
                child: Scaffold(
                  body: Align(
                    alignment: Alignment.topLeft,
                    child: DriveExplorerItemTileTrailing(item: b, drive: drive),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(ArDriveDropdown));
      final listMenu = await openedMenu(tester);
      expect(listMenu, isNotEmpty);

      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Pier.jpg'),
          buttons: kSecondaryMouseButton);
      final galleryMenu = await openedMenu(tester);

      expect(galleryMenu, listMenu);
      // And the tile was chosen first, as a click does.
      verify(() => detailCubit.selectDataItem(b, openDetails: false)).called(1);
    });

    testWidgets('so does a right-click on the menu button itself',
        (tester) async {
      await pump(tester, app(all));
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: Offset.zero);
      addTearDown(pointer.removePointer);
      await pointer.moveTo(tester.getCenter(tileOf('Pier.jpg')));
      await tester.pumpAndSettle();

      await mouseTap(
          tester, find.byKey(const ValueKey('gallery-tile-trailing')),
          buttons: kSecondaryMouseButton);

      expect(await openedMenu(tester), contains('Preview'));
    });

    testWidgets('a folder\'s tile has the list\'s folder menu', (tester) async {
      await pump(tester, app(all));
      await mouseTap(tester, tileOf('Trips'), buttons: kSecondaryMouseButton);
      final menu = await openedMenu(tester);
      expect(menu, contains('Open'));
      expect(menu, isNot(contains('Preview')));
    });
  });

  group('the keyboard', () {
    String? focused() => FocusManager.instance.primaryFocus?.debugLabel;

    testWidgets('arrows move between tiles, row-aware', (tester) async {
      await pump(tester, app([a, b, c, d, doc]), size: const Size(1000, 800));
      await mouseTap(tester, tileOf('Alfama.jpg'));
      expect(focused(), 'Alfama.jpg');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(focused(), 'Pier.jpg');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(focused(), 'Alfama.jpg');

      // Down goes to the row below, across the next month's header, and lands
      // on the tile nearest across: the first of September's.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.pump();
      expect(focused(), 'Snow.jpg');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.pump();
      expect(focused(), 'Alfama.jpg');
    });

    testWidgets('moving past the first and last tile stays put',
        (tester) async {
      await pump(tester, app([a, b]));
      await mouseTap(tester, tileOf('Alfama.jpg'));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(focused(), 'Alfama.jpg');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(focused(), 'Pier.jpg');
    });
  });

  group('for a screen reader', () {
    testWidgets('a tile says its name and type, and whether it is chosen',
        (tester) async {
      final handle = tester.ensureSemantics();
      await pump(tester, app(all, selected: b));

      SemanticsNode node(String name) => tester.getSemantics(tileOf(name));

      expect(node('Pier.jpg').label, 'Pier.jpg, JPEG image');
      expect(node('Pier.jpg').hasFlag(SemanticsFlag.isSelected), isTrue);
      expect(node('Alfama.jpg').hasFlag(SemanticsFlag.isSelected), isFalse);
      expect(node('Trips').label, 'Trips, Folder');
      expect(node('Itinerary.pdf').label, 'Itinerary.pdf, PDF');
      expect(node('Pier.jpg').hasFlag(SemanticsFlag.isButton), isTrue);
      handle.dispose();
    });

    testWidgets('a month header is a header', (tester) async {
      final handle = tester.ensureSemantics();
      await pump(tester, app(all));
      final node = tester.getSemantics(find.text('October 2026'));
      expect(node.hasFlag(SemanticsFlag.isHeader), isTrue);
      handle.dispose();
    });
  });

  testWidgets('hidden items are not shown (the caller filters them)',
      (tester) async {
    // The list filters hidden rows before the table; the gallery is given the
    // same rows, so what it shows is what it is given.
    await pump(tester, app([a, b]));
    expect(tileOf('Alfama.jpg'), findsOneWidget);
    expect(tileOf('Dunes.jpg'), findsNothing);
  });

  testWidgets('the list\'s sort is the gallery\'s: Name, Alfama first',
      (tester) async {
    final z = fileItem('z', name: 'Zoo.jpg', created: oct, variants: wide('z'));
    final m = fileItem('m', name: 'Map.jpg', created: oct, variants: wide('m'));
    await pump(
      tester,
      app([z, m, a], sortColumn: ColumnIndexes.name, sortOrder: TableSort.asc),
    );
    // Name ascending, as the list's header would have it.
    final expected = sortExplorerRows(
        [z, m, a], ColumnIndexes.name, TableSort.asc,
        typeLabel: (i) => i.contentType).map((e) => e.name).toList();
    final onScreen = [z, m, a].map((e) => e.name).toList()
      ..sort((x, y) => tester
          .getTopLeft(tileOf(x))
          .dx
          .compareTo(tester.getTopLeft(tileOf(y)).dx));
    expect(onScreen, expected);
  });

  testWidgets('a details panel narrowing the gallery keeps desktop rows',
      (tester) async {
    final many = [
      for (var i = 0; i < 6; i++)
        fileItem('n$i', name: 'n$i.jpg', created: oct, variants: wide('n$i'))
    ];
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: 600, child: app(many)),
    ));
    await tester.pump();
    await tester.pump();
    expect(tester.getSize(tileOf('n0.jpg')).height,
        greaterThan(galleryPhoneRowHeight * 1.5));
  });

  group('on a phone', () {
    testWidgets('folders, headers and tiles keep the 16 px side gutter',
        (tester) async {
      await pump(tester, app(all), size: const Size(390, 800));
      for (final name in ['Trips', 'Alfama.jpg', 'Pier.jpg']) {
        final rect = tester.getRect(tileOf(name));
        expect(rect.left, greaterThanOrEqualTo(16), reason: name);
        expect(rect.right, lessThanOrEqualTo(390 - 16), reason: name);
      }
      expect(
          tester
              .getTopLeft(
                  find.byKey(const ValueKey('gallery-month-select')).first)
              .dx,
          greaterThanOrEqualTo(16));
      // Rows fill the width between the gutters.
      final row = tester.getRect(tileOf('Alfama.jpg'));
      expect(row.left, 16);
    });
  });

  group('month select', () {
    Finder control() => find.byKey(const ValueKey('gallery-month-select'));

    List<String> lastChosen() =>
        (verify(() => detailCubit.selectItems(captureAny())).captured.last
                as List<ArDriveDataTableItem>)
            .map((e) => e.id)
            .toList();

    testWidgets('on a phone the control is always there, and selects the month',
        (tester) async {
      await pump(tester, app(all), size: const Size(390, 800));
      expect(control(), findsNWidgets(2));
      // October: a, b, c.
      await tester.tap(control().first);
      expect(lastChosen(), ['a', 'b', 'c']);
    });

    testWidgets('on a desktop it shows when the header is hovered',
        (tester) async {
      await pump(tester, app(all));
      expect(control(), findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.text('October 2026')));
      await tester.pump();
      expect(control(), findsOneWidget);
      await tester.tap(control());
      expect(lastChosen(), ['a', 'b', 'c']);
    });

    testWidgets('a month already chosen is taken out again', (tester) async {
      when(() => detailCubit.selectedItems).thenReturn([a, b, c, d]);
      await pump(tester, app(all, multi: [a, b, c, d]));
      // Shown without hover: something in it is chosen.
      expect(control(), findsNWidgets(2));
      await tester.tap(control().first);
      expect(lastChosen(), ['d']);
    });

    testWidgets(
        'a single selected photo is not ticked into its month, so the '
        'control does what it shows', (tester) async {
      final handle = tester.ensureSemantics();
      // September holds Snow.jpg alone.
      await pump(tester, app([a, b, c, d], selected: d),
          size: const Size(390, 800));
      final node = tester.getSemantics(control().last);
      expect(node.hasFlag(SemanticsFlag.isChecked), isFalse);
      await tester.tap(control().last);
      expect(lastChosen(), ['d']);
      handle.dispose();
    });

    testWidgets('a sync holding multi-select shut leaves no control',
        (tester) async {
      await pump(tester, app(all, lock: true), size: const Size(390, 800));
      expect(control(), findsNothing);
      verifyNever(() => detailCubit.selectItems(any()));
    });

    testWidgets('a screen reader hears the control and whether it is on',
        (tester) async {
      final handle = tester.ensureSemantics();
      await pump(tester, app(all, multi: [a, b, c]),
          size: const Size(390, 800));
      final node = tester.getSemantics(control().first);
      expect(node.label, contains('Select October 2026'));
      expect(node.hasFlag(SemanticsFlag.isChecked), isTrue);
      handle.dispose();
    });
  });

  group('month headers align with the tiles', () {
    testWidgets('text starts at the tiles\' left edge, at rest and on hover',
        (tester) async {
      await pump(tester, app(all));
      double left(Finder f) => tester.getTopLeft(f).dx;
      final tiles = left(tileOf('Alfama.jpg'));
      expect(left(find.text('October 2026')), tiles);
      expect(left(tileOf('Trips')), tiles);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.text('October 2026')));
      await tester.pump();
      expect(
          find.byKey(const ValueKey('gallery-month-select')), findsOneWidget);
      expect(left(find.text('October 2026')), tiles);
      // The control sits after the count, not before the name.
      expect(
        tester
            .getTopLeft(find.byKey(const ValueKey('gallery-month-select')))
            .dx,
        greaterThan(left(find.text('3 items'))),
      );
    });

    testWidgets('on a phone the same, inside the gutter', (tester) async {
      await pump(tester, app(all), size: const Size(390, 800));
      expect(tester.getTopLeft(find.text('October 2026')).dx, 16);
      expect(tester.getTopLeft(tileOf('Alfama.jpg')).dx, 16);
    });
  });

  group('quiet type tiles', () {
    for (final dark in [false, true]) {
      testWidgets(
          'portrait 3:4, a quiet fill and muted icon and name '
          '(${dark ? 'dark' : 'light'})', (tester) async {
        await pump(tester, app([doc], dark: dark));
        final size = tester.getSize(tileOf('Itinerary.pdf'));
        expect(size.width / size.height, closeTo(3 / 4, 0.02));

        final tokens = ArDriveTheme.of(tester.element(find.byType(Scaffold)))
            .themeData
            .colorTokens;
        final fill = tester.widget<ColoredBox>(
            find.byKey(const ValueKey('gallery-type-tile')));
        expect(fill.color, tokens.containerL1);
        // Closer to the page than a photo's skeleton (containerL2).
        expect(fill.color, isNot(tokens.containerL2));

        final tile = find.byKey(const ValueKey('gallery-type-tile'));
        final icon = tester.widget<Icon>(
            find.descendant(of: tile, matching: find.byType(Icon)));
        expect(icon.color, tokens.iconLow);
        final name = tester.widget<Text>(
            find.descendant(of: tile, matching: find.text('Itinerary.pdf')));
        expect(name.style!.color, tokens.textMid);
        expect(name.maxLines, 2);
      });
    }

    testWidgets('stay in date order among the photos', (tester) async {
      final newer = fileItem('n',
          name: 'Notes.md',
          contentType: 'text/markdown',
          created: DateTime(2026, 10, 20));
      await pump(
          tester,
          app([a, newer, b],
              sortColumn: ColumnIndexes.dateCreated, sortOrder: TableSort.asc));
      // Within October, in the list's date order: the notes sit between.
      Offset x(String n) => tester.getTopLeft(tileOf(n));
      final order = ['Alfama.jpg', 'Notes.md', 'Pier.jpg']..sort((p, q) {
          final dy = x(p).dy.compareTo(x(q).dy);
          return dy != 0 ? dy : x(p).dx.compareTo(x(q).dx);
        });
      final expected = sortExplorerRows(
          [a, newer, b], ColumnIndexes.dateCreated, TableSort.asc,
          typeLabel: (i) => i.contentType).map((e) => e.name).toList();
      expect(order, expected);
    });
  });

  group('tile sizes and dragging on a phone', () {
    late _MemoryStore store;
    const phone = Size(390, 800);

    setUp(() {
      store = _MemoryStore();
      GalleryPhoneTileSize.store = store;
    });
    tearDown(() => GalleryPhoneTileSize.store = null);

    // Enough photos of one month to scroll.
    final many = [
      for (var i = 0; i < 60; i++)
        fileItem('p$i', name: 'P$i.jpg', created: oct, variants: wide('p$i')),
    ];

    double rowHeight(WidgetTester tester, String name) =>
        tester.getSize(tileOf(name)).height;

    /// Two fingers from [focal], [from] apart, moved to [to] apart.
    Future<void> pinch(WidgetTester tester, Offset focal,
        {required double from, required double to, bool rest = true}) async {
      final one = await tester.startGesture(focal - Offset(from / 2, 0),
          pointer: 1, kind: PointerDeviceKind.touch);
      final two = await tester.startGesture(focal + Offset(from / 2, 0),
          pointer: 2, kind: PointerDeviceKind.touch);
      await tester.pump();
      const steps = 8;
      for (var k = 1; k <= steps; k++) {
        final half = (from + (to - from) * k / steps) / 2;
        await one.moveTo(focal - Offset(half, 0));
        await two.moveTo(focal + Offset(half, 0));
        await tester.pump();
      }
      await one.up();
      await two.up();
      await tester.pump();
      if (!rest) return;
      await tester.pump();
      // The loader's rest after the scroll a size change makes.
      await tester.pump(const Duration(seconds: 2));
    }

    testWidgets('pinching out makes the tiles bigger, one size at a time',
        (tester) async {
      await pump(tester, app([a, b, c, d]), size: phone);
      expect(rowHeight(tester, 'Alfama.jpg'),
          closeTo(galleryPhoneRowHeights[1], 15));

      final centre = tester.getCenter(tileOf('Alfama.jpg'));
      // Wider by a half: past one step's quarter, short of two.
      await pinch(tester, centre, from: 100, to: 150);
      expect(rowHeight(tester, 'Alfama.jpg'),
          closeTo(galleryPhoneRowHeights[2], 30));
      expect(store.values[GalleryPhoneTileSize.key], '2');

      // Already the largest: wider again changes nothing.
      await pinch(tester, tester.getCenter(tileOf('Alfama.jpg')),
          from: 100, to: 200);
      expect(rowHeight(tester, 'Alfama.jpg'),
          closeTo(galleryPhoneRowHeights[2], 30));
    });

    testWidgets('a pinch glides the tiles to their new places, not a jump',
        (tester) async {
      await pump(tester, app([a, b, c, d]), size: phone);
      final centre = tester.getCenter(tileOf('Alfama.jpg'));
      final first = tester.getTopLeft(tileOf('Pier.jpg'));

      await pinch(tester, centre, from: 100, to: 150, rest: false);
      // Just changed size: the second photo has not reached its place yet.
      final during = tester.getTopLeft(tileOf('Pier.jpg'));
      await tester.pump(const Duration(seconds: 1));
      final after = tester.getTopLeft(tileOf('Pier.jpg'));

      expect(after, isNot(first));
      expect(during, isNot(after));
    });

    testWidgets('pinching in makes them smaller, and the default is forgotten',
        (tester) async {
      store.values[GalleryPhoneTileSize.key] = '2';
      await pump(tester, app([a, b, c, d]), size: phone);
      // Opens at the size it was left at.
      expect(rowHeight(tester, 'Alfama.jpg'),
          closeTo(galleryPhoneRowHeights[2], 30));

      await pinch(tester, tester.getCenter(tileOf('Alfama.jpg')),
          from: 200, to: 140);
      expect(rowHeight(tester, 'Alfama.jpg'),
          closeTo(galleryPhoneRowHeights[1], 15));
      expect(store.values.containsKey(GalleryPhoneTileSize.key), isFalse);

      await pinch(tester, tester.getCenter(tileOf('Alfama.jpg')),
          from: 200, to: 140);
      expect(rowHeight(tester, 'Alfama.jpg'),
          closeTo(galleryPhoneRowHeights[0], 15));
      expect(store.values[GalleryPhoneTileSize.key], '0');
    });

    testWidgets('the photo under the fingers stays under them', (tester) async {
      await pump(tester, app(many), size: phone);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -600));
      await tester.pumpAndSettle();

      // A tile in the middle of the screen, and a point a third down it.
      final names = [for (var i = 0; i < 60; i++) 'P$i.jpg'];
      final name = names.firstWhere((n) {
        final f = tileOf(n);
        if (f.evaluate().isEmpty) return false;
        final y = tester.getCenter(f).dy;
        return y > 350 && y < 450;
      });
      final before = tester.getRect(tileOf(name));
      final focal = Offset(before.center.dx, before.top + before.height / 3);

      await pinch(tester, focal, from: 100, to: 150);
      final after = tester.getRect(tileOf(name));
      expect(after.height, greaterThan(before.height * 1.4));
      // The same third of the same photo, at the same height on screen.
      expect(after.top + after.height / 3, closeTo(focal.dy, 2));
    });

    testWidgets('two fingers held still on a photo select nothing',
        (tester) async {
      await pump(tester, app([a, b, c, d]), size: phone);
      final centre = tester.getCenter(tileOf('Alfama.jpg'));
      final one = await tester.startGesture(centre - const Offset(10, 0),
          pointer: 1, kind: PointerDeviceKind.touch);
      final two = await tester.startGesture(centre + const Offset(10, 0),
          pointer: 2, kind: PointerDeviceKind.touch);
      // Long enough for a long press, which a pinch is not.
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
      await one.up();
      await two.up();
      await tester.pump(const Duration(seconds: 1));
      verifyNever(() => detailCubit.selectItems(any()));
      verifyNever(() => detailCubit.openDataItem(any()));

      // The next gesture, one finger, long-presses as usual.
      await tester.longPress(tileOf('Pier.jpg'));
      verify(() => detailCubit.selectItems(any())).called(1);
    });

    testWidgets('one finger still scrolls; a pinch on a desktop does nothing',
        (tester) async {
      await pump(tester, app([a, b, c, d]));
      final before = rowHeight(tester, 'Alfama.jpg');
      await pinch(tester, tester.getCenter(tileOf('Alfama.jpg')),
          from: 100, to: 200);
      expect(rowHeight(tester, 'Alfama.jpg'), before);
      expect(store.values, isEmpty);
    });

    testWidgets('after a long press, dragging takes in every tile it passes',
        (tester) async {
      await pump(tester, app(many), size: phone);
      final from = tester.getCenter(tileOf('P1.jpg'));
      final finger =
          await tester.startGesture(from, kind: PointerDeviceKind.touch);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      final first = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(first.map((e) => e.id), ['p1']);

      await finger.moveTo(tester.getCenter(tileOf('P6.jpg')));
      await tester.pump();
      var chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['p1', 'p2', 'p3', 'p4', 'p5', 'p6']);

      // Back over P3: the tiles past it go out again.
      await finger.moveTo(tester.getCenter(tileOf('P3.jpg')));
      await tester.pump();
      chosen = verify(() => detailCubit.selectItems(captureAny())).captured.last
          as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['p1', 'p2', 'p3']);

      await finger.up();
      await tester.pump();
      verifyNever(() => detailCubit.openDataItem(any()));
    });

    testWidgets('dragging before the long-pressed tile takes in that way too',
        (tester) async {
      await pump(tester, app(many), size: phone);
      final finger = await tester.startGesture(
          tester.getCenter(tileOf('P5.jpg')),
          kind: PointerDeviceKind.touch);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await finger.moveTo(tester.getCenter(tileOf('P2.jpg')));
      await tester.pump();
      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['p2', 'p3', 'p4', 'p5']);
      await finger.up();
    });

    testWidgets('held at the bottom edge, the list scrolls and takes tiles in',
        (tester) async {
      await pump(tester, app(many), size: phone);
      final scroll =
          tester.state<ScrollableState>(find.byType(Scrollable).first).position;
      final finger = await tester.startGesture(
          tester.getCenter(tileOf('P1.jpg')),
          kind: PointerDeviceKind.touch);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      final gallery = tester.getRect(find.byType(ArDriveSectionedGallery));
      // The middle of the screen, which is the gap between two tiles here:
      // the nearest tile still counts.
      await finger.moveTo(Offset(gallery.center.dx, gallery.bottom - 8));
      for (var k = 0; k < 40; k++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(scroll.pixels, greaterThan(100));
      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.length, greaterThan(10));
      expect(chosen.first.id, 'p1');

      await finger.up();
      await tester.pump();
      // Let go, it stops.
      final stopped = scroll.pixels;
      for (var k = 0; k < 10; k++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(scroll.pixels, stopped);
    });

    testWidgets('a sync shutting multi-select mid-drag ends the drag',
        (tester) async {
      await pump(tester, app(many), size: phone);
      final finger = await tester.startGesture(
          tester.getCenter(tileOf('P1.jpg')),
          kind: PointerDeviceKind.touch);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      clearInteractions(detailCubit);
      await tester.pumpWidget(app(many, lock: true));
      await tester.pump();
      await finger.moveTo(tester.getCenter(tileOf('P6.jpg')));
      await tester.pump();
      verifyNever(() => detailCubit.selectItems(any()));
      await finger.up();
      await tester.pump();
    });

    testWidgets('a size step shows no frame at the old offset', (tester) async {
      await pump(tester, app(many), size: phone);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -600));
      await tester.pumpAndSettle();
      final name = [for (var i = 0; i < 60; i++) 'P$i.jpg'].firstWhere((n) {
        final f = tileOf(n);
        if (f.evaluate().isEmpty) return false;
        final y = tester.getCenter(f).dy;
        return y > 350 && y < 450;
      });
      final before = tester.getRect(tileOf(name));
      final focal = before.center;
      final one = await tester.startGesture(focal - const Offset(50, 0),
          pointer: 1, kind: PointerDeviceKind.touch);
      final two = await tester.startGesture(focal + const Offset(50, 0),
          pointer: 2, kind: PointerDeviceKind.touch);
      await tester.pump();
      await one.moveTo(focal - const Offset(70, 0));
      await two.moveTo(focal + const Offset(70, 0));
      // The very frame the size changes in.
      await tester.pump();
      // The tile is laid out at its new size in this frame, and drawn from
      // where it was (the glide's first frame), so the photo under the
      // fingers has not moved and no frame shows a stale offset.
      final after = tester.getRect(tileOf(name));
      expect(tester.getSize(tileOf(name)).height,
          greaterThan(before.height * 1.4));
      expect(after.center.dy, closeTo(focal.dy, 2));
      await one.up();
      await two.up();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('a long press held still near the bottom selects only one',
        (tester) async {
      await pump(tester, app(many), size: phone);
      final scroll =
          tester.state<ScrollableState>(find.byType(Scrollable).first).position;
      final gallery = tester.getRect(find.byType(ArDriveSectionedGallery));
      // A tile in the bottom 56 px, where a moving finger would scroll.
      final name = [for (var i = 0; i < 60; i++) 'P$i.jpg'].lastWhere((n) {
        final f = tileOf(n);
        if (f.evaluate().isEmpty) return false;
        final r = tester.getRect(f);
        return r.bottom <= gallery.bottom && r.bottom > gallery.bottom - 56;
      });
      final at = Offset(tester.getCenter(tileOf(name)).dx,
          tester.getRect(tileOf(name)).bottom - 10);
      final finger =
          await tester.startGesture(at, kind: PointerDeviceKind.touch);
      for (var k = 0; k < 60; k++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(scroll.pixels, 0);
      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.length, 1);
      await finger.up();
      await tester.pump();
    });

    testWidgets('a mouse held down then moved selects one, as before',
        (tester) async {
      await pump(tester, app(many), size: phone);
      final mouse = await tester.startGesture(
          tester.getCenter(tileOf('P1.jpg')),
          kind: PointerDeviceKind.mouse);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await mouse.moveTo(tester.getCenter(tileOf('P6.jpg')));
      await tester.pump();
      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['p1']);
      await mouse.up();
      await tester.pump();
    });

    testWidgets('a quick two-finger tap opens nothing', (tester) async {
      await pump(tester, app([a, b, c, d]), size: phone);
      final centre = tester.getCenter(tileOf('Alfama.jpg'));
      final one = await tester.startGesture(centre - const Offset(10, 0),
          pointer: 1, kind: PointerDeviceKind.touch);
      final two = await tester.startGesture(centre + const Offset(10, 0),
          pointer: 2, kind: PointerDeviceKind.touch);
      await tester.pump(const Duration(milliseconds: 50));
      await one.up();
      await two.up();
      await tester.pump(const Duration(seconds: 1));
      verifyNever(() => detailCubit.openDataItem(any()));
      verifyNever(() => detailCubit.selectItems(any()));

      // A tap after it opens as usual.
      await tester.tap(tileOf('Pier.jpg'));
      await tester.pump(const Duration(seconds: 1));
      verify(() => detailCubit.openDataItem(any())).called(1);
    });

    testWidgets('the folder changing mid-drag ends the drag, without errors',
        (tester) async {
      await pump(tester, app(many), size: phone);
      final finger = await tester.startGesture(
          tester.getCenter(tileOf('P5.jpg')),
          kind: PointerDeviceKind.touch);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      // A sync takes most of the photos away.
      await tester.pumpWidget(app(many.sublist(0, 3)));
      await tester.pump();
      clearInteractions(detailCubit);
      await finger.moveTo(tester.getCenter(tileOf('P2.jpg')));
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull);
      verifyNever(() => detailCubit.selectItems(any()));
      await finger.up();
      await tester.pump();
    });

    testWidgets('on a wide touch screen a long press keeps the desktop\'s',
        (tester) async {
      await pump(tester, app(many), size: const Size(1000, 800));
      final finger = await tester.startGesture(
          tester.getCenter(tileOf('P1.jpg')),
          kind: PointerDeviceKind.touch);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await finger.moveTo(tester.getCenter(tileOf('P4.jpg')));
      await tester.pump();
      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['p1']);
      await finger.up();
      await tester.pump();
    });

    testWidgets('while selecting, a long press adds rather than starting over',
        (tester) async {
      when(() => detailCubit.selectedItems).thenReturn(many.sublist(0, 1));
      await pump(tester, app(many, multi: many.sublist(0, 1)), size: phone);
      await tester.longPress(tileOf('P4.jpg'));
      final chosen = verify(() => detailCubit.selectItems(captureAny()))
          .captured
          .last as List<ArDriveDataTableItem>;
      expect(chosen.map((e) => e.id), ['p0', 'p4']);
    });
  });
}
