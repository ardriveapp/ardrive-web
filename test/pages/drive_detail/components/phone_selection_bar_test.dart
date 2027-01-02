import 'dart:io';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/pages/drive_detail/components/phone_selection_bar.dart';
import 'package:ardrive/pages/drive_detail/components/selection_actions.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:drift/drift.dart' show OrderingMode;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_portal/flutter_portal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../../../test_utils/utils.dart';

/// The phone explorer's count bar: it shows while items are chosen and takes
/// the + New button's place, its actions follow who owns the drive, and Back
/// ends the selection before it leaves the folder.
void main() {
  late MockDriveDetailCubit cubit;

  final drive = Drive(
    id: 'drive',
    rootFolderId: 'root',
    name: 'Photos',
    ownerAddress: 'owner',
    dateCreated: DateTime(2026, 1, 1),
    lastUpdated: DateTime(2026, 1, 1),
    privacy: 'public',
    isHidden: false,
  );

  FolderEntry folder(String id, {String? parent}) => FolderEntry(
        id: id,
        driveId: 'drive',
        name: id == 'root' ? 'Root' : 'Trips',
        parentFolderId: parent,
        path: '',
        dateCreated: DateTime(2026, 1, 1),
        lastUpdated: DateTime(2026, 1, 1),
        isGhost: false,
        isHidden: false,
      );

  DriveDetailLoadSuccess stateWith({
    bool multiselect = true,
    ExplorerViewMode mode = ExplorerViewMode.gallery,
    FolderEntry? shown,
  }) =>
      DriveDetailLoadSuccess(
        currentDrive: drive,
        hasWritePermissions: true,
        folderInView: FolderWithContents(
          folder: shown ?? folder('root'),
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
        currentFolderContents: const [],
        columnVisibility: const {},
        pathSegments: const [],
        viewMode: mode,
      );

  FileDataTableItem file(String id) => FileDataTableItem(
        driveId: 'drive',
        lastUpdated: DateTime(2026, 1, 1),
        name: '$id.jpg',
        size: 10,
        dateCreated: DateTime(2026, 1, 1),
        contentType: 'image/jpeg',
        index: 0,
        isOwner: true,
        fileId: id,
        parentFolderId: 'root',
        dataTxId: 'tx$id',
        lastModifiedDate: DateTime(2026, 1, 1),
        metadataTx: null,
        dataTx: null,
        pinnedDataOwnerAddress: null,
      );

  FolderDataTableItem folderItem(String id) => FolderDataTableItem(
        driveId: 'drive',
        folderId: id,
        name: 'Folder $id',
        parentFolderId: 'root',
        dateCreated: DateTime(2026, 1, 1),
        lastUpdated: DateTime(2026, 1, 1),
        contentType: 'folder',
        index: 0,
        isOwner: true,
        isGhostFolder: false,
      );

  setUp(() {
    cubit = MockDriveDetailCubit();
    when(() => cubit.selectItems(any())).thenAnswer((_) async {});
    when(() => cubit.forceDisableMultiselect).thenReturn(false);
    when(() => cubit.isClosed).thenReturn(false);
  });

  Widget host(Widget child, {bool dark = false, double bottomInset = 0}) =>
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
          home: BlocProvider<DriveDetailCubit>.value(
            value: cubit,
            child: Portal(
              child: MediaQuery(
                data: MediaQueryData(
                  size: const Size(390, 800),
                  padding: EdgeInsets.only(bottom: bottomInset),
                ),
                child: Scaffold(
                    body: const SizedBox(), bottomNavigationBar: child),
              ),
            ),
          ),
        ),
      );

  Future<void> pumpBar(
    WidgetTester tester,
    DriveDetailLoadSuccess state, {
    List<ArDriveDataTableItem>? selected,
    bool owner = true,
    bool dark = false,
    double bottomInset = 0,
  }) async {
    await tester.binding.setSurfaceSize(const Size(390, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    when(() => cubit.selectedItems).thenReturn(selected ?? [file('a')]);
    await tester.pumpWidget(host(
      PhoneExplorerBottomBar(
        state: state,
        isOwner: owner,
        newButton: const SizedBox(key: ValueKey('new-button'), height: 87),
      ),
      dark: dark,
      bottomInset: bottomInset,
    ));
    await tester.pumpAndSettle();
  }

  final bar = find.byKey(const ValueKey('phone-selection-bar'));
  final newButton = find.byKey(const ValueKey('new-button'));
  final download = find.byKey(const ValueKey('phone-selection-download'));
  final move = find.byKey(const ValueKey('phone-selection-move'));
  final more = find.byKey(const ValueKey('phone-selection-more'));

  group('showing', () {
    testWidgets('the bar shows with one item chosen, and + New does not',
        (tester) async {
      await pumpBar(tester, stateWith());

      expect(bar, findsOneWidget);
      expect(newButton, findsNothing);
      expect(find.text('1 selected'), findsOneWidget);
    });

    testWidgets('it counts every item chosen', (tester) async {
      await pumpBar(tester, stateWith(),
          selected: [file('a'), file('b'), folderItem('f')]);

      expect(find.text('3 selected'), findsOneWidget);
    });

    testWidgets('with nothing chosen it is + New that shows', (tester) async {
      await pumpBar(tester, stateWith(multiselect: false), selected: []);

      expect(bar, findsNothing);
      expect(newButton, findsOneWidget);
    });

    testWidgets('Download follows the desktop\'s rule: not selecting, no bar',
        (tester) async {
      // Items held but multi-select off, as after a move.
      await pumpBar(tester, stateWith(multiselect: false));

      expect(bar, findsNothing);
      expect(newButton, findsOneWidget);
    });

    testWidgets('the list, which does not select, never shows it',
        (tester) async {
      await pumpBar(tester, stateWith(mode: ExplorerViewMode.list));

      expect(bar, findsNothing);
      expect(newButton, findsOneWidget);
    });
  });

  group('clearing', () {
    testWidgets('the x clears the selection', (tester) async {
      await pumpBar(tester, stateWith());

      await tester.tap(find.byKey(const ValueKey('phone-selection-clear')));

      verify(() => cubit.selectItems(const [])).called(1);
    });

    testWidgets('a press beside the x glyph, inside its square, clears too',
        (tester) async {
      await pumpBar(tester, stateWith());
      final box =
          tester.getRect(find.byKey(const ValueKey('phone-selection-clear')));

      await tester.tapAt(box.topLeft + const Offset(3, 3));

      verify(() => cubit.selectItems(const [])).called(1);
    });
  });

  group('who sees what', () {
    testWidgets('an owner has Download, Move and the menu with Add license',
        (tester) async {
      await pumpBar(tester, stateWith());

      expect(download, findsOneWidget);
      expect(move, findsOneWidget);
      expect(more, findsOneWidget);

      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text('Add license'), findsOneWidget);
    });

    testWidgets('a visitor has Download alone: no Move, no empty menu',
        (tester) async {
      await pumpBar(tester, stateWith(), owner: false);

      expect(download, findsOneWidget);
      expect(move, findsNothing);
      expect(more, findsNothing);
      expect(find.text('Add license'), findsNothing);
    });
  });

  group('the bar itself', () {
    testWidgets('every target is at least 44 px, in both themes',
        (tester) async {
      for (final dark in [false, true]) {
        await pumpBar(tester, stateWith(), dark: dark);
        for (final key in [
          'phone-selection-clear',
          'phone-selection-download',
          'phone-selection-move',
          'phone-selection-more',
        ]) {
          final size = tester.getSize(find.byKey(ValueKey(key)));
          expect(size.width, greaterThanOrEqualTo(44), reason: key);
          expect(size.height, greaterThanOrEqualTo(44), reason: key);
        }
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('it sits above the bottom safe area, not under it',
        (tester) async {
      await pumpBar(tester, stateWith(), bottomInset: 34);

      final rect = tester.getRect(bar);
      expect(rect.height, phoneSelectionBarHeight + 34);
      // The controls end where the inset starts.
      expect(tester.getRect(download).bottom, lessThanOrEqualTo(800 - 34));
    });
  });

  group('moving', () {
    test('a move that was started ends the selection', () async {
      await moveThenClearSelection(cubit, () async {
        when(() => cubit.forceDisableMultiselect).thenReturn(true);
      });

      verify(() => cubit.selectItems(const [])).called(1);
    });

    test('a move that was cancelled keeps it', () async {
      await moveThenClearSelection(cubit, () async {});

      verifyNever(() => cubit.selectItems(any()));
    });
  });

  group('Back', () {
    Future<void> pumpGuard(
      WidgetTester tester, {
      required bool selecting,
      required VoidCallback onClear,
      required List<String> log,
    }) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => PhoneSelectionBackGuard(
                selecting: selecting,
                onClear: onClear,
                child: const Text('folder'),
              ),
            )),
            child: const Text('home'),
          ),
        ),
      ));
      await tester.tap(find.text('home'));
      await tester.pumpAndSettle();
      expect(find.text('folder'), findsOneWidget);
    }

    testWidgets('clears the selection first and stays in the folder',
        (tester) async {
      var cleared = 0;
      await pumpGuard(tester,
          selecting: true, onClear: () => cleared++, log: []);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(cleared, 1);
      expect(find.text('folder'), findsOneWidget);
    });

    testWidgets('registers the browser Back hook only while selecting',
        (tester) async {
      final delegate = AppRouterDelegate();
      addTearDown(delegate.clearState);
      Widget app(bool selecting) =>
          ChangeNotifierProvider<AppRouterDelegate>.value(
            value: delegate,
            child: PhoneSelectionBackGuard(
              selecting: selecting,
              onClear: () {},
              child: const SizedBox(),
            ),
          );

      await tester.pumpWidget(app(false));
      expect(delegate.backInterceptor, isNull);
      await tester.pumpWidget(app(true));
      expect(delegate.backInterceptor, isNotNull);
      await tester.pumpWidget(app(false));
      expect(delegate.backInterceptor, isNull);
      await tester.pumpWidget(app(true));
      await tester.pumpWidget(const SizedBox());
      expect(delegate.backInterceptor, isNull);
    });

    testWidgets('leaves the folder when nothing is chosen', (tester) async {
      var cleared = 0;
      await pumpGuard(tester,
          selecting: false, onClear: () => cleared++, log: []);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(cleared, 0);
      expect(find.text('folder'), findsNothing);
    });
  });

  group('the shared handlers', () {
    test('Download is offered when something is chosen while selecting', () {
      when(() => cubit.selectedItems).thenReturn([file('a')]);
      expect(canDownloadSelection(stateWith(), cubit), isTrue);
      expect(
          canDownloadSelection(stateWith(multiselect: false), cubit), isFalse);

      when(() => cubit.selectedItems).thenReturn([]);
      expect(canDownloadSelection(stateWith(), cubit), isFalse);
    });

    testWidgets('the zip is named for a lone folder, else the folder in view',
        (tester) async {
      late BuildContext context;
      await tester.pumpWidget(Builder(builder: (c) {
        context = c;
        return const SizedBox();
      }));

      String nameIn(FolderEntry shown, List<ArDriveDataTableItem> chosen) {
        when(() => cubit.state).thenReturn(stateWith(shown: shown));
        return selectionZipName(context, cubit, chosen);
      }

      expect(nameIn(folder('root'), [folderItem('f')]), 'Folder f');
      expect(nameIn(folder('root'), [file('a'), file('b')]), 'Photos');
      expect(nameIn(folder('trips', parent: 'root'), [file('a')]), 'Trips');
    });

    test('the desktop bar calls the same handlers the phone bar does', () {
      final desktop = File('lib/pages/drive_detail/drive_detail_page.dart')
          .readAsStringSync();
      expect(desktop, contains('downloadSelection(context)'));
      expect(desktop, contains('moveSelection('));
      expect(desktop, contains('licenseSelection('));
      expect(desktop, contains('canDownloadSelection('));
      // And nothing of their own in front of the dialogs.
      expect(desktop, isNot(contains('promptToMove(')));
      expect(desktop, isNot(contains('promptToLicense(')));

      final phone =
          File('lib/pages/drive_detail/components/phone_selection_bar.dart')
              .readAsStringSync();
      expect(phone, contains('downloadSelection(context)'));
      expect(phone, contains('moveSelection('));
      expect(phone, contains('licenseSelection('));
    });
  });
}
