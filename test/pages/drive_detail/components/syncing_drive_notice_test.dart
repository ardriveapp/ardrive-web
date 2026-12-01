import 'dart:async';

import 'package:ardrive/pages/drive_detail/components/syncing_drive_notice.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../test_utils/mocks.dart';

void main() {
  late MockSyncBloc syncCubit;
  late StreamController<SyncState> stateController;

  setUp(() {
    syncCubit = MockSyncBloc();
    stateController = StreamController<SyncState>.broadcast();
    whenListen(syncCubit, stateController.stream, initialState: SyncIdle());
  });

  tearDown(() async => stateController.close());

  Widget wrap({ArDriveThemeData? theme, Widget? content}) => ArDriveTheme(
        themeData: theme ?? lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: Scaffold(
            body: BlocProvider<SyncCubit>.value(
              value: syncCubit,
              child: SyncingDriveNotice(
                driveId: 'drive-on-screen',
                child: content ?? const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );

  const line =
      'Still reading this drive, so more items may appear. Selecting several is paused until it finishes.';

  testWidgets('a running sync says why several items cannot be selected',
      (tester) async {
    // The lock is old; the silence is what a background sync made reachable.
    // With the app usable for the whole login sync, ctrl/cmd-click and ctrl-A
    // were hard no-ops with nothing disabled and no explanation, which reads
    // as the app being broken rather than busy.
    await tester.pumpWidget(wrap());
    await tester.pumpAndSettle();

    expect(find.text(line), findsNothing,
        reason: 'precondition: nothing is said when nothing is locked');

    stateController.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    expect(find.text(line), findsOneWidget);
  });

  testWidgets('it says nothing once the sync is over', (tester) async {
    await tester.pumpWidget(wrap());
    stateController.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();
    expect(find.text(line), findsOneWidget);

    stateController.add(SyncComplete(
      entitiesSynced: 0,
      completedAt: DateTime.now(),
      sequence: 1,
    ));
    await tester.pumpAndSettle();

    expect(find.text(line), findsNothing);
  });

  Future<void> pumpExplorer(
    WidgetTester tester, {
    required GlobalKey table,
    required GlobalKey bar,
    required ValueNotifier<double> panel,
  }) =>
      tester.pumpWidget(ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: Scaffold(
            // The phone's bottom bar: outside the explorer.
            bottomNavigationBar: SizedBox(key: bar, height: 80),
            body: BlocProvider<SyncCubit>.value(
              value: syncCubit,
              child: ValueListenableBuilder<double>(
                valueListenable: panel,
                // The details panel opening narrows the explorer, with no
                // change to the window.
                builder: (context, width, _) => Row(
                  children: [
                    Expanded(
                      child: SyncingDriveNotice(
                        driveId: 'drive-on-screen',
                        child: SizedBox.expand(key: table),
                      ),
                    ),
                    SizedBox(width: width),
                  ],
                ),
              ),
            ),
          ),
        ),
      ));

  testWidgets(
      'it floats inside the explorer, above the bottom bar, and moves '
      'nothing', (tester) async {
    final table = GlobalKey();
    final bar = GlobalKey();
    await pumpExplorer(
      tester,
      table: table,
      bar: bar,
      panel: ValueNotifier(0),
    );
    final before = tester.getRect(find.byKey(table));

    stateController.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    expect(find.text(line), findsOneWidget);
    expect(tester.getRect(find.byKey(table)), before,
        reason: 'the table does not move when the notice appears');
    final notice = tester.getRect(find.byType(ArDriveNotice));
    expect(before.contains(notice.topLeft), isTrue);
    expect(before.contains(notice.bottomRight - const Offset(1, 1)), isTrue,
        reason: 'inside the explorer, not the window');
    expect(
        notice.bottom, lessThanOrEqualTo(tester.getRect(find.byKey(bar)).top),
        reason: 'above the bottom bar, which it must not cover');
    expect(notice.top, greaterThan(before.top));

    stateController.add(SyncComplete(
      entitiesSynced: 0,
      completedAt: DateTime.now(),
      sequence: 1,
    ));
    await tester.pumpAndSettle();

    expect(find.text(line), findsNothing);
    expect(tester.getRect(find.byKey(table)), before);
  });

  testWidgets('it follows the explorer when its width changes', (tester) async {
    final table = GlobalKey();
    final panel = ValueNotifier<double>(0);
    await pumpExplorer(
      tester,
      table: table,
      bar: GlobalKey(),
      panel: panel,
    );
    stateController.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();
    final wide = tester.getRect(find.byType(ArDriveNotice));

    panel.value = 500;
    await tester.pumpAndSettle();

    final narrow = tester.getRect(find.byType(ArDriveNotice));
    final explorer = tester.getRect(find.byKey(table));
    expect(explorer.width, lessThan(400));
    expect(narrow.center.dx, closeTo(explorer.center.dx, 0.5),
        reason: 'centred on the explorer as it is now, not as it was');
    expect(narrow.center.dx, lessThan(wide.center.dx));
    expect(narrow.right, lessThanOrEqualTo(explorer.right));
  });

  test('the notice and the lock read the same condition', () {
    bool locks(SyncState state, {String? syncingDriveId}) =>
        SyncingDriveNotice.locksMultiSelect(
          state,
          syncingDriveId: syncingDriveId,
          driveId: 'drive-on-screen',
        );

    // The data table is locked with this exact predicate. Deriving the two
    // separately is how the notice goes quiet while the lock stays on.
    expect(
      locks(SyncInProgress(trigger: SyncTrigger.background)),
      isTrue,
      reason: 'an all-drives sync writes this drive too',
    );
    expect(
      locks(SyncInProgress(trigger: SyncTrigger.userInitiated)),
      isTrue,
    );
    expect(locks(SyncIdle()), isFalse);
    expect(
      locks(SyncLoadingDrives()),
      isFalse,
      reason: 'loading the drives list rewrites no rows in the open folder',
    );
  });

  /// The limitation this removes: syncing one drive used to disable selection
  /// in every other one, including drives that sync was never going to write.
  test('only a sync that could write this drive holds its selection', () {
    bool locks(String? syncingDriveId) => SyncingDriveNotice.locksMultiSelect(
          SyncInProgress(trigger: SyncTrigger.userInitiated),
          syncingDriveId: syncingDriveId,
          driveId: 'drive-on-screen',
        );

    expect(
      locks('a-different-drive'),
      isFalse,
      reason: 'nothing is rewriting the rows the reader is selecting',
    );
    expect(locks('drive-on-screen'), isTrue);
    expect(
      locks(null),
      isTrue,
      reason: 'an all-drives sync really is writing every drive',
    );
  });

  testWidgets('it is drawn in the theme it lands in', (tester) async {
    Future<Color> textColourUnder(ArDriveThemeData theme) async {
      await tester.pumpWidget(wrap(theme: theme));
      stateController.add(SyncInProgress(trigger: SyncTrigger.background));
      await tester.pumpAndSettle();

      // The notice draws its sentence in the normal text colour; the info
      // colour is the icon's and the surface's.
      final text = tester.widget<RichText>(find.descendant(
        of: find.byType(ArDriveNotice),
        matching: find.byWidgetPredicate(
            (w) => w is RichText && w.text.toPlainText() == line),
      ));
      await tester.pumpWidget(const SizedBox());

      return text.text.style!.color!;
    }

    final light = await textColourUnder(lightTheme());
    final dark = await textColourUnder(
      ArDriveThemeData(colorTokens: ArDriveColorTokens.darkMode()),
    );

    expect(light, lightTheme().colorTokens.textHigh);
    expect(dark, ArDriveColorTokens.darkMode().textHigh);
    expect(light, isNot(dark));
  });

  /// The fact this notice exists for, kept honest by name.
  ///
  /// A reader can now open a drive while it is being walked - which is the
  /// point - and a list that is four files long during a sync is four *so
  /// far*. Nothing else on the screen says so: the ring in the top bar reports
  /// that a sync is running, not that this list is short because of it.
  testWidgets('says the list is still filling, not only that selection is off',
      (tester) async {
    await tester.pumpWidget(wrap());
    stateController.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    final text = tester.widget<Text>(find.byType(Text)).data!;

    expect(
      text.toLowerCase(),
      contains('more items may appear'),
      reason: 'a reader who cannot tell four from four-so-far will read a '
          'half-walked drive as a drive that lost files',
    );
  });

  /// A run over a chosen few does not write the drives it was not given.
  ///
  /// `syncingDriveId` is null for a subset run exactly as it is for an
  /// all-drives one, so reading it alone told thirteen drives they were being
  /// rewritten while four were. The rows had this fixed; the notice that says
  /// so in words did not.
  test('a subset run leaves the drives it does not cover alone', () {
    bool locks(String driveId, {Set<String>? run}) =>
        SyncingDriveNotice.locksMultiSelect(
          SyncInProgress(trigger: SyncTrigger.userInitiated),
          syncingDriveId: null,
          syncingDriveIds: run,
          driveId: driveId,
        );

    expect(
      locks('in-the-run', run: {'in-the-run', 'also-in-it'}),
      isTrue,
    );
    expect(
      locks('not-in-the-run', run: {'in-the-run', 'also-in-it'}),
      isFalse,
      reason: 'nothing is rewriting this drive, so nothing should tell its '
          'reader that the list is filling or that selection is paused',
    );
    expect(
      locks('any-drive'),
      isTrue,
      reason: 'no scope at all is still an all-drives run',
    );
  });

  testWidgets('a screen reader hears the notice before the list',
      (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
        wrap(content: ListView(children: const [Text('first file')])));
    stateController.add(SyncInProgress(trigger: SyncTrigger.background));
    await tester.pumpAndSettle();

    final labels = <String>[];
    void walk(SemanticsNode node) {
      if (node.label.isNotEmpty) labels.add(node.label);
      for (final child in node
          .debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)) {
        walk(child);
      }
    }

    var root = tester.getSemantics(find.text('first file'));
    while (root.parent != null) {
      root = root.parent!;
    }
    walk(root);
    final notice = labels.indexWhere((l) => l.contains('Still reading'));
    final file = labels.indexWhere((l) => l.contains('first file'));
    expect(notice, isNonNegative);
    expect(file, isNonNegative);
    expect(notice, lessThan(file), reason: labels.join(' | '));
    handle.dispose();
  });
}
