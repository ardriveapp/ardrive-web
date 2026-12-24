import 'dart:typed_data';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/authentication/login/blocs/login_bloc.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/authentication/login/views/creating_account_view.dart';
import 'package:ardrive/authentication/login/views/enter_recovery_phrase_view.dart';
import 'package:ardrive/authentication/login/views/landing_view.dart';
import 'package:ardrive/components/ardrive_wordmark.dart';
import 'package:ardrive/authentication/login/views/log_in_view.dart';
import 'package:ardrive/authentication/login/views/login_page.dart';
import 'package:ardrive/authentication/login/views/modals/enter_your_password_modal.dart';
import 'package:ardrive/authentication/components/max_device_sizes_constrained_box.dart';
import 'package:ardrive/authentication/login/views/wallet_wait_view.dart';
import 'package:ardrive/authentication/login/views/modals/secure_your_wallet_modal.dart';
import 'package:ardrive/authentication/login/views/used_metamask_before_view.dart';
import 'package:ardrive/authentication/login/views/welcome_back_view.dart';
import 'package:ardrive/components/wallet_gradient_avatar.dart';
import 'package:ardrive/turbo/services/payment_service.dart';
import 'package:ardrive/authentication/login/views/tiles/tiles_view.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/profile/profile_presence_hint.dart';
import 'package:ardrive/services/authentication/biometric_authentication.dart';
import 'package:ardrive/theme/theme_switcher_bloc.dart';
import 'package:ardrive/user/name/presentation/bloc/profile_name_bloc.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/user/user_preferences.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ario_sdk/ario_sdk.dart';
import 'package:bip39/bip39.dart' as bip39;
import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../../../test_utils/fake_user.dart';
import '../../../test_utils/utils.dart';
import 'package:ardrive/utils/secret_blur.dart';

class _MockLoginBloc extends MockBloc<LoginEvent, LoginState>
    implements LoginBloc {}

class _MockUserPreferencesRepository extends Mock
    implements UserPreferencesRepository {}

class _MockProfileNameBloc extends MockBloc<ProfileNameEvent, ProfileNameState>
    implements ProfileNameBloc {}

class _MockPaymentService extends Mock implements PaymentService {}

Future<IOFile> _file(String text) => IOFile.fromData(
      Uint8List.fromList(text.codeUnits),
      name: 'file.json',
      lastModifiedDate: DateTime(2026),
    );

void main() {
  late _MockLoginBloc loginBloc;
  late _MockProfileNameBloc profileNameBloc;
  late MockBiometricAuthentication biometrics;
  late _MockUserPreferencesRepository userPreferences;
  late MockArDriveAuth auth;

  setUpAll(() async {
    registerFallbackValue(const CleanProfileName());
    registerFallbackValue(const ShowLanding());
    registerFallbackValue(await _file('x'));
  });

  setUp(() {
    loginBloc = _MockLoginBloc();
    profileNameBloc = _MockProfileNameBloc();
    biometrics = MockBiometricAuthentication();
    userPreferences = _MockUserPreferencesRepository();
    auth = MockArDriveAuth();
    when(() => auth.getWalletAddress()).thenAnswer((_) async => null);
    when(() => userPreferences.watch())
        .thenAnswer((_) => const Stream<UserPreferences>.empty());
    when(() => userPreferences.currentPreferences).thenReturn(null);
    when(() => biometrics.checkDeviceSupport()).thenAnswer((_) async => false);
    when(() => biometrics.isEnabled()).thenAnswer((_) async => false);
    when(() => biometrics.enabledStream)
        .thenAnswer((_) => const Stream<bool>.empty());
    whenListen(loginBloc, const Stream<LoginState>.empty(),
        initialState: const LoginInitial(
            isArConnectAvailable: false, existingUserFlow: true));
    whenListen(profileNameBloc, const Stream<ProfileNameState>.empty(),
        initialState: const ProfileNameInitial(null));
  });

  Future<void> pump(WidgetTester tester, Widget child) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      // Above the app, as in main.dart, so dialogs can read them too.
      MultiBlocProvider(
        providers: [
          BlocProvider<LoginBloc>.value(value: loginBloc),
          BlocProvider<ProfileNameBloc>.value(value: profileNameBloc),
          RepositoryProvider<BiometricAuthentication>.value(value: biometrics),
          RepositoryProvider<ArDriveAuth>.value(value: auth),
          RepositoryProvider<UserPreferencesRepository>.value(
              value: userPreferences),
          ChangeNotifierProvider<ActivityTracker>(
            create: (_) => ActivityTracker(),
          ),
        ],
        child: ArDriveApp(
          builder: (context) => MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: Center(child: child)),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  List<LoginEvent> added() =>
      verify(() => loginBloc.add(captureAny())).captured.cast<LoginEvent>();

  /// The wordmark says the name, so the greeting does not repeat it.
  testWidgets('the landing shows the wordmark and says Welcome',
      (tester) async {
    await pump(tester, const LandingView());

    expect(find.byType(ArDriveWordmark), findsOneWidget);
    expect(find.text('Welcome'), findsOneWidget);
    expect(find.textContaining('Welcome to'), findsNothing);
  });

  /// The version is in Help, not under "Open a drive without logging in".
  testWidgets('the landing says no version', (tester) async {
    await pump(tester, const LandingView());

    expect(find.byKey(const Key('openDriveLandingLink')), findsOneWidget);
    expect(find.textContaining('Version'), findsNothing);
  });

  group('which panel', () {
    test('the account on this device is unlocked in the panel', () {
      expect(
          loginPanelFor(const PromptPassword(alreadyLoggedIn: true), loginBloc),
          isA<WelcomeBackView>());
      expect(loginPanelRebuildsOn(const PromptPassword(alreadyLoggedIn: true)),
          isTrue);
    });

    testWidgets(
        'the account on this device gets no password dialog over the panel; '
        'a wallet just chosen does', (tester) async {
      await pump(
        tester,
        Builder(
          builder: (context) => Column(children: [
            TextButton(
              onPressed: () => handleLoginState(
                  context, const PromptPassword(alreadyLoggedIn: true)),
              child: const Text('reload'),
            ),
            TextButton(
              onPressed: () => handleLoginState(
                  context, PromptPassword(wallet: getTestWallet())),
              child: const Text('keyfile'),
            ),
          ]),
        ),
      );
      await tester.tap(find.text('reload'));
      await tester.pumpAndSettle();
      expect(find.byType(EnterYourPasswordWidget), findsNothing);

      await tester.tap(find.text('keyfile'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(EnterYourPasswordWidget), findsOneWidget);
    });

    testWidgets(
        'a wallet chosen from Sign up gets the new-account password step '
        '(fromSignUp reaches the dialog)', (tester) async {
      when(() => profileNameBloc.state)
          .thenReturn(const ProfileNameInitial(null));
      await pump(
        tester,
        Builder(
          builder: (context) => TextButton(
            onPressed: () => handleLoginState(
              context,
              CreateNewPassword(
                wallet: getTestWallet(),
                isNewUser: false,
                showWalletCreated: false,
                fromSignUp: true,
              ),
            ),
            child: const Text('sign up'),
          ),
        ),
      );
      await tester.tap(find.text('sign up'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      final dialog = tester
          .widget<SecureYourWalletWidget>(find.byType(SecureYourWalletWidget));
      expect(dialog.fromSignUp, isTrue);
      // A new account here, so its title says so, not "Welcome back".
      expect(find.text('Choose a password'), findsOneWidget);
      expect(find.text('Welcome back'), findsNothing);
    });

    test('an account a browser wallet opens is opened in the panel too', () {
      expect(
          loginPanelFor(const PromptWalletUnlock(wallet: BrowserWallet.wander),
              loginBloc),
          isA<WelcomeBackView>());
      expect(
          loginPanelRebuildsOn(
              const PromptWalletUnlock(wallet: BrowserWallet.wander)),
          isTrue);
    });

    test('a password for a wallet just chosen leaves the panel as it was', () {
      expect(loginPanelRebuildsOn(const PromptPassword()), isFalse);
    });

    test('errors and dialogs leave the panel as it was', () {
      for (final state in [
        const GatewayLoginFailure('down', 'https://gateway'),
        const LoginUnknownFailure('x'),
        const LoginFailure('x'),
        const LoginShowBlockingDialog(message: 'm'),
        LoginShowLoader(),
        LoginCloseBlockingDialog(),
        LoginCheckingPassword(),
        LoginPasswordFailed(),
        LoginPasswordFailedWithPrivateDriveNotFound(),
        const LoginProfileFromNewerVersion(),
      ]) {
        expect(loginPanelRebuildsOn(state), isFalse, reason: '$state');
      }
    });

    testWidgets('a step change crossfades, and is instant when motion is off',
        (tester) async {
      Widget panel(String key, {bool reduced = false}) => MaterialApp(
            home: Builder(
              builder: (context) => MediaQuery(
                data:
                    MediaQuery.of(context).copyWith(disableAnimations: reduced),
                child: LoginPanelFade(child: Text(key, key: Key(key))),
              ),
            ),
          );
      await tester.pumpWidget(panel('a'));
      await tester.pumpWidget(panel('b'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('a')), findsOneWidget);
      expect(find.byKey(const Key('b')), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const Key('a')), findsNothing);

      // Instant with motion off (a fresh tree: the switcher's durations are
      // fixed when a step arrives).
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(panel('x', reduced: true));
      await tester.pumpWidget(panel('y', reduced: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const Key('x')), findsNothing);
      expect(find.byKey(const Key('y')), findsOneWidget);
    });

    testWidgets('the old step is gone before the new one starts to show',
        (tester) async {
      Widget panel(String key) => MaterialApp(
            home: LoginPanelFade(child: SizedBox(key: Key(key))),
          );
      double opacityOf(String key) {
        final fade = find
            .ancestor(
                of: find.byKey(Key(key)), matching: find.byType(FadeTransition))
            .first;
        return tester.widget<FadeTransition>(fade).opacity.value;
      }

      await tester.pumpWidget(panel('a'));
      await tester.pumpWidget(panel('b'));
      final seenBoth = <int>[];
      var elapsed = 0;
      for (final at in [50, 100, 150, 200]) {
        await tester.pump(Duration(milliseconds: at - elapsed));
        elapsed = at;
        final out = find.byKey(const Key('a')).evaluate().isEmpty
            ? 0.0
            : opacityOf('a');
        final inn = opacityOf('b');
        if (out > 0 && inn > 0) seenBoth.add(at);
      }
      expect(seenBoth, isEmpty, reason: 'the two steps are never both drawn');
      // And the old one is already fading at 50 ms, not held until 100.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(panel('a'));
      await tester.pumpWidget(panel('b'));
      await tester.pump(const Duration(milliseconds: 50));
      expect(opacityOf('a'), lessThan(1));
    });

    testWidgets('the step arriving takes its autofocus; the one leaving none',
        (tester) async {
      final aFocus = FocusNode();
      final bFocus = FocusNode();
      addTearDown(aFocus.dispose);
      addTearDown(bFocus.dispose);
      Widget panel(Key key, FocusNode node) => MaterialApp(
            home: Material(
              child: LoginPanelFade(
                child: SizedBox(
                  key: key,
                  width: 200,
                  child: TextField(focusNode: node, autofocus: true),
                ),
              ),
            ),
          );
      await tester.pumpWidget(panel(const Key('a'), aFocus));
      await tester.pump();
      expect(aFocus.hasFocus, isTrue);
      await tester.pumpWidget(panel(const Key('b'), bFocus));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('a')), findsOneWidget, reason: 'mid-fade');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(bFocus.hasFocus, isTrue);
      expect(aFocus.hasFocus, isFalse);
    });

    testWidgets('the recovery phrase step has focus in its field once settled',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Material(
          child: ArDriveApp(
            builder: (_) => const LoginPanelFade(
              child: SizedBox(
                key: Key('landing'),
                child: TextField(autofocus: false),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Material(
          child: ArDriveApp(
            builder: (_) => const LoginPanelFade(
              child: SizedBox(
                key: Key('enterRecoveryPhraseView'),
                width: 400,
                child: EnterRecoveryPhraseView(),
              ),
            ),
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      final field = find.descendant(
          of: find.byType(EnterRecoveryPhraseView),
          matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(field).focusNode.hasFocus, isTrue);
    });

    test('a finished sign-in swaps the panel to its waiting card', () {
      final user = fakeUserJson;
      expect(loginPanelRebuildsOn(LoginSuccess(user)), isTrue);
      expect(loginPanelFor(LoginSuccess(user), loginBloc),
          isA<MaxDeviceSizesConstrainedBox>());
    });

    test('each step has its panel', () {
      when(() => loginBloc.isArConnectAvailable).thenReturn(false);
      when(() => loginBloc.isMetamaskAvailable).thenReturn(false);
      when(() => loginBloc.isSolanaAvailable).thenReturn(false);
      expect(
          loginPanelFor(
              const LoginInitial(
                  isArConnectAvailable: false, existingUserFlow: true),
              loginBloc),
          isA<LogInView>());
      expect(loginPanelFor(const LoginEnterRecoveryPhrase(), loginBloc),
          isA<EnterRecoveryPhraseView>());
      expect(
          loginPanelFor(
              const LoginWaitingOnWallet(wallet: BrowserWallet.wander),
              loginBloc),
          isA<WalletWaitView>());
    });
  });

  testWidgets(
      'asks whether this MetaMask was used before, and says which answer '
      'was picked', (tester) async {
    await pump(tester, const UsedMetaMaskBeforeView());

    expect(find.text('Have you used ArDrive with this MetaMask before?'),
        findsOneWidget);
    expect(
        find.text('Accounts made with MetaMask before ArDrive 3.0 have a '
            'password. If you set one, choose Yes. No makes a new, empty '
            'account.'),
        findsOneWidget);
    // Equal weight: neither answer is the primary one.
    ButtonVariant variant(String key) =>
        tester.widget<ArDriveButtonNew>(find.byKey(Key(key))).variant;
    expect(variant('usedMetaMaskBeforeYes'), variant('usedMetaMaskBeforeNo'));
    expect(variant('usedMetaMaskBeforeNo'), isNot(ButtonVariant.primary));
    await tester.tap(find.text("No, I'm new"));
    await tester.tap(find.text('Yes'));
    expect(added(), [
      const AnswerUsedArDriveBefore(usedBefore: false),
      const AnswerUsedArDriveBefore(usedBefore: true),
    ]);
    expect(loginPanelFor(const LoginAskUsedMetaMaskBefore(), loginBloc),
        isA<UsedMetaMaskBeforeView>());
  });

  group('Welcome back with a wallet', () {
    Future<void> show(WidgetTester tester, PromptWalletUnlock state) async {
      whenListen(loginBloc, const Stream<LoginState>.empty(),
          initialState: state);
      when(() => profileNameBloc.state)
          .thenReturn(const ProfileNameInitial(null));
      await pump(tester, const WelcomeBackView());
      await tester.pump();
    }

    testWidgets('asks for one approval, with no password field',
        (tester) async {
      await show(
          tester, const PromptWalletUnlock(wallet: BrowserWallet.wander));

      expect(find.text('Continue with Wander'), findsOneWidget);
      expect(find.byKey(const Key('welcomeBackPassword')), findsNothing);
      await tester.tap(find.text('Continue with Wander'));
      expect(added(), contains(const UnlockWithWallet()));
    });

    testWidgets('shows no notice about locked drives', (tester) async {
      await show(
          tester, const PromptWalletUnlock(wallet: BrowserWallet.wander));

      expect(find.textContaining('lock again'), findsNothing);
    });

    testWidgets('says why the last try opened nothing', (tester) async {
      await show(
          tester,
          const PromptWalletUnlock(
            wallet: BrowserWallet.metamask,
            problem: WalletUnlockProblem.otherAccount,
          ));

      expect(find.text('Continue with MetaMask'), findsOneWidget);
      expect(
          find.text('Your wallet is on another account. Switch to this one, '
              'or use a different account.'),
          findsOneWidget);
    });

    testWidgets('the wait says what the approval opens', (tester) async {
      await pump(
        tester,
        const WalletWaitView(
          wallet: BrowserWallet.wander,
          request: BrowserWalletRequest.openDrives,
        ),
      );

      expect(
          find.text('Approve in Wander to open your drives'), findsOneWidget);
    });
  });

  testWidgets(
      'an account saved by a newer ArDrive offers only a reload: no '
      'password, and no way to forget it', (tester) async {
    whenListen(
      loginBloc,
      Stream<LoginState>.fromIterable([const LoginProfileFromNewerVersion()]),
      initialState: const PromptPassword(alreadyLoggedIn: true),
    );

    await pump(tester, const WelcomeBackView());
    await tester.pump();

    expect(find.byKey(const Key('welcomeBackSavedByNewer')), findsOneWidget);
    expect(find.byKey(const Key('welcomeBackReload')), findsOneWidget);
    expect(find.byKey(const Key('welcomeBackPassword')), findsNothing);
    expect(find.byKey(const Key('welcomeBackDifferentAccount')), findsNothing);
  });

  group('before the check for an account is in', () {
    test('draws the panel the hint expects, not yet usable', () {
      final welcomeBack = loginPanelFor(LoginLoading(), loginBloc,
          presence: ProfilePresence.present);
      expect(welcomeBack, isA<WelcomeBackView>());
      expect((welcomeBack as WelcomeBackView).ready, isFalse);

      final landing = loginPanelFor(LoginLoading(), loginBloc,
          presence: ProfilePresence.absent);
      expect(landing, isA<LandingView>());
      expect((landing as LandingView).ready, isFalse);

      expect(
          loginPanelFor(LoginLoading(), loginBloc,
              presence: ProfilePresence.unknown),
          isA<CheckingForAccountPanel>(),
          reason: 'no guess: a returning user must not see the landing');
    });

    test('under the key of the panel it stands in for, which is ready', () {
      final early = loginPanelFor(LoginLoading(), loginBloc,
          presence: ProfilePresence.present) as WelcomeBackView;
      final real =
          loginPanelFor(const PromptPassword(alreadyLoggedIn: true), loginBloc)
              as WelcomeBackView;
      expect(early.key, real.key);
      expect(real.ready, isTrue);

      final earlyLanding = loginPanelFor(LoginLoading(), loginBloc,
          presence: ProfilePresence.absent) as LandingView;
      final realLanding =
          loginPanelFor(const LoginLanding(), loginBloc) as LandingView;
      expect(earlyLanding.key, realLanding.key);
      expect(realLanding.ready, isTrue);
    });

    test('is ready once the check is in', () {
      expect(loginPanelIsReady(LoginLoading()), isFalse);
      expect(loginPanelIsReady(const LoginLanding()), isTrue);
      expect(loginPanelIsReady(const PromptPassword(alreadyLoggedIn: true)),
          isTrue);
    });

    testWidgets('a landing drawn early sends nothing', (tester) async {
      await pump(tester, const LandingView(ready: false));
      await tester.tap(find.text('Log in'));
      await tester.tap(find.text('Sign up'));
      await tester.tap(find.byKey(const Key('openDriveLandingLink')));
      await tester.pump();
      verifyNever(() => loginBloc.add(any()));
      expect(find.text('Open a drive'), findsNothing,
          reason: 'no dialog either');
    });

    testWidgets(
        'Welcome back drawn early takes the password, and sends it once the '
        'check is in', (tester) async {
      var ready = false;
      late StateSetter setReady;
      await pump(
        tester,
        StatefulBuilder(builder: (context, setState) {
          setReady = setState;
          return WelcomeBackView(
              key: const Key('welcomeBackView'), ready: ready);
        }),
      );
      bool disabled() => tester
          .widget<ArDriveButtonNew>(find.byKey(const Key('welcomeBackLogIn')))
          .isDisabled;

      await tester.enterText(find.byType(EditableText), 'secret');
      await tester.pump();
      expect(disabled(), isTrue);
      await tester.tap(find.byKey(const Key('welcomeBackLogIn')));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      verifyNever(() => loginBloc.add(any()));

      setReady(() => ready = true);
      await tester.pump();
      expect(disabled(), isFalse, reason: 'the typed password is kept');
      await tester.tap(find.byKey(const Key('welcomeBackLogIn')));
      expect(added().single, const UnlockUserWithPassword(password: 'secret'));
    });
  });

  group('Log in', () {
    Widget logIn({bool ar = false, bool eth = false, bool sol = false}) =>
        LogInView(
          isArConnectAvailable: ar,
          isMetamaskAvailable: eth,
          isSolanaAvailable: sol,
        );

    testWidgets('says what it is for, and offers the phrase or keyfile',
        (tester) async {
      await pump(tester, logIn());
      expect(find.text('Log in'), findsOneWidget);
      expect(
          find.text('Use the account you made with ArDrive, '
              'or a wallet you already have.'),
          findsOneWidget);
      expect(find.text('Recovery phrase or keyfile'), findsOneWidget);
      expect(find.text('or a browser wallet'), findsNothing,
          reason: 'no wallet is installed, so none is offered');
      expect(find.byType(LogInOption), findsOneWidget);
    });

    testWidgets('offers only the wallets that are installed', (tester) async {
      await pump(tester, logIn(ar: true, eth: true));
      expect(find.text('or a browser wallet'), findsOneWidget);
      expect(find.text('Wander'), findsOneWidget);
      expect(find.text('MetaMask'), findsOneWidget);
      expect(find.text('Phantom or Solflare'), findsNothing);

      await pump(tester, logIn(sol: true));
      expect(find.text('Phantom or Solflare'), findsOneWidget);
      expect(find.text('Wander'), findsNothing);
    });

    testWidgets('each option and link does what it says', (tester) async {
      await pump(tester, logIn(ar: true, eth: true));
      await tester.tap(find.text('Recovery phrase or keyfile'));
      await tester.tap(find.text('Wander'));
      await tester.tap(find.text('MetaMask'));
      await tester.tap(find.byKey(const Key('logInBack')));
      await tester.tap(find.byKey(const Key('logInCreateAccount')));
      final events = added();
      expect(events[0], isA<EnterSeedPhrase>());
      expect(events[1], isA<AddWalletFromArConnect>());
      expect(events[2], isA<LoginWithMetamask>());
      expect(events[3], isA<ShowLanding>());
      // Sign up's choice, which offers a wallet if there is one, and whose
      // Back comes back here.
      expect(events[4], const StartSignUp(fromLogIn: true));
    });
  });

  group('Sign up with a wallet in the browser', () {
    Widget signUp({bool ar = false, bool eth = false, bool sol = false}) =>
        LogInView(
          signUp: true,
          isArConnectAvailable: ar,
          isMetamaskAvailable: eth,
          isSolanaAvailable: sol,
        );

    testWidgets('offers a new account first, then the wallets found',
        (tester) async {
      await pump(tester, signUp(ar: true, sol: true));
      expect(find.text('Create your account'), findsOneWidget);
      expect(find.text('Create an account'), findsOneWidget);
      expect(find.text('or use a wallet you already have'), findsOneWidget);
      expect(find.text('Wander'), findsOneWidget);
      expect(find.text('Phantom or Solflare'), findsOneWidget);
      expect(find.text('MetaMask'), findsNothing);
      expect(find.text('Recovery phrase or keyfile'), findsNothing);
      expect(
          find.textContaining('Already have an account?', findRichText: true),
          findsOneWidget);
      expect(find.byKey(const Key('signUpLogIn')), findsOneWidget);
      expect(
          tester.widget<ArDriveLink>(find.byKey(const Key('signUpLogIn'))).text,
          'Log in');
    });

    testWidgets('each row and link does what it says', (tester) async {
      await pump(tester, signUp(ar: true, eth: true));
      await tester.tap(find.text('Create an account'));
      await tester.tap(find.text('Wander'));
      await tester.tap(find.text('MetaMask'));
      await tester.tap(find.byKey(const Key('logInBack')));
      await tester.tap(find.byKey(const Key('signUpLogIn')));
      final events = added();
      expect(events[0], isA<CreateNewWallet>());
      expect(events[1], isA<AddWalletFromArConnect>());
      expect(events[2], isA<LoginWithMetamask>());
      expect(events[3], isA<ShowLanding>());
      expect(events[4], const SelectLoginFlow(existingUser: true));
    });

    testWidgets('Back returns to Log in when it came from there',
        (tester) async {
      await pump(
          tester,
          const LogInView(
            signUp: true,
            backToLogIn: true,
            isArConnectAvailable: true,
            isMetamaskAvailable: false,
            isSolanaAvailable: false,
          ));
      await tester.tap(find.byKey(const Key('logInBack')));
      expect(added().single, const SelectLoginFlow(existingUser: true));
    });

    test('the panel follows the flow', () {
      when(() => loginBloc.signUpFromLogIn).thenReturn(false);
      when(() => loginBloc.isArConnectAvailable).thenReturn(true);
      when(() => loginBloc.isMetamaskAvailable).thenReturn(false);
      when(() => loginBloc.isSolanaAvailable).thenReturn(false);
      final choice = loginPanelFor(
          const LoginInitial(
              isArConnectAvailable: true, existingUserFlow: false),
          loginBloc) as LogInView;
      expect(choice.signUp, isTrue);
      expect(choice.backToLogIn, isFalse);
      when(() => loginBloc.signUpFromLogIn).thenReturn(true);
      expect(
          (loginPanelFor(
                  const LoginInitial(
                      isArConnectAvailable: true, existingUserFlow: false),
                  loginBloc) as LogInView)
              .backToLogIn,
          isTrue);
      final logIn = loginPanelFor(
          const LoginInitial(
              isArConnectAvailable: true, existingUserFlow: true),
          loginBloc) as LogInView;
      expect(logIn.signUp, isFalse);
      expect(loginPanelFor(const LoginCreatingAccount(), loginBloc),
          isA<CreatingAccountView>());
    });
  });

  // Drawn on the first frame, the bento's pictures, slides and text took
  // seconds of main thread on a throttled phone, which the database's worker
  // waited for. The sign-in page holds still (TickerMode off) until its panel
  // is usable, and the bento waits with it.
  group('the bento while the page is held still', () {
    Future<void> pumpScaffold(WidgetTester tester,
        {required bool moving,
        required Size size,
        bool nextFrame = true}) async {
      final preferences = _MockUserPreferencesRepository();
      when(() => preferences.watch())
          .thenAnswer((_) => const Stream<UserPreferences>.empty());
      when(() => preferences.currentPreferences).thenReturn(null);
      when(() => loginBloc.isArConnectAvailable).thenReturn(false);
      when(() => loginBloc.isMetamaskAvailable).thenReturn(false);
      when(() => loginBloc.isSolanaAvailable).thenReturn(false);
      final payments = _MockPaymentService();
      when(() => payments.getUsdPerGiB()).thenAnswer((_) async => 23.69);
      whenListen(loginBloc, const Stream<LoginState>.empty(),
          initialState: const LoginLanding());
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MultiBlocProvider(
          providers: [
            BlocProvider<LoginBloc>.value(value: loginBloc),
            BlocProvider<ProfileNameBloc>.value(value: profileNameBloc),
            RepositoryProvider<UserPreferencesRepository>.value(
                value: preferences),
            RepositoryProvider<PaymentService>.value(value: payments),
            BlocProvider<ThemeSwitcherBloc>(
              create: (_) =>
                  ThemeSwitcherBloc(userPreferencesRepository: preferences),
            ),
          ],
          child: ArDriveApp(
            builder: (context) => MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: TickerMode(
                enabled: moving,
                child: const LoginPageScaffold(loginState: LoginLanding()),
              ),
            ),
          ),
        ),
      );
      if (nextFrame) await tester.pump();
    }

    testWidgets('on a desktop, a plain surface until the page moves',
        (tester) async {
      await pumpScaffold(tester, moving: false, size: const Size(1440, 900));
      expect(find.byKey(const Key('bentoPlaceholder')), findsOneWidget);
      expect(find.byType(TilesView), findsNothing);

      await pumpScaffold(tester,
          moving: true, size: const Size(1440, 900), nextFrame: false);
      // The frame that makes the panel usable first, the bento in the next.
      expect(find.byType(TilesView), findsNothing);
      await tester.pump();
      expect(find.byKey(const Key('bentoPlaceholder')), findsNothing);
      expect(find.byType(TilesView), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('on a phone, nothing below the panel until the page moves',
        (tester) async {
      await pumpScaffold(tester, moving: false, size: const Size(390, 844));
      await tester.pump();
      expect(find.byType(TilesView), findsNothing);

      await pumpScaffold(tester, moving: true, size: const Size(390, 844));
      await tester.pump();
      expect(find.byType(TilesView), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('the get-started link', () {
    Future<void> pumpPage(WidgetTester tester, LoginState state) async {
      final preferences = _MockUserPreferencesRepository();
      when(() => preferences.watch())
          .thenAnswer((_) => const Stream<UserPreferences>.empty());
      when(() => preferences.currentPreferences).thenReturn(null);
      when(() => loginBloc.isArConnectAvailable).thenReturn(true);
      when(() => loginBloc.isMetamaskAvailable).thenReturn(false);
      when(() => loginBloc.isSolanaAvailable).thenReturn(false);
      when(() => loginBloc.existingUserFlow).thenReturn(false);
      when(() => loginBloc.signUpFromLogIn).thenReturn(false);
      final profile = MockProfileCubit();
      when(() => profile.presence).thenReturn(ProfilePresence.absent);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MultiBlocProvider(
          providers: [
            BlocProvider<LoginBloc>.value(value: loginBloc),
            BlocProvider<ProfileNameBloc>.value(value: profileNameBloc),
            BlocProvider<ProfileCubit>.value(value: profile),
            RepositoryProvider<UserPreferencesRepository>.value(
                value: preferences),
            BlocProvider<ThemeSwitcherBloc>(
              create: (_) =>
                  ThemeSwitcherBloc(userPreferencesRepository: preferences),
            ),
          ],
          child: ArDriveApp(
            builder: (context) => MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: LoginPageScaffold(
                isGettingStartedLoading: !gettingStartedReady(state),
                loginState: state,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('shows the choice, not a spinner, when a wallet is found',
        (tester) async {
      const choice =
          LoginInitial(isArConnectAvailable: true, existingUserFlow: false);
      whenListen(loginBloc, const Stream<LoginState>.empty(),
          initialState: choice);
      await pumpPage(tester, choice);
      expect(find.text('Create your account'), findsOneWidget);
      expect(find.text('Wander'), findsOneWidget);
    });

    testWidgets('goes to Creating, with no word about wallets, when none is',
        (tester) async {
      const creating = LoginCreatingAccount();
      whenListen(loginBloc, const Stream<LoginState>.empty(),
          initialState: creating);
      await pumpPage(tester, creating);
      expect(
          find.textContaining('This can take up to a minute'), findsOneWidget);
      expect(find.textContaining('No wallet found'), findsNothing);
    });

    test('waits only while the account check runs', () {
      expect(gettingStartedReady(LoginLoading()), isFalse);
      expect(
          gettingStartedReady(const LoginInitial(
              isArConnectAvailable: true, existingUserFlow: false)),
          isTrue);
    });
  });

  testWidgets(
      'Creating your account says how long and why it is safe, and nothing '
      'about wallets', (tester) async {
    await pump(tester, const CreatingAccountView());
    expect(
        find.text('This can take up to a minute. Your account key is made '
            'here on your device, so it never leaves it.'),
        findsOneWidget);
    expect(find.text('Keep this tab open.'), findsOneWidget);
    expect(find.textContaining('No wallet found'), findsNothing);
  });

  testWidgets('Sign up on the first panel starts sign-up', (tester) async {
    when(() => loginBloc.anyWalletDetected).thenReturn(false);
    await pump(tester, const LandingView());
    await tester.tap(find.text('Sign up'));
    expect(added().single, isA<StartSignUp>());
  });

  group('Enter your recovery phrase', () {
    Future<void> enter(WidgetTester tester, String phrase) async {
      await tester.enterText(find.byType(EditableText), phrase);
      await tester.tap(find.byKey(const Key('phraseContinue')));
      await tester.pump();
    }

    testWidgets(
        'the phrase is a secret but not a password: hidden on screen and '
        'to screen readers, and never suggested or corrected', (tester) async {
      final handle = tester.ensureSemantics();
      await pump(tester, const EnterRecoveryPhraseView());
      await tester.enterText(find.byType(EditableText), 'river lantern');
      await tester.pump();

      final field = tester.widget<EditableText>(find.byType(EditableText));
      expect(field.obscureText, isFalse,
          reason: 'a password field has the browser offer to save it');
      expect(field.maxLines, greaterThan(1));
      expect(field.autocorrect, isFalse);
      expect(field.enableSuggestions, isFalse);
      expect(field.autofillHints, anyOf(isNull, isEmpty));

      String value() => tester.getSemantics(find.byType(EditableText)).value;
      expect(value(), isNot(contains('river')));
      expect(value(), '\u2022' * 'river lantern'.length);
      final span = field.controller.buildTextSpan(
          context: tester.element(find.byType(EditableText)),
          style: const TextStyle(color: Color(0xFF000000)),
          withComposing: false);
      expect(span.style!.color!.opacity, 0, reason: 'only the blur is drawn');
      expect(
          Shadow.convertRadiusToSigma(span.style!.shadows!.single.blurRadius),
          closeTo(secretBlurSigma, 0.01),
          reason: 'the shared secret blur');
      expect(secretBlurSigma, greaterThanOrEqualTo(10),
          reason: 'blurred too strongly to read a word');

      await tester.tap(find.byKey(const Key('phraseShow')));
      await tester.pump();
      expect(find.text('Hide'), findsOneWidget);
      expect(value(), 'river lantern');
      handle.dispose();
    });

    testWidgets('says what is wrong with a phrase, and sends none',
        (tester) async {
      await pump(tester, const EnterRecoveryPhraseView());
      await enter(tester, '');
      expect(find.text('Enter your 12 words.'), findsOneWidget);
      await enter(tester, 'abandon abandon abandon');
      expect(find.text('Enter every word of your recovery phrase.'),
          findsOneWidget);
      await enter(tester, List.filled(12, 'abandon').join(' '));
      expect(find.text("That isn't a recovery phrase. Check each word."),
          findsOneWidget);
      verifyNever(() => loginBloc.add(any()));
    });

    testWidgets('sends a valid phrase as one line of lower-case words',
        (tester) async {
      final phrase = bip39.generateMnemonic();
      await pump(tester, const EnterRecoveryPhraseView());
      await enter(tester, '  ${phrase.toUpperCase().replaceAll(' ', '   ')}\n');
      final sent = added().single as AddWalletFromSeedPhraseLogin;
      expect(sent.mnemonic, phrase);
    });

    testWidgets('a file that is not a keyfile says so', (tester) async {
      final notes = await tester.runAsync(() => _file('my notes'));
      when(() => loginBloc.validateAndReturnWalletFile(any()))
          .thenAnswer((_) async => null);
      await pump(
          tester, EnterRecoveryPhraseView(pickKeyfile: () async => notes!));
      await tester.tap(find.byKey(const Key('phraseChooseKeyfile')));
      await tester.pump();
      expect(
          find.text("That file isn't a keyfile. Choose the keyfile you saved."),
          findsOneWidget);
      verifyNever(() => loginBloc.add(any()));
    });

    testWidgets('a file that cannot be read says so', (tester) async {
      final keyfile = await tester.runAsync(() => _file(getWalletString));
      when(() => loginBloc.validateAndReturnWalletFile(any()))
          .thenThrow(const KeyfileUnreadableException());
      await pump(
          tester, EnterRecoveryPhraseView(pickKeyfile: () async => keyfile!));
      await tester.tap(find.byKey(const Key('phraseChooseKeyfile')));
      await tester.pump();
      expect(find.text("Couldn't read that file. Try again."), findsOneWidget);
      expect(find.textContaining("isn't a keyfile"), findsNothing);
      verifyNever(() => loginBloc.add(any()));
    });

    testWidgets('a keyfile goes on to the password, with the wallet it read',
        (tester) async {
      final keyfile = await tester.runAsync(() => _file(getWalletString));
      final wallet = getTestWallet();
      when(() => loginBloc.validateAndReturnWalletFile(any()))
          .thenAnswer((_) async => wallet);
      await pump(
          tester, EnterRecoveryPhraseView(pickKeyfile: () async => keyfile!));
      await tester.tap(find.byKey(const Key('phraseChooseKeyfile')));
      await tester.pump();
      final sent = added().single as AddWalletFile;
      expect(sent.wallet, same(wallet));
    });

    testWidgets('closing the file picker does nothing', (tester) async {
      await pump(
          tester,
          EnterRecoveryPhraseView(
              pickKeyfile: () async => throw ActionCanceledException()));
      await tester.tap(find.byKey(const Key('phraseChooseKeyfile')));
      await tester.pump();
      expect(find.textContaining("isn't a keyfile"), findsNothing);
      verifyNever(() => loginBloc.add(any()));
    });

    testWidgets('Back goes to Log in', (tester) async {
      await pump(tester, const EnterRecoveryPhraseView());
      await tester.tap(find.byKey(const Key('phraseBack')));
      expect(added().single, const SelectLoginFlow(existingUser: true));
    });
  });

  group('the phrase panel on a narrow phone with the keyboard up', () {
    for (final size in const [Size(360, 640), Size(375, 667)]) {
      testWidgets('fits at ${size.width.toInt()} wide, error showing',
          (tester) async {
        final preferences = _MockUserPreferencesRepository();
        when(() => preferences.watch())
            .thenAnswer((_) => const Stream<UserPreferences>.empty());
        when(() => preferences.currentPreferences).thenReturn(null);
        whenListen(loginBloc, const Stream<LoginState>.empty(),
            initialState: const LoginEnterRecoveryPhrase());
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        tester.view.viewInsets = const FakeViewPadding(bottom: 300);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MultiBlocProvider(
            providers: [
              BlocProvider<LoginBloc>.value(value: loginBloc),
              BlocProvider<ProfileNameBloc>.value(value: profileNameBloc),
              RepositoryProvider<UserPreferencesRepository>.value(
                  value: preferences),
              BlocProvider<ThemeSwitcherBloc>(
                create: (_) =>
                    ThemeSwitcherBloc(userPreferencesRepository: preferences),
              ),
            ],
            child: ArDriveApp(
              builder: (context) => const MaterialApp(
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: LoginPageScaffold(loginState: LoginEnterRecoveryPhrase()),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        final continueButton = find.byKey(const Key('phraseContinue'));
        await tester.ensureVisible(continueButton);
        await tester.tap(continueButton);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull,
            reason: 'the panel must scroll, not overflow');
        expect(find.text('Enter your 12 words.'), findsOneWidget);

        final keyfile = find.byKey(const Key('phraseChooseKeyfile'));
        await tester.ensureVisible(keyfile);
        await tester.pumpAndSettle();
        expect(tester.getRect(keyfile).bottom,
            lessThanOrEqualTo(size.height - 300));
      });
    }
  });

  group('Approve in your wallet', () {
    final cases = {
      BrowserWallet.wander: 'Wander',
      BrowserWallet.metamask: 'MetaMask',
      BrowserWallet.phantom: 'Phantom',
      BrowserWallet.solflare: 'Solflare',
    };
    for (final MapEntry(key: wallet, value: name) in cases.entries) {
      testWidgets('names $name', (tester) async {
        await pump(
            tester,
            WalletWaitView(
                wallet: wallet, request: BrowserWalletRequest.connect));
        expect(find.text('Approve in $name'), findsOneWidget);
        expect(
            find.text('$name asks you to connect to ArDrive. '
                'Approve it there to continue.'),
            findsOneWidget);
      });
    }

    testWidgets('says when it is a sign in rather than a connection',
        (tester) async {
      await pump(
          tester,
          const WalletWaitView(
              wallet: BrowserWallet.phantom,
              request: BrowserWalletRequest.signIn));
      expect(
          find.text('Phantom asks you to sign in to ArDrive. '
              'Approve it there to continue.'),
          findsOneWidget);
    });

    testWidgets('another Solana wallet is "your wallet"', (tester) async {
      await pump(
          tester,
          const WalletWaitView(
              wallet: BrowserWallet.otherSolana,
              request: BrowserWalletRequest.connect));
      expect(find.text('Approve in your wallet'), findsOneWidget);
    });

    testWidgets('Cancel cancels', (tester) async {
      await pump(
          tester,
          const WalletWaitView(
              wallet: BrowserWallet.wander,
              request: BrowserWalletRequest.connect));
      await tester.tap(find.byKey(const Key('walletWaitCancel')));
      expect(added().single, isA<CancelWalletLogin>());
    });
  });

  group('Welcome back', () {
    testWidgets('unlocks with the password', (tester) async {
      await pump(tester, const WelcomeBackView());
      expect(find.text('Welcome back'), findsOneWidget);
      expect(find.text('Enter your password to open your drives.'),
          findsOneWidget);
      bool disabled() => tester
          .widget<ArDriveButtonNew>(find.byKey(const Key('welcomeBackLogIn')))
          .isDisabled;
      expect(disabled(), isTrue);
      await tester.enterText(find.byType(EditableText), 'secret');
      await tester.pump();
      expect(disabled(), isFalse);
      await tester.tap(find.byKey(const Key('welcomeBackLogIn')));
      expect(added().single, const UnlockUserWithPassword(password: 'secret'));
    });

    const address = 'iKryOeZQMONi2965nKz528htMMN_sB0123456789oRjA';

    testWidgets('says which account it unlocks', (tester) async {
      when(() => auth.getWalletAddress()).thenAnswer((_) async => address);
      await pump(tester, const WelcomeBackView());
      await tester.pump();
      expect(find.text('iKryOe...oRjA'), findsOneWidget);
      verify(() =>
              profileNameBloc.add(const LoadProfileNameBeforeLogin(address)))
          .called(1);
    });

    testWidgets('and its ArNS name, once loaded', (tester) async {
      when(() => auth.getWalletAddress()).thenAnswer((_) async => address);
      whenListen(
        profileNameBloc,
        const Stream<ProfileNameState>.empty(),
        initialState: const ProfileNameLoaded(
            PrimaryNameDetails(primaryName: 'arie'), address),
      );
      await pump(tester, const WelcomeBackView());
      await tester.pump();
      expect(find.text('arie'), findsOneWidget);
      expect(find.text('iKryOe...oRjA'), findsOneWidget);
    });

    Future<void> pumpWithName(WidgetTester tester, String? logo) async {
      when(() => auth.getWalletAddress()).thenAnswer((_) async => address);
      whenListen(
        profileNameBloc,
        const Stream<ProfileNameState>.empty(),
        initialState: ProfileNameLoaded(
            PrimaryNameDetails(primaryName: 'arie', logo: logo), address),
      );
      await pump(tester, const WelcomeBackView());
      await tester.pump();
    }

    Finder logoImage(String url) => find.byWidgetPredicate((w) =>
        w is Image &&
        w.image is NetworkImage &&
        (w.image as NetworkImage).url == url);

    testWidgets('shows the ArNS logo as the account picture', (tester) async {
      await pumpWithName(tester, 'abc123txid');
      final avatar = find.byKey(const Key('welcomeBackAvatar'));
      expect(avatar, findsOneWidget);
      expect(tester.getSize(avatar), const Size(56, 56));
      expect(
          find.ancestor(
              of: logoImage('https://turbo-gateway.com/abc123txid'),
              matching: find.byType(ClipOval)),
          findsOneWidget);
      expect(logoImage('https://turbo-gateway.com/abc123txid'), findsOneWidget);
    });

    testWidgets('takes a logo URL as it is', (tester) async {
      await pumpWithName(tester, 'https://example.com/a.png');
      expect(logoImage('https://example.com/a.png'), findsOneWidget);
    });

    testWidgets('shows the wallet avatar when the name has no logo',
        (tester) async {
      await pumpWithName(tester, null);
      final avatar = find.byKey(const Key('welcomeBackAvatar'));
      expect(find.descendant(of: avatar, matching: find.byType(Image)),
          findsNothing);
      expect(
          tester
              .widget<WalletGradientAvatar>(find.descendant(
                  of: avatar, matching: find.byType(WalletGradientAvatar)))
              .address,
          address);
    });

    testWidgets('shows the wallet avatar while the name loads', (tester) async {
      when(() => auth.getWalletAddress()).thenAnswer((_) async => address);
      await pump(tester, const WelcomeBackView());
      await tester.pump();
      final avatar = find.byKey(const Key('welcomeBackAvatar'));
      expect(tester.getSize(avatar), const Size(56, 56));
      expect(
          find.descendant(
              of: avatar, matching: find.byType(WalletGradientAvatar)),
          findsOneWidget);
    });

    testWidgets('falls back to the wallet avatar when the logo fails',
        (tester) async {
      await pumpWithName(tester, 'abc123txid');
      // The test HTTP client answers 400, so the logo errors out.
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      await tester.pump();
      final avatar = find.byKey(const Key('welcomeBackAvatar'));
      expect(
          find.descendant(
              of: avatar, matching: find.byType(WalletGradientAvatar)),
          findsOneWidget);
    });

    testWidgets('the wallet unlock shows the picture too', (tester) async {
      when(() => auth.getWalletAddress()).thenAnswer((_) async => address);
      whenListen(
        loginBloc,
        const Stream<LoginState>.empty(),
        initialState: const PromptWalletUnlock(wallet: BrowserWallet.wander),
      );
      await pump(tester, const WelcomeBackView());
      await tester.pump();
      expect(find.byKey(const Key('welcomeBackAvatar')), findsOneWidget);
    });

    testWidgets('says the password is being checked, then that it was wrong',
        (tester) async {
      whenListen(
        loginBloc,
        Stream<LoginState>.fromIterable(
            [LoginCheckingPassword(), LoginPasswordFailed()]),
        initialState: const PromptPassword(alreadyLoggedIn: true),
      );
      await pump(tester, const WelcomeBackView());
      expect(find.text('Invalid password. Please try again.'), findsOneWidget);

      await tester.enterText(find.byType(EditableText), 'again');
      await tester.pump();
      expect(find.text('Invalid password. Please try again.'), findsNothing,
          reason: 'typing again clears it');
    });

    testWidgets('shows that it is checking', (tester) async {
      whenListen(loginBloc, const Stream<LoginState>.empty(),
          initialState: LoginCheckingPassword());
      await pump(tester, const WelcomeBackView());
      expect(find.text('Checking your password...'), findsOneWidget);
    });

    testWidgets(
        'Use a different account forgets this one after asking, '
        'and keeps the page', (tester) async {
      await pump(tester, const WelcomeBackView());
      await tester.tap(find.byKey(const Key('welcomeBackDifferentAccount')));
      await tester.pumpAndSettle();
      expect(find.text('Use a different account?'), findsOneWidget);
      await tester.tap(find.text('Forget wallet'));
      await tester.pumpAndSettle();
      expect(added().single, isA<ForgetWallet>());
      expect(find.byType(WelcomeBackView), findsOneWidget,
          reason: 'only the dialog closes; the bloc moves the panel on');
    });
  });
}
