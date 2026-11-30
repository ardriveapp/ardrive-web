import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Every menu surface wears the stroke token as its edge, in both themes. In
/// dark the menu's fill sits one step off the page and blended into it.
void main() {
  final themes = {
    'dark': null,
    'light': lightTheme(),
  };

  Color expectedEdge(WidgetTester tester) => ArDriveTheme.of(
        tester.element(find.byType(Scaffold)),
      ).themeData.colorTokens.strokeMid;

  Border? menuBorder(WidgetTester tester) {
    final card = tester.widget<ArDriveCard>(find.byType(ArDriveCard).last);
    if (card.border != null) return card.border;
    // The submenu paints its edge over the card, to keep its items in place.
    for (final box
        in tester.widgetList<DecoratedBox>(find.byType(DecoratedBox))) {
      final decoration = box.decoration;
      if (box.position == DecorationPosition.foreground &&
          decoration is BoxDecoration) {
        return decoration.border as Border?;
      }
    }
    return null;
  }

  Future<void> pump(WidgetTester tester, ArDriveThemeData? theme, Widget menu) {
    return tester.pumpWidget(
      ArDriveApp(
        themeData: theme,
        builder: (context) => MaterialApp(
          home:
              Scaffold(body: Align(alignment: Alignment.topLeft, child: menu)),
        ),
      ),
    );
  }

  themes.forEach((name, theme) {
    testWidgets('the submenu has the stroke edge in $name', (tester) async {
      await pump(
        tester,
        theme,
        ArDriveSubmenu(
          menuChildren: [
            ArDriveSubmenuItem(
              widget: const SizedBox(width: 120, height: 48, child: Text('A')),
              onClick: () {},
            ),
          ],
          child: const SizedBox(width: 80, height: 40, child: Text('New')),
        ),
      );
      await tester.tap(find.text('New'));
      await tester.pumpAndSettle();

      expect(menuBorder(tester), Border.all(color: expectedEdge(tester)));
    });

    testWidgets('the dropdown has the stroke edge in $name', (tester) async {
      await pump(
        tester,
        theme,
        ArDriveDropdown(
          items: [
            ArDriveDropdownItem(
              onClick: () {},
              content: const SizedBox(height: 48, child: Text('A')),
            ),
          ],
          child: const SizedBox(width: 80, height: 40, child: Text('menu')),
        ),
      );
      await tester.tap(find.text('menu'));
      await tester.pumpAndSettle();

      expect(menuBorder(tester), Border.all(color: expectedEdge(tester)));
    });
  });
}
