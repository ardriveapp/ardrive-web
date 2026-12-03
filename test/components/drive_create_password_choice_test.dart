import 'package:ardrive/authentication/password/breached_password.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/components/drive_create_form.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart'
    show DrivePrivacy;
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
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
/// account that signed in with a password: "Use it" (the default) or
/// "Choose a new one", which opens the new-password fields.
void main() {
  late _MockDriveCreateCubit cubit;
  late MockProfileCubit profileCubit;
  late _Breaches breaches;

  const initial = DriveCreateInitial(privacy: DrivePrivacy.private);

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
        '$name: Use it is the default, and makes the drive with nothing '
        'changed', (tester) async {
      await pump(tester, size: size, dark: dark);

      expect(find.text('Drive password'), findsOneWidget);
      expect(
          find.text(
              'Your private drives use the password you chose at sign-in.'),
          findsOneWidget);
      expect(find.text('Use it'), findsOneWidget);
      expect(find.text('Choose a new one'), findsOneWidget);
      expect(
          tester
              .widget<ArDriveSegmentedControl<bool>>(
                  find.byType(ArDriveSegmentedControl<bool>))
              .selected,
          isFalse);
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
      await tester.pump();
      expect(find.textContaining('12 characters'), findsOneWidget);
      expect(createEnabled(tester), isFalse);

      await tester.enterText(field('newPassword'), _strong);
      await tester.enterText(field('confirmNewPassword'), _strong);
      await tester.pumpAndSettle();
      expect(createEnabled(tester), isTrue);

      await tester.tap(createButton());
      await tester.pumpAndSettle();
      verify(() => cubit.submit('Drive', newSignInPassword: _strong)).called(1);
      expect(tester.takeException(), isNull);
    });
  }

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

    await tester.tap(createButton());
    await tester.pumpAndSettle();

    verifyNever(() => cubit.submit(any(),
        newSignInPassword: any(named: 'newSignInPassword')));
    verifyNever(() => cubit.submit(any()));
    expect(find.textContaining('breach'), findsOneWidget);
  });

  testWidgets('back to Use it closes the fields and allows Create again',
      (tester) async {
    await pump(tester);
    await tester.enterText(find.byType(EditableText).first, 'Drive');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose a new one'));
    await tester.pumpAndSettle();
    expect(createEnabled(tester), isFalse);

    await tester.tap(find.text('Use it'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('newPassword')), findsNothing);
    expect(createEnabled(tester), isTrue);
  });

  testWidgets(
      'nothing above the fields moves when the choice changes, and the row '
      'keeps its place while it is checked', (tester) async {
    when(() => cubit.signInPasswordOffer)
        .thenReturn(SignInPasswordOffer.checking);
    await pump(tester);
    Rect rowRect() =>
        tester.getRect(find.byKey(const Key('drivePasswordChoiceControl')));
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
    expect(find.byKey(const Key('drivePasswordChoiceControl')), findsNothing);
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
}
