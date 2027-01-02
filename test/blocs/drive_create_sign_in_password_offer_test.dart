import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart'
    show DrivePrivacy;
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/locked_drives/domain/locked_drive.dart';
import 'package:ardrive/models/models.dart' show Drive;
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/upload_entry/presentation/first_upload.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/utils.dart';

class _MockDriveUnlocker extends Mock implements DriveUnlocker {}

class _FakeDriveTx extends Fake implements TransactionCommonMixin {}

const _strong = 'Velvet harbour 47 lanterns drift';

/// A keyfile, recovery phrase or generated account chose its password at
/// sign-in, and its first private drive would silently be made with it, for
/// good. Create drive offers "Use it" or "Choose a new one" then, and only
/// then: no private drive anywhere (Arweave included), and a password that
/// can be changed here. Anything unknown offers nothing.
void main() {
  late MockDriveDao driveDao;
  late MockProfileCubit profileCubit;
  late MockDrivesCubit drivesCubit;
  late DriveUnlockSession session;
  late _MockDriveUnlocker unlocker;
  late MockArweaveService arweave;
  late MockArDriveAuth auth;
  late String address;
  final oldKey = SecretKey([1, 2, 3]);
  final newKey = SecretKey([4, 5, 6]);

  setUpAll(() {
    registerFallbackValue(getTestWallet());
    registerFallbackValue(SecretKey([0]));
  });

  User user({String password = 'sign-in password', SecretKey? key}) => User(
        password: password,
        wallet: getTestWallet(),
        walletAddress: address,
        walletBalance: BigInt.from(10000001),
        cipherKey: key ?? oldKey,
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      );

  void signedInWith(String password) =>
      when(() => profileCubit.state).thenReturn(
          ProfileLoggedIn(user: user(password: password), useTurbo: false));

  void drives({
    List<Drive> userDrives = const [],
    List<LockedDrive> locked = const [],
  }) =>
      when(() => drivesCubit.state).thenReturn(DrivesLoadSuccess(
        selectedDriveId: null,
        userDrives: userDrives,
        sharedDrives: const [],
        drivesWithAlerts: const [],
        canCreateNewDrive: true,
        lockedDrives: locked,
      ));

  void onChain(Future<TransactionCommonMixin?> Function() answer) =>
      when(() => arweave.getFirstPrivateDriveTx(any(),
          maxRetries: any(named: 'maxRetries'))).thenAnswer((_) => answer());

  setUp(() async {
    address = await getTestWallet().getAddress();
    driveDao = MockDriveDao();
    profileCubit = MockProfileCubit();
    drivesCubit = MockDrivesCubit();
    session = DriveUnlockSession();
    unlocker = _MockDriveUnlocker();
    arweave = MockArweaveService();
    auth = MockArDriveAuth();
    when(() => unlocker.session).thenReturn(session);
    when(() => profileCubit.logoutIfWalletMismatch())
        .thenAnswer((_) async => false);
    when(() => auth.canReplaceSignInPassword()).thenAnswer((_) async => true);
    when(() => auth.replaceSignInPassword(any()))
        .thenAnswer((invocation) async {
      final replaced = user(
          password: invocation.positionalArguments.first as String,
          key: newKey);
      when(() => auth.currentUser).thenReturn(replaced);
      return replaced;
    });
    onChain(() async => null);
    signedInWith('sign-in password');
    drives();
    when(() => driveDao.createDrive(
          name: any(named: 'name'),
          ownerAddress: any(named: 'ownerAddress'),
          privacy: any(named: 'privacy'),
          wallet: any(named: 'wallet'),
          password: any(named: 'password'),
          signatureType: any(named: 'signatureType'),
          profileKey: any(named: 'profileKey'),
        )).thenThrow(Exception('stop here'));
  });

  DriveCreateCubit cubit({
    DrivePrivacy privacy = DrivePrivacy.private,
    bool withAuth = true,
  }) =>
      DriveCreateCubit(
        arweave: arweave,
        turboUploadService: DontUseUploadService(),
        driveDao: driveDao,
        profileCubit: profileCubit,
        drivesCubit: drivesCubit,
        privacy: privacy,
        driveUnlocker: unlocker,
        arDriveAuth: withAuth ? auth : null,
      );

  List<List<Object?>> created() => verify(() => driveDao.createDrive(
            name: any(named: 'name'),
            ownerAddress: any(named: 'ownerAddress'),
            privacy: any(named: 'privacy'),
            wallet: any(named: 'wallet'),
            password: captureAny(named: 'password'),
            signatureType: any(named: 'signatureType'),
            profileKey: captureAny(named: 'profileKey'),
          ))
      .captured
      .fold<List<List<Object?>>>(
          [],
          (pairs, value) => pairs.isEmpty || pairs.last.length == 2
              ? (pairs..add([value]))
              : (pairs..last.add(value)));

  void neverCreated() => verifyNever(() => driveDao.createDrive(
        name: any(named: 'name'),
        ownerAddress: any(named: 'ownerAddress'),
        privacy: any(named: 'privacy'),
        wallet: any(named: 'wallet'),
        password: any(named: 'password'),
        signatureType: any(named: 'signatureType'),
        profileKey: any(named: 'profileKey'),
      ));

  Drive drive(String privacy) => Drive(
        id: 'drive',
        rootFolderId: 'root',
        ownerAddress: address,
        name: 'drive',
        lastUpdated: DateTime(2026),
        dateCreated: DateTime(2026),
        privacy: privacy,
        isHidden: false,
      );

  group('offered', () {
    test(
        'to a password account with no private drive, once Arweave and the '
        'profile have answered; checking until then', () async {
      final create = cubit();
      expect(create.signInPasswordOffer, isNull,
          reason: 'nothing is offered before it is checked');

      final check = create.checkSignInPasswordOffer();
      expect(create.signInPasswordOffer, SignInPasswordOffer.checking);
      await check;

      expect(create.signInPasswordOffer, SignInPasswordOffer.offered);
      expect(create.drivePasswordAsk, isNull,
          reason: 'Use it makes the drive the way it always was');
      await create.close();
    });

    test('with only public drives', () async {
      drives(userDrives: [drive(DrivePrivacyTag.public)]);
      final create = cubit();
      await create.checkSignInPasswordOffer();

      expect(create.signInPasswordOffer, SignInPasswordOffer.offered);
      await create.close();
    });
  });

  group('not offered', () {
    Future<SignInPasswordOffer?> offerAfterCheck(
        DriveCreateCubit create) async {
      await create.checkSignInPasswordOffer();
      final offer = create.signInPasswordOffer;
      await create.close();
      return offer;
    }

    test('with a private drive listed', () async {
      drives(userDrives: [drive(DrivePrivacyTag.private)]);
      expect(await offerAfterCheck(cubit()), isNull);
      verifyNever(() => arweave.getFirstPrivateDriveTx(any(),
          maxRetries: any(named: 'maxRetries')));
    });

    test('with a locked private drive', () async {
      drives(locked: [
        LockedDrive(
          driveId: 'locked',
          ownerAddress: address,
          signatureType: DriveSignatureType.v2,
          lastUpdated: DateTime(2026),
        ),
      ]);
      expect(await offerAfterCheck(cubit()), isNull);
    });

    test('while the drive list has not loaded', () async {
      when(() => drivesCubit.state).thenReturn(DrivesLoadInProgress());
      expect(await offerAfterCheck(cubit()), isNull);
    });

    test('when Arweave has a private drive the list does not show yet',
        () async {
      onChain(() async => _FakeDriveTx());
      expect(await offerAfterCheck(cubit()), isNull);
    });

    test('when Arweave does not answer: unknown is never an offer', () async {
      onChain(() async => throw Exception('gateway down'));
      expect(await offerAfterCheck(cubit()), isNull);
    });

    test('when the password cannot be changed here (a second tab, say)',
        () async {
      when(() => auth.canReplaceSignInPassword())
          .thenAnswer((_) async => false);
      expect(await offerAfterCheck(cubit()), isNull);
    });

    test('when asking whether it can be changed fails', () async {
      when(() => auth.canReplaceSignInPassword())
          .thenAnswer((_) async => throw StateError('db'));
      expect(await offerAfterCheck(cubit()), isNull);
    });

    test('for a public drive', () async {
      expect(
          await offerAfterCheck(cubit(privacy: DrivePrivacy.public)), isNull);
    });

    test('when the sign-in password opened none of their drives', () async {
      session.setSignInPasswordProven(address, false);
      expect(await offerAfterCheck(cubit()), isNull);
    });

    test('without the auth to change it (the sign-up My files)', () async {
      expect(await offerAfterCheck(cubit(withAuth: false)), isNull);
    });

    test(
        'to a browser wallet account: it still sets a drive password, '
        'unchanged', () async {
      signedInWith('');
      final create = cubit();
      await create.checkSignInPasswordOffer();

      expect(create.signInPasswordOffer, isNull);
      expect(create.drivePasswordAsk, DrivePasswordAsk.set);
      verifyNever(() => auth.canReplaceSignInPassword());
      await create.close();
    });
  });

  group('Choose a new one', () {
    test(
        'replaces the sign-in password first, then makes the drive with it '
        'and the new profile key', () async {
      final create = cubit();
      await create.checkSignInPasswordOffer();

      await create.submit('Photos', newSignInPassword: _strong);

      verify(() => auth.replaceSignInPassword(_strong)).called(1);
      final made = created();
      expect(made, hasLength(1));
      expect(made.single[0], _strong);
      expect(made.single[1], same(newKey));
      await create.close();
    });

    test('Use it makes the drive with the sign-in password, changing nothing',
        () async {
      final create = cubit();
      await create.checkSignInPasswordOffer();

      await create.submit('Photos');

      verifyNever(() => auth.replaceSignInPassword(any()));
      expect(created().single, ['sign-in password', same(oldKey)]);
      await create.close();
    });

    test(
        'a password that cannot be saved makes no drive, and says so in the '
        'dialog', () async {
      when(() => auth.replaceSignInPassword(any()))
          .thenAnswer((_) async => throw StateError('disk full'));
      final create = cubit();
      await create.checkSignInPasswordOffer();

      await create.submit('Photos', newSignInPassword: _strong);

      neverCreated();
      expect(
        create.state,
        const DriveCreateFailure(
          privacy: DrivePrivacy.private,
          signInPasswordNotReplaced: true,
        ),
      );
      await create.close();
    });

    test(
        'a drive that fails after the password changed says the password '
        'changed; the offer is gone, and Try again makes the drive with the '
        'new password', () async {
      final create = cubit();
      await create.checkSignInPasswordOffer();

      await create.submit('Photos', newSignInPassword: _strong);

      expect(
        create.state,
        const DriveCreateFailure(
          privacy: DrivePrivacy.private,
          signInPasswordChanged: true,
        ),
      );
      expect(create.signInPasswordOffer, isNull);

      // The profile follows the auth stream to the new password.
      when(() => profileCubit.state).thenReturn(ProfileLoggedIn(
          user: user(password: _strong, key: newKey), useTurbo: false));
      await create.submit('Photos');

      verify(() => auth.replaceSignInPassword(any())).called(1);
      final made = created();
      expect(made, hasLength(2));
      expect(made.last[0], _strong);
      expect(made.last[1], same(newKey));
      expect(
        create.state,
        const DriveCreateFailure(privacy: DrivePrivacy.private),
        reason: 'this try changed no password',
      );
      await create.close();
    });

    test('a drive that fails with no password change says nothing about one',
        () async {
      final create = cubit();
      await create.checkSignInPasswordOffer();

      await create.submit('Photos');

      expect(create.state,
          const DriveCreateFailure(privacy: DrivePrivacy.private));
      await create.close();
    });

    test(
        'withdrawn since the form looked: says so, and nothing is changed '
        'or made', () async {
      final create = cubit();
      await create.checkSignInPasswordOffer();
      expect(create.signInPasswordOffer, SignInPasswordOffer.offered);
      // A private drive of theirs turns up while the breach check runs.
      drives(userDrives: [drive(DrivePrivacyTag.private)]);

      await create.submit('Photos', newSignInPassword: _strong);

      expect(
        create.state,
        const DriveCreateFailure(
          privacy: DrivePrivacy.private,
          signInPasswordOfferWithdrawn: true,
        ),
      );
      verifyNever(() => auth.replaceSignInPassword(any()));
      neverCreated();
      await create.close();
    });

    test('withdrawn during the wallet check: the password is not changed',
        () async {
      final create = cubit();
      await create.checkSignInPasswordOffer();
      when(() => profileCubit.logoutIfWalletMismatch()).thenAnswer((_) async {
        drives(userDrives: [drive(DrivePrivacyTag.private)]);
        return false;
      });

      await create.submit('Photos', newSignInPassword: _strong);

      expect((create.state as DriveCreateFailure).signInPasswordOfferWithdrawn,
          isTrue);
      verifyNever(() => auth.replaceSignInPassword(any()));
      neverCreated();
      await create.close();
    });

    test('is refused before Arweave has answered, and says so', () async {
      final create = cubit();

      await create.submit('Photos', newSignInPassword: _strong);

      expect((create.state as DriveCreateFailure).signInPasswordOfferWithdrawn,
          isTrue);
      verifyNever(() => auth.replaceSignInPassword(any()));
      neverCreated();
      await create.close();
    });

    test(
        'once replaced, a fresh check (another Create drive, or the first '
        "upload's) offers nothing, and the drive takes the new password",
        () async {
      // As ArDriveAuth does: once per session.
      var replacedOnce = false;
      when(() => auth.canReplaceSignInPassword())
          .thenAnswer((_) async => !replacedOnce);
      when(() => auth.replaceSignInPassword(any())).thenAnswer((i) async {
        replacedOnce = true;
        return user(
            password: i.positionalArguments.first as String, key: newKey);
      });
      final first = cubit();
      await first.checkSignInPasswordOffer();
      await first.submit('Photos', newSignInPassword: _strong);
      expect((first.state as DriveCreateFailure).signInPasswordChanged, isTrue);
      await first.close();
      // The profile follows the auth stream to the new password.
      when(() => profileCubit.state).thenReturn(ProfileLoggedIn(
          user: user(password: _strong, key: newKey), useTurbo: false));

      final again = cubit();
      await again.checkSignInPasswordOffer();
      expect(again.signInPasswordOffer, isNull);
      await again.close();

      final outcome = await makeFirstPrivateDrive(
        cubit: cubit(),
        askNewDrivePassword: () async => fail('not a browser wallet'),
        askPasswordChoice: (_) async => fail('offered a second time'),
      );
      expect(outcome, FirstUploadDrive.failed);
      verify(() => auth.replaceSignInPassword(any())).called(1);
      expect(created().last[0], _strong);
    });

    test('must meet the new-account rules', () async {
      final create = cubit();
      await create.checkSignInPasswordOffer();

      await expectLater(create.submit('Photos', newSignInPassword: 'short'),
          throwsArgumentError);
      verifyNever(() => auth.replaceSignInPassword(any()));
      neverCreated();
      await create.close();
    });
  });

  group('the first upload\'s My files', () {
    test('asks, and a new password replaces the sign-in one', () async {
      var asked = 0;
      final outcome = await makeFirstPrivateDrive(
        cubit: cubit(),
        askNewDrivePassword: () async => fail('not a browser wallet'),
        askPasswordChoice: (replace) async {
          asked++;
          // As the dialog does before it closes.
          expect(await replace(_strong), SignInPasswordReplacement.replaced);
          return (newPassword: _strong);
        },
      );

      expect(asked, 1);
      verify(() => auth.replaceSignInPassword(_strong)).called(1);
      expect(created().single[0], _strong);
      // The stubbed createDrive throws after the key is made: the password
      // did change, and the outcome says so.
      expect(outcome, FirstUploadDrive.passwordChangedNoDrive);
    });

    test('Cancel makes nothing', () async {
      final outcome = await makeFirstPrivateDrive(
        cubit: cubit(),
        askNewDrivePassword: () async => fail('not a browser wallet'),
        askPasswordChoice: (_) async => null,
      );

      expect(outcome, FirstUploadDrive.cancelled);
      neverCreated();
    });

    test(
        'a password that cannot be saved is said in the dialog, which stays; '
        'Cancel then makes nothing', () async {
      when(() => auth.replaceSignInPassword(any()))
          .thenAnswer((_) async => throw StateError('disk full'));
      SignInPasswordReplacement? said;
      final outcome = await makeFirstPrivateDrive(
        cubit: cubit(),
        askNewDrivePassword: () async => fail('not a browser wallet'),
        askPasswordChoice: (replace) async {
          said = await replace(_strong);
          return null;
        },
      );

      expect(said, SignInPasswordReplacement.failed);
      expect(outcome, FirstUploadDrive.cancelled);
      neverCreated();
    });

    test('with a private drive on Arweave, nothing is asked', () async {
      onChain(() async => _FakeDriveTx());
      final outcome = await makeFirstPrivateDrive(
        cubit: cubit(),
        askNewDrivePassword: () async => fail('not a browser wallet'),
        askPasswordChoice: (_) async => fail('not offered'),
      );

      expect(created().single[0], 'sign-in password');
      expect(outcome, FirstUploadDrive.failed);
    });
  });
}
