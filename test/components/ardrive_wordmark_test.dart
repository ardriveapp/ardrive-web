import 'package:ardrive/components/ardrive_wordmark.dart';
import 'package:ardrive/misc/resources.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pump(
    WidgetTester tester,
    Widget child, {
    ArDriveThemeData? theme,
  }) async {
    await tester.pumpWidget(
      ArDriveApp(
        themeData: theme,
        builder: (context) => MaterialApp(
          home: Scaffold(body: Center(child: child)),
        ),
      ),
    );
  }

  String asset(WidgetTester tester) {
    final image = tester.widget<Image>(find.byType(Image)).image;
    return (image as AssetImage).assetName;
  }

  testWidgets('is dark on the light theme', (tester) async {
    await pump(tester, const ArDriveWordmark(), theme: lightTheme());

    expect(asset(tester), Resources.images.brand.blackLogo2);
  });

  testWidgets('is white on the dark theme', (tester) async {
    await pump(
      tester,
      const ArDriveWordmark(),
      theme: ArDriveThemeData(colorTokens: ArDriveColorTokens.darkMode()),
    );

    expect(asset(tester), Resources.images.brand.whiteLogo2);
  });

  testWidgets('takes its full size before the picture arrives', (tester) async {
    await pump(tester, const ArDriveWordmark());

    // The box is sized up front, not by the picture once it decodes.
    final box = tester.widget<SizedBox>(
      find.descendant(
        of: find.byType(ArDriveWordmark),
        matching: find.byType(SizedBox),
      ),
    );
    expect(box.width, 40 * 573 / 130);
    expect(box.height, 40);
  });

  testWidgets('is read as ArDrive, or not at all when told so', (tester) async {
    final handle = tester.ensureSemantics();

    await pump(tester, const ArDriveWordmark());
    expect(find.bySemanticsLabel('ArDrive'), findsOneWidget);

    await pump(tester, const ArDriveWordmark(semanticLabel: null));
    expect(find.bySemanticsLabel('ArDrive'), findsNothing);

    handle.dispose();
  });
}
