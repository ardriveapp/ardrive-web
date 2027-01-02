import 'dart:async';

import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pumpResult(
    WidgetTester tester,
    ArNSFlowOutcome outcome, {
    Future<ArNSFlowOutcome> Function(ArNSFlowOutcome)? retry,
    ValueChanged<ArNSFlowOutcome>? onChanged,
  }) =>
      tester.pumpWidget(
        ArDriveApp(
          builder: (context) => MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 300,
                  child: ArNSFlowNameResult(
                    outcome: outcome,
                    retry: retry,
                    onChanged: onChanged,
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  // After uploading a file with a name on devnet, "Name saved" stood 600 px
  // tall and empty: the name took the whole row and the caption beside it
  // was laid out a letter wide.
  testWidgets('a real-length name wraps and the caption reads in one line',
      (tester) async {
    await pumpResult(
      tester,
      const ArNSFlowOutcome(live: ['upload-one_ardrive-e2e-791j1aooiy6l5i']),
    );

    expect(tester.takeException(), isNull);
    final caption = find.text('Live within about 5 min.');
    expect(caption, findsOneWidget);
    expect(tester.getSize(caption).width, greaterThan(150));
    expect(
        tester.getSize(find.byType(ArNSFlowNameResult)).height, lessThan(120));
  });

  // It said "about 5 minutes" whatever cache time the names were given.
  testWidgets('says the cache time the names were given', (tester) async {
    await pumpResult(
      tester,
      const ArNSFlowOutcome(live: ['blog_acme'], liveWithinSeconds: 3600),
    );

    expect(find.text('Live within about 1 hour.'), findsOneWidget);
  });

  testWidgets('a name that failed can be tried again from the done step',
      (tester) async {
    final again = Completer<ArNSFlowOutcome>();
    ArNSFlowOutcome? reported;
    await pumpResult(
      tester,
      const ArNSFlowOutcome(live: ['blog_acme'], failed: ['arkive_acme']),
      retry: (_) => again.future,
      onChanged: (o) => reported = o,
    );

    expect(
      find.text(
          "Couldn't change arkive_acme.ar.io. Try again, or do it later in "
          'Names.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Try again'));
    await tester.pump();
    expect(find.text('Try again'), findsNothing, reason: 'it is running');

    again.complete(const ArNSFlowOutcome(live: ['blog_acme', 'arkive_acme']));
    await tester.pump();
    await tester.pump();

    expect(find.byType(ArDriveNotice), findsNothing);
    expect(
      tester
          .widgetList<ArDriveLink>(find.byType(ArDriveLink))
          .map((l) => l.text),
      ['blog_acme.ar.io', 'arkive_acme.ar.io'],
    );
    expect(reported?.failed, isEmpty);
  });

  testWidgets('a change nobody answered for offers no Try again',
      (tester) async {
    await pumpResult(
      tester,
      const ArNSFlowOutcome(unsure: ['arkive_acme']),
      retry: (o) async => o,
    );
    expect(find.text('arkive_acme.ar.io'), findsOneWidget);
    expect(
      find.text("We didn't hear back about this change. Check your names "
          'before trying again.'),
      findsOneWidget,
    );
    expect(find.text('Try again'), findsNothing);
  });

  testWidgets('without a retry the failure still says where to change it',
      (tester) async {
    await pumpResult(
      tester,
      const ArNSFlowOutcome(failed: ['arkive_acme']),
    );
    expect(find.text('Try again'), findsNothing);
    expect(find.textContaining('do it later in Names'), findsOneWidget);
  });
}
