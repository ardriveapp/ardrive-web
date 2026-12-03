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

class _MockHide extends MockBloc<GlobalHideEvent, GlobalHideState>
    implements GlobalHideBloc {}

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

  setUpAll(() {
    registerFallbackValue(ExplorerViewMode.list);
    Provider.debugCheckInvalidValueType = null;
  });

  setUp(() {
    cubit = MockDriveDetailCubit();
    sync = MockSyncBloc();
    activity = _MockActivityTracker();
    hide = _MockHide();
    whenListen(hide, const Stream<GlobalHideState>.empty(),
        initialState: const GlobalHideInitial(userHasHiddenDrive: false));
    whenListen(cubit, const Stream<DriveDetailState>.empty(),
        initialState: DriveDetailLoadEmpty());
    when(() => cubit.selectedItem).thenReturn(null);
    when(() => cubit.selectedItems).thenReturn(const []);
    when(() => cubit.sortForFolder(any())).thenReturn(null);
    when(() => cubit.setViewMode(any())).thenAnswer((_) async {});
    whenListen(sync, const Stream<SyncState>.empty(), initialState: SyncIdle());
    when(() => sync.syncingDriveId).thenReturn(null);
    when(() => sync.syncingDriveIds).thenReturn(<String>{});
    when(() => activity.isMultiSelectEnabled).thenReturn(true);
  });

  Future<void> pump(WidgetTester tester, ExplorerViewMode mode) async {
    tester.view.physicalSize = const Size(1100, 1087);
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
              Provider<GalleryImageLoader>.value(value: _MockLoader()),
            ],
            child: Provider<ActivityTracker>.value(
              value: activity,
              child: Scaffold(
                body: Builder(
                  builder: (context) => buildPublicationRootForTest(
                    context,
                    items: [file('a.md'), file('b.md')],
                    folder: createMockFolderEntry(driveId: 'drive'),
                    drive: drive,
                    viewMode: mode,
                    header: const SizedBox(key: Key('header'), height: 120),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('the gallery opens under the header, with the switch',
      (tester) async {
    await pump(tester, ExplorerViewMode.gallery);

    expect(find.byKey(const Key('header')), findsOneWidget);
    expect(find.byType(ExplorerGallery), findsOneWidget);
    expect(find.byType(ExplorerViewSwitch), findsOneWidget);
  });

  testWidgets('the switch goes back to the list', (tester) async {
    await pump(tester, ExplorerViewMode.gallery);

    await tester.tap(find.byIcon(ArDriveIcons.listView().icon));
    verify(() => cubit.setViewMode(ExplorerViewMode.list)).called(1);
  });
}
