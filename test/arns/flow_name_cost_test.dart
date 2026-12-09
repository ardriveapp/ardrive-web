import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockNameCubit extends MockCubit<ArNSNameDialogState>
    implements ArNSFlowNameCubit {}

/// The name step's price is said in the flow's own cost, as a line under its
/// amount, not as a second "Cost" of its own.
void main() {
  Future<_MockNameCubit> pump(
    WidgetTester tester, {
    required bool hasWork,
    List<String> planned = const ['arkive_acme'],
  }) async {
    final names = _MockNameCubit();
    whenListen(
      names,
      const Stream<ArNSNameDialogState>.empty(),
      initialState: ArNSNameDialogState(
        mode: ArNSNameDialogMode.nameItem,
        cost: ArNSCost(
          credits: BigInt.from(120000000000),
          metadataWrites: 0,
        ),
      ),
    );
    when(() => names.hasWork).thenReturn(hasWork);
    when(() => names.plannedNames).thenReturn(planned);
    await tester.pumpWidget(ArDriveApp(
      builder: (context) => MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ArNSFlowNameCost(cubit: names)),
      ),
    ));
    await tester.pump();
    return names;
  }

  testWidgets('says what the name adds to the cost', (tester) async {
    await pump(tester, hasWork: true);
    expect(find.text('Plus 0.1200 credits for the name'), findsOneWidget);
    expect(find.text('Cost'), findsNothing);
  });

  testWidgets('names in the plural', (tester) async {
    await pump(tester, hasWork: true, planned: ['a_acme', 'b_acme']);
    expect(find.text('Plus 0.1200 credits for the names'), findsOneWidget);
  });

  testWidgets('nothing, and no space, when no name changes', (tester) async {
    await pump(tester, hasWork: false);
    expect(find.textContaining('Plus'), findsNothing);
    expect(tester.getSize(find.byType(ArNSFlowNameCost)).height, 0);
  });
}
