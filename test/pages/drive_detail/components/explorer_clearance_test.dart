import 'dart:async';

import 'package:ardrive/pages/drive_detail/components/syncing_drive_notice.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../test_utils/mocks.dart';

class _Row extends IndexedItem {
  const _Row(super.index, {required this.id});

  final String id;

  @override
  List<Object?> get props => [id];
}

/// The desktop table's foot, as the explorer builds it: under the sync notice,
/// with room kept below the last row whether or not a sync is running.
void main() {
  late MockSyncBloc sync;
  late StreamController<SyncState> syncStates;
  final rows = [for (var i = 0; i < 20; i++) _Row(i, id: 'row-$i')];

  setUp(() {
    sync = MockSyncBloc();
    syncStates = StreamController<SyncState>.broadcast();
    whenListen(sync, syncStates.stream, initialState: SyncIdle());
  });

  tearDown(() async => syncStates.close());

  Future<ScrollController> pump(
    WidgetTester tester, {
    double bottomPadding = SyncingDriveNotice.clearance,
  }) async {
    tester.view.physicalSize = const Size(1200, 800);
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
          home: BlocProvider<SyncCubit>.value(
            value: sync,
            child: Scaffold(
              body: SyncingDriveNotice(
                driveId: 'drive',
                child: ArDriveDataTable<_Row>(
                  columns: [TableColumn('Name', 1, index: 0)],
                  rows: rows,
                  buildRow: (row) => TableRowWidget([Text(row.id)]),
                  rowsPerPageText: 'Rows per page',
                  bottomPadding: bottomPadding,
                  onChangeMultiSelecting: (_) {},
                  sortRows: (list, column, order) => list,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return Scrollable.of(tester.element(find.text('row-0'))).widget.controller!;
  }

  testWidgets('the last row scrolls fully clear of the notice', (tester) async {
    final controller = await pump(tester);
    syncStates.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();

    final last = tester.getRect(find.text('row-19'));
    final notice = tester.getRect(find.byType(ArDriveNotice));
    expect(last.bottom, lessThanOrEqualTo(notice.top));
  });

  testWidgets('the room does not change between idle and syncing',
      (tester) async {
    final controller = await pump(tester);
    final idle = controller.position.maxScrollExtent;

    syncStates.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    expect(controller.position.maxScrollExtent, idle);
  });

  testWidgets('without the padding the last row sits under the notice',
      (tester) async {
    final controller = await pump(tester, bottomPadding: 0);
    syncStates.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();

    final last = tester.getRect(find.text('row-19'));
    final notice = tester.getRect(find.byType(ArDriveNotice));
    expect(last.bottom, greaterThan(notice.top));
  });

  testWidgets('a paginated table keeps the notice above the page buttons',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final many = [for (var i = 0; i < 60; i++) _Row(i, id: 'row-$i')];
    whenListen(sync, syncStates.stream,
        initialState: SyncInProgress(trigger: SyncTrigger.background));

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
          home: BlocProvider<SyncCubit>.value(
            value: sync,
            child: Scaffold(
              body: ArDriveDataTable<_Row>(
                columns: [TableColumn('Name', 1, index: 0)],
                rows: many,
                buildRow: (row) => TableRowWidget([Text(row.id)]),
                rowsPerPageText: 'Rows per page',
                bottomPadding: SyncingDriveNotice.clearance,
                wrapBody: (body) =>
                    SyncingDriveNotice(driveId: 'drive', child: body),
                onChangeMultiSelecting: (_) {},
                sortRows: (list, column, order) => list,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final notice = tester.getRect(find.byType(ArDriveNotice));
    final footer = tester.getRect(find.text('Rows per page'));
    expect(notice.bottom, lessThanOrEqualTo(footer.top),
        reason: 'the notice is over the rows, not the page controls');
    expect(footer.bottom, lessThanOrEqualTo(800));
    // Nothing of the notice is over the footer to hide it from a tap.
    expect(notice.overlaps(footer), isFalse);
  });
}
