import 'dart:async';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/file_share_dialog.dart';
import 'package:ardrive/components/share_warning.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive/pages/drive_detail/components/hover_widget.dart'
    show ArDriveIconButton;
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/services.dart';
import 'package:mocktail/mocktail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

class MockFileShareCubit extends MockCubit<FileShareState>
    implements FileShareCubit {}

/// The warnings in the share file dialog.
///
/// Both were small text in `strokeRed`, a border colour: short of AA on the
/// modal in both themes and close to unreadable in dark mode. They now use the
/// same panel as the drive dialog, where the colour is carried by the icon and
/// border and the sentence itself is readable.
void main() {
  late MockFileShareCubit cubit;

  setUp(() => cubit = MockFileShareCubit());

  Future<void> pumpState(
    WidgetTester tester,
    FileShareState state, {
    Size size = const Size(1200, 1600),
    double textScale = 0.5,
    Locale locale = const Locale('en', ''),
    Stream<FileShareState>? updates,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    whenListen(cubit, updates ?? const Stream<FileShareState>.empty(),
        initialState: state);

    await tester.pumpWidget(
      ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          locale: locale,
          supportedLocales: AppLocalizations.supportedLocales,
          // The test font gives every character the full font size in width,
          // about twice a real font, so the key toggle's one-line label would
          // overflow the dialog here though it fits in the app.
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: Scaffold(
            body: BlocProvider<FileShareCubit>.value(
              value: cubit,
              child: const FileShareDialog(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  FileShareLoadSuccess privateFile({
    bool isPending = false,
    bool keyIsInLink = false,
  }) =>
      FileShareLoadSuccess(
        fileName: 'notes.txt',
        fileShareLink: Uri.parse('https://app.ardrive.io/#/file/abc/view'),
        isPublicFile: false,
        isPending: isPending,
        fileKeyBase64: 'X123YZAB-CD4e5fgHIjKlmN6O7pqrStuVwxYzaBcd8E',
        keyIsInLink: keyIsInLink,
      );

  Finder warning(String text) => find.descendant(
        of: find.byType(ShareWarning),
        matching: find.textContaining(text),
      );

  testWidgets('says nothing in red for an ordinary private share',
      (tester) async {
    await pumpState(tester, privateFile());

    expect(find.byType(ShareWarning), findsNothing);
  });

  testWidgets('warns that a link holding the key is the file', (tester) async {
    await pumpState(tester, privateFile(keyIsInLink: true));

    expect(warning('This link now opens the file on its own.'), findsOneWidget);
  });

  testWidgets('warns that a pending file may not open yet', (tester) async {
    await pumpState(tester, privateFile(isPending: true));

    expect(warning('This file is still pending'), findsOneWidget);
  });

  // Every character of a key has to be told apart, so it is in monospace. The
  // link reads as an address to open and stays in the body face.
  testWidgets('draws the access key in monospace and the link in body type',
      (tester) async {
    await pumpState(tester, privateFile());

    final fields =
        tester.widgetList<ArDriveCopyField>(find.byType(ArDriveCopyField));
    expect(
      {for (final field in fields) field.label: field.isMonospace},
      {'Link': false, 'Access key': true},
    );
  });

  // The link gets a QR code beside Copy. The key does not: it is sent
  // separately, on purpose, and a code of it would be a second copy on a screen.
  testWidgets('offers a QR code of the link, not of the access key',
      (tester) async {
    await pumpState(tester, privateFile());

    expect(find.byTooltip('QR code'), findsOneWidget);
    final field = tester.widget<ArDriveCopyField>(
      find.byWidgetPredicate((w) => w is ArDriveCopyField && w.label == 'Link'),
    );
    expect(field.trailing, isNotNull);
  });

  for (final (name, size) in [
    ('desktop', const Size(1200, 1600)),
    ('phone', const Size(390, 844)),
  ]) {
    // The link row and the access key row are one grid: fields, the eye and
    // the QR code, and the two Copy labels end on the same edges.
    testWidgets('lines the link row up with the access key row on a $name',
        (tester) async {
      await pumpState(tester, privateFile(), size: size);

      double right(Finder f) => tester.getTopRight(f.first).dx;
      final fields = find.byType(ArDriveCopyField).evaluate().toList();
      expect(fields, hasLength(2));
      Finder fieldBox(int i) => find.descendant(
          of: find.byWidget(fields[i].widget),
          matching: find.byType(ArDriveTextFieldNew));
      expect(right(fieldBox(0)), right(fieldBox(1)), reason: 'fields');

      // The labels start on one edge: they are a column.
      expect(
        tester.getTopLeft(find.text('Copy link', findRichText: true).first).dx,
        tester.getTopLeft(find.text('Copy key', findRichText: true).first).dx,
        reason: 'copy labels',
      );
      final qr = tester.getRect(find.byTooltip('QR code').first);
      final copy =
          tester.getRect(find.text('Copy link', findRichText: true).first);
      // Right after Copy link, with a gap of its own, inside the row.
      expect(qr.left, greaterThanOrEqualTo(copy.right + ArDriveSpacing.xs));
      final eye = tester.getRect(find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == 'Show access key'));
      expect(qr.left, greaterThan(eye.right));
    });

    // One place for it: ticking "Include the key in the link" does not move it,
    // nor change how wide the link's field is.
    testWidgets(
        'keeps the QR control where it is when the key is ticked on a '
        '$name', (tester) async {
      // The state changes under a mounted dialog, as it does when the sharer
      // ticks the box: a second pump on the same cubit would never reach it.
      final updates = StreamController<FileShareState>();
      addTearDown(updates.close);
      await pumpState(tester, privateFile(),
          size: size, updates: updates.stream);
      Rect qr() => tester.getRect(find.byTooltip('QR code').first);
      double fieldWidth() => tester
          .getRect(find
              .descendant(
                  of: find.byType(ArDriveCopyField).first,
                  matching: find.byType(ArDriveTextFieldNew))
              .first)
          .width;
      final qrBefore = qr();
      final fieldBefore = fieldWidth();
      // The access key's row is there: the key goes apart from the link.
      expect(find.byType(ArDriveCopyField), findsNWidgets(2));

      updates.add(privateFile(keyIsInLink: true));
      await tester.pump();
      // And the state did change: that row is gone.
      expect(find.byType(ArDriveCopyField), findsOneWidget);

      expect(qr().left, qrBefore.left);
      expect(fieldWidth(), fieldBefore);
    });
  }

  // The link is finished a moment after the dialog opens, or cannot be. The
  // control comes in then, or never does, in room that was kept for it: the
  // link's field is the same width throughout. With the key in the link, so
  // there is no separate key row to hold the room for it.
  for (final (name, loading, failed) in [
    ('while the link is finished', true, false),
    ('when the link could not be finished', false, true),
  ]) {
    testWidgets('keeps the link field\'s width $name', (tester) async {
      FileShareLoadSuccess privateWith({
        required bool loading,
        required bool failed,
      }) =>
          FileShareLoadSuccess(
            fileName: 'notes.txt',
            fileShareLink: Uri.parse('https://app.ardrive.io/#/file/abc/view'),
            isPublicFile: false,
            isPending: false,
            fileKeyBase64: 'X123YZAB-CD4e5fgHIjKlmN6O7pqrStuVwxYzaBcd8E',
            keyIsInLink: true,
            isLoadingCipherDetails: loading,
            cipherDetailsFailed: failed,
          );
      final updates = StreamController<FileShareState>();
      addTearDown(updates.close);
      await pumpState(tester, privateWith(loading: loading, failed: failed),
          updates: updates.stream);
      double fieldWidth() => tester
          .getRect(find
              .descendant(
                  of: find.byType(ArDriveCopyField).first,
                  matching: find.byType(ArDriveTextFieldNew))
              .first)
          .width;
      final before = fieldWidth();
      expect(find.byTooltip('QR code'), findsNothing);
      // Only the link's row: the key is in the link.
      expect(find.byType(ArDriveCopyField), findsOneWidget);

      updates.add(privateWith(loading: false, failed: false));
      await tester.pump();
      expect(find.byTooltip('QR code'), findsOneWidget);
      expect(fieldWidth(), before);
    });
  }

  // The longest translations of Copy link and Copy key share one column and
  // neither clips, on a phone.
  for (final locale in [
    const Locale('es'),
    const Locale('hi'),
    const Locale('ja'),
    const Locale('zh'),
    const Locale('zh', 'HK'),
  ]) {
    testWidgets('keeps the rows lined up in $locale on a phone',
        (tester) async {
      await pumpState(
        tester,
        privateFile(),
        size: const Size(390, 844),
        locale: locale,
      );
      final strings = await AppLocalizations.delegate.load(locale);
      expect(tester.takeException(), isNull);

      final fields = find.byType(ArDriveCopyField).evaluate().toList();
      Finder box(int i) => find.descendant(
          of: find.byWidget(fields[i].widget),
          matching: find.byType(ArDriveTextFieldNew));
      expect(tester.getTopRight(box(0)).dx, tester.getTopRight(box(1)).dx);

      final link = find.text(strings.copyLink, findRichText: true).first;
      final key = find.text(strings.copyAccessKey, findRichText: true).first;
      expect(tester.getTopLeft(link).dx, tester.getTopLeft(key).dx);

      // Neither runs past the dialog's edge.
      final card = tester.getRect(find.byType(ArDriveCard).last);
      expect(tester.getTopRight(link).dx, lessThanOrEqualTo(card.right));
      expect(tester.getTopRight(key).dx, lessThanOrEqualTo(card.right));
    });
  }

  testWidgets('the key toggle label wraps on a phone instead of overflowing',
      (tester) async {
    await pumpState(
      tester,
      privateFile(),
      size: const Size(390, 844),
      textScale: 1,
    );
    expect(tester.takeException(), isNull);
    expect(
      find.textContaining('Include the key in the link'),
      findsOneWidget,
    );
  });

  testWidgets('offers no QR code while the link is still being finished',
      (tester) async {
    await pumpState(
      tester,
      FileShareLoadSuccess(
        fileName: 'notes.txt',
        fileShareLink: Uri.parse('https://app.ardrive.io/#/file/abc/view'),
        isPublicFile: false,
        isPending: false,
        fileKeyBase64: 'X123YZAB-CD4e5fgHIjKlmN6O7pqrStuVwxYzaBcd8E',
        isLoadingCipherDetails: true,
      ),
    );

    expect(find.byTooltip('QR code'), findsNothing);
  });

  group('the QR code swaps in for the dialog', () {
    testWidgets(
        'says the access key is needed, and Back brings the dialog '
        'back as it was', (tester) async {
      await pumpState(tester, privateFile());
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();

      expect(find.text('Anyone who scans this will also need the access key.'),
          findsOneWidget);
      expect(find.text('Share file with others'), findsNothing);
      expect(find.text('Back'), findsOneWidget);
      // One dialog, never two.
      expect(find.byType(ArDriveStandardModalNew), findsOneWidget);

      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.text('Share file with others'), findsOneWidget);
      expect(find.byTooltip('QR code'), findsOneWidget);
      // Nothing was asked of the cubit.
      verifyNever(() => cubit.setKeyIsInLink(any()));
    });

    testWidgets('Escape goes back, and focus returns to the QR control',
        (tester) async {
      await pumpState(tester, privateFile());
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Share file with others'), findsOneWidget);
      final qr = tester.widget<ArDriveIconButton>(find.byWidgetPredicate(
          (w) => w is ArDriveIconButton && w.tooltip == 'QR code'));
      expect(qr.focusNode!.hasFocus, isTrue);
    });
  });

  testWidgets('offers no QR code of a link that could not finish',
      (tester) async {
    await pumpState(
      tester,
      FileShareLoadSuccess(
        fileName: 'notes.txt',
        fileShareLink: Uri.parse('https://app.ardrive.io/#/file/abc/view'),
        isPublicFile: false,
        isPending: false,
        fileKeyBase64: 'X123YZAB-CD4e5fgHIjKlmN6O7pqrStuVwxYzaBcd8E',
        cipherDetailsFailed: true,
      ),
    );

    expect(find.byTooltip('QR code'), findsNothing);
  });

  testWidgets('a failed or pending file is a notice with Close, not OK',
      (tester) async {
    for (final state in <FileShareState>[
      FileShareLoadedFailedFile(),
      FileShareLoadedPendingFile(),
    ]) {
      await pumpState(tester, state);

      expect(find.byType(ArDriveNotice), findsOneWidget);
      expect(find.text('OK'), findsNothing);
      expect(
        tester
            .widget<ArDriveButtonNew>(
                find.widgetWithText(ArDriveButtonNew, 'Close'))
            .variant,
        ButtonVariant.secondary,
      );
    }
  });
}
