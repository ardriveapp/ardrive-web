import 'package:ardrive/blocs/hide/global_hide_bloc.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/gallery/explorer/explorer_gallery.dart';
import 'package:ardrive/gallery/image_loader/gallery_image_loader.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/gallery/explorer/explorer_view_switch.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/presentation/publication_chrome.dart';
import 'package:ardrive/publication/presentation/publication_loader/publication_loader_cubit.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../../../test_utils/mocks.dart';
import '../../../test_utils/utils.dart';

class _MockActivityTracker extends Mock implements ActivityTracker {}

class _MockLoader extends Mock implements GalleryImageLoader {}

class _MockLoaderCubit extends MockCubit<PublicationLoaderState>
    implements PublicationLoaderCubit {}

class _MockHide extends MockBloc<GlobalHideEvent, GlobalHideState>
    implements GlobalHideBloc {}

Map<String, dynamic> _pageJson() => {
      'version': 1,
      'driveId': 'c863be1f-a725-4554-9a9e-18268ed8a035',
      'rootFolderId': '41520b33-28c1-4892-886b-b845a5709085',
      'scope': {'type': 'drive'},
      'privacy': 'public',
      'owner': 'iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA',
      'snapshot': {
        'path': 'snapshot',
        'txId': 'a8dfadXLDbkLLbd5jmi297xfvJvns9Trn7axRXgniow',
        'tags': <String, dynamic>{
          'Drive-Id': 'c863be1f-a725-4554-9a9e-18268ed8a035',
          'Block-Start': '0',
          'Block-End': '1879136',
          'Entity-Count': '6',
          'State-Version': '1',
        },
      },
      'title': 'Arie',
      'description': 'Diagrams and drawings.',
      'publishedAt': '2026-10-21T18:02:11Z',
      'viewer': {
        'release': '2.91.0',
        'manifest': 'kQJt49W-uYw_E7YSqQqkUARNZPg4H38hFnOMP4hf9MA',
      },
    };

/// A publication's root on a wide screen, public or private, when its owner
/// chose the gallery: the gallery opens under the page header, with the
/// switch to leave it. It used to stay a list with no switch.
void main() {
  final drive = Drive(
    id: 'drive',
    rootFolderId: 'root',
    name: 'Drive',
    ownerAddress: 'owner',
    dateCreated: DateTime(2026, 1, 1),
    lastUpdated: DateTime(2026, 1, 1),
    privacy: 'public',
    isHidden: false,
  );

  FileDataTableItem file(String name) => FileDataTableItem(
        driveId: 'drive',
        lastUpdated: DateTime(2026, 1, 1),
        name: name,
        size: 10,
        dateCreated: DateTime(2026, 1, 1),
        contentType: 'text/markdown',
        index: 0,
        isOwner: true,
        fileId: 'file-$name',
        parentFolderId: 'root',
        dataTxId: 'tx-$name',
        lastModifiedDate: DateTime(2026, 1, 1),
        metadataTx: null,
        dataTx: null,
        pinnedDataOwnerAddress: null,
      );

  late MockDriveDetailCubit cubit;
  late MockSyncBloc sync;
  late _MockActivityTracker activity;
  late _MockHide hide;
  late _MockLoaderCubit publicationLoader;

  setUpAll(() {
    registerFallbackValue(ExplorerViewMode.list);
    Provider.debugCheckInvalidValueType = null;
  });

  setUp(() {
    cubit = MockDriveDetailCubit();
    sync = MockSyncBloc();
    activity = _MockActivityTracker();
    hide = _MockHide();
    publicationLoader = _MockLoaderCubit();
    when(() => publicationLoader.state).thenReturn(PublicationReady(
      PublicationConfig.fromJson(_pageJson()),
    ));
    whenListen(hide, const Stream<GlobalHideState>.empty(),
        initialState: const GlobalHideInitial(userHasHiddenDrive: false));
    whenListen(cubit, const Stream<DriveDetailState>.empty(),
        initialState: DriveDetailLoadEmpty());
    when(() => cubit.selectedItem).thenReturn(null);
    when(() => cubit.forceDisableMultiselect).thenReturn(false);
    when(() => cubit.selectedItems).thenReturn(const []);
    when(() => cubit.sortForFolder(any())).thenReturn(null);
    when(() => cubit.setViewMode(any())).thenAnswer((_) async {});
    whenListen(sync, const Stream<SyncState>.empty(), initialState: SyncIdle());
    when(() => sync.syncingDriveId).thenReturn(null);
    when(() => sync.syncingDriveIds).thenReturn(<String>{});
    when(() => activity.isMultiSelectEnabled).thenReturn(true);
  });

  PublicationRootHeader parts(BuildContext context, ExplorerViewMode mode) =>
      PublicationRootHeader(
        context: context,
        mode: mode,
        selecting: false,
        extent: CollapsingHeaderExtent(),
        titleKey: GlobalKey(),
        onDownload: () {},
        onCopyLink: () {},
        onShowQrCode: () {},
      );

  Future<void> host(
    WidgetTester tester,
    Widget Function(BuildContext context) child, {
    double width = 1100,
  }) async {
    tester.view.physicalSize = Size(width, 1087);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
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
          home: MultiBlocProvider(
            providers: [
              BlocProvider<DriveDetailCubit>.value(value: cubit),
              BlocProvider<SyncCubit>.value(value: sync),
              BlocProvider<GlobalHideBloc>.value(value: hide),
              BlocProvider<PublicationLoaderCubit>.value(
                  value: publicationLoader),
              Provider<GalleryImageLoader>.value(value: _MockLoader()),
            ],
            child: Provider<ActivityTracker>.value(
              value: activity,
              child: Scaffold(body: Builder(builder: child)),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// The wide root, as the explorer lays it out.
  Future<void> pumpWide(WidgetTester tester, ExplorerViewMode mode,
          {double width = 1100}) =>
      host(
        tester,
        (context) => buildPublicationRootForTest(
          context,
          items: [file('a.md'), file('b.md')],
          folder: createMockFolderEntry(driveId: 'drive'),
          drive: drive,
          viewMode: mode,
          parts: parts(context, mode),
        ),
        width: width,
      );

  /// The phone root: the list's header sliver, or the gallery's header above
  /// it, each as the page builds it.
  Future<void> pumpPhone(WidgetTester tester, ExplorerViewMode mode) => host(
        tester,
        (context) {
          final root = parts(context, mode);
          return mode == ExplorerViewMode.gallery
              ? Column(children: root.phoneGalleryTop())
              : CustomScrollView(slivers: root.phoneListSlivers());
        },
        width: 390,
      );

  testWidgets('the gallery opens under the header, with the switch',
      (tester) async {
    await pumpWide(tester, ExplorerViewMode.gallery);

    expect(find.byType(PublicationHeader), findsOneWidget);
    expect(find.byType(ExplorerGallery), findsOneWidget);
    expect(find.byType(ExplorerViewSwitch), findsOneWidget);
  });

  testWidgets('columns open under the header, with the switch', (tester) async {
    await host(
      tester,
      (context) => buildPublicationColumnsForTest(
        context,
        columns: const SizedBox(key: ValueKey('columns')),
        parts: parts(context, ExplorerViewMode.columns),
      ),
    );

    expect(find.byType(PublicationHeader), findsOneWidget);
    expect(find.byKey(const ValueKey('columns')), findsOneWidget);
    expect(find.byIcon(ArDriveIcons.columns().icon), findsOneWidget);

    await tester.tap(find.byIcon(ArDriveIcons.listView().icon));
    verify(() => cubit.setViewMode(ExplorerViewMode.list)).called(1);
  });

  testWidgets('the switch goes back to the list', (tester) async {
    await pumpWide(tester, ExplorerViewMode.gallery);

    await tester.tap(find.byIcon(ArDriveIcons.listView().icon));
    verify(() => cubit.setViewMode(ExplorerViewMode.list)).called(1);
  });

  for (final width in [1100.0, 1440.0]) {
    testWidgets('the switch is in the same place in both views, $width wide',
        (tester) async {
      await pumpWide(tester, ExplorerViewMode.gallery, width: width);
      final inGallery = tester.getTopLeft(find.byType(ExplorerViewSwitch));

      await pumpWide(tester, ExplorerViewMode.list, width: width);
      expect(find.byType(ExplorerGallery), findsNothing);
      final inList = tester.getTopLeft(find.byType(ExplorerViewSwitch));

      expect(inList, inGallery);
    });
  }

  testWidgets('the switch is in the same place in both views on a phone',
      (tester) async {
    await pumpPhone(tester, ExplorerViewMode.gallery);
    final inGallery = tester.getTopLeft(find.byType(ExplorerViewSwitch));

    await pumpPhone(tester, ExplorerViewMode.list);
    final inList = tester.getTopLeft(find.byType(ExplorerViewSwitch));

    expect(inList, inGallery);
  });
}
