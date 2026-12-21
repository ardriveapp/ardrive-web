import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart';
import 'package:drift/drift.dart' show OrderingMode;
import 'package:ardrive/blocs/hide/global_hide_bloc.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/gallery/image_loader/gallery_image_loader.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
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

/// Ticking rows used to take every row's menu away, and with it More info
/// on the ticked row. Every row keeps its menu now, as in Google Drive.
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

  FileDataTableItem file(String name, int index) => FileDataTableItem(
        driveId: 'drive',
        lastUpdated: DateTime(2026, 1, 1),
        name: name,
        size: 10,
        dateCreated: DateTime(2026, 1, 1),
        contentType: 'text/markdown',
        index: index,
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

  final items = [file('a.md', 0), file('b.md', 1), file('c.md', 2)];

  DriveDetailLoadSuccess state({required bool multiselect}) =>
      DriveDetailLoadSuccess(
        currentDrive: drive,
        hasWritePermissions: true,
        folderInView: FolderWithContents(
          folder: createMockFolderEntry(driveId: 'drive'),
          subfolders: const [],
          files: const [],
        ),
        contentOrderBy: DriveOrder.name,
        contentOrderingMode: OrderingMode.asc,
        rowsPerPage: 25,
        availableRowsPerPage: const [25],
        multiselect: multiselect,
        driveIsEmpty: false,
        selectedItem: null,
        currentFolderContents: items,
        columnVisibility: const {},
        pathSegments: const [],
        viewMode: ExplorerViewMode.list,
      );

  setUp(() {
    cubit = MockDriveDetailCubit();
    sync = MockSyncBloc();
    activity = _MockActivityTracker();
    hide = _MockHide();
    publicationLoader = _MockLoaderCubit();
    when(() => publicationLoader.state)
        .thenReturn(const PublicationLoadingSettings());
    whenListen(hide, const Stream<GlobalHideState>.empty(),
        initialState: const GlobalHideInitial(userHasHiddenDrive: false));
    when(() => cubit.selectedItem).thenReturn(null);
    when(() => cubit.forceDisableMultiselect).thenReturn(false);
    when(() => cubit.selectedItems).thenReturn([items.first]);
    when(() => cubit.sortForFolder(any())).thenReturn(null);
    whenListen(sync, const Stream<SyncState>.empty(), initialState: SyncIdle());
    when(() => sync.syncingDriveId).thenReturn(null);
    when(() => sync.syncingDriveIds).thenReturn(<String>{});
    when(() => activity.isMultiSelectEnabled).thenReturn(true);
  });

  Future<void> pump(WidgetTester tester, DriveDetailLoadSuccess s) async {
    whenListen(cubit, const Stream<DriveDetailState>.empty(), initialState: s);
    tester.view.physicalSize = const Size(1100, 900);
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
              child: Scaffold(
                body: Builder(
                    builder: (context) => buildDataListForTest(context, s)),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('every row keeps its menu while a row is ticked', (tester) async {
    await pump(tester, state(multiselect: true));
    expect(find.byType(DriveExplorerItemTileTrailing), findsNWidgets(3));
  });

  testWidgets('and with nothing ticked, as before', (tester) async {
    await pump(tester, state(multiselect: false));
    expect(find.byType(DriveExplorerItemTileTrailing), findsNWidgets(3));
  });
}
