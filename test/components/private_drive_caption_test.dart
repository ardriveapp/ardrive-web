import 'package:ardrive/components/private_drive_marks.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pump(
    WidgetTester tester, {
    required bool isPrivate,
    bool dark = false,
    double width = 600,
  }) async {
    await tester.pumpWidget(ArDriveTheme(
      themeData: dark
          ? ArDriveThemeData(colorTokens: ArDriveColorTokens.darkMode())
          : lightTheme(),
      child: MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: PrivateDriveCaption(isPrivate: isPrivate),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  const words = 'Encrypted. Only people with the key can see these';

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';

    testWidgets('a private drive says so, quietly ($mode)', (tester) async {
      await pump(tester, isPrivate: true, dark: dark);
      expect(
          find.byKey(const ValueKey('private-drive-caption')), findsOneWidget);
      final text = tester.widget<Text>(find.text(words));
      final tokens =
          dark ? ArDriveColorTokens.darkMode() : lightTheme().colorTokens;
      // Caption text in the mid tone, not a coloured box.
      expect(text.style!.color, tokens.textMid);
      expect(find.byType(DecoratedBox), findsNothing);
    });
  }

  testWidgets('a public drive says nothing', (tester) async {
    await pump(tester, isPrivate: false);
    expect(find.byKey(const ValueKey('private-drive-caption')), findsNothing);
    expect(find.text(words), findsNothing);
  });

  testWidgets('in a narrow row it is cut, not overflowed', (tester) async {
    await pump(tester, isPrivate: true, width: 120);
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('private-drive-caption')), findsOneWidget);
  });

  testWidgets('hideWhenCut draws it whole or not at all', (tester) async {
    Future<void> inWidth(double width) async {
      await tester.pumpWidget(ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: const PrivateDriveCaption(
                    isPrivate: true, hideWhenCut: true),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    await inWidth(600);
    expect(find.text(words), findsOneWidget);
    await inWidth(120);
    expect(find.text(words), findsNothing);
    expect(find.byKey(const ValueKey('private-drive-caption')), findsNothing);
  });

  testWidgets('what is measured is what is drawn, bold text included',
      (tester) async {
    late BuildContext context;
    Future<void> pumpBold(bool bold) async {
      await tester.pumpWidget(ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          builder: (c, child) => MediaQuery(
            data: MediaQuery.of(c).copyWith(boldText: bold),
            child: child!,
          ),
          home: Builder(builder: (c) {
            context = c;
            return const SizedBox();
          }),
        ),
      ));
    }

    await pumpBold(false);
    expect(
        privateDriveCaptionStyle(context).fontWeight, isNot(FontWeight.bold));
    await pumpBold(true);
    expect(privateDriveCaptionStyle(context).fontWeight, FontWeight.bold);
  });
}
