import 'package:ardrive/components/qr_code/qr_code_dialog.dart';
import 'package:ardrive/publication/presentation/publish/publish_dialog.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

/// The QR code a publish dialog's link row swaps in: titled and named for what
/// was published, and with an X only where its dialog has one.
void main() {
  Future<void> open(
    WidgetTester tester, {
    required String title,
    bool isFileName = false,
    bool hostHasClose = true,
  }) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: QrSwapHost(
              child: PublishedLink(
                link: 'https://ardrive.net/abc/',
                qrTitle: title,
                qrTitleIsFileName: isFileName,
                qrHostHasClose: hostHasClose,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('QR code'));
    await tester.pumpAndSettle();
  }

  QrCodeContent code(WidgetTester tester) =>
      tester.widget<QrCodeContent>(find.byType(QrCodeContent));

  testWidgets('a published file\'s code names its image without the extension',
      (tester) async {
    await open(tester, title: 'report.pdf', isFileName: true);
    expect(code(tester).titleIsFileName, isTrue);
  });

  testWidgets('a published page\'s code keeps its title\'s dots',
      (tester) async {
    await open(tester, title: 'Plan.v2');
    expect(code(tester).titleIsFileName, isFalse);
  });

  bool hasX() => find
      .byWidgetPredicate(
          (w) => w is ArDriveIcon && w.icon == ArDriveIconsData.x)
      .evaluate()
      .isNotEmpty;

  testWidgets('the code has an X where its dialog has one', (tester) async {
    await open(tester, title: 'Site');
    expect(hasX(), isTrue);
  });

  testWidgets('and none where its dialog has none (the done step)',
      (tester) async {
    await open(tester, title: 'Site', hostHasClose: false);
    expect(code(tester).hasCloseButton, isFalse);
    expect(hasX(), isFalse);
  });
}
