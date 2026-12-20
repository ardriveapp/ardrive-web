import 'package:ardrive/components/details_panel.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pump(WidgetTester tester, DetailsPanelItem item) =>
      tester.pumpWidget(ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          home: Scaffold(
            body: Center(child: SizedBox(width: 300, child: item)),
          ),
        ),
      ));

  testWidgets('a short label leaves its value the rest of the row',
      (tester) async {
    await pump(
      tester,
      const DetailsPanelItem(
        itemTitle: 'Name',
        leading: SizedBox(key: ValueKey('value'), height: 10),
      ),
    );

    final value = tester.getSize(find
        .ancestor(
            of: find.byKey(const ValueKey('value')),
            matching: find.byType(Align))
        .first);
    // A fixed three fifths was 180.
    expect(value.width, greaterThan(220));
  });

  testWidgets('a long label takes at most two fifths of the row',
      (tester) async {
    await pump(
      tester,
      const DetailsPanelItem(
        itemTitle: 'A label much longer than any panel has room for',
        leading: SizedBox(key: ValueKey('value'), height: 10),
      ),
    );

    final label = tester
        .getSize(find.text('A label much longer than any panel has room for'));
    expect(label.width, lessThanOrEqualTo(120));
  });
}
