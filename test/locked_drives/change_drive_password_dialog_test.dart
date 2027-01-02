import 'dart:typed_data';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/authentication/password/breached_password.dart';
import 'package:ardrive/blocs/upload/models/upload_review_summary.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/domain/drive_password_change.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/presentation/change_drive_password_cubit.dart';
import 'package:ardrive/locked_drives/presentation/change_drive_password_dialog.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Selectable;
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../test_utils/utils.dart';

class _Change extends Mock implements DrivePasswordChange {}

class _CostReader extends Mock implements MetadataWriteCostReader {}

class _Tabs extends Mock implements DeviceTabs {}

class _Dao extends Mock implements DriveDao {}

DriveKeyChangeInProgress _savedChange(String driveId) =>
    DriveKeyChangeInProgress(
      driveId: driveId,
      key: DriveKeyVersion(
          '11111111-1111-4111-8111-111111111111', List.filled(32, 1)),
      record: SealedDriveKeyRecord(
          '11111111-1111-4111-8111-111111111111', Uint8List(12), Uint8List(48)),
      step: DriveKeyChangeStep.saved,
      createdAt: DateTime.utc(2026, 12, 7),
    );

class _BrowserWallet extends Mock implements ArConnectWallet {}

class _Drives extends Fake implements Selectable<Drive> {
  _Drives(this.drives);

  final List<Drive> drives;

  @override
  Future<List<Drive>> get() async => drives;
}

class _Breaches extends Fake implements BreachedPasswordCheck {
  @override
  Future<bool?> isBreached(String password) async => false;
}

const _address = 'owner-address';
const _strong = 'Velvet harbour 47 lanterns drift';

/// Change drive password, from Account and security.
Future<bool> _runsTrue() async => true;

void main() {
  late Database db;
  late _Dao dao;
  late _Change change;
  late MockArDriveAuth auth;
  late _CostReader costReader;
  late bool ownsDatabase;
  late Map<String, DriveKeyChangeResult> results;

  setUpAll(() {
    registerFallbackValue(getTestWallet());
    registerFallbackValue(BigInt.zero);
    registerFallbackValue(SecretKey([0]));
    registerFallbackValue(<String>[]);
    registerFallbackValue(_runsTrue);
  });

  setUp(() async {
    db = getTestDb();
    change = _Change();
    auth = MockArDriveAuth();
    costReader = _CostReader();
    ownsDatabase = true;
    results = {};

    for (final id in ['a', 'b']) {
      await db.into(db.drives).insert(DrivesCompanion.insert(
            id: id,
            rootFolderId: '$id-root',
            ownerAddress: _address,
            name: 'Drive $id',
            privacy: DrivePrivacyTag.private,
          ));
    }
    // Read here, outside the widget test's fake clock, which a real query
    // never finishes in.
    final drives = await db.driveDao.allDrives().get();
    dao = _Dao();
    when(() => dao.allDrives()).thenReturn(_Drives(drives));
    // Nothing left saved: a drive that failed didn't change.
    when(() => dao.hasKeyChange(any())).thenAnswer((_) async => false);
    when(() => dao.keyChange(any(), profileKey: any(named: 'profileKey')))
        .thenAnswer((_) async => null);
    // Remember on: a change still finishing is saved on disk.
    when(() =>
            dao.isKeyChangeOnDisk(any(), profileKey: any(named: 'profileKey')))
        .thenAnswer((_) async => true);
    // As the DAO does: runs only while every change is on disk.
    when(() => dao.whileKeyChangesOnDisk<bool>(any(),
        profileKey: any(named: 'profileKey'),
        run: any(named: 'run'))).thenAnswer((call) async {
      final key = call.namedArguments[#profileKey] as SecretKey;
      for (final id in call.positionalArguments.first as Iterable<String>) {
        if (!await dao.isKeyChangeOnDisk(id, profileKey: key)) return null;
      }
      return (call.namedArguments[#run] as Future<bool> Function())();
    });
    when(() => auth.currentUser).thenReturn(User(
      password: 'old-password',
      wallet: getTestWallet(),
      walletAddress: _address,
      walletBalance: BigInt.zero,
      cipherKey: SecretKey([1, 2, 3]),
      profileType: ProfileType.json,
      errorFetchingIOTokens: false,
    ));
    when(() => auth.canReplaceSignInPassword()).thenAnswer((_) async => true);
    when(() => auth.replaceSignInPassword(any()))
        .thenAnswer((_) async => auth.currentUser);
    when(() => costReader.read(
          itemSizes: any(named: 'itemSizes'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).thenAnswer((_) async => MetadataWriteCost(UploadReviewSummary(
          method: UploadMethod.turbo,
          isFree: true,
          priceUnavailable: false,
          isCovered: true,
          overFreeAllowance: false,
          offersPaymentChoice: false,
          usesLegacySelector: false,
          creditsCost: BigInt.zero,
          creditsBalance: BigInt.zero,
          usdCost: null,
          arCost: BigInt.zero,
        )));
    when(() => change.savedChangesAllow(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          newPassword: any(named: 'newPassword'),
          driveIds: any(named: 'driveIds'),
        )).thenAnswer((_) async => true);
    when(() => change.change(
          wallet: any(named: 'wallet'),
          profileKey: any(named: 'profileKey'),
          currentPassword: any(named: 'currentPassword'),
          newPassword: any(named: 'newPassword'),
          driveIds: any(named: 'driveIds'),
          headers: any(named: 'headers'),
          onSaved: any(named: 'onSaved'),
        )).thenAnswer((invocation) async {
      final ids = invocation.namedArguments[#driveIds] as List<String>;
      return {
        for (final id in ids) id: results[id] ?? DriveKeyChangeResult.done
      };
    });
  });

  tearDown(() => db.close());

  Future<void> open(WidgetTester tester,
      {Size size = const Size(1000, 1100)}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final cubit = ChangeDrivePasswordCubit(
      change: change,
      driveDao: dao,
      session: DriveUnlockSession(),
      auth: auth,
      costReader: costReader,
      tabs: _Tabs(),
      ownsDatabase: () => ownsDatabase,
    );
    addTearDown(cubit.close);
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<ActivityTracker>(
            create: (_) => ActivityTracker()),
        RepositoryProvider<ArDriveAuth>.value(value: auth),
      ],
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
          home: Scaffold(
            body: Center(
              child: BlocProvider.value(
                value: cubit,
                child: ChangeDrivePasswordDialog(breachCheck: _Breaches()),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Finder field(String key) => find.descendant(
      of: find.byKey(Key(key)), matching: find.byType(EditableText));

  Future<void> fill(WidgetTester tester,
      {String current = 'old-password'}) async {
    // The form scrolls in a short window, as the test's is.
    Future<void> type(String key, String text) async {
      await tester.ensureVisible(field(key));
      await tester.enterText(field(key), text);
    }

    await type('changeDrivePasswordCurrent', current);
    await type('newPassword', _strong);
    await type('confirmNewPassword', _strong);
    await tester.pumpAndSettle();
    final saved = find.byKey(const Key('changeDrivePasswordSaved'));
    await tester.ensureVisible(saved);
    await tester.pumpAndSettle();
    await tester.tap(saved);
    await tester.pumpAndSettle();
  }

  Future<void> submit(WidgetTester tester) async {
    await tester.tap(find.text('Change password'));
    // The cubit reads the database, which is real.
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
  }

  bool changeEnabled(WidgetTester tester) => tester
      .widget<ArDriveButtonNew>(find.ancestor(
          of: find.text('Change password'),
          matching: find.byType(ArDriveButtonNew)))
      .isDisabled
      .not;

  testWidgets(
      'asks for the current password and a new one, and says what changes',
      (tester) async {
    await open(tester);

    expect(find.text('Change drive password'), findsOneWidget);
    expect(find.text('Current password'), findsOneWidget);
    expect(find.text('New password'), findsOneWidget);
    expect(find.text('Confirm password'), findsOneWidget);
    expect(find.text('Suggest a strong password'), findsOneWidget);
    expect(
        find.text('Every drive the current password opens changes to the new '
            'one. Files already on Arweave stay readable with the old password '
            'and your wallet.'),
        findsOneWidget);
    expect(
        find.text('This also changes your sign-in password.'), findsOneWidget);
    expect(changeEnabled(tester), isFalse);

    await fill(tester);
    expect(changeEnabled(tester), isTrue);
  });

  testWidgets('a wallet account is not told its sign-in password changes',
      (tester) async {
    when(() => auth.currentUser).thenReturn(User(
      password: '',
      wallet: getTestWallet(),
      walletAddress: _address,
      walletBalance: BigInt.zero,
      cipherKey: SecretKey([1, 2, 3]),
      profileType: ProfileType.arConnect,
      errorFetchingIOTokens: false,
    ));
    await open(tester);
    expect(find.text('This also changes your sign-in password.'), findsNothing);
  });

  testWidgets(
      'in a short window the form scrolls under Change password, which stays '
      'in view', (tester) async {
    await open(tester, size: const Size(1000, 600));
    expect(tester.getRect(find.text('Change password')).bottom,
        lessThanOrEqualTo(600));
    await fill(tester);
    expect(tester.getRect(find.text('Change password')).bottom,
        lessThanOrEqualTo(600));
    expect(changeEnabled(tester), isTrue);
  });

  testWidgets('Change password waits for "I\'ve saved this password"',
      (tester) async {
    await open(tester);
    await tester.enterText(field('changeDrivePasswordCurrent'), 'old-password');
    await tester.enterText(field('newPassword'), _strong);
    await tester.enterText(field('confirmNewPassword'), _strong);
    await tester.pumpAndSettle();
    expect(changeEnabled(tester), isFalse);

    final saved = find.byKey(const Key('changeDrivePasswordSaved'));
    await tester.ensureVisible(saved);
    await tester.pumpAndSettle();
    await tester.tap(saved);
    await tester.pumpAndSettle();
    expect(changeEnabled(tester), isTrue);
  });

  testWidgets(
      'a different new password after "I\'ve saved this password" asks for '
      'it again; a retyped confirmation does not', (tester) async {
    await open(tester);
    await fill(tester);
    expect(changeEnabled(tester), isTrue);

    await tester.enterText(field('confirmNewPassword'), '${_strong}x');
    await tester.enterText(field('confirmNewPassword'), _strong);
    await tester.pumpAndSettle();
    expect(changeEnabled(tester), isTrue);

    await tester.enterText(field('newPassword'), '${_strong}2');
    await tester.enterText(field('confirmNewPassword'), '${_strong}2');
    await tester.pumpAndSettle();
    expect(changeEnabled(tester), isFalse);
  });

  testWidgets('every drive changed: the password, and signing in with it',
      (tester) async {
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Password changed'), findsOneWidget);
    expect(find.text('Sign in with the new password from now on.'),
        findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(find.text('OK'), findsOneWidget);
  });

  testWidgets(
      'every drive changed but the sign-in password could not: says to '
      'sign in with the old one', (tester) async {
    when(() => auth.replaceSignInPassword(any())).thenThrow(Exception('x'));
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Password changed'), findsOneWidget);
    expect(
        find.text('Your drives use the new password, but your sign-in '
            "password couldn't be changed. Sign in with the old one."),
        findsOneWidget);
    expect(
        find.text('Sign in with the new password from now on.'), findsNothing);
  });

  testWidgets('a wrong current password is said where it was typed',
      (tester) async {
    await open(tester);
    await fill(tester, current: 'typo');
    await submit(tester);

    expect(find.text('Wrong password'), findsOneWidget);
    expect(find.text('Current password'), findsOneWidget);

    await tester.enterText(field('changeDrivePasswordCurrent'), 'typo2');
    await tester.pumpAndSettle();
    expect(find.text('Wrong password'), findsNothing);
  });

  testWidgets('another tab owns the database: says what to do', (tester) async {
    ownsDatabase = false;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(
        find.text(
            "This tab can't save changes. Close any other ArDrive tabs, then "
            'reload this one.'),
        findsOneWidget);
  });

  testWidgets(
      'a drive that did not change is listed, the sign-in password stays, '
      'and Try again finishes it', (tester) async {
    results['b'] = DriveKeyChangeResult.notPosted;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text("Some drives didn't change"), findsOneWidget);
    expect(find.text('Drive b'), findsOneWidget);
    expect(find.text("Didn't change"), findsOneWidget);
    expect(find.text('Drive a'), findsNothing);
    expect(
        find.text('Your sign-in password stays the same until every drive '
            'has changed.'),
        findsOneWidget);

    results['b'] = DriveKeyChangeResult.done;
    await tester.tap(find.text('Try again'));
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(find.text('Password changed'), findsOneWidget);
  });

  testWidgets('drives still finishing: Almost done, and nothing to retry',
      (tester) async {
    results['b'] = DriveKeyChangeResult.waiting;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Almost done'), findsOneWidget);
    expect(find.text('Finishing'), findsOneWidget);
    expect(find.text('These finish on their own in a few minutes.'),
        findsOneWidget);
    expect(find.text('Sign in with the new password from now on.'),
        findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(find.text('OK'), findsOneWidget);
  });

  testWidgets(
      'drives still finishing and the sign-in password could not change: '
      'says to sign in with the old one', (tester) async {
    results['b'] = DriveKeyChangeResult.waiting;
    when(() => auth.replaceSignInPassword(any())).thenThrow(Exception('x'));
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Almost done'), findsOneWidget);
    expect(
        find.text("Your sign-in password couldn't be changed. Sign in with "
            'the old one.'),
        findsOneWidget);
    expect(
        find.text('Sign in with the new password from now on.'), findsNothing);
  });

  testWidgets(
      'a finishing change that left the disk before the sign-in password '
      'was replaced: the sign-in password waits', (tester) async {
    results['b'] = DriveKeyChangeResult.waiting;
    // On disk when first checked; moved to memory (a Forget) by the time
    // the password would be replaced.
    var checks = 0;
    when(() =>
            dao.isKeyChangeOnDisk(any(), profileKey: any(named: 'profileKey')))
        .thenAnswer((_) async => checks++ == 0);
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Almost done'), findsOneWidget);
    verifyNever(() => auth.replaceSignInPassword(any()));
    expect(
        find.text('Sign in with the new password from now on.'), findsNothing);
  });

  testWidgets(
      'drives still finishing in memory only: keep ArDrive open, and the '
      'sign-in password waits', (tester) async {
    when(() =>
            dao.isKeyChangeOnDisk(any(), profileKey: any(named: 'profileKey')))
        .thenAnswer((_) async => false);
    results['b'] = DriveKeyChangeResult.waiting;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(
        find.text('These finish in a few minutes. Keep ArDrive open until '
            'they do.'),
        findsOneWidget);
    expect(
        find.text('Sign in with the new password from now on.'), findsNothing);
  });

  testWidgets(
      'a post that failed after the change was saved is finishing, never '
      '"didn\'t change", and Try again posts it now', (tester) async {
    results['b'] = DriveKeyChangeResult.notPosted;
    when(() => dao.hasKeyChange('b')).thenAnswer((_) async => true);
    when(() => dao.keyChange('b', profileKey: any(named: 'profileKey')))
        .thenAnswer((_) async => _savedChange('b'));
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Almost done'), findsOneWidget);
    expect(find.text('Finishing'), findsOneWidget);
    expect(find.text("Didn't change"), findsNothing);
    // Nothing is on its way: a sync would wait the hour, Try again doesn't.
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets(
      'a saved change this profile key does not open never goes on: it '
      'didn\'t change, and the sign-in password stays', (tester) async {
    results['b'] = DriveKeyChangeResult.notPosted;
    when(() => dao.hasKeyChange('b')).thenAnswer((_) async => true);
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Finishing'), findsNothing);
    expect(find.text("Didn't change"), findsOneWidget);
    expect(
        find.text('Sign in with the new password from now on.'), findsNothing);
  });

  testWidgets('no drive changed: nothing says the others did', (tester) async {
    results['a'] = DriveKeyChangeResult.notPosted;
    results['b'] = DriveKeyChangeResult.notPosted;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text("Some drives didn't change"), findsOneWidget);
    expect(find.text('The others use the new password.'), findsNothing);
  });

  testWidgets('some drives changed: the others are said to use it',
      (tester) async {
    results['b'] = DriveKeyChangeResult.notPosted;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('The others use the new password.'), findsOneWidget);
  });

  testWidgets(
      'a browser wallet finishes here: Try again is offered for drives '
      'still finishing', (tester) async {
    when(() => auth.currentUser).thenReturn(User(
      password: '',
      wallet: _BrowserWallet(),
      walletAddress: _address,
      walletBalance: BigInt.zero,
      cipherKey: SecretKey([1, 2, 3]),
      profileType: ProfileType.arConnect,
      errorFetchingIOTokens: false,
    ));
    results['b'] = DriveKeyChangeResult.waiting;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Almost done'), findsOneWidget);
    expect(find.text('Try again in a minute to finish them.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('a drive with another password is listed as left alone',
      (tester) async {
    results['b'] = DriveKeyChangeResult.otherPassword;
    await open(tester);
    await fill(tester);
    await submit(tester);

    expect(find.text('Password changed'), findsOneWidget);
    expect(find.text("These use another password, so they weren't changed."),
        findsOneWidget);
    expect(find.text('Uses another password'), findsOneWidget);
  });
}

extension on bool {
  bool get not => !this;
}
