import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/hide/global_hide_bloc.dart';
import 'package:ardrive/gallery/explorer/explorer_gallery.dart';
import 'package:ardrive/gallery/explorer/photo_colour.dart';
import 'package:ardrive/gallery/image_loader/gallery_image_loader.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_portal/flutter_portal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../../test_utils/locked_drive_fixtures.dart';
import '../../test_utils/utils.dart';
import 'gallery_test_items.dart';

class _MockSyncCubit extends MockCubit<SyncState> implements SyncCubit {}

class _MockGlobalHideBloc extends MockBloc<GlobalHideEvent, GlobalHideState>
    implements GlobalHideBloc {}

/// Answers every fetch with [bytes], once [gate] (if given) is open.
class _Fetcher implements GalleryImageFetcher {
  _Fetcher(this.bytes);

  final Uint8List bytes;
  Completer<void>? gate;
  int fetches = 0;

  @override
  Future<Uint8List> fetch(
    GalleryFetchTarget target, {
    required Future<void> cancelWhen,
  }) async {
    fetches++;
    await gate?.future;
    return bytes;
  }
}

Future<ui.Image> _solid(Color colour, {int size = 16}) {
  final pixels = Uint8List(size * size * 4);
  for (var i = 0; i < pixels.length; i += 4) {
    pixels[i] = colour.red;
    pixels[i + 1] = colour.green;
    pixels[i + 2] = colour.blue;
    pixels[i + 3] = 255;
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(
      pixels, size, size, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

class _OneImage extends ImageProvider<_OneImage> {
  _OneImage(this.info);

  final ImageInfo info;

  @override
  Future<_OneImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_OneImage key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(SynchronousFuture(info));
}

void main() {
  setUp(() {
    GalleryPhotoColours.store = MemoryKeyValueStore();
    GalleryPhotoColours.reset();
  });
  tearDown(() {
    GalleryPhotoColours.reset();
    GalleryPhotoColours.store = null;
  });

  group('averageColourOf', () {
    testWidgets('reads a photo\'s colour from the pixels', (tester) async {
      await tester.runAsync(() async {
        final red =
            await averageColourOf(await _solid(const Color(0xFFC83020)));
        expect(red, const Color(0xFFC83020));
      });
    });
  });

  group('dominantColourOfProvider', () {
    testWidgets('gives back the image copy it was handed', (tester) async {
      await tester.runAsync(() async {
        final image = await _solid(const Color(0xFFC83020));
        final info = ImageInfo(image: image);
        final provider = _OneImage(info);
        final colour = await dominantColourOfProvider(provider);
        await Future<void>.delayed(Duration.zero);
        expect(colour, const Color(0xFFC83020));
        // Only the original's own handle is left open.
        expect(image.debugGetOpenHandleStackTraces(), hasLength(1));
      });
    });
  });

  group('tintedSkeleton', () {
    final light = lightTheme().colorTokens.containerL2;
    final dark = ArDriveColorTokens.darkMode().containerL2;

    for (final entry in {'light': light, 'dark': dark}.entries) {
      final skeleton = entry.value;
      test('borrows the photo\'s hue and stays quiet (${entry.key})', () {
        final red = tintedSkeleton(skeleton, const Color(0xFFD02010));
        expect(red, isNot(skeleton));
        expect(red.red, greaterThan(red.blue));

        // Neither a white nor a black photo flashes the skeleton.
        for (final photo in [
          const Color(0xFFFFFFFF),
          const Color(0xFF000000)
        ]) {
          final tinted = tintedSkeleton(skeleton, photo);
          expect(
            (tinted.computeLuminance() - skeleton.computeLuminance()).abs(),
            lessThanOrEqualTo(photoTintMaxLuminanceStep),
          );
        }
      });
    }
  });

  group('GalleryPhotoColours', () {
    test('remembers a colour, across a restart', () {
      GalleryPhotoColours.write('a', const Color(0xFF102030));
      GalleryPhotoColours.flush();
      GalleryPhotoColours.forgetMemory();
      expect(GalleryPhotoColours.read('a'), const Color(0xFF102030));
      expect(GalleryPhotoColours.read('missing'), isNull);
    });

    testWidgets('is written when the app is hidden, not left to the timer',
        (tester) async {
      final store = GalleryPhotoColours.store as MemoryKeyValueStore;
      GalleryPhotoColours.write('a', const Color(0xFF102030));
      expect(store.values.containsKey(GalleryPhotoColours.key), isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      expect(store.values.containsKey(GalleryPhotoColours.key), isTrue);
    });

    testWidgets('keeps saving while colours keep arriving', (tester) async {
      final store = GalleryPhotoColours.store as MemoryKeyValueStore;
      // A colour every 1.5 s never lets the 2 s debounce rest.
      var saved = false;
      for (var i = 0; i < 20 && !saved; i++) {
        GalleryPhotoColours.write('f$i', const Color(0xFF102030));
        await tester.pump(const Duration(milliseconds: 1500));
        saved = store.values.containsKey(GalleryPhotoColours.key);
        if (saved) {
          expect(i * 1.5, lessThanOrEqualTo(10));
        }
      }
      expect(saved, isTrue);
    });

    test('is bounded: the oldest go first', () {
      for (var i = 0; i < GalleryPhotoColours.maxEntries + 25; i++) {
        GalleryPhotoColours.write('f$i', const Color(0xFF102030));
      }
      expect(GalleryPhotoColours.length, GalleryPhotoColours.maxEntries);
      expect(GalleryPhotoColours.read('f0'), isNull);
      expect(
          GalleryPhotoColours.read('f${GalleryPhotoColours.maxEntries + 24}'),
          isNotNull);
    });

    test('a damaged memory is no memory', () {
      final store = GalleryPhotoColours.store as MemoryKeyValueStore;
      store.values[GalleryPhotoColours.key] = '{not json';
      GalleryPhotoColours.forgetMemory();
      expect(GalleryPhotoColours.read('a'), isNull);
    });
  });

  group('a tile\'s skeleton', () {
    late MockProfileCubit profileCubit;
    late MockDriveDetailCubit detailCubit;
    late _MockSyncCubit syncCubit;
    late MockArDriveAuth auth;
    late _MockGlobalHideBloc hideBloc;
    late _Fetcher fetcher;
    late GalleryImageLoader loader;

    Drive driveOf(String privacy) => Drive(
          id: 'drive',
          rootFolderId: 'root',
          name: 'Photos',
          ownerAddress: getTestUser().walletAddress,
          dateCreated: DateTime(2026, 1, 1),
          lastUpdated: DateTime(2026, 1, 1),
          privacy: privacy,
          isHidden: false,
        );

    setUp(() {
      profileCubit = MockProfileCubit();
      detailCubit = MockDriveDetailCubit();
      syncCubit = _MockSyncCubit();
      auth = MockArDriveAuth();
      hideBloc = _MockGlobalHideBloc();
      fetcher = _Fetcher(Uint8List(0));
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
    });

    tearDown(() => loader.dispose());

    Widget app(Drive drive, List<ArDriveDataTableItem> items) => ArDriveTheme(
          themeData: lightTheme(),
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
                      body: ExplorerGallery(
                        items: items,
                        drive: drive,
                        folderId: 'root',
                        selectedItem: null,
                        multiSelected: const [],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

    Future<void> pump(WidgetTester tester, Widget widget) async {
      tester.view.physicalSize = const Size(1000, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(widget);
      await tester.pump();
      await tester.pump();
    }

    Future<void> settle(WidgetTester tester) async {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    Color? skeleton(WidgetTester tester) => tester
        .widget<ColoredBox>(
            find.byKey(const ValueKey('gallery-tile-skeleton')).first)
        .color;

    final photo =
        fileItem('p', name: 'p.jpg', variants: [variant('thumb-p', 800, 400)]);

    testWidgets('is plain with no colour known, until the photo says',
        (tester) async {
      final png = await tester.runAsync(() async {
        final image = await _solid(const Color(0xFFC83020), size: 32);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        return data!.buffer.asUint8List();
      });
      final tokens = lightTheme().colorTokens;
      fetcher = _Fetcher(png!)..gate = Completer<void>();
      loader.dispose();
      loader = GalleryImageLoader(
        fetcher: fetcher,
        config: const GalleryLoaderConfig(idleDelay: Duration.zero),
      );

      await pump(tester, app(driveOf('public'), [photo]));
      expect(skeleton(tester), tokens.containerL2);
      expect(GalleryPhotoColours.read('p'), isNull);

      // The small thumbnail arrives: its colour is worked out and kept.
      fetcher.gate!.complete();
      await settle(tester);
      await settle(tester);
      expect(fetcher.fetches, 1, reason: 'no request just for the colour');
      final learned = GalleryPhotoColours.read('p');
      expect(learned, isNotNull);
      expect(learned!.red, greaterThan(learned.blue));
      await tester.pump(GalleryPhotoColours.saveDelay);
    });

    testWidgets('is tinted from the first frame on the next visit',
        (tester) async {
      GalleryPhotoColours.write('p', const Color(0xFFC83020));
      fetcher.gate = Completer<void>();
      final tokens = lightTheme().colorTokens;

      await pump(tester, app(driveOf('public'), [photo]));
      final tint = skeleton(tester)!;
      expect(tint, tintedSkeleton(tokens.containerL2, const Color(0xFFC83020)));
      expect(tint, isNot(tokens.containerL2));
      await tester.pump(GalleryPhotoColours.saveDelay);
    });

    testWidgets('a private photo\'s colour is never kept', (tester) async {
      final png = await tester.runAsync(() async {
        final image = await _solid(const Color(0xFFC83020), size: 32);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        return data!.buffer.asUint8List();
      });
      fetcher = _Fetcher(png!);
      loader.dispose();
      loader = GalleryImageLoader(
        fetcher: fetcher,
        config: const GalleryLoaderConfig(idleDelay: Duration.zero),
      );
      GalleryPhotoColours.write('p', const Color(0xFFC83020));
      GalleryPhotoColours.reset();

      await pump(tester, app(driveOf('private'), [photo]));
      await settle(tester);
      await settle(tester);
      expect(fetcher.fetches, greaterThan(0));
      expect(GalleryPhotoColours.read('p'), isNull);
      expect(GalleryPhotoColours.length, 0);
    });
  });
}
