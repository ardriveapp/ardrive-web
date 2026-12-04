import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/activity_tracker.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart'
    show DrivePrivacy;
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/pages/app_router_delegate.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/upload_entry/presentation/first_upload.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:provider/provider.dart';

import '../test_utils/utils.dart';

class _MockDriveUnlocker extends Mock implements DriveUnlocker {}

class _MockRouter extends Mock implements AppRouterDelegate {}

const _strong = 'Velvet harbour 47 lanterns drift';

/// The first upload's "My files", for an account that signed in with a
/// password and chose a new one: what the person is told when it fails.
void main() {
  late MockDriveDao driveDao;
  late MockProfileCubit profileCubit;
  late MockDrivesCubit drivesCubit;
  late MockArweaveService arweave;
  late MockArDriveAuth auth;
  late _MockDriveUnlocker unlocker;
  late String address;

  setUpAll(() {
    registerFallbackValue(getTestWallet());
    registerFallbackValue(SecretKey([0]));
  });

  User user(String password) => User(
        password: password,
        wallet: getTestWallet(),
        walletAddress: address,
        walletBalance: BigInt.from(10000001),
        cipherKey: SecretKey([1, 2, 3]),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      );

  setUp(() async {
    address = await getTestWallet().getAddress();
    driveDao = MockDriveDao();
    profileCubit = MockProfileCubit();
    drivesCubit = MockDrivesCubit();
    arweave = MockArweaveService();
    auth = MockArDriveAuth();
    unlocker = _MockDriveUnlocker();
    when(() => unlocker.session).thenReturn(DriveUnlockSession());
    when(() => profileCubit.state).thenReturn(
        ProfileLoggedIn(user: user('sign-in password'), useTurbo: false));
    when(() => profileCubit.logoutIfWalletMismatch())
        .thenAnswer((_) async => false);
    when(() => drivesCubit.state).thenReturn(DrivesLoadSuccess(
      selectedDriveId: null,
      userDrives: const [],
      sharedDrives: const [],
      drivesWithAlerts: const [],
      canCreateNewDrive: true,
    ));
    when(() => drivesCubit.driveSelections)
        .thenAnswer((_) => const Stream.empty());
    when(() => arweave.getFirstPrivateDriveTx(any(),
        maxRetries: any(named: 'maxRetries'))).thenAnswer((_) async => null);
    when(() => auth.canReplaceSignInPassword()).thenAnswer((_) async => true);
    when(() => driveDao.createDrive(
          name: any(named: 'name'),
          ownerAddress: any(named: 'ownerAddress'),
          privacy: any(named: 'privacy'),
          wallet: any(named: 'wallet'),
          password: any(named: 'password'),
          signatureType: any(named: 'signatureType'),
          profileKey: any(named: 'profileKey'),
        )).thenThrow(Exception('Turbo is away'));
  });

  Future<void> upload(WidgetTester tester) async {
    late BuildContext context;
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
          home: BlocProvider<ProfileCubit>.value(
            value: profileCubit,
            child: Scaffold(
              body: Builder(builder: (c) {
                context = c;
                return const SizedBox();
              }),
            ),
          ),
        ),
      ),
    ));

    // Signing and hashing run on real async work, which the test clock
    // doesn't drive: the upload runs with real time, then the result is
    // drawn.
    await tester.runAsync(() async {
      await uploadIntoFirstDrive(
        context,
        router: _MockRouter(),
        drivesCubit: drivesCubit,
        isFolderUpload: false,
        openCreateDrive: () async {},
        newCubit: () => DriveCreateCubit(
          privacy: DrivePrivacy.private,
          arweave: arweave,
          turboUploadService: DontUseUploadService(),
          driveDao: driveDao,
          profileCubit: profileCubit,
          drivesCubit: drivesCubit,
          driveUnlocker: unlocker,
          arDriveAuth: auth,
        ),
        askNewDrivePassword: () async => fail('not a browser wallet'),
        // As the dialog does: it replaces before it closes, and stays open
        // (here: is cancelled) when that fails.
        askPasswordChoice: (replace) async =>
            await replace(_strong) == SignInPasswordReplacement.replaced
                ? (newPassword: _strong)
                : null,
      );
    });
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets(
      'My files failing after the new password was saved says the password '
      'is set', (tester) async {
    when(() => auth.replaceSignInPassword(any()))
        .thenAnswer((_) async => user(_strong));

    await upload(tester);

    expect(
        find.text(
            'Your new password is set. Something went wrong creating the drive. Try again.'),
        findsOneWidget);
    expect(find.text("Couldn't set up My files. Try again."), findsNothing);
  });

  testWidgets(
      'a new password that could not be saved makes nothing, and no toast '
      'talks of a drive (the dialog said it)', (tester) async {
    when(() => auth.replaceSignInPassword(any()))
        .thenAnswer((_) async => throw StateError('disk full'));

    await upload(tester);

    expect(find.textContaining('My files'), findsNothing);
    expect(find.textContaining('new password is set'), findsNothing);
    verifyNever(() => driveDao.createDrive(
          name: any(named: 'name'),
          ownerAddress: any(named: 'ownerAddress'),
          privacy: any(named: 'privacy'),
          wallet: any(named: 'wallet'),
          password: any(named: 'password'),
          signatureType: any(named: 'signatureType'),
          profileKey: any(named: 'profileKey'),
        ));
  });
}
