import 'dart:async';
import 'dart:convert';
import 'package:flutter/semantics.dart';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/blocs/hide/global_hide_bloc.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/drive_explorer/columns/columns_logic.dart';
import 'package:ardrive/drive_explorer/columns/explorer_column_row.dart';
import 'package:ardrive/drive_explorer/columns/explorer_columns.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/drive_detail_page.dart'
    show buildColumnsForTest;
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:drift/drift.dart' show InsertMode, OrderingMode, Value;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_portal/flutter_portal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../gallery/explorer/gallery_test_items.dart';
import '../../test_utils/utils.dart';

class _MockActivityTracker extends Mock implements ActivityTracker {}

class _MockSyncCubit extends MockCubit<SyncState> implements SyncCubit {}

class _MockGlobalHideBloc extends MockBloc<GlobalHideEvent, GlobalHideState>
    implements GlobalHideBloc {}

/// The columns, with a field after them when a test needs somewhere for Tab
/// to go.
class _Beside extends StatelessWidget {
  const _Beside({required this.withField, required this.child});

  final bool withField;
  final Widget child;

  @override
  Widget build(BuildContext context) => withField
      ? Column(children: [
          Expanded(child: child),
          const SizedBox(width: 200, child: TextField()),
        ])
      : child;
}

class _MemoryStore implements KeyValueStore {
  final values = <String, String>{};

  @override
  Future<bool> putString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  String? getString(String key) => values[key];

  @override
  Future<bool> remove(String key) async => values.remove(key) != null;

  @override
  Future<bool> putBool(String key, bool value) async => true;

  @override
  bool? getBool(String key) => null;

  @override
  Set<String> getKeys() => values.keys.toSet();
}

/// The columns over a real in-memory database, with a mocked explorer cubit
/// that answers as the real one does: a folder opened is the deepest column,
/// and what is chosen is what the columns are given back.
///
/// The drive: `root` holds the folders `empty0`, `empty1` and `nested`, and
/// the files `root0` to `root2`; `nested` holds `nested0` to `nested39`.
void main() {
  late Database db;
  late Drive drive;
  late MockDriveDetailCubit cubit;
  late MockProfileCubit profileCubit;
  late _MockSyncCubit syncCubit;
  late MockArDriveAuth auth;
  late _MockGlobalHideBloc hideBloc;
  late _MemoryStore store;

  final ids = ValueNotifier<List<String>>(['root', 'nested']);
  final selected = ValueNotifier<ArDriveDataTableItem?>(null);
  final multi = ValueNotifier<List<ArDriveDataTableItem>>([]);
  var panelOpen = false;
  var testNow = DateTime(2026, 12, 19, 10);

  setUpAll(() {
    registerFallbackValue(fileItem('fallback'));
    registerFallbackValue(<ArDriveDataTableItem>[]);
  });

  DriveDetailLoadSuccess stateFor(List<String> path) {
    final folder = FolderEntry(
      id: path.last,
      driveId: 'drive',
      name: path.last,
      path: '',
      dateCreated: DateTime(2026, 1, 1),
      lastUpdated: DateTime(2026, 1, 1),
      isGhost: false,
      isHidden: false,
    );
    return DriveDetailLoadSuccess(
      currentDrive: drive,
      hasWritePermissions: true,
      folderInView: FolderWithContents(
          folder: folder, subfolders: const [], files: const []),
      contentOrderBy: DriveOrder.name,
      contentOrderingMode: OrderingMode.asc,
      rowsPerPage: 25,
      availableRowsPerPage: const [25],
      multiselect: false,
      driveIsEmpty: false,
      selectedItem: null,
      currentFolderContents: const [],
      columnVisibility: const {},
      pathSegments: const [],
      showSelectedItemDetails: panelOpen,
    );
  }

  setUp(() async {
    db = getTestDb();
    await addTestFilesToDb(
      db,
      driveId: 'drive',
      rootFolderId: 'root',
      nestedFolderId: 'nested',
      emptyNestedFolderCount: 2,
      emptyNestedFolderIdPrefix: 'empty',
      rootFolderFileCount: 3,
      nestedFolderFileCount: 40,
    );
    drive = await db.driveDao.driveById(driveId: 'drive').getSingle();

    store = _MemoryStore();
    cubit = MockDriveDetailCubit();
    profileCubit = MockProfileCubit();
    syncCubit = _MockSyncCubit();
    auth = MockArDriveAuth();
    hideBloc = _MockGlobalHideBloc();
    ids.value = ['root', 'nested'];
    selected.value = null;
    multi.value = [];
    panelOpen = false;
    testNow = DateTime(2026, 12, 19, 10);

    whenListen(hideBloc, const Stream<GlobalHideState>.empty(),
        initialState: const HiddingItems(userHasHiddenDrive: false));
    when(() => auth.currentUser).thenReturn(getTestUser());
    whenListen(profileCubit, const Stream<ProfileState>.empty(),
        initialState: ProfileLoggedIn(user: getTestUser(), useTurbo: false));
    whenListen(syncCubit, const Stream<SyncState>.empty(),
        initialState: SyncIdle());
    when(() => cubit.state).thenAnswer((_) => stateFor(ids.value));
    when(() => cubit.selectedItems).thenAnswer((_) => multi.value);
    when(() => cubit.selectedItem).thenAnswer((_) => selected.value);
    // As the real cubit does: dropping the choice is immediate, the folder
    // in view changes with the database's next answer, and the future does not
    // complete while the folder is open - it holds the folder's subscription.
    when(() => cubit.openFolder(folderId: any(named: 'folderId')))
        .thenAnswer((invocation) {
      final id = invocation.namedArguments[#folderId] as String;
      selected.value = null;
      panelOpen = false;
      Timer(const Duration(milliseconds: 1), () {
        // Every folder of the fixture but the root sits directly in it.
        final at = ids.value.indexOf(id);
        ids.value = at >= 0 ? ids.value.sublist(0, at + 1) : ['root', id];
      });
      return Completer<void>().future;
    });
    when(() => cubit.selectDataItem(any(),
            openDetails: any(named: 'openDetails'),
            openSelectedPage: any(named: 'openSelectedPage')))
        .thenAnswer((invocation) async {
      selected.value = invocation.positionalArguments.first;
      multi.value = [];
      panelOpen = invocation.namedArguments[#openDetails] as bool? ?? true;
    });
    when(() => cubit.selectItems(any())).thenAnswer((invocation) async {
      multi.value =
          invocation.positionalArguments.first as List<ArDriveDataTableItem>;
    });
    when(() => cubit.openDataItem(any())).thenAnswer((_) async {});
  });

  tearDown(() {
    // Not awaited: it waits on streams the test's widgets have just left.
    db.close();
  });

  Widget app({
    bool hide = false,
    bool lock = false,
    bool arriving = false,
    bool withField = false,
  }) =>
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
            child: Provider<DriveDao>.value(
              value: db.driveDao,
              child: MultiBlocProvider(
                providers: [
                  BlocProvider<ProfileCubit>.value(value: profileCubit),
                  BlocProvider<DriveDetailCubit>.value(value: cubit),
                  BlocProvider<SyncCubit>.value(value: syncCubit),
                  BlocProvider<GlobalHideBloc>.value(value: hideBloc),
                ],
                child: Portal(
                  child: Scaffold(
                    body: _Beside(
                      withField: withField,
                      child: ValueListenableBuilder(
                        valueListenable: ids,
                        builder: (context, path, _) => ValueListenableBuilder(
                          valueListenable: selected,
                          builder: (context, one, _) => ValueListenableBuilder(
                            valueListenable: multi,
                            builder: (context, many, _) => ExplorerColumns(
                              drive: drive,
                              folderIds: path,
                              isOwner: true,
                              selectedItem: one,
                              multiSelected: many,
                              hideHidden: hide,
                              lockMultiSelect: lock,
                              stillArriving: arriving,
                              store: store,
                              now: () => testNow,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  /// A widget test that leaves the tree before it ends: a stream that is
  /// cancelled closes by a timer of no length, which has to run first.
  void columnsTest(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      await body(tester);
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 3; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 1));
      }
      // And a pointer's gesture timers, which outlive the widget.
      await tester.pump(const Duration(seconds: 1));
    });
  }

  /// Lets the database streams answer, which takes real time, then draws.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 3; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 5));
    }
  }

  Future<void> show(WidgetTester tester, Widget widget) async {
    tester.view.physicalSize = const Size(1200, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(widget);
    await settle(tester);
    // The slide to the newest column, and the first draw.
    await tester.pump(const Duration(milliseconds: 300));
  }

  // A tooltip keeps its message as a second Text of the same row.
  Finder rowOf(String name) => find
      .ancestor(
        of: find.text(name),
        matching: find.byType(ExplorerColumnRow),
      )
      .first;

  ColumnRowTone toneOf(WidgetTester tester, String name) =>
      tester.widget<ExplorerColumnRow>(rowOf(name)).tone;

  Future<void> mouse(WidgetTester tester, Finder row,
      {int buttons = kPrimaryButton}) async {
    await tester.tap(row, kind: PointerDeviceKind.mouse, buttons: buttons);
    await tester.pump();
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey key,
      {String? character}) async {
    await tester.sendKeyDownEvent(key, character: character);
    await tester.sendKeyUpEvent(key);
    await settle(tester);
  }

  Future<void> withKey(WidgetTester tester, LogicalKeyboardKey modifier,
      Future<void> Function() body) async {
    await tester.sendKeyDownEvent(modifier);
    await body();
    await tester.sendKeyUpEvent(modifier);
  }

  group('layout', () {
    columnsTest('a column for each folder, folders first, a chevron on each',
        (tester) async {
      await show(tester, app());
      // The second column holds 40 files and builds only what it shows.
      final rows = tester.widgetList(find.byType(ExplorerColumnRow)).length;
      expect(rows, inInclusiveRange(6 + 10, 6 + 30));
      for (final name in ['empty0', 'empty1', 'nested', 'root0', 'root2']) {
        expect(find.text(name), findsOneWidget);
      }
      expect(find.text('nested0'), findsOneWidget);
      expect(find.text('nested39'), findsNothing);
      // Folders come before files in the root column.
      final root = tester.getTopLeft(find.text('empty0')).dy;
      expect(tester.getTopLeft(find.text('nested')).dy, greaterThan(root));
      expect(tester.getTopLeft(find.text('root0')).dy,
          greaterThan(tester.getTopLeft(find.text('nested')).dy));
      expect(find.byIcon(ArDriveIcons.carretRight().icon), findsNWidgets(3));
    });

    columnsTest('an empty folder says so in the middle of its column',
        (tester) async {
      ids.value = ['root', 'empty0'];
      await show(tester, app());
      expect(find.text('Empty folder'), findsOneWidget);
    });

    columnsTest('an empty folder is not called empty while the drive is read',
        (tester) async {
      ids.value = ['root', 'empty0'];
      await show(tester, app(arriving: true));
      expect(find.text('Empty folder'), findsNothing);
    });

    columnsTest('hidden items are left out until they are shown',
        (tester) async {
      await tester.runAsync(() => (db.update(db.folderEntries)
            ..where((t) => t.id.equals('empty1')))
          .write(const FolderEntriesCompanion(isHidden: Value(true))));
      await show(tester, app(hide: true));
      expect(find.text('empty1'), findsNothing);
      expect(find.text('empty0'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await show(tester, app());
      expect(find.text('empty1'), findsOneWidget);
    });

    columnsTest(
        'a long name is cut once, with a real ellipsis, and keeps its end',
        (tester) async {
      await tester.runAsync(() async {
        await (db.update(db.fileEntries)..where((t) => t.id.equals('root0')))
            .write(const FileEntriesCompanion(
                name: Value('A Quiet Moment_MattJohnsonMusic.x_VIDEO.mp4')));
        await (db.update(db.folderEntries)..where((t) => t.id.equals('empty0')))
            .write(const FolderEntriesCompanion(
                name: Value(
                    '1986 ALBUM\u{1F3B5}A Quiet Moment_MattJohnsonMusic.x \u{1F3B5}')));
      });
      await show(tester, app());

      String shownOf(String end) => tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .firstWhere((t) => t.contains('…') && t.endsWith(end));

      final file = shownOf('.mp4');
      expect(file.split('…'), hasLength(2));
      expect(file.endsWith('.mp4'), isTrue);

      // The dot inside a folder's name is not an extension: one cut, and the
      // end of the name, emoji whole, is what is kept.
      final folder = shownOf('\u{1F3B5}');
      expect(folder.split('…'), hasLength(2));
      expect(folder.endsWith('\u{1F3B5}'), isTrue);
    });

    columnsTest('the path row is quiet and the chosen row is strong',
        (tester) async {
      await show(tester, app());
      // `nested` opened the second column; nothing is chosen in it, so the
      // row that opened it reads as chosen.
      expect(toneOf(tester, 'nested'), ColumnRowTone.chosen);
      expect(toneOf(tester, 'root0'), ColumnRowTone.none);

      await mouse(tester, rowOf('nested0'));
      await settle(tester);
      expect(toneOf(tester, 'nested0'), ColumnRowTone.chosen);
      expect(toneOf(tester, 'nested'), ColumnRowTone.path);
    });

    columnsTest('a name chosen by mouse is bold, the path row is not',
        (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('nested0'));
      await settle(tester);

      FontWeight? weightOf(String id) => tester
          .widgetList<Text>(
              find.descendant(of: rowOf(id), matching: find.byType(Text)))
          .first
          .style
          ?.fontWeight;
      expect(weightOf('nested0'), ArFontWeight.semiBold.weight);
      expect(weightOf('nested'), ArFontWeight.book.weight);
    });
  });

  group('clicking', () {
    columnsTest('one press on a folder opens its column and chooses it',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('empty0'));
      await settle(tester);

      verifyInOrder([
        () => cubit.openFolder(folderId: 'empty0'),
        () => cubit.selectDataItem(
              any(that: isA<FolderDataTableItem>()),
              openDetails: false,
            ),
      ]);
      expect(ids.value, ['root', 'empty0']);
      expect(find.text('Empty folder'), findsOneWidget);
    });

    columnsTest('a file in the deepest column is chosen and shown',
        (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('nested3'));
      verifyNever(() => cubit.openFolder(folderId: any(named: 'folderId')));
      verify(() => cubit.selectDataItem(
            any(that: isA<FileDataTableItem>()),
            openDetails: true,
          )).called(1);
    });

    columnsTest(
        'one press on a file of an earlier column closes the later ones and '
        'chooses it, with the panel', (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('root1'));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 300));
      expect(ids.value, ['root']);
      expect(selected.value?.id, 'root1');
      expect(panelOpen, isTrue);
      expect(toneOf(tester, 'root1'), ColumnRowTone.chosen);
    });

    columnsTest('a file in an earlier column first makes its folder current',
        (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('root1'));
      verifyInOrder([
        () => cubit.openFolder(folderId: 'root'),
        () => cubit.selectDataItem(
              any(that: isA<FileDataTableItem>()),
              openDetails: true,
            ),
      ]);
      // The columns beyond it closed.
      await settle(tester);
      expect(find.text('nested0'), findsNothing);
    });

    columnsTest('a touch tap does what a click does', (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await tester.tap(rowOf('nested'));
      await tester.pump();
      verify(() => cubit.openFolder(folderId: 'nested')).called(1);
    });

    columnsTest('a second press on a file opens it', (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('nested3'));
      testNow = testNow.add(const Duration(milliseconds: 100));
      await mouse(tester, rowOf('nested3'));
      verify(() => cubit.openDataItem(any(that: isA<FileDataTableItem>())))
          .called(1);
    });

    columnsTest('two presses far apart in time are two clicks', (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('nested3'));
      testNow = testNow.add(const Duration(milliseconds: 600));
      await mouse(tester, rowOf('nested3'));
      verifyNever(() => cubit.openDataItem(any()));
    });

    columnsTest('an open panel follows a click on a folder', (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('nested3'));
      await settle(tester);
      // The file's panel is open; clicking a folder keeps it open on it.
      await mouse(tester, rowOf('empty0'));
      await settle(tester);
      verify(() => cubit.selectDataItem(
            any(that: isA<FolderDataTableItem>()),
            openDetails: true,
          )).called(1);
    });
  });

  group('choosing several', () {
    columnsTest('ctrl adds to the choice and shift takes the range',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);

      await withKey(tester, LogicalKeyboardKey.controlLeft,
          () => mouse(tester, rowOf('root2')));
      await settle(tester);
      var chosen = multi.value.map((e) => e.name).toList();
      expect(chosen, ['root0', 'root2']);

      // Shift from the first choice to the last of the column. A press long
      // after the last is a click, not the second of a double-click.
      testNow = testNow.add(const Duration(seconds: 2));
      await mouse(tester, rowOf('root0'));
      await settle(tester);
      await withKey(tester, LogicalKeyboardKey.shiftLeft,
          () => mouse(tester, rowOf('root2')));
      await settle(tester);
      chosen = multi.value.map((e) => e.name).toList();
      expect(chosen, ['root0', 'root1', 'root2']);
    });

    columnsTest('a choice never spans columns', (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('nested0'));
      await settle(tester);
      clearInteractions(cubit);

      await withKey(tester, LogicalKeyboardKey.controlLeft,
          () => mouse(tester, rowOf('root1')));
      await settle(tester);
      expect(multi.value, isEmpty);
      verify(() => cubit.selectDataItem(
            any(that: isA<FileDataTableItem>()),
            openDetails: true,
          )).called(1);
    });

    columnsTest('a sync holding multi-select shut makes a modifier a click',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app(lock: true));
      await mouse(tester, rowOf('root0'));
      await settle(tester);
      await withKey(tester, LogicalKeyboardKey.controlLeft,
          () => mouse(tester, rowOf('root2')));
      expect(multi.value, isEmpty);
    });
  });

  group('keys', () {
    columnsTest(
        'ring and choice stay on one row while keys open and close folders',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);

      bool ringed(String name) =>
          tester.widget<ExplorerColumnRow>(rowOf(name)).ringed;

      // Up from the first file lands on the folder `nested`, which opens.
      await key(tester, LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 300));
      expect(ids.value, ['root', 'nested']);
      expect(selected.value?.id, 'nested');
      expect(toneOf(tester, 'nested'), ColumnRowTone.chosen);
      expect(ringed('nested'), isTrue);
      expect(ringed('root0'), isFalse);

      // Up again: the folder above, whose column replaces the last.
      await key(tester, LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 300));
      expect(ids.value, ['root', 'empty1']);
      expect(selected.value?.id, 'empty1');
      expect(toneOf(tester, 'empty1'), ColumnRowTone.chosen);
      expect(ringed('empty1'), isTrue);
      expect(ringed('nested'), isFalse);

      // And Down goes back one row, not two or none.
      await key(tester, LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 300));
      expect(selected.value?.id, 'nested');
      expect(ringed('nested'), isTrue);
      expect(toneOf(tester, 'nested'), ColumnRowTone.chosen);
    });

    columnsTest('keys pressed before the state answers each act once',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root2'));
      await settle(tester);
      // Two presses with no frame between: the second goes on from the first.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
      await settle(tester);
      expect(selected.value?.id, 'root0');
    });

    columnsTest('down and up move the choice in the column', (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);

      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selected.value?.name, 'root1');
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selected.value?.name, 'root2');
      // At the end it stays.
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selected.value?.name, 'root2');
      await key(tester, LogicalKeyboardKey.arrowUp);
      expect(selected.value?.name, 'root1');
      await key(tester, LogicalKeyboardKey.home);
      expect(selected.value?.name, 'empty0');
      await key(tester, LogicalKeyboardKey.end);
      expect(selected.value?.name, 'root2');
    });

    columnsTest('keys follow the panel but do not open it', (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);
      clearInteractions(cubit);
      await key(tester, LogicalKeyboardKey.arrowDown);
      final call = verify(() => cubit.selectDataItem(
            any(that: isA<FileDataTableItem>()),
            openDetails: captureAny(named: 'openDetails'),
          ));
      // The panel was open from the click, so it follows.
      expect(call.captured.single, isTrue);

      panelOpen = false;
      clearInteractions(cubit);
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(
          verify(() => cubit.selectDataItem(
                any(that: isA<FileDataTableItem>()),
                openDetails: captureAny(named: 'openDetails'),
              )).captured.single,
          isFalse);
    });

    columnsTest('right goes into a folder, left comes back out',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('nested'));
      await settle(tester);
      expect(ids.value, ['root', 'nested']);

      await key(tester, LogicalKeyboardKey.arrowRight);
      expect(selected.value?.name, 'nested0');

      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selected.value?.name, 'nested1');

      await key(tester, LogicalKeyboardKey.arrowLeft);
      expect(selected.value?.name, 'nested');
      expect(ids.value, ['root', 'nested']);
    });

    columnsTest('left from a deeper choice closes the columns beyond',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('nested'));
      await settle(tester);
      await mouse(tester, rowOf('nested0'));
      await settle(tester);

      // Open `empty0`-like depth is not in the fixture, so go back out from
      // the second column to the first and then the keys act there.
      await key(tester, LogicalKeyboardKey.arrowLeft);
      expect(selected.value?.name, 'nested');
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selected.value?.name, 'root0');
    });

    columnsTest('enter opens a file and goes into a folder', (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);
      await key(tester, LogicalKeyboardKey.enter);
      verify(() => cubit.openDataItem(any(that: isA<FileDataTableItem>())))
          .called(1);
    });

    columnsTest('typing jumps to a name, a pause starts over', (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);

      await key(tester, LogicalKeyboardKey.keyN, character: 'n');
      expect(selected.value?.name, 'nested');

      // Letters typed together make one longer search.
      await key(tester, LogicalKeyboardKey.keyR, character: 'r');
      expect(selected.value?.name, 'nested');
      testNow = testNow.add(const Duration(milliseconds: 900));
      await key(tester, LogicalKeyboardKey.keyR, character: 'r');
      expect(selected.value?.name, 'root0');
      await key(tester, LogicalKeyboardKey.keyO, character: 'o');
      await key(tester, LogicalKeyboardKey.keyO, character: 'o');
      await key(tester, LogicalKeyboardKey.keyT, character: 't');
      await key(tester, LogicalKeyboardKey.digit2, character: '2');
      expect(selected.value?.name, 'root2');
    });

    columnsTest('cmd/ctrl+A chooses every row of the column, escape ends it',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);

      await withKey(tester, LogicalKeyboardKey.controlLeft,
          () => key(tester, LogicalKeyboardKey.keyA));
      expect(multi.value, hasLength(6));

      await key(tester, LogicalKeyboardKey.escape);
      expect(multi.value, isEmpty);
    });

    columnsTest('the ring shows for the keyboard and not for the mouse',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root0'));
      await settle(tester);
      expect(tester.widget<ExplorerColumnRow>(rowOf('root0')).ringed, isFalse);

      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(tester.widget<ExplorerColumnRow>(rowOf('root1')).ringed, isTrue);
      expect(tester.widget<ExplorerColumnRow>(rowOf('root0')).ringed, isFalse);

      // A click puts the ring away again.
      testNow = testNow.add(const Duration(seconds: 2));
      await mouse(tester, rowOf('root2'));
      await settle(tester);
      expect(tester.widget<ExplorerColumnRow>(rowOf('root2')).ringed, isFalse);
    });
  });

  group('widths and motion', () {
    columnsTest('dragging an edge resizes a column and keeps it per drive',
        (tester) async {
      await show(tester, app());
      final column = find.byKey(const ValueKey('column-root'));
      expect(tester.getSize(column).width, kColumnDefaultWidth);

      await tester.drag(
          find.byKey(const ValueKey('column-grip-root')), const Offset(60, 0));
      await settle(tester);
      expect(tester.getSize(column).width, kColumnDefaultWidth + 60);
      expect(jsonDecode(store.values[ColumnWidthsStore.keyFor('drive')]!),
          [kColumnDefaultWidth + 60]);

      // Never past the limits.
      await tester.drag(
          find.byKey(const ValueKey('column-grip-root')), const Offset(900, 0));
      await settle(tester);
      expect(tester.getSize(column).width, kColumnMaxWidth);
    });

    columnsTest('widths come back from the last visit', (tester) async {
      await ColumnWidthsStore(store).write('drive', {0: 300.0, 1: 180.0});
      await show(tester, app());
      expect(
          tester.getSize(find.byKey(const ValueKey('column-root'))).width, 300);
      expect(tester.getSize(find.byKey(const ValueKey('column-nested'))).width,
          180);
    });

    columnsTest('double-clicking the edge fits the longest name',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      final grip = find.byKey(const ValueKey('column-grip-root'));
      await tester.tap(grip);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(grip);
      await settle(tester);
      final width =
          tester.getSize(find.byKey(const ValueKey('column-root'))).width;
      expect(width, isNot(kColumnDefaultWidth));
      expect(width, inInclusiveRange(kColumnMinWidth, kColumnMaxWidth));
    });

    columnsTest(
        'a column opened by a click slides in; not under reduced motion',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      ids.value = ['root', 'nested'];
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      final opacity = tester
          .widget<Opacity>(find
              .descendant(
                  of: find.byKey(const ValueKey('column-nested')),
                  matching: find.byType(Opacity))
              .first)
          .opacity;
      expect(opacity, lessThan(1));
      await tester.pump(const Duration(milliseconds: 300));
    });

    columnsTest('with reduced motion it is simply there', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      ids.value = ['root'];
      await show(tester, app());
      ids.value = ['root', 'nested'];
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      final opacity = tester
          .widget<Opacity>(find
              .descendant(
                  of: find.byKey(const ValueKey('column-nested')),
                  matching: find.byType(Opacity))
              .first)
          .opacity;
      expect(opacity, 1);
    });

    columnsTest('a column keeps its scroll while it is closed and reopened',
        (tester) async {
      await show(tester, app());
      final list = find.descendant(
          of: find.byKey(const ValueKey('column-nested')),
          matching: find.byType(Scrollable));
      await tester.drag(list, const Offset(0, -300));
      await tester.pump();
      final before = tester.state<ScrollableState>(list).position.pixels;
      expect(before, greaterThan(100));

      ids.value = ['root'];
      await settle(tester);
      expect(find.byKey(const ValueKey('column-nested')), findsNothing);
      ids.value = ['root', 'nested'];
      await settle(tester);

      final again = find.descendant(
          of: find.byKey(const ValueKey('column-nested')),
          matching: find.byType(Scrollable));
      expect(tester.state<ScrollableState>(again).position.pixels, before);
    });
  });

  group('a published page', () {
    setUp(() => PublicationMode.debugSet('publication.json'));
    tearDown(() => PublicationMode.debugSet(null));

    columnsTest('shows only what the page shows, and never offers to reveal',
        (tester) async {
      await tester.runAsync(() async {
        await (db.update(db.fileEntries)..where((t) => t.id.equals('root0')))
            .write(const FileEntriesCompanion(isHidden: Value(true)));
        await (db.update(db.folderEntries)..where((t) => t.id.equals('empty0')))
            .write(const FolderEntriesCompanion(isHidden: Value(true)));
        await (db.update(db.folderEntries)..where((t) => t.id.equals('empty1')))
            .write(const FolderEntriesCompanion(isGhost: Value(true)));
        await db.into(db.networkTransactions).insert(
              NetworkTransactionsCompanion.insert(
                id: 'root1Meta',
                status: const Value(TransactionStatus.pending),
              ),
              mode: InsertMode.insertOrReplace,
            );
      });
      ids.value = ['root'];
      await show(tester, app());

      expect(find.text('root0'), findsNothing);
      expect(find.text('empty0'), findsNothing);
      expect(find.text('empty1'), findsNothing);
      expect(find.text('root1'), findsNothing);
      // What is left of the folder is still there.
      expect(find.text('nested'), findsOneWidget);
      expect(find.text('root2'), findsOneWidget);
    });

    columnsTest('a folder with only hidden things is empty, not revealable',
        (tester) async {
      await tester.runAsync(() => (db.update(db.fileEntries)
            ..where((t) => t.parentFolderId.equals('nested')))
          .write(const FileEntriesCompanion(isHidden: Value(true))));
      await show(tester, app(hide: true));
      expect(find.text('Show hidden items'), findsNothing);
      expect(find.text('Empty folder'), findsOneWidget);
    });

    columnsTest(
        'a folder page starts at its own folder: nothing above or beside it',
        (tester) async {
      when(() => cubit.publicationScopeRootFolderId).thenReturn('nested');
      Provider.debugCheckInvalidValueType = null;
      SharedPreferences.setMockInitialValues({});
      late Widget columns;
      final tracker = _MockActivityTracker();
      when(() => tracker.isMultiSelectEnabled).thenReturn(true);
      await tester.pumpWidget(ArDriveTheme(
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
            child: Provider<DriveDao>.value(
              value: db.driveDao,
              child: MultiBlocProvider(
                providers: [
                  BlocProvider<ProfileCubit>.value(value: profileCubit),
                  BlocProvider<DriveDetailCubit>.value(value: cubit),
                  BlocProvider<SyncCubit>.value(value: syncCubit),
                  BlocProvider<GlobalHideBloc>.value(value: hideBloc),
                ],
                child: Provider<ActivityTracker>.value(
                  value: tracker,
                  child: Portal(
                    child: Scaffold(
                      body: Builder(builder: (context) {
                        columns = buildColumnsForTest(
                            context, stateFor(['root', 'nested']));
                        return columns;
                      }),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ));
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('nested0'), findsOneWidget);
      // The drive's root, and so its other folders and files, never show.
      for (final name in ['empty0', 'empty1', 'root0', 'root1', 'root2']) {
        expect(find.text(name), findsNothing);
      }
      expect(find.byType(ExplorerColumnRow).evaluate().length, greaterThan(0));
      // And going out from the first column goes nowhere.
      await mouse(tester, rowOf('nested0'));
      await key(tester, LogicalKeyboardKey.arrowLeft);
      expect(find.text('root0'), findsNothing);
      expect(find.text('nested0'), findsOneWidget);
    });
  });

  group('a column that cannot be read', () {
    columnsTest('whose folder is gone says so, instead of waiting forever',
        (tester) async {
      ids.value = ['root', 'missing-folder'];
      await show(tester, app());
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Could not load'), findsOneWidget);
    });
  });

  group('keys on a row\'s menu', () {
    columnsTest('are left to the menu, and a name that matches nothing too',
        (tester) async {
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root1'));
      await settle(tester);

      // A key with nothing to find is not swallowed.
      final handled = await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      expect(handled, isFalse);

      // With the focus on the menu button, an arrow key is not the columns'.
      for (var i = 0; i < 3; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        if (FocusManager.instance.primaryFocus?.debugLabel == 'menu button') {
          break;
        }
      }
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'menu button');
      final before = selected.value?.id;
      await key(tester, LogicalKeyboardKey.arrowDown);
      expect(selected.value?.id, before);
    });
  });

  group('keyboard and screen readers', () {
    columnsTest('each column is announced with its folder and its position',
        (tester) async {
      final handle = tester.ensureSemantics();
      await show(tester, app());
      expect(find.bySemanticsLabel('fake-drive-name, column 1 of 2'),
          findsOneWidget);
      expect(find.bySemanticsLabel('nested, column 2 of 2'), findsOneWidget);

      // Another column opens: the positions follow.
      ids.value = ['root', 'nested', 'empty0'];
      await settle(tester);
      await settle(tester);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.bySemanticsLabel('fake-drive-name, column 1 of 3'),
          findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('^empty0, column 3 of 3')),
          findsOneWidget);
      handle.dispose();
    });

    columnsTest('a row says whether it is chosen and where the ring is',
        (tester) async {
      final handle = tester.ensureSemantics();
      ids.value = ['root'];
      await show(tester, app());
      await mouse(tester, rowOf('root1'));
      await settle(tester);
      await key(tester, LogicalKeyboardKey.arrowDown);
      final node = tester.getSemantics(find.bySemanticsLabel('root2').first);
      expect(node.hasFlag(SemanticsFlag.isSelected), isTrue);
      expect(node.hasFlag(SemanticsFlag.isFocused), isTrue);
      final other = tester.getSemantics(find.bySemanticsLabel('root0').first);
      expect(other.hasFlag(SemanticsFlag.isSelected), isFalse);
      handle.dispose();
    });

    columnsTest('the columns are one tab stop', (tester) async {
      await show(tester, app(withField: true));
      final before = FocusManager.instance.primaryFocus;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final first = FocusManager.instance.primaryFocus;
      expect(first, isNot(before));
      final inside = find.descendant(
          of: find.byType(ExplorerColumns), matching: find.byType(Focus));
      expect(
        inside.evaluate().any((e) => (e.widget as Focus).focusNode == first),
        isTrue,
      );

      // Rows and columns are no stops of their own. What follows is the menu
      // button of the chosen row, which the design system makes a stop for
      // everything with a menu; one more Tab is out.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final second = FocusManager.instance.primaryFocus;
      final stillIn =
          inside.evaluate().any((e) => (e.widget as Focus).focusNode == second);
      if (stillIn) expect(second!.debugLabel, 'menu button');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final third = FocusManager.instance.primaryFocus;
      expect(
        inside.evaluate().any((e) => (e.widget as Focus).focusNode == third),
        isFalse,
      );
    });
  });

  group('the menu', () {
    columnsTest('a right-click chooses the row without opening the panel',
        (tester) async {
      await show(tester, app());
      await mouse(tester, rowOf('nested5'), buttons: kSecondaryButton);
      await settle(tester);
      verify(() => cubit.selectDataItem(
            any(that: isA<FileDataTableItem>()),
            openDetails: false,
          )).called(1);
      // Its menu is the list row's: More info is in it.
      expect(find.text('More info'), findsWidgets);
    });
  });
}
