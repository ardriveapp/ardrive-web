import 'dart:async';

import 'package:ardrive/components/signing_out_cover.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final navigatorKey = GlobalKey<NavigatorState>();

  /// As production: one page, with a constant key, whatever it shows.
  Widget app(Widget page, {bool scaffold = true}) => ArDriveApp(
        builder: (context) => MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SigningOutCoverHost(
            navigatorKey: navigatorKey,
            child: Navigator(
              key: navigatorKey,
              pages: [
                MaterialPage<void>(
                  key: const ValueKey('AppShell'),
                  child:
                      scaffold ? Scaffold(body: page) : Material(child: page),
                ),
              ],
              onPopPage: (route, result) => route.didPop(result),
            ),
          ),
        ),
      );

  /// Not pumpAndSettle: it would run the fake clock past the timeout.
  Future<void> frames(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  tearDown(() {
    SigningOutCoverHost.timeout = const Duration(seconds: 20);
  });

  testWidgets('covers the screen for the whole sign-out and goes with it',
      (tester) async {
    await tester.pumpWidget(app(const Text('drives')));
    final signOut = Completer<void>();

    final done = SignOutProgress.track(() => signOut.future);
    await frames(tester);

    expect(find.byType(SigningOutCover), findsOneWidget);
    expect(find.text('drives'), findsNothing, reason: 'opaque');

    // The shell is replaced underneath; the one page keeps its key, so only
    // the sign-out ending takes the cover away.
    await tester.pumpWidget(app(const Text('sign in')));
    await frames(tester);
    expect(find.byType(SigningOutCover), findsOneWidget);
    expect(find.text('sign in'), findsNothing);

    signOut.complete();
    await done;
    await frames(tester);

    expect(find.byType(SigningOutCover), findsNothing);
    expect(find.text('sign in'), findsOneWidget);
  });

  testWidgets('Back cannot pop it during the wipe', (tester) async {
    await tester.pumpWidget(app(const Text('drives')));
    final signOut = Completer<void>();
    final done = SignOutProgress.track(() => signOut.future);
    await frames(tester);

    await navigatorKey.currentState!.maybePop();
    await frames(tester);

    expect(find.byType(SigningOutCover), findsOneWidget);

    signOut.complete();
    await done;
    await frames(tester);
    expect(find.byType(SigningOutCover), findsNothing);
  });

  testWidgets('a failed sign-out removes the cover and says so',
      (tester) async {
    await tester.pumpWidget(app(const Text('drives')));

    final failing = SignOutProgress.track<void>(
      () async => throw StateError('could not clear'),
    );
    await expectLater(failing, throwsStateError);
    await frames(tester);

    expect(find.byType(SigningOutCover), findsNothing);
    expect(find.text("Couldn't sign out. Try again."), findsOneWidget);
  });

  testWidgets('a sign-out that hangs is uncovered after the timeout',
      (tester) async {
    SigningOutCoverHost.timeout = const Duration(seconds: 2);
    await tester.pumpWidget(app(const Text('drives')));
    final signOut = Completer<void>();
    final done = SignOutProgress.track(() => signOut.future);
    await frames(tester);
    expect(find.byType(SigningOutCover), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await frames(tester);

    expect(find.byType(SigningOutCover), findsNothing);
    expect(find.text("Couldn't sign out. Try again."), findsOneWidget);

    signOut.complete();
    await done;
    await frames(tester);
  });

  testWidgets('a retry after the timeout is covered again', (tester) async {
    SigningOutCoverHost.timeout = const Duration(seconds: 2);
    await tester.pumpWidget(app(const Text('drives')));
    final first = Completer<void>();
    final a = SignOutProgress.track(() => first.future);
    await frames(tester);
    await tester.pump(const Duration(seconds: 3));
    await frames(tester);
    expect(find.byType(SigningOutCover), findsNothing,
        reason: 'precondition: the first sign-out gave up its cover');

    // Still running, so active stays true; the retry must still cover.
    final second = Completer<void>();
    final b = SignOutProgress.track(() => second.future);
    await frames(tester);
    expect(find.byType(SigningOutCover), findsOneWidget);

    first.complete();
    second.complete();
    await a;
    await b;
    await frames(tester);
    expect(find.byType(SigningOutCover), findsNothing);
  });

  testWidgets('two sign-outs at once remove the cover once, when both end',
      (tester) async {
    await tester.pumpWidget(app(const Text('drives')));
    final first = Completer<void>();
    final second = Completer<void>();
    final a = SignOutProgress.track(() => first.future);
    final b = SignOutProgress.track(() => second.future);
    await frames(tester);
    expect(find.byType(SigningOutCover), findsOneWidget);

    first.complete();
    await a;
    await frames(tester);
    expect(find.byType(SigningOutCover), findsOneWidget);

    second.complete();
    await b;
    await frames(tester);
    expect(find.byType(SigningOutCover), findsNothing);
    expect(tester.takeException(), isNull);
  });

  /// The desktop sign-in layout is a plain Material, with no Scaffold for a
  /// snack bar to show on.
  testWidgets('a failed sign-out says so where there is no Scaffold',
      (tester) async {
    await tester.pumpWidget(app(const Text('sign in'), scaffold: false));

    final failing = SignOutProgress.track<void>(
      () async => throw StateError('could not clear'),
    );
    await expectLater(failing, throwsStateError);
    await frames(tester);

    expect(tester.takeException(), isNull);
    expect(find.text("Couldn't sign out. Try again."), findsOneWidget);

    await tester.pump(const Duration(seconds: 5));
    expect(find.text("Couldn't sign out. Try again."), findsNothing);
  });
}
