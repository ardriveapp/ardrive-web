import 'dart:async';
import 'dart:typed_data';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/hide/global_hide_bloc.dart';
import 'package:ardrive/gallery/explorer/explorer_gallery.dart';
import 'package:ardrive/gallery/explorer/folder_cover.dart';
import 'package:ardrive/gallery/image_loader/gallery_image_loader.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/pages/drive_detail/models/drive_table_columns.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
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

class _Fetcher implements GalleryImageFetcher {
  final fetched = <String>[];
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

String _label(ArDriveDataTableItem item) => '';

void main() {
  group('pickFolderCovers', () {
    final oct = DateTime(2026, 10, 15);
    FileDataTableItem img(String id, {DateTime? at, bool thumb = true}) =>
        fileItem(id,
            name: '$id.jpg',
            created: at ?? oct,
            variants: thumb ? [variant('t-$id', 100, 100)] : null);

    test('takes the first four images by name when there is no sort', () {
      final picked = pickFolderCovers(
        [img('e'), img('b'), img('d'), img('a'), img('c')],
        typeLabel: _label,
      );
      expect(picked.map((e) => e.fileId), ['a', 'b', 'c', 'd']);
    });

    test('follows the folder\'s sort', () {
      final picked = pickFolderCovers(
        [
          img('a', at: DateTime(2026, 1, 1)),
          img('b', at: DateTime(2026, 3, 1)),
          img('c', at: DateTime(2026, 2, 1)),
        ],
        sortColumn: ColumnIndexes.dateCreated,
        sortOrder: TableSort.desc,
        typeLabel: _label,
      );
      final reverse = pickFolderCovers(
        [
          img('a', at: DateTime(2026, 1, 1)),
          img('b', at: DateTime(2026, 3, 1)),
          img('c', at: DateTime(2026, 2, 1)),
        ],
        sortColumn: ColumnIndexes.dateCreated,
        sortOrder: TableSort.asc,
        typeLabel: _label,
      );
      expect(picked.map((e) => e.fileId), isNot(reverse.map((e) => e.fileId)));
      expect(picked.map((e) => e.fileId).toSet(), {'a', 'b', 'c'});
    });

    test('skips what is not an image with a thumbnail, hidden or failed', () {
      final picked = pickFolderCovers(
        [
          fileItem('doc',
              name: 'a.pdf',
              contentType: 'application/pdf',
              variants: [variant('t-doc', 100, 100)]),
          img('nothumb', thumb: false),
          fileItem('hid',
              name: 'b.jpg',
              isHidden: true,
              variants: [variant('t-hid', 100, 100)]),
          img('ok'),
        ],
        typeLabel: _label,
      );
      expect(picked.map((e) => e.fileId), ['ok']);
    });

    test('none at all is empty', () {
      expect(pickFolderCovers(const [], typeLabel: _label), isEmpty);
    });
  });

  group('FolderCoverReader', () {
    final folder = folderItem('f1');
    FileDataTableItem img(String id) =>
        fileItem(id, name: '$id.jpg', variants: [variant('t-$id', 100, 100)]);

    test('reads again each time: a folder that gains images follows', () async {
      var files = <FileDataTableItem>[];
      final reader = FolderCoverReader(
        readFiles: (_, __) async => files,
        typeLabel: _label,
      );
      expect(await reader.coversOf(folder), isEmpty);
      files = [img('a')];
      expect((await reader.coversOf(folder)).map((e) => e.fileId), ['a']);
    });

    test('a failed read is not remembered', () async {
      var fail = true;
      final reader = FolderCoverReader(
        readFiles: (_, __) async {
          if (fail) throw StateError('db');
          return [img('a')];
        },
        typeLabel: _label,
      );
      expect(await reader.coversOf(folder), isEmpty);
      fail = false;
      expect(await reader.coversOf(folder), hasLength(1));
    });

    test('a queued read takes the place over: nobody slips in between',
        () async {
      final gates = <Completer<void>>[];
      final reader = FolderCoverReader(
        readFiles: (_, __) async {
          final gate = Completer<void>();
          gates.add(gate);
          await gate.future;
          return [img('a')];
        },
        typeLabel: _label,
      );
      final all = [
        for (var i = 0; i < 3; i++) reader.coversOf(folderItem('f$i')),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(gates.length, 2, reason: 'the third waits');

      gates[0].complete();
      await Future<void>.delayed(Duration.zero);
      expect(gates.length, 3, reason: 'the queued read took the place');
      expect(reader.gate.running, 2);

      // Asked after the queued one started: it queues, it does not run.
      final late = reader.coversOf(folderItem('late'));
      await Future<void>.delayed(Duration.zero);
      expect(gates.length, 3);
      expect(reader.gate.running, 2);

      for (var i = 0; i < 4; i++) {
        await Future<void>.delayed(Duration.zero);
        for (final g in gates.where((g) => !g.isCompleted).toList()) {
          g.complete();
        }
      }
      await Future.wait([...all, late]);
      expect(gates.length, 4);
      expect(reader.gate.running, 0);
    });

    test('readers made afresh share one gate, so the cap holds across them',
        () async {
      final gate = CoverReadGate();
      final gates = <Completer<void>>[];
      FolderCoverReader reader() => FolderCoverReader(
            gate: gate,
            readFiles: (_, __) async {
              final g = Completer<void>();
              gates.add(g);
              await g.future;
              return [img('a')];
            },
            typeLabel: _label,
          );
      // Two generations of the reader, as a row change makes.
      final all = [
        for (var i = 0; i < 2; i++) reader().coversOf(folderItem('a$i')),
        for (var i = 0; i < 2; i++) reader().coversOf(folderItem('b$i')),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(gates.length, 2);
      expect(gate.running, 2);
      while (gates.length < 4 || gates.any((g) => !g.isCompleted)) {
        for (final g in gates.where((g) => !g.isCompleted).toList()) {
          g.complete();
        }
        await Future<void>.delayed(Duration.zero);
        expect(gate.running, lessThanOrEqualTo(2));
      }
      await Future.wait(all);
    });

    test('no more than two reads are in flight, the rest queue', () async {
      final gates = <Completer<void>>[];
      var running = 0, most = 0, done = 0;
      final reader = FolderCoverReader(
        readFiles: (_, __) async {
          running++;
          most = most > running ? most : running;
          final gate = Completer<void>();
          gates.add(gate);
          await gate.future;
          running--;
          return [img('a')];
        },
        typeLabel: _label,
      );
      final all = [
        for (var i = 0; i < 6; i++)
          reader.coversOf(folderItem('f$i')).then((_) => done++),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(gates.length, 2);
      while (done < 6) {
        for (final g in gates.where((g) => !g.isCompleted).toList()) {
          g.complete();
        }
        await Future<void>.delayed(Duration.zero);
      }
      await Future.wait(all);
      expect(most, 2);
      expect(gates.length, 6);
    });
  });

  group('folder tiles', () {
    late MockProfileCubit profileCubit;
    late MockDriveDetailCubit detailCubit;
    late _MockSyncCubit syncCubit;
    late MockArDriveAuth auth;
    late _MockGlobalHideBloc hideBloc;
    late _Fetcher fetcher;
    late GalleryImageLoader loader;
    late List<String> reads;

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

    setUp(() {
      profileCubit = MockProfileCubit();
      detailCubit = MockDriveDetailCubit();
      syncCubit = _MockSyncCubit();
      auth = MockArDriveAuth();
      hideBloc = _MockGlobalHideBloc();
      fetcher = _Fetcher();
      reads = [];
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
      when(() => detailCubit.sortForFolder(any())).thenReturn(null);
    });

    tearDown(() => loader.dispose());

    Widget app(
      List<ArDriveDataTableItem> items,
      Map<String, List<FileDataTableItem>> inside,
    ) =>
        ArDriveTheme(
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
                        readFolderFiles: (driveId, folderId) async {
                          reads.add(folderId);
                          return inside[folderId] ?? const [];
                        },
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
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
      await tester.pump();
    }

    FileDataTableItem photo(String id) =>
        fileItem(id, name: '$id.jpg', variants: [variant('t-$id', 100, 100)]);

    final cover = find.byKey(const ValueKey('gallery-folder-cover'));
    final mark = find.byKey(const ValueKey('gallery-folder-tile'));

    testWidgets(
        'a folder with many images shows four, fetching their '
        'small thumbnails only', (tester) async {
      await pump(
        tester,
        app([
          folderItem('f1', name: 'Lisbon')
        ], {
          'f1': [
            for (final id in ['e', 'd', 'c', 'b', 'a']) photo(id)
          ]
        }),
      );
      expect(cover, findsOneWidget);
      expect(fetcher.fetched.toSet(), {'t-a', 't-b', 't-c', 't-d'});
      expect(find.byKey(const ValueKey('gallery-folder-cover-skeleton')),
          findsNothing);
    });

    testWidgets('a cover cell whose thumbnail is not there asks for the next',
        (tester) async {
      fetcher.missing.add('t-small');
      final file = fileItem('a',
          name: 'a.jpg',
          variants: [variant('t-small', 100, 100), variant('t-big', 800, 800)]);
      await pump(
        tester,
        app([
          folderItem('f1', name: 'Lisbon')
        ], {
          'f1': [file]
        }),
      );
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      await tester.pump();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();

      expect(fetcher.fetched, contains('t-small'));
      expect(fetcher.fetched, contains('t-big'));
    });

    testWidgets('fewer than four leave quiet skeleton cells', (tester) async {
      await pump(
        tester,
        app([
          folderItem('f1', name: 'Kids')
        ], {
          'f1': [photo('a'), photo('b')]
        }),
      );
      expect(cover, findsOneWidget);
      expect(find.byKey(const ValueKey('gallery-folder-cover-skeleton')),
          findsNWidgets(2));
      expect(fetcher.fetched.toSet(), {'t-a', 't-b'});
    });

    testWidgets('a cover follows the folder when its rows change',
        (tester) async {
      final inside = <String, List<FileDataTableItem>>{'f1': const []};
      final folder = folderItem('f1', name: 'Lisbon');
      await pump(tester, app([folder], inside));
      expect(cover, findsNothing);

      inside['f1'] = [photo('a')];
      // The explorer's rows change (a new list): the folder is read again.
      await pump(tester, app([folder, folderItem('f2')], inside));
      expect(cover, findsOneWidget);
    });

    testWidgets('no images keeps the plain folder mark', (tester) async {
      await pump(
        tester,
        app([folderItem('f1', name: 'Scans')], {'f1': const []}),
      );
      expect(cover, findsNothing);
      expect(mark, findsOneWidget);
      expect(fetcher.fetched, isEmpty);
    });

    testWidgets('folders below the screen are not read or fetched',
        (tester) async {
      final folders = [
        for (var i = 0; i < 800; i++) folderItem('f$i', name: 'Folder $i'),
      ];
      await pump(
          tester,
          app(folders, {
            for (final f in folders) f.id: [photo('p-${f.id}')],
          }));
      expect(reads, isNotEmpty);
      // Only folders that are on screen were read: the list builds a little
      // past the screen, and those must wait until they are seen.
      for (final id in reads) {
        final rect = tester.getRect(find.byWidgetPredicate((w) =>
            w is ArDriveGalleryTile && w.name == 'Folder ${id.substring(1)}'));
        expect(rect.top, lessThan(800), reason: '$id was read');
      }
      expect(
          find.byWidgetPredicate(
              (w) => w is ArDriveGalleryTile && w.name == 'Folder 799',
              skipOffstage: false),
          findsNothing);
      expect(reads, isNot(contains('f799')));
      expect(fetcher.fetched, isNot(contains('t-p-f799')));
    });
  });
}
