import 'dart:async';
import 'dart:io';
import 'dart:ui' show SemanticsFlag;

import 'package:ardrive/authentication/password/breached_password.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/drive_create_form.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart'
    show DrivePrivacy;
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/presentation/drive_password_choice.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';
import 'package:reactive_forms/reactive_forms.dart';

import '../test_utils/utils.dart';

class _MockDriveCreateCubit extends MockCubit<DriveCreateState>
    implements DriveCreateCubit {}

class _Breaches extends Fake implements BreachedPasswordCheck {
  final breached = <String>{};

  @override
  Future<bool?> isBreached(String password) async =>
      breached.contains(password);
}

const _strong = 'Velvet harbour 47 lanterns drift';

/// "Drive password" in Create drive, before the first private drive of an
/// account that signed in with a password: a line saying the sign-in
/// password is used, with a "Choose a new one" link that opens the
/// new-password fields, and "Keep my sign-in password" to close them.
void main() {
  late _MockDriveCreateCubit cubit;
  late MockProfileCubit profileCubit;
  late _Breaches breaches;

  const initial = DriveCreateInitial(privacy: DrivePrivacy.private);

  // The app's font, so the widths here are the ones users see: in the test
  // font every glyph is a square em and nothing fits on one line. Loaded here:
  // a real file read never finishes inside `testWidgets`.
  setUpAll(() async {
    final loader = FontLoader('packages/ardrive_ui/Wavehaus');
    for (final file in Directory('packages/ardrive_ui/assets/fonts')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('Wavehaus'))) {
      final bytes = await file.readAsBytes();
      loader.addFont(
          Future.value(ByteData.view(Uint8List.fromList(bytes).buffer)));
    }
    await loader.load();
  });

  setUp(() async {
    cubit = _MockDriveCreateCubit();
    profileCubit = MockProfileCubit();
    breaches = _Breaches();
    final wallet = getTestWallet();
    when(() => profileCubit.state).thenReturn(ProfileLoggedIn(
      user: User(
        password: 'sign-in password',
        wallet: wallet,
        walletAddress: await wallet.getAddress(),
        walletBalance: BigInt.one,
        cipherKey: SecretKey([1]),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      ),
      useTurbo: true,
    ));
    when(() => cubit.form).thenReturn(FormGroup({
      'privacy': FormControl<String>(value: DrivePrivacy.private.name),
    }));
    when(() => cubit.needsDrivePassword).thenReturn(false);
    when(() => cubit.drivePasswordAsk).thenReturn(null);
    when(() => cubit.signInPasswordOffer)
        .thenReturn(SignInPasswordOffer.offered);
    when(() => cubit.checkSignInPasswordOffer()).thenAnswer((_) async {});
    when(() => cubit.submit(any(),
            newSignInPassword: any(named: 'newSignInPassword')))
        .thenAnswer((_) async {});
    when(() => cubit.submit(any())).thenAnswer((_) async {});
  });

  Future<void> pump(
    WidgetTester tester, {
    Stream<DriveCreateState> states = const Stream.empty(),
    Size size = const Size(1440, 900),
    bool dark = false,
  }) async {
    whenListen(cubit, states, initialState: initial);
    // The view, not only the surface: the dialog sizes itself to the
    // screen it is on.
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ChangeNotifierProvider<ActivityTracker>(
      create: (_) => ActivityTracker(),
      child: ArDriveTheme(
        themeData: dark ? null : lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: Scaffold(
            body: SingleChildScrollView(
              child: MultiBlocProvider(
                providers: [
                  BlocProvider<ProfileCubit>.value(value: profileCubit),
                  BlocProvider<DriveCreateCubit>.value(value: cubit),
                ],
                child: DriveCreateForm(breachCheck: breaches),
              ),
            ),
          ),
        ),
      ),
    ));
  }

  Finder savedBox() => find.byKey(const Key('drivePasswordSaved'));

  Finder field(String key) => find.descendant(
      of: find.byKey(Key(key)), matching: find.byType(EditableText));

  Finder createButton() =>
      find.widgetWithText(ArDriveButtonNew, 'Create drive').hitTestable();

  bool createEnabled(WidgetTester tester) =>
      !tester.widget<ArDriveButtonNew>(createButton()).isDisabled;

  for (final (name, size, dark) in [
    ('desktop, light', const Size(1440, 900), false),
    ('390 px, dark', const Size(390, 844), true),
  ]) {
    testWidgets(
        '$name: the sign-in password is the default, one line with a link and '
        'no buttons, and the drive is made with nothing changed',
        (tester) async {
      await pump(tester, size: size, dark: dark);

      expect(find.text('Drive password'), findsOneWidget);
      expect(find.text('Uses your sign-in password.'), findsOneWidget);
      expect(find.text('Choose a new one'), findsOneWidget);
      expect(find.text('Keep my sign-in password'), findsNothing);
      expect(
          find.descendant(
              of: find.byKey(const Key('drivePasswordChoice')),
              matching: find.byType(ArDriveButtonNew)),
          findsNothing);
      expect(find.byKey(const Key('newPassword')), findsNothing);

      await tester.enterText(find.byType(EditableText).first, 'Drive');
      await tester.pump();
      expect(createEnabled(tester), isTrue);

      await tester.tap(createButton());
      await tester.pumpAndSettle();
      verify(() => cubit.submit('Drive')).called(1);
      verifyNever(() => cubit.submit(any(),
          newSignInPassword: any(named: 'newSignInPassword')));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '$name: Choose a new one opens the new-password fields, and the '
        'drive is made with the new password once both match', (tester) async {
      await pump(tester, size: size, dark: dark);
      await tester.enterText(find.byType(EditableText).first, 'Drive');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Choose a new one'));
      await tester.pumpAndSettle();

      expect(field('newPassword'), findsOneWidget);
      expect(field('confirmNewPassword'), findsOneWidget);
      expect(createEnabled(tester), isFalse);

      await tester.enterText(field('newPassword'), 'too short');
      await tester.pumpAndSettle();
      expect(find.textContaining('12 characters'), findsOneWidget);
      expect(createEnabled(tester), isFalse);

      await tester.enterText(field('newPassword'), _strong);
      await tester.enterText(field('confirmNewPassword'), _strong);
      await tester.pumpAndSettle();
      expect(createEnabled(tester), isFalse,
          reason: 'not until they say the password is saved');

      await tester.tap(savedBox());
      await tester.pumpAndSettle();
      expect(createEnabled(tester), isTrue);

      await tester.tap(createButton());
      await tester.pumpAndSettle();
      verify(() => cubit.submit('Drive', newSignInPassword: _strong)).called(1);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets("back doesn't close Create drive while it works", (tester) async {
    bool canPop() => tester
        .widget<PopScope>(find.ancestor(
            of: find.byType(ArDriveStandardModalNew),
            matching: find.byType(PopScope)))
        .canPop;
    final states = StreamController<DriveCreateState>();
    addTearDown(states.close);
    await pump(tester, states: states.stream);
    expect(canPop(), isTrue);

    states.add(const DriveCreateInProgress(privacy: DrivePrivacy.private));
    await tester.pump();
    await tester.pump();
    expect(canPop(), isFalse);
  });

  testWidgets(
      'the choice shows once the checks answer, though the form opened as '
      'Public', (tester) async {
    final checks = Completer<void>();
    when(() => cubit.checkSignInPasswordOffer())
        .thenAnswer((_) => checks.future);
    when(() => cubit.signInPasswordOffer).thenReturn(null);
    await pump(tester);
    expect(find.text('Choose a new one'), findsNothing);

    // Switched to Private meanwhile; the cubit emits nothing when they answer.
    when(() => cubit.signInPasswordOffer)
        .thenReturn(SignInPasswordOffer.offered);
    checks.complete();
    await tester.pumpAndSettle();
    expect(find.text('Choose a new one'), findsOneWidget);
  });

  testWidgets(
      'an offer gone as Create is pressed is said: no drive is made with the '
      'sign-in password instead', (tester) async {
    await pump(tester);
    await tester.enterText(find.byType(EditableText).first, 'Drive');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    await tester.enterText(field('newPassword'), _strong);
    await tester.enterText(field('confirmNewPassword'), _strong);
    await tester.pumpAndSettle();
    await tester.tap(savedBox());
    await tester.pumpAndSettle();

    when(() => cubit.signInPasswordOffer).thenReturn(null);
    await tester.tap(createButton());
    await tester.pumpAndSettle();

    verify(() => cubit.refuseNewSignInPassword()).called(1);
    verifyNever(() => cubit.submit(any()));
    verifyNever(() => cubit.submit(any(),
        newSignInPassword: any(named: 'newSignInPassword')));
  });

  testWidgets('a breached new password makes nothing, and says so',
      (tester) async {
    breaches.breached.add(_strong);
    await pump(tester);
    await tester.enterText(find.byType(EditableText).first, 'Drive');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    await tester.enterText(field('newPassword'), _strong);
    await tester.enterText(field('confirmNewPassword'), _strong);
    await tester.pumpAndSettle();
    await tester.tap(savedBox());
    await tester.pumpAndSettle();

    await tester.tap(createButton());
    await tester.pumpAndSettle();

    verifyNever(() => cubit.submit(any(),
        newSignInPassword: any(named: 'newSignInPassword')));
    verifyNever(() => cubit.submit(any()));
    expect(find.textContaining('breach'), findsOneWidget);
  });

  testWidgets(
      'Keep my sign-in password closes the fields, drops what was typed and '
      'any error, and allows Create again', (tester) async {
    await pump(tester);
    await tester.enterText(find.byType(EditableText).first, 'Drive');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    await tester.enterText(field('newPassword'), 'too short');
    await tester.tap(savedBox());
    await tester.pumpAndSettle();
    expect(find.textContaining('12 characters'), findsOneWidget);
    expect(tester.widget<ArDriveCheckBox>(savedBox()).checked, isTrue);
    expect(createEnabled(tester), isFalse);

    await tester.tap(find.text('Keep my sign-in password'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('newPassword')), findsNothing);
    expect(find.text('Choose a new one'), findsOneWidget);
    expect(createEnabled(tester), isTrue);

    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(field('newPassword')).controller.text,
        isEmpty,
        reason: 'nothing stale is left');
    expect(find.textContaining('12 characters'), findsNothing);
    expect(tester.widget<ArDriveCheckBox>(savedBox()).checked, isFalse,
        reason: 'Keep my sign-in password clears the tick');
  });

  testWidgets(
      'the keyboard: Space and Enter work both links, and the focus goes to '
      'Password on opening and back to the link on closing', (tester) async {
    await pump(tester);
    FocusNode focusOf(String text) => Focus.of(tester.element(find.text(text)));

    focusOf('Choose a new one').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(field('newPassword'), findsOneWidget);
    expect(tester.widget<EditableText>(field('newPassword')).focusNode.hasFocus,
        isTrue);

    focusOf('Keep my sign-in password').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('newPassword')), findsNothing);
    expect(focusOf('Choose a new one').hasPrimaryFocus, isTrue);
  });

  testWidgets('a screen reader hears each link as a button with its label',
      (tester) async {
    final semantics = tester.ensureSemantics();
    await pump(tester);
    expect(tester.getSemantics(find.byKey(const Key('chooseNewDrivePassword'))),
        containsSemantics(label: 'Choose a new one', isButton: true));

    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(find.byKey(const Key('keepSignInPassword'))),
        containsSemantics(label: 'Keep my sign-in password', isButton: true));
    semantics.dispose();
  });

  testWidgets(
      'the tick is for the password it was given: another password, typed or '
      'suggested, clears it; editing only the confirmation does not',
      (tester) async {
    await pump(tester);
    await tester.enterText(find.byType(EditableText).first, 'Drive');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    await tester.enterText(field('newPassword'), _strong);
    await tester.enterText(field('confirmNewPassword'), _strong);
    await tester.tap(savedBox());
    await tester.pumpAndSettle();
    bool ticked() => tester.widget<ArDriveCheckBox>(savedBox()).checked;
    expect(ticked(), isTrue);
    expect(createEnabled(tester), isTrue);

    // The same password again: still the one they saved.
    await tester.enterText(field('confirmNewPassword'), '${_strong}x');
    await tester.enterText(field('confirmNewPassword'), _strong);
    await tester.pumpAndSettle();
    expect(ticked(), isTrue);

    // Another valid password in both fields: validity never changes, the
    // tick still goes.
    const other = 'Copper meadow 82 kites wander';
    await tester.enterText(field('newPassword'), other);
    await tester.enterText(field('confirmNewPassword'), other);
    await tester.pumpAndSettle();
    expect(ticked(), isFalse);
    expect(createEnabled(tester), isFalse);

    await tester.tap(savedBox());
    await tester.pumpAndSettle();
    expect(createEnabled(tester), isTrue);

    // A suggestion fills both fields with a new password. Its word list is
    // read from the assets with real time.
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('suggestPasswordButton')));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(field('newPassword')).controller.text,
        isNot(other));
    expect(ticked(), isFalse);
    expect(createEnabled(tester), isFalse);
  });

  testWidgets(
      'the saved box never shows by default, and the fields sit under the '
      'heading without their own Password label, still named for a screen '
      'reader', (tester) async {
    final semantics = tester.ensureSemantics();
    await pump(tester);
    expect(savedBox(), findsNothing);

    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    expect(savedBox(), findsOneWidget);
    expect(find.text('Password'), findsNothing);
    expect(find.text('Confirm password'), findsOneWidget);
    final node = tester.getSemantics(field('newPassword'));
    expect(node.label, startsWith('Password'));
    expect(node.hasFlag(SemanticsFlag.isTextField), isTrue);
    semantics.dispose();
  });

  for (final width in [1440.0, 390.0]) {
    testWidgets('at $width px the sentence and its link share one line',
        (tester) async {
      await pump(tester, size: Size(width, 900));

      final sentence = tester.getRect(find.text('Uses your sign-in password.'));
      final link = tester.getRect(find.text('Choose a new one'));
      expect(sentence.height, lessThan(24), reason: 'one line');
      expect((link.bottom - sentence.bottom).abs(), lessThan(3));
      expect(link.left, greaterThan(sentence.right));
    });
  }

  // Widget tests draw text in a test font far wider than the app's, so here
  // the link always wraps; that it shares the heading's row where it fits is
  // checked in a browser. What holds at any width: the link is never drawn
  // over the heading, at its end or under it, and nothing overflows.
  for (final width in [1440.0, 390.0, 320.0]) {
    testWidgets('at $width px the link ends the heading row or wraps under it',
        (tester) async {
      await pump(tester, size: Size(width, 900));
      await tester.tap(find.text('Choose a new one'));
      await tester.pumpAndSettle();

      final heading = tester.getRect(find.text('Drive password'));
      final link = tester.getRect(find.text('Keep my sign-in password'));
      final sameRow = (link.center.dy - heading.center.dy).abs() < 4;
      expect(sameRow ? link.left > heading.right : link.top >= heading.bottom,
          isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'nothing above the fields moves when the choice changes, and the row '
      'keeps its place while it is checked', (tester) async {
    when(() => cubit.signInPasswordOffer)
        .thenReturn(SignInPasswordOffer.checking);
    await pump(tester);
    Offset rowRect() => tester.getTopLeft(find.text('Drive password'));
    final whileChecking = tester.getRect(createButton());
    final controlWhileChecking = rowRect();
    expect(find.text('Drive password').hitTestable(), findsNothing,
        reason: 'not offered until it is known');

    when(() => cubit.signInPasswordOffer)
        .thenReturn(SignInPasswordOffer.offered);
    await tester.enterText(find.byType(EditableText).first, 'Drive');
    await tester.pumpAndSettle();
    expect(find.text('Drive password').hitTestable(), findsOneWidget);
    expect(tester.getRect(createButton()), whileChecking,
        reason: 'the row had its space while it was checked');
    expect(rowRect(), controlWhileChecking);

    final nameField = tester.getRect(find.byType(EditableText).first);
    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    expect(rowRect(), controlWhileChecking);
    expect(tester.getRect(find.byType(EditableText).first), nameField);
  });

  testWidgets('no row when nothing is offered', (tester) async {
    when(() => cubit.signInPasswordOffer).thenReturn(null);
    await pump(tester);

    expect(find.text('Drive password'), findsNothing);
    expect(find.byKey(const Key('drivePasswordChoice')), findsNothing);
  });

  testWidgets(
      'a new password that could not be saved is an error notice in the '
      'dialog', (tester) async {
    await pump(tester,
        states: Stream.value(const DriveCreateFailure(
            privacy: DrivePrivacy.private, signInPasswordNotReplaced: true)));
    await tester.pumpAndSettle();

    expect(find.text("Couldn't save your new password. No drive was created."),
        findsOneWidget);
    expect(find.byType(ArDriveNotice), findsOneWidget);
  });

  for (final payment in [false, true]) {
    testWidgets(
        'a drive that failed after the new password was saved says the '
        'password changed${payment ? ', even when Turbo wanted Credits' : ''}',
        (tester) async {
      await pump(tester,
          states: Stream.value(DriveCreateFailure(
              privacy: DrivePrivacy.private,
              isPaymentError: payment,
              signInPasswordChanged: true)));
      await tester.pumpAndSettle();

      expect(
          find.text(
              'Your new password is set. Something went wrong creating the drive. Try again.'),
          findsOneWidget);
      expect(find.textContaining('check your connection'), findsNothing);
      expect(find.byType(DriveCreateForm), findsOneWidget,
          reason: 'the dialog stays open to say so');
      expect(tester.takeException(), isNull);
    });
  }

  Future<Future<DrivePasswordChosen?>> openChoiceDialog(
      WidgetTester tester, ReplaceSignInPassword replace) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late Future<DrivePasswordChosen?> result;
    await tester.pumpWidget(ChangeNotifierProvider<ActivityTracker>(
      create: (_) => ActivityTracker(),
      child: ArDriveTheme(
        themeData: lightTheme(),
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('en', '')],
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => result = showDrivePasswordChoiceDialog(
                  context,
                  walletAddress: 'wallet-address',
                  replace: replace,
                  breachCheck: breaches,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return result;
  }

  bool continueEnabled(WidgetTester tester) => !tester
      .widget<ArDriveButtonNew>(
          find.widgetWithText(ArDriveButtonNew, 'Continue'))
      .isDisabled;

  Future<void> chooseNew(WidgetTester tester) async {
    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    await tester.enterText(field('newPassword'), _strong);
    await tester.enterText(field('confirmNewPassword'), _strong);
    await tester.pumpAndSettle();
  }

  int autofillSaves(WidgetTester tester) => tester.testTextInput.log
      .where((call) => call.method == 'TextInput.finishAutofillContext')
      .where((call) => call.arguments == true)
      .length;

  testWidgets(
      "the first upload's dialog can't be closed while the password is being "
      'replaced', (tester) async {
    final replacing = Completer<SignInPasswordReplacement>();
    final result =
        await openChoiceDialog(tester, (password) => replacing.future);
    await chooseNew(tester);
    await tester.tap(find.byKey(const Key('drivePasswordSaved')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pump();

    final dialog = find.byKey(const Key('drivePasswordChoiceDialog'));
    await tester.tap(find.text('Cancel'), warnIfMissed: false);
    await tester.pump(const Duration(seconds: 1));
    expect(dialog, findsOneWidget, reason: 'Cancel');
    // The browser's or the phone's back.
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 1));
    expect(dialog, findsOneWidget, reason: 'back');

    replacing.complete(SignInPasswordReplacement.replaced);
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(await result, (newPassword: _strong));
  });

  testWidgets(
      "the first upload's dialog: Continue waits for a valid new password and "
      'the tick, replaces the password, then asks the browser to save it',
      (tester) async {
    final replaced = <String>[];
    var savesAtReplace = -1;
    final result = await openChoiceDialog(tester, (password) async {
      replaced.add(password);
      savesAtReplace = autofillSaves(tester);
      return SignInPasswordReplacement.replaced;
    });

    expect(continueEnabled(tester), isTrue, reason: 'the sign-in password');
    await chooseNew(tester);
    expect(continueEnabled(tester), isFalse);

    await tester.tap(savedBox());
    await tester.pumpAndSettle();
    expect(continueEnabled(tester), isTrue);
    await tester.tap(find.widgetWithText(ArDriveButtonNew, 'Continue'));
    await tester.pumpAndSettle();

    expect(replaced, [_strong]);
    expect(savesAtReplace, 0, reason: 'nothing saved before it is replaced');
    expect(autofillSaves(tester), 1);
    expect((await result)?.newPassword, _strong);
  });

  for (final (outcome, message) in [
    (
      SignInPasswordReplacement.failed,
      "Couldn't save your new password. No drive was created."
    ),
    (
      SignInPasswordReplacement.withdrawn,
      "Your drive password can't be changed now. No drive was created."
    ),
  ]) {
    testWidgets(
        "the first upload's dialog: a password not taken (${outcome.name}) "
        'is said there; the dialog stays and the browser saves nothing',
        (tester) async {
      var closed = false;
      final result = await openChoiceDialog(tester, (_) async => outcome);
      unawaited(result.then((_) => closed = true));
      await chooseNew(tester);
      await tester.tap(savedBox());
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ArDriveButtonNew, 'Continue'));
      await tester.pumpAndSettle();

      expect(find.text(message), findsOneWidget);
      expect(
          find.byKey(const Key('drivePasswordChoiceDialog')), findsOneWidget);
      expect(closed, isFalse);
      expect(autofillSaves(tester), 0);
    });
  }

  testWidgets('an unexpected failure is said, and the dialog can be closed',
      (tester) async {
    final result = await openChoiceDialog(
        tester, (_) async => throw ArgumentError('unexpected'));
    await chooseNew(tester);
    await tester.tap(savedBox());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('drivePasswordChoiceRefused')), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  testWidgets(
      'once a new password is refused for good, only the sign-in one can '
      'continue', (tester) async {
    var tries = 0;
    final result = await openChoiceDialog(tester, (_) async {
      tries++;
      return SignInPasswordReplacement.withdrawn;
    });
    await chooseNew(tester);
    await tester.tap(savedBox());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(continueEnabled(tester), isFalse);
    await tester.showKeyboard(field('confirmNewPassword'));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(tries, 1);

    await tester.tap(find.text('Keep my sign-in password'));
    await tester.pumpAndSettle();
    expect(continueEnabled(tester), isTrue);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(await result, (newPassword: null));
  });

  for (final (name, state, saves) in [
    (
      'the drive failed after the password changed',
      const DriveCreateFailure(
          privacy: DrivePrivacy.private, signInPasswordChanged: true),
      1
    ),
    (
      'the password could not be saved',
      const DriveCreateFailure(
          privacy: DrivePrivacy.private, signInPasswordNotReplaced: true),
      0
    ),
  ]) {
    testWidgets(
        'Create drive asks the browser to save the new password once it is '
        'the account\'s: $name', (tester) async {
      await pump(tester, states: Stream.value(state));
      await tester.pumpAndSettle();
      expect(autofillSaves(tester), saves);
    });
  }

  testWidgets(
      'an offer withdrawn before Create is said, with no Try again that would '
      'use the sign-in password instead', (tester) async {
    await pump(tester,
        states: Stream.value(const DriveCreateFailure(
            privacy: DrivePrivacy.private,
            signInPasswordOfferWithdrawn: true)));
    await tester.pumpAndSettle();

    expect(
        find.text(
            "Your drive password can't be changed now. No drive was created."),
        findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(ArDriveNotice), matching: find.text('Try again')),
        findsNothing);
  });
}
