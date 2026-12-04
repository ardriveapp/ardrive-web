import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/file_share_dialog.dart';
import 'package:ardrive/components/qr_code/qr_code_dialog.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _MockFileShareCubit extends MockCubit<FileShareState>
    implements FileShareCubit {}

/// The QR code dialog is Share file's dialog in every measure but its width
/// and content: same components, so the same title row, padding, buttons and
/// corners. Pinned so a hand-set size can't creep in.
void main() {
  Widget app(Widget home, {required bool dark}) =>
      ChangeNotifierProvider<ActivityTracker>(
        create: (_) => ActivityTracker(),
        child: ArDriveTheme(
          themeData: dark ? null : lightTheme(),
          child: MaterialApp(
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: home),
          ),
        ),
      );

  Map<String, Object?> measure(WidgetTester tester, String title) {
    final card = find.byType(ArDriveCard).last;
    final cardRect = tester.getRect(card);
    final titleFinder = find.text(title).last;
    final style = tester.widget<Text>(titleFinder).style!;
    final close = find.widgetWithText(ArDriveButtonNew, 'Close');
    return {
      'radius': tester.widget<ArDriveCard>(card).borderRadius,
      'titleSize': style.fontSize,
      'titleWeight': style.fontWeight,
      'titleLeftPadding': tester.getTopLeft(titleFinder).dx - cardRect.left,
      'titleTopPadding': tester.getTopLeft(titleFinder).dy - cardRect.top,
      'buttonHeight': tester.getSize(close).height,
      'buttonRightPadding': cardRect.right -
          tester
              .getRect(find
                  .descendant(of: card, matching: find.byType(ArDriveButtonNew))
                  .last)
              .right,
    };
  }

  for (final dark in [false, true]) {
    testWidgets('matches Share file, ${dark ? 'dark' : 'light'}',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final cubit = _MockFileShareCubit();
      whenListen(cubit, const Stream<FileShareState>.empty(),
          initialState: FileShareLoadSuccess(
            fileName: 'notes.txt',
            fileShareLink: Uri.parse('https://app.ardrive.io/#/file/abc/view'),
            isPublicFile: true,
            isPending: false,
          ));
      await tester.pumpWidget(app(
        BlocProvider<FileShareCubit>.value(
            value: cubit, child: const FileShareDialog()),
        dark: dark,
      ));
      await tester.pump();
      // Share file has Close in its actions and the corner X.
      final share = measure(tester, 'Share file with others');

      await tester.pumpWidget(app(
        Builder(
          builder: (context) => TextButton(
            onPressed: () => QrCodeDialog.show(context,
                link: 'https://ardrive.net/abc', title: 'notes.txt'),
            child: const Text('open'),
          ),
        ),
        dark: dark,
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final qr = measure(tester, 'notes.txt');

      expect(qr, share);
    });
  }
}
