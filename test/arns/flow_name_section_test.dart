import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/arns_wallet/arns_wallet_cubit.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/arns/presentation/widgets/arns_widgets.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ario_sdk/ario_sdk.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockWalletCubit extends MockCubit<ArNSWalletState>
    implements ArNSWalletCubit {}

class _MockNameCubit extends MockCubit<ArNSNameDialogState>
    implements ArNSFlowNameCubit {}

/// The name step inside a flow such as an upload: one row like the options
/// under it, not a boxed card.
void main() {
  Future<_MockNameCubit> pump(
    WidgetTester tester,
    ArNSDialogStage stage, {
    bool checkingNames = false,
    bool namesCheckFailed = false,
    List<ArNSNameRecord> following = const [],
    List<ArNSManagedName> managed = const [],
    bool leaveOnOld = false,
    ArNSRecordChoice? choice,
  }) async {
    final names = _MockNameCubit();
    whenListen(
      names,
      const Stream<ArNSNameDialogState>.empty(),
      initialState: ArNSNameDialogState(
        mode: ArNSNameDialogMode.nameItem,
        stage: stage,
        checkingNames: checkingNames,
        namesCheckFailed: namesCheckFailed,
        following: following,
        names: managed,
        leaveOnOld: leaveOnOld,
        choice: choice,
      ),
    );
    when(() => names.recheckNames()).thenAnswer((_) async {});
    when(() => names.ready).thenReturn(true);
    when(() => names.hasWork).thenReturn(false);
    when(() => names.repointing).thenReturn(null);
    final wallet = _MockWalletCubit();
    whenListen(wallet, const Stream<ArNSWalletState>.empty(),
        initialState: const ArNSWalletState());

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
          home: Scaffold(
            body: BlocProvider<ArNSWalletCubit>.value(
              value: wallet,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [ArNSFlowNameSection(cubit: names)],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return names;
  }

  testWidgets('is one row, the same as the options row, in no box',
      (tester) async {
    await pump(tester, ArNSDialogStage.choose);

    expect(find.text('Give it a name like yours.ar.io'), findsOneWidget);
    expect(find.text('Optional'), findsOneWidget);
    expect(find.byType(ArDriveDisclosure), findsOneWidget);
    expect(tester.getSize(find.byType(ArNSFlowNameSection)).height,
        ArDriveDisclosure.rowHeight);
    final boxes = find.descendant(
      of: find.byType(ArNSFlowNameSection),
      matching: find.byWidgetPredicate((w) =>
          w is Container &&
          w.decoration is BoxDecoration &&
          (w.decoration as BoxDecoration).border != null),
    );
    expect(boxes, findsNothing);
  });

  testWidgets('with no names, offers Get a name on the row itself',
      (tester) async {
    await pump(tester, ArNSDialogStage.noNames);

    final row = tester.getRect(find.byType(ArDriveDisclosure));
    final link = find.byType(ArDriveLink);
    expect(link, findsOneWidget);
    expect(tester.widget<ArDriveLink>(link).text, 'Get a name');
    // On the row, at its end, rather than behind a chevron.
    expect(row.contains(tester.getCenter(link)), isTrue);
    expect(tester.getCenter(link).dx, greaterThan(row.center.dx));
    expect(find.byIcon(Icons.expand_more), findsNothing);
    expect(find.text('No names yet'), findsNothing);
  });

  // A republish reads the names again before it moves any: the step says so
  // while it waits.
  testWidgets('says it is reading the names while an update checks them',
      (tester) async {
    await pump(tester, ArNSDialogStage.choose, checkingNames: true);

    expect(find.text('Reading your names'), findsOneWidget);
    expect(find.byType(ArDriveNotice), findsNothing);
  });

  testWidgets('a failed check says no names move, and Try again reads again',
      (tester) async {
    final names =
        await pump(tester, ArNSDialogStage.choose, namesCheckFailed: true);

    expect(
      find.text("Your names couldn't be read, so none will move."),
      findsOneWidget,
    );
    await tester.tap(find.text('Try again'));
    verify(() => names.recheckNames()).called(1);
  });

  testWidgets('a failed check with names read before says only what is unknown',
      (tester) async {
    await pump(
      tester,
      ArNSDialogStage.choose,
      namesCheckFailed: true,
      following: const [
        ArNSNameRecord(
          name: 'acme',
          undername: 'arkive',
          transactionId: 'tx',
          ttlSeconds: 300,
        ),
      ],
    );

    expect(find.textContaining('a name not listed here stays'), findsOneWidget);
    expect(find.textContaining('none will move'), findsNothing);
  });

  const arkive = ArNSNameRecord(
    name: 'acme',
    undername: 'arkive',
    transactionId: 'tx',
    ttlSeconds: 300,
  );

  // A republish of a page with a name: one row about that name, not a loose
  // line and a "Give it a name" row as if it had none.
  testWidgets('an item with a name: one row saying what happens to it',
      (tester) async {
    final names =
        await pump(tester, ArNSDialogStage.choose, following: const [arkive]);
    when(() => names.setLeaveOnOld(any())).thenReturn(null);

    expect(find.text('Name'), findsOneWidget);
    expect(find.text('Give it a name like yours.ar.io'), findsNothing);
    expect(find.textContaining('arkive_acme.ar.io'), findsOneWidget);
    expect(find.textContaining('moves here'), findsOneWidget);
    expect(tester.getSize(find.byType(ArNSFlowNameSection)).height,
        ArDriveDisclosure.rowHeight);

    await tester.tap(find.text('Name'));
    await tester.pumpAndSettle();
    expect(find.text('Leave the name on the old version'), findsOneWidget);
    expect(find.text('Add another name'), findsOneWidget);
  });

  // One name can move and one is in its grace period: the row says which
  // is which, not "move here" for both.
  testWidgets('names that move and names that stay are said apart',
      (tester) async {
    const blog = ArNSNameRecord(
      name: 'lapsed',
      undername: 'blog',
      transactionId: 'tx',
      ttlSeconds: 300,
    );
    await pump(
      tester,
      ArNSDialogStage.choose,
      following: const [arkive, blog],
      managed: [
        ArNSManagedName(
          name: 'lapsed',
          processId: 'ant-lapsed',
          role: ArNSRole.owner,
          type: ArNSNameType.lease,
          endTimestamp: DateTime.now().subtract(const Duration(days: 1)),
          undernameLimit: 10,
          records: const [blog],
        ),
      ],
    );

    expect(
      _inOrder(tester, [
        'arkive_acme.ar.io',
        'moves here',
        'blog_lapsed.ar.io',
        'stays on the old version',
      ]),
      isTrue,
    );
    expect(find.text('move here'), findsNothing);
  });

  // Another name picked as well is said as added, not run on from "stays".
  testWidgets('another name picked is said as added', (tester) async {
    await pump(
      tester,
      ArNSDialogStage.choose,
      following: const [arkive],
      leaveOnOld: true,
      choice: const ArNSRecordChoice(name: 'acme', undername: 'docs'),
    );
    expect(
      _inOrder(tester, [
        'arkive_acme.ar.io',
        'stays on the old version',
        'docs_acme.ar.io added',
      ]),
      isTrue,
    );
  });

  // The name it already has is said in the row, not offered again as
  // another name to add.
  testWidgets('opened: the name first, and not offered again', (tester) async {
    await pump(
      tester,
      ArNSDialogStage.choose,
      following: const [arkive],
      managed: const [
        ArNSManagedName(
          name: 'acme',
          processId: 'ant-acme',
          role: ArNSRole.owner,
          type: ArNSNameType.permabuy,
          endTimestamp: null,
          undernameLimit: 10,
          records: [
            ArNSNameRecord(
              name: 'acme',
              undername: '@',
              transactionId: 'else',
              ttlSeconds: 300,
            ),
            arkive,
          ],
        ),
      ],
    );
    await tester.tap(find.text('Name'));
    await tester.pumpAndSettle();

    final listed = find.text('arkive_acme.ar.io');
    expect(listed, findsNWidgets(2), reason: 'named first, and in the list');
    expect(
      tester.getTopLeft(listed.first).dy <
          tester.getTopLeft(find.text('Leave the name on the old version')).dy,
      isTrue,
    );
    expect(find.text('Moves here'), findsOneWidget);
    final row = tester.widget<ArNSChoiceRow>(find.ancestor(
        of: find.text('Moves here'), matching: find.byType(ArNSChoiceRow)));
    expect(row.enabled, isFalse);
    final other = tester.widget<ArNSChoiceRow>(find.ancestor(
        of: find.text('acme.ar.io'), matching: find.byType(ArNSChoiceRow)));
    expect(other.enabled, isTrue);
  });
}

/// Whether each text shows once, left to right in this order.
bool _inOrder(WidgetTester tester, List<String> texts) {
  final xs = [for (final t in texts) tester.getTopLeft(find.text(t)).dx];
  for (var i = 1; i < xs.length; i++) {
    if (xs[i] <= xs[i - 1]) return false;
  }
  return true;
}
