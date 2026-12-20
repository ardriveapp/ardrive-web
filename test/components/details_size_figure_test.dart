import 'package:ardrive/components/details_panel.dart';
import 'package:ardrive/utils/num_to_string_parsers.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('contentsSummary', () {
    late AppLocalizations l10n;
    setUpAll(() async {
      l10n = await AppLocalizations.delegate.load(const Locale('en'));
    });

    String summary(int folders, int files) => contentsSummary(
        folderCount: folders, fileCount: files, localizations: l10n);

    test('names only what there is', () {
      expect(summary(0, 19), '19 files');
      expect(summary(0, 1), '1 file');
      expect(summary(3, 0), '3 folders');
      expect(summary(1, 0), '1 folder');
      expect(summary(3, 19), '3 folders, 19 files');
    });

    test('nothing at all is Empty', () {
      expect(summary(0, 0), 'Empty');
    });
  });

  group('DetailsSizeFigure', () {
    Future<void> pump(WidgetTester tester, double width,
            {ArDriveThemeData? theme}) =>
        tester.pumpWidget(ArDriveTheme(
          themeData: theme ?? lightTheme(),
          child: MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: width,
                  child: const DetailsSizeFigure(
                    bytes: 38680000,
                    contents: '19 files',
                  ),
                ),
              ),
            ),
          ),
        ));

    testWidgets('what it holds sits right of the size, on its baseline',
        (tester) async {
      await pump(tester, 700);
      final size = find.text('36.89 MiB');
      final contents = find.text('19 files');
      final figure = find.byType(DetailsSizeFigure);

      expect(tester.getRect(contents).right,
          moreOrLessEquals(tester.getRect(figure).right, epsilon: 0.5));
      expect(tester.getRect(contents).left,
          greaterThan(tester.getRect(size).right));
      // On the size's baseline, not its top: the smaller line starts lower.
      expect(tester.getRect(contents).top,
          greaterThan(tester.getRect(size).top + 4));
      // And ends near the same line, where centred it would sit higher.
      expect(
          (tester.getRect(contents).bottom - tester.getRect(size).bottom).abs(),
          lessThan(8));
    });

    testWidgets('too narrow for both, what it holds goes under the size',
        (tester) async {
      await pump(tester, 120);
      expect(tester.getRect(find.text('19 files')).top,
          greaterThanOrEqualTo(tester.getRect(find.text('36.89 MiB')).bottom));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'keeps the design system styles: heading 2 light and the '
        'paragraph in low text', (tester) async {
      await pump(tester, 300,
          theme: ArDriveThemeData(colorTokens: ArDriveColorTokens.darkMode()));
      final context = tester.element(find.byType(DetailsSizeFigure));
      final typography = ArDriveTypographyNew.of(context);
      final colors = ArDriveTheme.of(context).themeData.colorTokens;

      final size = tester.widget<Text>(find.text('36.89 MiB')).style!;
      final contents = tester.widget<Text>(find.text('19 files')).style!;
      final heading = typography.heading2(
          color: colors.textHigh, fontWeight: ArFontWeight.light);
      final paragraph = typography.paragraphNormal(color: colors.textLow);

      expect(size.fontFamily, heading.fontFamily);
      expect(size.fontSize, heading.fontSize);
      expect(size.fontWeight, heading.fontWeight);
      expect(size.color, colors.textHigh);
      expect(contents.fontFamily, paragraph.fontFamily);
      expect(contents.fontSize, paragraph.fontSize);
      expect(contents.color, colors.textLow);
    });
  });
}
