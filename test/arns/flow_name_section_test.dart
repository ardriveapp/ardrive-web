import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/arns_wallet/arns_wallet_cubit.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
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
      find.text("Your names couldn't be read, so none will move to the new "
          'version.'),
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
}
