import 'dart:typed_data';
import 'dart:async';

import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/turbo/utils/get_signature_headers_for_turbo.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/locked_drives/data/sign_in_password_proof_store.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/arns/data/arns_pending_action_store.dart';
import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/daos/profile_dao.dart';
import 'package:ardrive/permanence/permanence_cache.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:ardrive/utils/metadata_cache.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:stash_memory/stash_memory.dart';

import '../test_utils/locked_drive_fixtures.dart' show MemoryKeyValueStore;
import '../test_utils/utils.dart';

class TransactionCommonMixinFake extends Fake
    implements TransactionCommonMixin {
  final Map<String, String> _tags = {};

  @override
  String get id => 'fake-drive-tx';

  void setTag(String name, String value) {
    _tags[name] = value;
  }

  @override
  List<TransactionCommonMixin$Tag> get tags => _tags.entries
      .map((e) => TransactionCommonMixin$Tag()
        ..name = e.key
        ..value = e.value)
      .toList();
}

final fakePrivateDriveV1 = TransactionCommonMixinFake()
  ..setTag(EntityTag.drivePrivacy, DrivePrivacyTag.private)
  ..setTag(EntityTag.driveId, 'some_drive_id')
  ..setTag(EntityTag.signatureType, DriveSignatureType.v1.toString());

/// A key value store over a map the test can look into.
class _KeptValues implements KeyValueStore {
  _KeptValues(this.values);

  final Map<String, String> values;

  @override
  Future<bool> putString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  String? getString(String key) => values[key];

  @override
  Future<bool> remove(String key) async {
    values.remove(key);
    return true;
  }

  @override
  Set<String> getKeys() => values.keys.toSet();

  @override
  Future<bool> putBool(String key, bool value) async => true;

  @override
  bool? getBool(String key) => null;
}

class MockDriveUnlocker extends Mock implements DriveUnlocker {}

class MockDeviceTabs extends Mock implements DeviceTabs {}

void main() {
  late ArDriveAuthImpl arDriveAuth;
  late MockArweaveService mockArweaveService;
  late MockUserRepository mockUserRepository;
  late MockArDriveCrypto mockArDriveCrypto;
  late MockBiometricAuthentication mockBiometricAuthentication;
  late MockSecureKeyValueStore mockSecureKeyValueStore;
  late MockArConnectService mockArConnectService;
  late MockDatabaseHelpers mockDatabaseHelpers;
  late MockDeviceTabs mockDeviceTabs;
  late MockDriveDao mockDriveDao;
  late MockDriveUnlocker mockDriveUnlocker;
  late MemoryKeyValueStore deviceStore;
  late SignInPasswordProofStore proofStore;
  late DriveUnlockSession unlockSession;

  final wallet = getTestWallet();

  /// The wallet's private drives, and what trying the password on them
  /// answers: opened, unless [failure] says otherwise.
  void privateDrivesAre(
    List<TransactionCommonMixin> txs, {
    DriveUnlockFailure? failure,
  }) {
    when(() => mockArweaveService.getUniqueUserDriveEntityTxs(any(),
        maxRetries: any(named: 'maxRetries'))).thenAnswer((_) async => txs);
    when(() => mockArweaveService.cachedUserDriveCreationTimes(any()))
        .thenReturn({});
    when(() => mockArweaveService.getEntityDataBytes(any(),
            configuredGatewayOnly: any(named: 'configuredGatewayOnly')))
        .thenAnswer((_) async => Uint8List(0));
    when(() => mockDriveUnlocker.tryPassword(
          wallet: any(named: 'wallet'),
          driveTx: any(named: 'driveTx'),
          data: any(named: 'data'),
          password: any(named: 'password'),
        )).thenAnswer((_) async => failure == null
        ? DriveKeyAttempt.opened(
            key: DriveKey(SecretKey([]), true),
            entity: DriveEntity(id: 'some_id', rootFolderId: 'some_id'),
          )
        : DriveKeyAttempt.failed(failure));
  }

  setUp(() async {
    mockArweaveService = MockArweaveService();
    mockUserRepository = MockUserRepository();
    mockArDriveCrypto = MockArDriveCrypto();
    mockBiometricAuthentication = MockBiometricAuthentication();
    mockSecureKeyValueStore = MockSecureKeyValueStore();
    mockArConnectService = MockArConnectService();
    mockDatabaseHelpers = MockDatabaseHelpers();
    mockDriveUnlocker = MockDriveUnlocker();
    deviceStore = MemoryKeyValueStore();
    proofStore = SignInPasswordProofStore(store: () async => deviceStore);

    final metadataCache = await MetadataCache.fromCacheStore(
      await newMemoryCacheStore(),
    );

    mockDeviceTabs = MockDeviceTabs();
    mockDriveDao = MockDriveDao();
    when(() => mockDatabaseHelpers.driveDao).thenReturn(mockDriveDao);
    when(() => mockDriveDao.detachForgottenDrives())
        .thenAnswer((_) async => []);
    when(() => mockDatabaseHelpers.wipeAfterSignOut())
        .thenAnswer((_) async => []);
    when(() => mockDatabaseHelpers.clearOlderCopies())
        .thenAnswer((_) async => false);
    // A profile is saved unless a test says otherwise: logout does nothing
    // without one.
    when(() => mockUserRepository.hasUser()).thenAnswer((_) async => true);

    arDriveAuth = ArDriveAuthImpl(
      arweave: mockArweaveService,
      userRepository: mockUserRepository,
      crypto: mockArDriveCrypto,
      databaseHelpers: mockDatabaseHelpers,
      arConnectService: mockArConnectService,
      biometricAuthentication: mockBiometricAuthentication,
      secureKeyValueStore: mockSecureKeyValueStore,
      metadataCache: metadataCache,
      driveUnlocker: mockDriveUnlocker,
      deviceTabs: mockDeviceTabs,
      signInPasswordProofStore: proofStore,
    );

    registerFallbackValue(wallet);
    registerFallbackValue(fakePrivateDriveV1);
    when(() => mockDriveUnlocker.session)
        .thenReturn(unlockSession = DriveUnlockSession());
    // Sign-out clears the session and the key-record listing together.
    when(() => mockDriveUnlocker.clear())
        .thenAnswer((_) => unlockSession.clear());
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(DriveEntity(
      id: 'some_id',
      rootFolderId: 'some_id',
    ));

    when(() => mockArConnectService.checkPermissions()).thenAnswer(
      (invocation) => Future.value(true),
    );
    when(() => mockArConnectService.isExtensionPresent()).thenAnswer(
      (invocation) => true,
    );
    when(() => mockArConnectService.disconnect()).thenAnswer(
      (invocation) => Future.value(null),
    );
  });

  group('ArDriveAuth', () {
    group('isUserLoggedIn method', () {
      test('Should return true when user is logged in', () async {
        when(() => mockUserRepository.hasUser()).thenAnswer((_) async => true);
        final isLoggedIn = await arDriveAuth.isUserLoggedIn();

        expect(isLoggedIn, true);
      });

      test('Should return false when user is not logged in', () async {
        when(() => mockUserRepository.hasUser()).thenAnswer((_) async => false);
        final isLoggedIn = await arDriveAuth.isUserLoggedIn();

        expect(isLoggedIn, false);
      });
    });

    group('isExistingUser method', () {
      test('Should return true when user is existing', () async {
        when(() => mockArweaveService.getUniqueUserDriveEntityTxs(any(),
                maxRetries: any(named: 'maxRetries')))
            .thenAnswer((_) async => [fakePrivateDriveV1]);
        final isExisting = await arDriveAuth.isExistingUser(wallet);

        expect(isExisting, true);
      });

      test('Should return false when user is not existing', () async {
        when(() => mockArweaveService.getUniqueUserDriveEntityTxs(any(),
            maxRetries: any(named: 'maxRetries'))).thenAnswer((_) async => []);
        final isExisting = await arDriveAuth.isExistingUser(wallet);

        expect(isExisting, false);
      });
    });
    group('userHasPassword method', () {
      // test
      test('Should return true when user has a private drive', () async {
        when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                maxRetries: any(named: 'maxRetries')))
            .thenAnswer((_) async => fakePrivateDriveV1);
        privateDrivesAre([fakePrivateDriveV1]);
        final hasPassword = await arDriveAuth.userHasPassword(wallet);

        expect(hasPassword, true);
      });

      test(
          'Should return false when user does not created a password yet when they dont have any ',
          () async {
        when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                maxRetries: any(named: 'maxRetries')))
            .thenAnswer((_) async => null);
        privateDrivesAre([]);
        final hasPassword = await arDriveAuth.userHasPassword(wallet);

        expect(hasPassword, false);
      });
    });
    group('login method', () {
      group('with biometrics', () {
        final loggedUser = User(
          password: 'password',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );
        test(
            'should return the user when has private drives and login with sucess. ',
            () async {
          when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                  maxRetries: any(named: 'maxRetries')))
              .thenAnswer((_) async => fakePrivateDriveV1);
          privateDrivesAre([fakePrivateDriveV1]);
          when(() => mockUserRepository.getARIOTokens(wallet))
              .thenAnswer((_) async => '0.4');
          when(() => mockUserRepository.getBalance(wallet))
              .thenAnswer((_) async => BigInt.one);
          when(() => mockBiometricAuthentication.isEnabled())
              .thenAnswer((_) async => false);
          when(() =>
                  mockArweaveService.getDriveSignatureForDrive(wallet, any()))
              .thenAnswer((_) async => Future.value(null));
          when(
            () => mockArDriveCrypto.deriveDriveKey(
                wallet, any(), any(), DriveSignatureType.v1, any()),
          ).thenAnswer(
              (invocation) => Future.value(DriveKey(SecretKey([]), true)));

          when(() => mockUserRepository.hasUser())
              .thenAnswer((invocation) => Future.value(true));

          when(
            () => mockArweaveService.getLatestDriveEntityWithId(
              any(),
              driveKey: any(named: 'driveKey'),
              maxRetries: any(named: 'maxRetries'),
              driveOwner: any(named: 'driveOwner'),
              configuredGatewayOnly: any(named: 'configuredGatewayOnly'),
            ),
          ).thenAnswer(
            (invocation) => Future.value(
              DriveEntity(
                id: 'some_id',
                rootFolderId: 'some_id',
              ),
            ),
          );

          when(() => mockUserRepository.deleteUser())
              .thenAnswer((invocation) async {});

          when(() => mockUserRepository.saveUser(
                  'password', ProfileType.json, wallet))
              .thenAnswer((invocation) => Future.value(null));

          when(() => mockUserRepository.getUser('password'))
              .thenAnswer((invocation) async => loggedUser);

          final user =
              await arDriveAuth.login(wallet, 'password', ProfileType.json);

          expect(user, isNotNull);
          expect(user, isNotNull);
          expect(user.password, loggedUser.password);
          expect(user.wallet, loggedUser.wallet);
          expect(user.walletAddress, 'walletAddress');
          expect(user.walletBalance, loggedUser.walletBalance);
          expect(user.cipherKey, loggedUser.cipherKey);
          expect(user.profileType, loggedUser.profileType);
        });

        test(
            'should return the user, and save the password on secure storage when has private drives and login with sucess.',
            () async {
          when(
            () => mockArweaveService.getFirstPrivateDriveTx(
              wallet,
              maxRetries: any(named: 'maxRetries'),
            ),
          ).thenAnswer((_) async => fakePrivateDriveV1);
          privateDrivesAre([fakePrivateDriveV1]);

          when(() => mockBiometricAuthentication.isEnabled())
              .thenAnswer((_) async => true);

          when(() => mockSecureKeyValueStore.putString(
                'password',
                'password',
              )).thenAnswer((_) async => true);
          when(() =>
                  mockArweaveService.getDriveSignatureForDrive(wallet, any()))
              .thenAnswer((_) async => Future.value(null));
          when(
            () => mockArDriveCrypto.deriveDriveKey(
                wallet, any(), any(), DriveSignatureType.v1, any()),
          ).thenAnswer(
              (invocation) => Future.value(DriveKey(SecretKey([]), true)));

          when(() => mockUserRepository.hasUser())
              .thenAnswer((invocation) => Future.value(true));
          when(() => mockUserRepository.getARIOTokens(wallet))
              .thenAnswer((_) async => '0.4');
          when(() => mockUserRepository.getBalance(wallet))
              .thenAnswer((_) async => BigInt.one);

          when(
            () => mockArweaveService.getLatestDriveEntityWithId(
              any(),
              driveKey: any(named: 'driveKey'),
              maxRetries: any(named: 'maxRetries'),
              driveOwner: any(named: 'driveOwner'),
              configuredGatewayOnly: any(named: 'configuredGatewayOnly'),
            ),
          ).thenAnswer(
            (invocation) => Future.value(
              DriveEntity(
                id: 'some_id',
                rootFolderId: 'some_id',
              ),
            ),
          );

          when(() => mockUserRepository.deleteUser())
              .thenAnswer((invocation) async {});

          when(() => mockUserRepository.saveUser(
                  'password', ProfileType.json, wallet))
              .thenAnswer((invocation) => Future.value(null));

          when(() => mockUserRepository.getUser('password'))
              .thenAnswer((invocation) async => loggedUser);

          final user =
              await arDriveAuth.login(wallet, 'password', ProfileType.json);

          expect(user, isNotNull);
          expect(user, isNotNull);
          expect(user.password, loggedUser.password);
          expect(user.wallet, loggedUser.wallet);
          expect(user.walletAddress, 'walletAddress');
          expect(user.walletBalance, loggedUser.walletBalance);
          expect(user.cipherKey, loggedUser.cipherKey);
          expect(user.profileType, loggedUser.profileType);

          verify(
              () => mockSecureKeyValueStore.putString('password', 'password'));
        });

        test('should return the user when there\'s no private drives',
            () async {
          when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                  maxRetries: any(named: 'maxRetries')))
              .thenAnswer((_) async => null);
          privateDrivesAre([]);

          when(() => mockBiometricAuthentication.isEnabled())
              .thenAnswer((_) async => false);

          when(() => mockUserRepository.hasUser())
              .thenAnswer((invocation) => Future.value(true));

          when(() => mockUserRepository.getARIOTokens(wallet))
              .thenAnswer((_) async => '0.4');
          when(() => mockUserRepository.getBalance(wallet))
              .thenAnswer((_) async => BigInt.one);

          when(() => mockUserRepository.deleteUser())
              .thenAnswer((invocation) async {});

          when(() => mockUserRepository.saveUser(
                  'password', ProfileType.json, wallet))
              .thenAnswer((invocation) => Future.value(null));

          when(() => mockUserRepository.getUser('password'))
              .thenAnswer((invocation) async => loggedUser);

          final user =
              await arDriveAuth.login(wallet, 'password', ProfileType.json);

          expect(user, isNotNull);
          expect(user, isNotNull);
          expect(user.password, loggedUser.password);
          expect(user.wallet, loggedUser.wallet);
          expect(user.walletAddress, 'walletAddress');
          expect(user.walletBalance, loggedUser.walletBalance);
          expect(user.cipherKey, loggedUser.cipherKey);
          expect(user.profileType, loggedUser.profileType);
        });

        test(
            'should return the user, and save the password on secure storage when there\'s no private drives',
            () async {
          when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                  maxRetries: any(named: 'maxRetries')))
              .thenAnswer((_) async => null);
          privateDrivesAre([]);

          when(() => mockUserRepository.hasUser())
              .thenAnswer((invocation) => Future.value(true));

          when(() => mockBiometricAuthentication.isEnabled())
              .thenAnswer((_) async => true);

          when(() => mockSecureKeyValueStore.putString(
                'password',
                'password',
              )).thenAnswer((_) async => true);

          when(() => mockUserRepository.deleteUser())
              .thenAnswer((invocation) async {});

          when(() => mockUserRepository.getARIOTokens(wallet))
              .thenAnswer((_) async => '0.4');
          when(() => mockUserRepository.getBalance(wallet))
              .thenAnswer((_) async => BigInt.one);

          when(() => mockUserRepository.saveUser(
                  'password', ProfileType.json, wallet))
              .thenAnswer((invocation) => Future.value(null));

          when(() => mockUserRepository.getUser('password'))
              .thenAnswer((invocation) async => loggedUser);

          final user =
              await arDriveAuth.login(wallet, 'password', ProfileType.json);

          expect(user, isNotNull);
          expect(user, isNotNull);
          expect(user.password, loggedUser.password);
          expect(user.wallet, loggedUser.wallet);
          expect(user.walletAddress, 'walletAddress');
          expect(user.walletBalance, loggedUser.walletBalance);
          expect(user.cipherKey, loggedUser.cipherKey);
          expect(user.profileType, loggedUser.profileType);

          verify(
              () => mockSecureKeyValueStore.putString('password', 'password'));
        });

        test('should return false when password is wrong', () async {
          when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                  maxRetries: any(named: 'maxRetries')))
              .thenAnswer((_) async => fakePrivateDriveV1);
          privateDrivesAre([fakePrivateDriveV1]);
          when(() =>
                  mockArweaveService.getDriveSignatureForDrive(wallet, any()))
              .thenAnswer((_) async => Future.value(null));
          privateDrivesAre([fakePrivateDriveV1],
              failure: DriveUnlockFailure.wrongPassword);

          await expectLater(
              () => arDriveAuth.login(wallet, 'password', ProfileType.json),
              throwsA(isA<PasswordOpensNoDriveException>().having(
                  (e) => e.passwordChanged, 'passwordChanged', isFalse)));
        });

        test(
            'a password the drives had before it was changed says so, so '
            'the new one is asked for', () async {
          when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                  maxRetries: any(named: 'maxRetries')))
              .thenAnswer((_) async => fakePrivateDriveV1);
          when(() =>
                  mockArweaveService.getDriveSignatureForDrive(wallet, any()))
              .thenAnswer((_) async => Future.value(null));
          privateDrivesAre([fakePrivateDriveV1],
              failure: DriveUnlockFailure.passwordChanged);

          await expectLater(
              () => arDriveAuth.login(wallet, 'password', ProfileType.json),
              throwsA(isA<PasswordOpensNoDriveException>().having(
                  (e) => e.passwordChanged, 'passwordChanged', isTrue)));
        });
      });

      group('without biometrics', () {
        const localizedReason = 'Please authenticate with biometrics';

        final loggedUser = User(
          password: 'password123',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );

        test(
            'should unlock user when biometric authentication succeeds and user is logged in',
            () async {
          when(() => mockBiometricAuthentication.isEnabled())
              .thenAnswer((_) async => false);
          when(() => mockBiometricAuthentication.authenticate(
                localizedReason: localizedReason,
                useCached: true,
              )).thenAnswer((_) async => true);

          when(() => mockSecureKeyValueStore.getString('password'))
              .thenAnswer((_) async => 'password123');

          when(() => mockUserRepository.hasUser())
              .thenAnswer((_) async => true);

          when(() => mockUserRepository.getARIOTokens(wallet))
              .thenAnswer((_) async => '0.4');
          when(() => mockUserRepository.getBalance(wallet))
              .thenAnswer((_) async => BigInt.one);

          when(() => mockUserRepository.getUser('password123'))
              .thenAnswer((invocation) => Future.value(loggedUser));

          final result = await arDriveAuth.unlockWithBiometrics(
            localizedReason: localizedReason,
          );

          expect(result, isA<User>());

          verify(() => mockBiometricAuthentication.authenticate(
                localizedReason: localizedReason,
                useCached: true,
              ));

          verify(() => mockSecureKeyValueStore.getString('password'));
          verify(() => mockUserRepository.hasUser());
        });

        test(
            'should throw AuthenticationFailedException when biometric authentication succeeds but user is not logged in',
            () async {
          when(() => mockBiometricAuthentication.authenticate(
                localizedReason: localizedReason,
                useCached: true,
              )).thenAnswer((_) async => true);

          when(() => mockUserRepository.hasUser())
              .thenAnswer((_) async => false);

          expect(
            arDriveAuth.unlockWithBiometrics(localizedReason: localizedReason),
            throwsA(isA<WrongPasswordException>()),
          );

          verifyNever(() => mockBiometricAuthentication.authenticate(
                localizedReason: localizedReason,
                useCached: true,
              ));

          verify(() => mockUserRepository.hasUser());
          verifyNever(() => mockSecureKeyValueStore.getString('password'));
        });

        test(
            'should throw AuthenticationFailedException when biometric authentication fails due to user not authenticating',
            () async {
          when(() => mockBiometricAuthentication.authenticate(
                localizedReason: localizedReason,
                useCached: true,
              )).thenAnswer((_) async => false);

          when(() => mockUserRepository.hasUser())
              .thenAnswer((_) async => true);

          expectLater(
            arDriveAuth.unlockWithBiometrics(localizedReason: localizedReason),
            throwsA(isA<WrongPasswordException>()),
          );

          verifyNever(() => mockSecureKeyValueStore.getString('password'));
        });

        // Biometric authentication fails due to password not found,
        // should throw AuthenticationFailedException
        test(
            'should throw AuthenticationUnknownException when biometric authentication fails due to password not found',
            () async {
          when(() => mockBiometricAuthentication.authenticate(
                localizedReason: localizedReason,
                useCached: true,
              )).thenAnswer((_) async => true);

          when(() => mockUserRepository.hasUser())
              .thenAnswer((_) async => true);

          when(() => mockSecureKeyValueStore.getString('password'))
              .thenAnswer((_) async => null);

          expectLater(
            arDriveAuth.unlockWithBiometrics(localizedReason: localizedReason),
            throwsA(isA<AuthenticationUnknownException>()),
          );
        });
      });
    });

    group('unlockUser method', () {
      final unlockedUser = User(
        password: 'password',
        wallet: wallet,
        walletAddress: 'walletAddress',
        walletBalance: BigInt.one,
        cipherKey: SecretKey([]),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      );

      test('should return the user when password is correct', () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => unlockedUser);
        when(() => mockUserRepository.getARIOTokens(wallet))
            .thenAnswer((_) async => '0.4');
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);

        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);

        final user = await arDriveAuth.unlockUser(password: 'password');

        expect(user, isNotNull);
        expect(arDriveAuth.currentUser, isNotNull);
        expect(user.password, unlockedUser.password);
        expect(user.wallet, unlockedUser.wallet);
        expect(user.walletAddress, 'walletAddress');
        expect(user.walletBalance, unlockedUser.walletBalance);
        expect(user.cipherKey, unlockedUser.cipherKey);
        expect(user.profileType, unlockedUser.profileType);
      });

      test('starts the session with the drives not remembered here locked',
          () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => unlockedUser);
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);

        await arDriveAuth.unlockUser(password: 'password');

        verify(() => mockDriveDao.detachForgottenDrives()).called(1);
      });

      test(
          'Welcome back and biometrics: a sign-in password this device left '
          'unproven is unproven in the new session too', () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((_) async => unlockedUser);
        when(() => mockUserRepository.getARIOTokens(wallet))
            .thenAnswer((_) async => '0.4');
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);

        await arDriveAuth.unlockUser(password: 'password');
        expect(unlockSession.signInPasswordProven('walletAddress'), isNull,
            reason: 'nothing recorded: nothing known');

        await proofStore.markUnproven('walletAddress');
        await arDriveAuth.unlockUser(password: 'password');
        expect(unlockSession.signInPasswordProven('walletAddress'), isFalse);
        expect(deviceStore.values.values, everyElement(isA<bool>()),
            reason: 'only the fact is stored, never a password');
      });

      test('should throw when password is not correct', () async {
        when(() => mockUserRepository.getUser('password'))
            .thenThrow(ProfilePasswordIncorrectException());

        expectLater(() => arDriveAuth.unlockUser(password: 'password'),
            throwsA(isA<WrongPasswordException>()));
      });
    });
    group('logout method', () {
      final unlockedUser = User(
        password: 'password',
        wallet: wallet,
        walletAddress: 'walletAddress',
        walletBalance: BigInt.one,
        cipherKey: SecretKey([]),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      );

      test(
          'with nothing saved and nobody signed in, deletes nothing but still '
          'clears what an abandoned sign-in left in memory', () async {
        when(() => mockUserRepository.hasUser()).thenAnswer((_) async => false);
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});
        unlockSession.rememberSignature(
            'owner', 'drive', DriveSignatureType.v2, Uint8List.fromList([1]));

        await arDriveAuth.logout();

        verify(() => mockDatabaseHelpers.clearSessionMemory()).called(1);
        verify(() => mockDriveUnlocker.clear()).called(1);
        expect(unlockSession.signature('owner', 'drive', DriveSignatureType.v2),
            isNull);
        verifyNever(() => mockUserRepository.deleteUser());
        verifyNever(() => mockDatabaseHelpers.deleteAllTables());
      });

      test('forgets the signed Turbo headers', () async {
        when(() => mockUserRepository.hasUser()).thenAnswer((_) async => false);
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});
        final manager = TurboSignatureHeadersManager.getInstance(
          tabVisibility: TabVisibilitySingleton(),
        );
        final first = await manager.getSignatureHeaders(wallet: wallet);

        await arDriveAuth.logout();

        final next = await manager.getSignatureHeaders(wallet: wallet);
        expect(next['x-nonce'], isNot(first['x-nonce']));
        TurboSignatureHeadersManager.clearSession();
      });

      test(
          'when it can\'t tell whether an account is saved, signs out as if '
          'one were', () async {
        when(() => mockUserRepository.hasUser())
            .thenThrow(Exception('database closed'));
        when(() => mockUserRepository.deleteUser()).thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});

        await arDriveAuth.logout();

        verify(() => mockUserRepository.deleteUser()).called(1);
        verify(() => mockDatabaseHelpers.deleteAllTables()).called(1);
      });

      test(
          'ends the session before the tables are emptied, so work for the '
          'account leaving writes nothing after the wipe', () async {
        when(() => mockUserRepository.hasUser())
            .thenThrow(Exception('database closed'));
        when(() => mockUserRepository.deleteUser()).thenAnswer((_) async {});
        final before = DriveKeyArgon2id.generation;
        int? atWipe;
        when(() => mockDatabaseHelpers.deleteAllTables()).thenAnswer((_) async {
          atWipe = DriveKeyArgon2id.generation;
        });
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});

        await arDriveAuth.logout();

        expect(atWipe, isNotNull);
        expect(atWipe, greaterThan(before));
      });

      test(
          'should delete the current user and delete it when user is logged in',
          () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.hasUser())
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockUserRepository.getARIOTokens(wallet))
            .thenAnswer((_) async => '0.4');
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);

        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => unlockedUser);
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);

        await arDriveAuth.unlockUser(password: 'password');

        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockSecureKeyValueStore.remove('password'))
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockSecureKeyValueStore.remove('biometricEnabled'))
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((invocation) async {});

        await arDriveAuth.logout();

        expect(() => arDriveAuth.currentUser,
            throwsA(isA<AuthenticationUserIsNotLoggedInException>()));
        verify(() => mockSecureKeyValueStore.remove('password')).called(1);
        verify(() => mockSecureKeyValueStore.remove('biometricEnabled'))
            .called(1);
        verify(() => mockDatabaseHelpers.deleteAllTables()).called(1);
        // What was read out of the tables goes with them: drive keys and
        // previewed bytes live in memory, not in a table.
        verify(() => mockDatabaseHelpers.clearSessionMemory()).called(1);
      });

      test(
          'clears the device after the tables: storage is wiped and the '
          'other tabs are told', () async {
        when(() => mockUserRepository.deleteUser()).thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});

        await arDriveAuth.logout();

        verifyInOrder([
          () => mockDatabaseHelpers.deleteAllTables(),
          () => mockDatabaseHelpers.clearSessionMemory(),
          () => mockDeviceTabs.announceSignedOut(),
          () => mockDatabaseHelpers.wipeAfterSignOut(),
        ]);
      });

      test(
          'with no account saved and nobody signed in, signing out does '
          'nothing: no tables, no wipe, no other tab told', () async {
        when(() => mockUserRepository.hasUser()).thenAnswer((_) async => false);

        await arDriveAuth.logout();

        verifyNever(() => mockUserRepository.deleteUser());
        verifyNever(() => mockDatabaseHelpers.deleteAllTables());
        verifyNever(() => mockDatabaseHelpers.wipeAfterSignOut());
        verifyNever(() => mockDeviceTabs.announceSignedOut());
      });

      test('a sign-out that fails wipes nothing and tells no other tab',
          () async {
        when(() => mockUserRepository.deleteUser())
            .thenThrow(StateError('the profile would not delete'));

        await expectLater(
          arDriveAuth.logout(),
          throwsA(isA<AuthenticationUnknownException>()),
        );

        verifyNever(() => mockDatabaseHelpers.wipeAfterSignOut());
        verifyNever(() => mockDeviceTabs.announceSignedOut());
      });

      test(
          'unlocking clears the older copies of the profile, in the '
          'background', () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => unlockedUser);
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);

        await arDriveAuth.unlockUser(password: 'password');

        verify(() => mockDatabaseHelpers.clearOlderCopies()).called(1);
      });

      test('a sign-out that came from another tab is not announced back',
          () async {
        when(() => mockUserRepository.deleteUser()).thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});

        await arDriveAuth.logout(fromAnotherTab: true);

        verifyNever(() => mockDeviceTabs.announceSignedOut());
        verify(() => mockDatabaseHelpers.wipeAfterSignOut()).called(1);
      });

      test('signing out forgets that the sign-in password was unproven',
          () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((_) async => unlockedUser);
        when(() => mockUserRepository.getARIOTokens(wallet))
            .thenAnswer((_) async => '0.4');
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);
        when(() => mockUserRepository.deleteUser()).thenAnswer((_) async {});
        when(() => mockSecureKeyValueStore.remove(any()))
            .thenAnswer((_) async => true);
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});
        await proofStore.markUnproven('walletAddress');
        await arDriveAuth.unlockUser(password: 'password');

        await arDriveAuth.logout();

        expect(await proofStore.isUnproven('walletAddress'), isFalse);
      });

      test('signs out even when Wander never answers', () async {
        ArConnectPrompt.readTimeout = const Duration(milliseconds: 50);
        addTearDown(ArConnectPrompt.reset);
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.hasUser())
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => unlockedUser);
        await arDriveAuth.unlockUser(password: 'password');

        // Locked, its prompt closed.
        when(() => mockArConnectService.checkPermissions())
            .thenAnswer((_) => Completer<bool>().future);
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockSecureKeyValueStore.remove(any()))
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((invocation) async {});

        await arDriveAuth.logout().timeout(const Duration(seconds: 5));

        expect(() => arDriveAuth.currentUser,
            throwsA(isA<AuthenticationUserIsNotLoggedInException>()));
        verify(() => mockDatabaseHelpers.deleteAllTables()).called(1);
      });

      for (final stalls in ['checkPermissions', 'disconnect']) {
        test('signs out on its own short wait when $stalls never answers',
            () async {
          // Far longer than the test's own timeout: only logout's own wait
          // can let it finish.
          ArConnectPrompt.readTimeout = const Duration(minutes: 10);
          addTearDown(ArConnectPrompt.reset);
          final wait = ArDriveAuthImpl.wanderLogoutWait;
          ArDriveAuthImpl.wanderLogoutWait = const Duration(milliseconds: 50);
          addTearDown(() => ArDriveAuthImpl.wanderLogoutWait = wait);
          when(() => mockBiometricAuthentication.isEnabled())
              .thenAnswer((_) async => false);
          when(() => mockUserRepository.hasUser())
              .thenAnswer((invocation) => Future.value(true));
          when(() => mockUserRepository.getBalance(wallet))
              .thenAnswer((_) async => BigInt.one);
          when(() => mockUserRepository.getUser('password'))
              .thenAnswer((invocation) async => unlockedUser);
          await arDriveAuth.unlockUser(password: 'password');

          if (stalls == 'checkPermissions') {
            when(() => mockArConnectService.checkPermissions())
                .thenAnswer((_) => Completer<bool>().future);
          } else {
            when(() => mockArConnectService.checkPermissions())
                .thenAnswer((_) async => true);
            when(() => mockArConnectService.disconnect())
                .thenAnswer((_) => Completer<void>().future);
          }
          when(() => mockUserRepository.deleteUser())
              .thenAnswer((invocation) async {});
          when(() => mockSecureKeyValueStore.remove(any()))
              .thenAnswer((invocation) => Future.value(true));
          when(() => mockDatabaseHelpers.deleteAllTables())
              .thenAnswer((invocation) async {});
          when(() => mockDatabaseHelpers.clearSessionMemory())
              .thenAnswer((invocation) async {});

          await arDriveAuth.logout().timeout(const Duration(seconds: 5));

          expect(() => arDriveAuth.currentUser,
              throwsA(isA<AuthenticationUserIsNotLoggedInException>()));
          verify(() => mockDatabaseHelpers.deleteAllTables()).called(1);
        });
      }

      test('clears what the permanence panel kept', () async {
        final kept = <String, String>{
          '${permanenceSpendStoragePrefix}walletAddress': 'a reading',
          'somethingElse': 'stays',
        };
        final permanenceCache = PermanenceCache(
          openStore: () async => _KeptValues(kept),
        );
        final auth = ArDriveAuthImpl(
          signInPasswordProofStore: proofStore,
          arweave: mockArweaveService,
          userRepository: mockUserRepository,
          crypto: mockArDriveCrypto,
          databaseHelpers: mockDatabaseHelpers,
          arConnectService: mockArConnectService,
          biometricAuthentication: mockBiometricAuthentication,
          secureKeyValueStore: mockSecureKeyValueStore,
          permanenceCache: permanenceCache,
        );
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((invocation) async {});

        await auth.logout();

        expect(kept.keys, ['somethingElse']);
      });

      test('forgets the unfinished name changes of every profile', () async {
        final kept = <String, String>{
          '${arnsPendingActionsStoragePrefix}walletAddress': '[]',
          'somethingElse': 'stays',
        };
        final auth = ArDriveAuthImpl(
          signInPasswordProofStore: proofStore,
          arweave: mockArweaveService,
          userRepository: mockUserRepository,
          crypto: mockArDriveCrypto,
          databaseHelpers: mockDatabaseHelpers,
          arConnectService: mockArConnectService,
          biometricAuthentication: mockBiometricAuthentication,
          secureKeyValueStore: mockSecureKeyValueStore,
          permanenceCache: PermanenceCache(
            openStore: () async => _KeptValues({}),
          ),
          arnsPendingActionStore: ArNSPendingActionStore(
            openStore: () async => _KeptValues(kept),
          ),
        );
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((invocation) async {});

        await auth.logout();

        expect(kept.keys, ['somethingElse']);
      });

      test('says it failed when drive keys could not be cleared from memory',
          () async {
        // A saved account, not unlocked: there is something to sign out.
        when(() => mockUserRepository.hasUser())
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenThrow(Exception('vault would not clear'));

        // A logout that reported success with drive keys still in memory would
        // be worse than one that says it failed.
        await expectLater(
          arDriveAuth.logout(),
          throwsA(isA<AuthenticationUnknownException>()),
        );
      });

      /// This is for the case when has user is true but the user is not logged in
      /// one example is the forget wallet page before the user is logged in
      test(
          'should delete the current user and delete it when user is not logged',
          () async {
        // As the comment above says: an account is saved, nobody unlocked it.
        when(() => mockUserRepository.hasUser())
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((invocation) async {});
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});

        await arDriveAuth.logout();

        verifyNever(() => mockSecureKeyValueStore.remove('password'));
        verifyNever(() => mockSecureKeyValueStore.remove('biometricEnabled'));
        verify(() => mockDatabaseHelpers.deleteAllTables()).called(1);
        // What was read out of the tables goes with them: drive keys and
        // previewed bytes live in memory, not in a table.
        verify(() => mockDatabaseHelpers.clearSessionMemory()).called(1);
        verify(() => mockUserRepository.deleteUser()).called(1);
        expect(() => arDriveAuth.currentUser,
            throwsA(isA<AuthenticationUserIsNotLoggedInException>()));
      });

      test('testing login + logout', () async {
        final loggedUser = User(
          password: 'password',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );
        when(
          () => mockArweaveService.getFirstPrivateDriveTx(
            wallet,
            maxRetries: any(named: 'maxRetries'),
          ),
        ).thenAnswer((_) async => fakePrivateDriveV1);
        privateDrivesAre([fakePrivateDriveV1]);
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.getARIOTokens(wallet))
            .thenAnswer((_) async => '0.4');
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);
        when(() => mockArweaveService.getDriveSignatureForDrive(wallet, any()))
            .thenAnswer((_) async => Future.value(null));
        when(
          () => mockArDriveCrypto.deriveDriveKey(
              wallet, any(), any(), DriveSignatureType.v1, any()),
        ).thenAnswer(
            (invocation) => Future.value(DriveKey(SecretKey([]), true)));
        when(() => mockUserRepository.hasUser())
            .thenAnswer((invocation) => Future.value(true));
        when(
          () => mockArweaveService.getLatestDriveEntityWithId(
            any(),
            driveKey: any(named: 'driveKey'),
            maxRetries: any(named: 'maxRetries'),
            driveOwner: any(named: 'driveOwner'),
            configuredGatewayOnly: any(named: 'configuredGatewayOnly'),
          ),
        ).thenAnswer((invocation) => Future.value(DriveEntity(
              id: 'some_id',
              rootFolderId: 'some_id',
            )));
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockUserRepository.saveUser(
                'password', ProfileType.json, wallet))
            .thenAnswer((invocation) => Future.value(null));
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => loggedUser);
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockSecureKeyValueStore.remove('password'))
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockSecureKeyValueStore.remove('biometricEnabled'))
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((invocation) async {});

        await arDriveAuth.login(wallet, 'password', ProfileType.json);

        verify(() => mockUserRepository.deleteUser()).called(1);

        await arDriveAuth.logout();

        expect(() => arDriveAuth.currentUser,
            throwsA(isA<AuthenticationUserIsNotLoggedInException>()));
        verify(() => mockSecureKeyValueStore.remove('password')).called(1);
        verify(() => mockSecureKeyValueStore.remove('biometricEnabled'))
            .called(1);
        verify(() => mockDatabaseHelpers.deleteAllTables()).called(1);
        // What was read out of the tables goes with them: drive keys and
        // previewed bytes live in memory, not in a table.
        verify(() => mockDatabaseHelpers.clearSessionMemory()).called(1);
        verify(() => mockUserRepository.deleteUser()).called(1);
      });
    });
    group('onAuthStateChanged method', () {
      late User loggedUser;

      setUp(() {
        loggedUser = User(
          password: 'password',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockArweaveService.getFirstPrivateDriveTx(wallet,
                maxRetries: any(named: 'maxRetries')))
            .thenAnswer((_) async => fakePrivateDriveV1);
        privateDrivesAre([fakePrivateDriveV1]);
        when(
          () => mockArDriveCrypto.deriveDriveKey(
              wallet, any(), any(), DriveSignatureType.v1, any()),
        ).thenAnswer(
            (invocation) => Future.value(DriveKey(SecretKey([]), true)));
        when(() => mockUserRepository.hasUser())
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockUserRepository.getARIOTokens(wallet))
            .thenAnswer((_) async => '0.4');
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => BigInt.one);

        when(
          () => mockArweaveService.getLatestDriveEntityWithId(
            any(),
            driveKey: any(named: 'driveKey'),
            maxRetries: any(named: 'maxRetries'),
            driveOwner: any(named: 'driveOwner'),
            configuredGatewayOnly: any(named: 'configuredGatewayOnly'),
          ),
        ).thenAnswer((invocation) => Future.value(DriveEntity(
              id: 'some_id',
              rootFolderId: 'some_id',
            )));
        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockUserRepository.saveUser(
                'password', ProfileType.json, wallet))
            .thenAnswer((invocation) => Future.value(null));

        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => loggedUser);

        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
      });
      test('should change the state when user logs in', () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockArweaveService.getDriveSignatureForDrive(wallet, any()))
            .thenAnswer((_) async => Future.value(null));

        final loggedUser = User(
          password: 'password',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );

        arDriveAuth.onAuthStateChanged().listen((user) {
          expect(user, isNotNull);
          expect(user!.password, loggedUser.password);
          expect(user.wallet, loggedUser.wallet);
          expect(user.walletAddress, 'walletAddress');
          expect(user.walletBalance, loggedUser.walletBalance);
          expect(user.cipherKey, loggedUser.cipherKey);
          expect(user.profileType, loggedUser.profileType);
        });

        await arDriveAuth.login(wallet, 'password', ProfileType.json);
      });

      test('should change the state when user logs out', () async {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.hasUser())
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((invocation) async => loggedUser);

        await arDriveAuth.unlockUser(password: 'password');

        when(() => mockUserRepository.deleteUser())
            .thenAnswer((invocation) async {});
        when(() => mockSecureKeyValueStore.remove('password'))
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockSecureKeyValueStore.remove('biometricEnabled'))
            .thenAnswer((invocation) => Future.value(true));
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((invocation) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((invocation) async {});

        arDriveAuth.onAuthStateChanged().listen((user) {
          expect(user, isNull);
        });

        await arDriveAuth.logout();
      });
    });
  });

  group('getWalletAddress method', () {
    test('should return the wallet address when user is logged in', () async {
      const publicKey =
          'y6tP8PVR5VSOsouFIDFBIDAAQ19b25pQRcDrdYDyBr7dtW5sKHHpcrA-I1scOk5H_ZX22_4E5T568SToox_y5XeBJ3nw9kB8HzgdmQyMnEBnb050NvKv2w47vD7I0I7qrRSqJ8dt3Q3UPZvkys9sm2HEpoMaaJ-Fx44ww1CYs5U2KXI-BSpwA7SQE3eRIESZ-kD4D9TYt5ykuslRKOM1lZSiRxGqKfpnutKNZ5tdl5-d9Z4eZ2qeMETevbhXUjh8p7sJbWb02hHozNJUBawuZ3xQ2KRQqymFM9GqKE8EnHIVvR2V1LIkbcWbEIuSpqviwLschZpQ9pbTljMOqKR7_ox_199qyU9z4nnJsGLBZnv5ilGs1J5dlCitDlRCMJ53A9e5GojEzKOpzaFfHlei9DD2MUN8cKc7_pQuFuhNwkMwzKduekmFgRdvIr0ZlyRiG02CX3txpXjqw5iBYjhs4fQhNE0nj9FzBnEm4z_NltyTAf8W6TbKN40AFn__A5-wUDQ1XdA7bgPfz4UMDyldkHLXTzdgn5jg2-233IO5PK0xOes0jMRdR1d0jqF38wldgWtBt6oDk8jic6hCUCP29zoYqlNRcJHKFRDWZaZMkmVQON6-EvilC7-sGiKsbcTIhRw-wuC0guQFHSUiJpJZB9hWmMHejGqME0mCin6gQFM';
      const expectedWalletAddress =
          'e3a1dzQ1DlGBHa7hjOzTtODLLHwwRsbq0evWvJMqkkc';

      when(() => mockUserRepository.getOwnerOfDefaultProfile())
          .thenAnswer((_) async => publicKey);

      final walletAddress = await arDriveAuth.getWalletAddress();

      expect(walletAddress, expectedWalletAddress);
    });

    test('should return null when user is not logged in', () async {
      when(() => mockUserRepository.getOwnerOfDefaultProfile())
          .thenAnswer((_) async => null);

      final walletAddress = await arDriveAuth.getWalletAddress();

      expect(walletAddress, null);
    });

    group('refreshBalance method', () {
      test('should update current user balance and notify listeners', () async {
        // Arrange
        final initialBalance = BigInt.one;
        final updatedBalance = BigInt.two;
        final initialUser = User(
          password: 'password',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: initialBalance,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );
        // Updated user with new balance
        final updatedUser = initialUser.copyWith(walletBalance: updatedBalance);

        arDriveAuth.currentUser = initialUser;

        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) async => updatedBalance);
        when(() => mockUserRepository.getARIOTokens(wallet))
            .thenAnswer((_) async => '0.4');

        // Act
        await arDriveAuth.refreshBalance();

        // Assert
        expect(arDriveAuth.currentUser.walletBalance, equals(updatedBalance));
        expect(arDriveAuth.currentUser.errorFetchingIOTokens, false);
        verify(() => mockUserRepository.getBalance(wallet)).called(1);

        // Verify that listeners are notified
        arDriveAuth.onAuthStateChanged().listen((user) {
          expect(user, equals(updatedUser));
        });
      });

      test('completes only once the new balance is in currentUser', () async {
        arDriveAuth.currentUser = User(
          password: 'password',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );

        // A real request takes a while; an immediate mock answer would land
        // before an un-awaited refresh returned anyway.
        when(() => mockUserRepository.getBalance(wallet)).thenAnswer(
          (_) => Future.delayed(
            const Duration(milliseconds: 50),
            () => BigInt.two,
          ),
        );

        await arDriveAuth.refreshBalance();

        expect(arDriveAuth.currentUser.walletBalance, BigInt.two);
      });

      test('keeps the previous balance when the refresh fails', () async {
        arDriveAuth.currentUser = User(
          password: 'password',
          wallet: wallet,
          walletAddress: 'walletAddress',
          walletBalance: BigInt.one,
          cipherKey: SecretKey([]),
          profileType: ProfileType.json,
          errorFetchingIOTokens: false,
        );
        when(() => mockUserRepository.getBalance(wallet))
            .thenThrow(Exception('gateway unavailable'));

        await arDriveAuth.refreshBalance();

        expect(arDriveAuth.currentUser.walletBalance, BigInt.one);
      });
    });

    group('balance refresh after unlockUser', () {
      final userWithFallbackBalance = User(
        password: 'password',
        wallet: wallet,
        walletAddress: 'walletAddress',
        walletBalance: BigInt.zero,
        cipherKey: SecretKey([]),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      );

      setUp(() {
        when(() => mockBiometricAuthentication.isEnabled())
            .thenAnswer((_) async => false);
        when(() => mockUserRepository.getUser('password'))
            .thenAnswer((_) async => userWithFallbackBalance);
      });

      test('publishes the real balance when the background refresh lands',
          () async {
        final balanceAnswer = Completer<BigInt>();
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) => balanceAnswer.future);

        final published = <User?>[];
        final subscription =
            arDriveAuth.onAuthStateChanged().listen(published.add);

        final user = await arDriveAuth.unlockUser(password: 'password');
        expect(user.walletBalance, BigInt.zero);

        balanceAnswer.complete(BigInt.from(42));
        await pumpEventQueue();

        expect(arDriveAuth.currentUser.walletBalance, BigInt.from(42));
        expect(published.last?.walletBalance, BigInt.from(42));

        await subscription.cancel();
      });

      test('does not bring the user back when the refresh lands after logout',
          () async {
        final balanceAnswer = Completer<BigInt>();
        when(() => mockUserRepository.getBalance(wallet))
            .thenAnswer((_) => balanceAnswer.future);
        when(() => mockUserRepository.deleteUser()).thenAnswer((_) async {});
        when(() => mockSecureKeyValueStore.remove(any()))
            .thenAnswer((_) async => true);
        when(() => mockDatabaseHelpers.deleteAllTables())
            .thenAnswer((_) async {});
        when(() => mockDatabaseHelpers.clearSessionMemory())
            .thenAnswer((_) async {});

        await arDriveAuth.unlockUser(password: 'password');
        await arDriveAuth.logout();

        final published = <User?>[];
        final subscription =
            arDriveAuth.onAuthStateChanged().listen(published.add);

        balanceAnswer.complete(BigInt.from(42));
        await pumpEventQueue();

        expect(
          () => arDriveAuth.currentUser,
          throwsA(isA<AuthenticationUserIsNotLoggedInException>()),
        );
        expect(published, isEmpty);

        await subscription.cancel();
      });
    });
  });
}
