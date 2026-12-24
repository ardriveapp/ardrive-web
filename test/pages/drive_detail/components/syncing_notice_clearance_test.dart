import 'dart:async';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/components/syncing_drive_notice.dart';
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../../test_utils/mocks.dart';

/// The notice floats over the foot of the phone's list. The list keeps room
/// under its last row for it, always, so that row can be scrolled clear.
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

  final items = <ArDriveDataTableItem>[
    for (var i = 0; i < 30; i++) file('file-${i.toString().padLeft(2, '0')}'),
  ];

  late MockDriveDetailCubit detail;
  late MockSyncBloc sync;
  late StreamController<SyncState> syncStates;

  setUpAll(() => registerFallbackValue(items.first));

  setUp(() {
    detail = MockDriveDetailCubit();
    when(() => detail.selectedItem).thenReturn(null);
    sync = MockSyncBloc();
    syncStates = StreamController<SyncState>.broadcast();
    whenListen(sync, syncStates.stream, initialState: SyncIdle());
  });

  tearDown(() async => syncStates.close());

  Future<ScrollController> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = ScrollController();
    addTearDown(controller.dispose);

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
              BlocProvider<DriveDetailCubit>.value(value: detail),
              BlocProvider<SyncCubit>.value(value: sync),
            ],
            child: Scaffold(
              body: SyncingDriveNotice(
                driveId: 'drive',
                child: ArDriveItemList(
                  controller: controller,
                  items: items,
                  drive: drive,
                  bottomClearance: SyncingDriveNotice.clearance,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return controller;
  }

  Finder row(ArDriveDataTableItem item) => find.ancestor(
        of: find.text(item.name),
        matching: find.byType(ArDriveItemListTile),
      );

  testWidgets('the last row scrolls fully clear of the notice', (tester) async {
    final controller = await pump(tester);
    syncStates.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();
    expect(find.byType(ArDriveNotice), findsOneWidget);

    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();

    final last = tester.getRect(row(items.last));
    final notice = tester.getRect(find.byType(ArDriveNotice));
    expect(last.bottom, lessThanOrEqualTo(notice.top),
        reason: 'the last row is fully visible above the notice');
  });

  testWidgets('the room is there with no sync, so the list never jumps',
      (tester) async {
    final controller = await pump(tester);
    final idle = controller.position.maxScrollExtent;

    syncStates.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    expect(controller.position.maxScrollExtent, idle);
  });
}
