import 'package:ardrive/components/signing_out_cover.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget app(List<Page<void>> pages, GlobalKey<NavigatorState> key) =>
      ArDriveApp(
        builder: (context) => MaterialApp(
          home: Navigator(
            key: key,
            pages: pages,
            onPopPage: (route, result) => route.didPop(result),
          ),
        ),
      );

  MaterialPage<void> page(String text) => MaterialPage<void>(
        key: ValueKey(text),
        child: Scaffold(body: Text(text)),
      );

  testWidgets(
      'covers the signed-in shell and goes with it when the sign-in page '
      'replaces it', (tester) async {
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(app([page('drives')], key));
    expect(find.text('drives'), findsOneWidget);

    final remove = showSigningOutCover(key.currentState!);
    await tester.pump();

    // Opaque: the page below is not built, so nothing of it can draw blank.
    expect(find.byType(SigningOutCover), findsOneWidget);
    expect(find.text('drives', skipOffstage: true), findsNothing);

    // The shell is replaced by the sign-in page: the cover goes with the
    // page it was pushed over, in the same frame, so nothing is blank.
    await tester.pumpWidget(app([page('sign in')], key));
    await tester.pumpAndSettle();
    expect(find.text('sign in'), findsOneWidget);
    expect(find.byType(SigningOutCover), findsNothing);

    // Taking it away after that is harmless.
    remove();
    await tester.pump();
    expect(find.text('sign in'), findsOneWidget);
  });
}
