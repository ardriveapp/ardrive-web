import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A greyed row (no onClick) ignores a tap: the menu stays open, so the
/// row's tooltip can say why it is unavailable, on touch as on hover.
void main() {
  testWidgets('a tap on a row with nothing to do keeps the menu open',
      (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final tapped = <String>[];

    await tester.pumpWidget(
      ArDriveApp(
        builder: (context) => MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: ArDriveDropdown(
                height: 48,
                items: [
                  ArDriveDropdownItem(
                    onClick: () => tapped.add('Share'),
                    content: const SizedBox(height: 48, child: Text('Share')),
                  ),
                  const ArDriveDropdownItem(
                    content: SizedBox(height: 48, child: Text('Download')),
                  ),
                ],
                child:
                    const SizedBox(width: 24, height: 24, child: Text('menu')),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('menu'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(find.text('Share'), findsOneWidget, reason: 'still open');

    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();
    expect(tapped, ['Share']);
    expect(find.text('Share'), findsNothing, reason: 'a real pick closes it');
  });
}
