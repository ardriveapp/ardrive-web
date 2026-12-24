import 'dart:async';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/drive_share_dialog.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class MockDriveShareCubit extends MockCubit<DriveShareState>
    implements DriveShareCubit {}

/// What the share drive dialog actually puts on screen.
///
/// These exist because the dialog had no test at all, and the gap showed: it
/// filled its fields from a bloc listener, which never fires for the state a
/// bloc is already in, so a public drive - whose link is built synchronously -
/// rendered an empty link field.
void main() {
  const driveId = 'a2b7ba0a-3b2a-4c1b-8a2f-6d1a0b3c4d5e';
  const driveKeyBase64 = 'X123YZAB-CD4e5fgHIjKlmN6O7pqrStuVwxYzaBcd8E';

  late MockDriveShareCubit cubit;

  Drive drive({required bool isPrivate}) => Drive(
        id: driveId,
        name: 'My Drive',
        ownerAddress: 'owner',
        rootFolderId: 'root',
        privacy: isPrivate ? DrivePrivacyTag.private : DrivePrivacyTag.public,
        isHidden: false,
        dateCreated: DateTime.utc(2026, 1, 1),
        lastUpdated: DateTime.utc(2026, 1, 1),
      );

  Widget wrap(Widget child) => ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: Scaffold(body: child),
        ),
      );

  Future<void> pumpState(
    WidgetTester tester,
    DriveShareState state, {
    Stream<DriveShareState>? updates,
  }) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    whenListen(cubit, updates ?? const Stream<DriveShareState>.empty(),
        initialState: state);

    await tester.pumpWidget(
      wrap(
        BlocProvider<DriveShareCubit>.value(
          value: cubit,
          child: const DriveShareDialog(),
        ),
      ),
    );
    await tester.pump();
  }

  /// The value shown in a field, whether or not it is masked.
  String fieldText(WidgetTester tester, int index) => tester
      .widgetList<EditableText>(find.byType(EditableText))
      .toList()[index]
      .controller
      .text;

  setUp(() => cubit = MockDriveShareCubit());

  group('DriveShareDialog', () {
    testWidgets('a public drive shows its link', (tester) async {
      // The regression that started this file: the public path builds its link
      // synchronously, so the dialog was already in the success state before
      // it could listen for one, and the field came up blank.
      await pumpState(
        tester,
        DriveShareLoadSuccess(
          drive: drive(isPrivate: false),
          driveShareLink: Uri.parse(
              'https://app.ardrive.io/#/drives/$driveId?name=My+Drive'),
        ),
      );

      expect(
        fieldText(tester, 0),
        'https://app.ardrive.io/#/drives/$driveId?name=My+Drive',
      );
    });

    testWidgets('offers a QR code of the link, and of no key', (tester) async {
      await pumpState(
        tester,
        DriveShareLoadSuccess(
          drive: drive(isPrivate: true),
          driveShareLink: Uri.parse('https://app.ardrive.io/#/drives/$driveId'),
          driveKeyBase64: driveKeyBase64,
          keyIsInLink: false,
        ),
      );

      expect(find.byTooltip('QR code'), findsOneWidget);
    });

    testWidgets(
        'the code swaps in, says the access key is needed, and Back '
        'returns', (tester) async {
      await pumpState(
        tester,
        DriveShareLoadSuccess(
          drive: drive(isPrivate: true),
          driveShareLink: Uri.parse('https://app.ardrive.io/#/drives/$driveId'),
          driveKeyBase64: driveKeyBase64,
          keyIsInLink: false,
        ),
      );
      await tester.tap(find.byTooltip('QR code'));
      await tester.pumpAndSettle();
      expect(find.text('Anyone who scans this will also need the access key.'),
          findsOneWidget);
      expect(find.byType(ArDriveStandardModalNew), findsOneWidget);

      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.text('Share drive with others'), findsOneWidget);
    });

    for (final (name, size) in [
      ('desktop', const Size(1200, 1600)),
      ('phone', const Size(390, 844)),
    ]) {
      testWidgets('lines the link row up with the access key row on a $name',
          (tester) async {
        await pumpState(
          tester,
          DriveShareLoadSuccess(
            drive: drive(isPrivate: true),
            driveShareLink:
                Uri.parse('https://app.ardrive.io/#/drives/$driveId'),
            driveKeyBase64: driveKeyBase64,
            keyIsInLink: false,
          ),
        );
        tester.view.physicalSize = size;

        await tester.pump();
        double right(Finder f) => tester.getTopRight(f.first).dx;
        final fields = find.byType(ArDriveCopyField).evaluate().toList();
        Finder box(int i) => find.descendant(
            of: find.byWidget(fields[i].widget),
            matching: find.byType(ArDriveTextFieldNew));
        expect(right(box(0)), right(box(1)), reason: 'fields');
        expect(
          tester
              .getTopLeft(find.text('Copy link', findRichText: true).first)
              .dx,
          tester.getTopLeft(find.text('Copy key', findRichText: true).first).dx,
        );
        final qr = tester.getRect(find.byTooltip('QR code').first);
        final copy =
            tester.getRect(find.text('Copy link', findRichText: true).first);
        expect(qr.left, greaterThanOrEqualTo(copy.right + ArDriveSpacing.xs));
      });

      // One place for it: ticking "Include the key" does not move it, nor
      // change how wide the link's field is.
      testWidgets(
          'keeps the QR control where it is when the key is ticked on '
          'a $name', (tester) async {
        DriveShareLoadSuccess state({required bool keyIsInLink}) =>
            DriveShareLoadSuccess(
              drive: drive(isPrivate: true),
              driveShareLink:
                  Uri.parse('https://app.ardrive.io/#/drives/$driveId'),
              driveKeyBase64: driveKeyBase64,
              keyIsInLink: keyIsInLink,
            );
        // The state changes under a mounted dialog, as it does when the
        // sharer ticks the box: a second pump on the same cubit would never
        // reach it.
        final updates = StreamController<DriveShareState>();
        addTearDown(updates.close);
        await pumpState(tester, state(keyIsInLink: false),
            updates: updates.stream);
        tester.view.physicalSize = size;
        await tester.pump();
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
        expect(find.byType(ArDriveCopyField), findsNWidgets(2));

        updates.add(state(keyIsInLink: true));
        await tester.pump();
        // And the state did change: the access key's row is gone.
        expect(find.byType(ArDriveCopyField), findsOneWidget);

        expect(qr().left, qrBefore.left);
        expect(fieldWidth(), fieldBefore);
      });
    }

    testWidgets('a keyless private drive does not claim the link is enough',
        (tester) async {
      // The old copy - "Anyone can access this private drive using the link
      // above" - was written when the key was always embedded. For the keyless
      // default it is simply false, and it is the sharer's only cue about what
      // they still have to send.
      await pumpState(
        tester,
        DriveShareLoadSuccess(
          drive: drive(isPrivate: true),
          driveShareLink: Uri.parse('https://app.ardrive.io/#/drives/$driveId'),
          driveKeyBase64: driveKeyBase64,
        ),
      );

      expect(
        find.textContaining('Anyone can access this private drive'),
        findsNothing,
      );
      expect(find.textContaining('The link alone'), findsOneWidget);

      // And the key is offered as its own artifact to send separately.
      expect(find.text('Drive access key'), findsOneWidget);
      expect(fieldText(tester, 1), driveKeyBase64);
    });

    testWidgets('embedding the key retires the separate artifact',
        (tester) async {
      await pumpState(
        tester,
        DriveShareLoadSuccess(
          drive: drive(isPrivate: true),
          driveShareLink: Uri.parse(
            'https://app.ardrive.io/#/drives/$driveId?driveKey=$driveKeyBase64',
          ),
          driveKeyBase64: driveKeyBase64,
          keyIsInLink: true,
        ),
      );

      expect(find.text('Drive access key'), findsNothing);
      expect(
        find.textContaining('can open every file in the drive'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Anyone can access this private drive'),
        findsNothing,
        reason: 'the warning says what the link opens; a notice under it '
            'only repeated it',
      );
    });

    testWidgets('a folder share is named after the folder, not the drive',
        (tester) async {
      when(() => cubit.folderId).thenReturn('folder-id');

      await pumpState(
        tester,
        DriveShareLoadSuccess(
          drive: drive(isPrivate: false),
          driveShareLink: Uri.parse(
            'https://app.ardrive.io/#/drives/$driveId/folders/folder-id',
          ),
          isFolder: true,
          folderName: 'Q4 Photos',
        ),
      );

      expect(find.text('Share folder with others'), findsOneWidget);
      expect(find.text('Q4 Photos'), findsOneWidget);
      expect(find.text('My Drive'), findsNothing);
      expect(
        find.text('Anyone with the link can open this folder.'),
        findsOneWidget,
      );
      expect(find.textContaining('public drive'), findsNothing);
    });

    group('a private folder share says the key opens the whole drive', () {
      // There is no folder key. A folder in a private drive is read with the
      // drive key, so sharing it hands over the rest of the drive too - and
      // copy that only mentions the folder would hide that.
      DriveShareLoadSuccess folderShare({required bool keyIsInLink}) =>
          DriveShareLoadSuccess(
            drive: drive(isPrivate: true),
            driveShareLink: Uri.parse(
              'https://app.ardrive.io/#/drives/$driveId/folders/folder-id'
              '${keyIsInLink ? '?driveKey=$driveKeyBase64' : ''}',
            ),
            driveKeyBase64: driveKeyBase64,
            keyIsInLink: keyIsInLink,
            isFolder: true,
            folderName: 'Q4 Photos',
          );

      testWidgets('when the key is sent separately', (tester) async {
        await pumpState(tester, folderShare(keyIsInLink: false));

        expect(
          find.textContaining('won’t open this folder'),
          findsOneWidget,
        );
        expect(
          find.textContaining("opens everything in 'My Drive'"),
          findsOneWidget,
        );
        expect(find.text('Include the drive key in the link'), findsOneWidget);
      });

      testWidgets('when the key is in the link', (tester) async {
        await pumpState(tester, folderShare(keyIsInLink: true));

        expect(
          find.textContaining(
              "can open everything in 'My Drive', not just this folder"),
          findsOneWidget,
        );
        expect(
          find.textContaining('the rest of'),
          findsNothing,
          reason: 'the warning says what the link opens; a notice under it '
              'only repeated it',
        );
        expect(
          find.textContaining('Anyone can access this private drive'),
          findsNothing,
        );
      });
    });

    // A private folder loads its drive's key before it has a link, and a
    // load can fail. The title is about what is being shared either way.
    for (final state in <DriveShareState>[
      DriveShareLoadInProgress(),
      const DriveShareLoadFail(),
    ]) {
      testWidgets('a folder share says folder while ${state.runtimeType}',
          (tester) async {
        when(() => cubit.folderId).thenReturn('folder-id');

        await pumpState(tester, state);

        expect(find.text('Share folder with others'), findsOneWidget);
        expect(find.text('Share drive with others'), findsNothing);
      });
    }

    testWidgets('a failure is shown, with a way out of it', (tester) async {
      // The state that used to be unreachable: the dialog spun forever instead.
      await pumpState(tester, const DriveShareLoadFail());

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(
        find.textContaining('access key could not be read on this device'),
        findsOneWidget,
        reason: 'the work is entirely local - a drive key read out of the '
            'database - so the message may not send the user to check their '
            'connection',
      );
      expect(
        find.textContaining('connection'),
        findsNothing,
        reason: 'nothing here touches the network',
      );
      expect(find.text('Try again'), findsOneWidget);
    });

    testWidgets('a failure is an error notice', (tester) async {
      await pumpState(tester, const DriveShareLoadFail());

      expect(
        find.descendant(
          of: find.byType(ArDriveNotice),
          matching: find.textContaining('access key could not be read'),
        ),
        findsOneWidget,
      );
    });

    for (final state in <DriveShareState>[
      DriveShareLoadInProgress(),
      const DriveShareLoadFail(),
    ]) {
      testWidgets('has a close button while ${state.runtimeType}',
          (tester) async {
        await pumpState(tester, state);

        // The corner close button; its label is the dialog's own Cancel/Close.
        expect(
            find.byWidgetPredicate(
                (w) => w is ArDriveIcon && w.icon == ArDriveIconsData.x),
            findsOneWidget);
      });
    }
  });
}
