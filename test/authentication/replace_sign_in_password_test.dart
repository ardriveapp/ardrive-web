import 'dart:async';

import 'package:ardrive/authentication/ardrive_auth.dart';
import 'package:ardrive/arns/data/arns_pending_action_store.dart';
import 'package:ardrive/arns/data/arns_wallet_store.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/device_unlock/data/device_tabs.dart';
import 'package:ardrive/device_unlock/domain/device_key.dart';
import 'package:ardrive/device_unlock/domain/device_secret_source.dart';
import 'package:ardrive/device_unlock/domain/device_unlocker.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/locked_drives/data/sign_in_password_proof_store.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/models/database/database_helpers.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/user/repositories/user_repository.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/utils/metadata_cache.dart';
import 'package:ario_sdk/ario_sdk.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Uint8List;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:stash_memory/stash_memory.dart';

import '../test_utils/locked_drive_fixtures.dart' show MemoryKeyValueStore;
import '../test_utils/utils.dart';

class _MockArioSDK extends Mock implements ArioSDK {}

class _MockDeviceTabs extends Mock implements DeviceTabs {}

class _MockUserRepository extends Mock implements UserRepository {}

const _old = 'a throwaway password';
const _new = 'Velvet harbour 47 lanterns drift';

/// "Choose a new one" in Create drive, before an account's first private
/// drive: the new password replaces the sign-in password on this device, over
/// a real profile store, so the next unlock takes it and not the old one.
void main() {
  late Database db;
  late MockArweaveService arweave;
  late DriveUnlockSession session;
  late MockBiometricAuthentication biometrics;
  late MockSecureKeyValueStore secure;
  late MemoryKeyValueStore proofKv;
  late SignInPasswordProofStore proofs;
  final wallet = getTestWallet();
  late String address;

  setUpAll(() async {
    address = await wallet.getAddress();
  });

  setUp(() {
    db = getTestDb();
    arweave = MockArweaveService();
    when(() => arweave.getWalletBalance(any()))
        .thenAnswer((_) async => BigInt.zero);
    when(() => arweave.getPendingTxFees(any()))
        .thenAnswer((_) async => BigInt.zero);
    session = DriveUnlockSession();
    biometrics = MockBiometricAuthentication();
    when(() => biometrics.isEnabled()).thenAnswer((_) async => false);
    secure = MockSecureKeyValueStore();
    when(() => secure.remove(any())).thenAnswer((_) async => true);
    when(() => secure.putString(any(), any())).thenAnswer((_) async => true);
    proofKv = MemoryKeyValueStore();
    proofs = SignInPasswordProofStore(store: () async => proofKv);
  });
  tearDown(() => db.close());

  Future<ArDriveAuthImpl> newAuth({UserRepository? repository}) async {
    final arnsKv = MemoryKeyValueStore();
    return ArDriveAuthImpl(
      arweave: arweave,
      userRepository:
          repository ?? UserRepository(db.profileDao, arweave, _MockArioSDK()),
      crypto: ArDriveCrypto(),
      biometricAuthentication: biometrics,
      secureKeyValueStore: secure,
      arnsWalletStore: ArNSWalletStore(openStore: () async => arnsKv),
      arnsPendingActionStore:
          ArNSPendingActionStore(openStore: () async => arnsKv),
      arConnectService: MockArConnectService(),
      databaseHelpers: DatabaseHelpers(db),
      metadataCache:
          await MetadataCache.fromCacheStore(await newMemoryCacheStore()),
      driveUnlocker: DriveUnlocker(
        crypto: ArDriveCrypto(),
        arweave: arweave,
        driveDao: db.driveDao,
        session: session,
      ),
      deviceTabs: _MockDeviceTabs(),
      signInPasswordProofStore: proofs,
      deviceUnlocker: DeviceUnlocker(),
    );
  }

  test(
      'the next unlock works with the new password and not the old one, and '
      'the session takes it as proven', () async {
    final auth = await newAuth();
    await auth.login(wallet, _old, ProfileType.json, skipDriveCheck: true);
    await proofs.markUnproven(address);
    final events = <User?>[];
    final sub = auth.onAuthStateChanged().listen(events.add);
    addTearDown(sub.cancel);

    expect(await auth.canReplaceSignInPassword(ownsDatabase: true), isTrue);
    final updated = await auth.replaceSignInPassword(_new);
    await pumpEventQueue();

    expect(updated.password, _new);
    expect(auth.currentUser.password, _new);
    expect(events.last?.password, _new,
        reason: 'the profile cubit follows this stream');
    expect(session.signInPasswordProven(address), isTrue);
    expect(await proofs.isUnproven(address), isFalse);

    // The next visit, Welcome back.
    final next = await newAuth();
    await expectLater(
      next.unlockUser(password: _old),
      throwsA(isA<WrongPasswordException>()),
    );
    final unlocked = await next.unlockUser(password: _new);
    expect(unlocked.walletAddress, address);
    expect(unlocked.wallet.toJwk(), wallet.toJwk());
    expect(await unlocked.cipherKey.extractBytes(),
        await updated.cipherKey.extractBytes(),
        reason: 'drive keys stored now open on the next visit');
  });

  test('biometrics unlock with the new password', () async {
    when(() => biometrics.isEnabled()).thenAnswer((_) async => true);
    final auth = await newAuth();
    await auth.login(wallet, _old, ProfileType.json, skipDriveCheck: true);

    await auth.replaceSignInPassword(_new);

    verify(() => secure.putString('password', _new)).called(1);
  });

  test('a failure to save changes nothing: the old password still unlocks',
      () async {
    final auth = await newAuth();
    final user =
        await auth.login(wallet, _old, ProfileType.json, skipDriveCheck: true);
    final failing = _MockUserRepository();
    when(() => failing.replacePassword(
          currentPassword: any(named: 'currentPassword'),
          newPassword: any(named: 'newPassword'),
        )).thenAnswer((_) async => throw StateError('disk full'));
    final broken = await newAuth(repository: failing);
    broken.currentUser = user;

    await expectLater(broken.replaceSignInPassword(_new), throwsStateError);

    expect(broken.currentUser, user);
    expect(session.signInPasswordProven(address), isNot(isTrue));
    final next = await newAuth();
    expect((await next.unlockUser(password: _old)).walletAddress, address);
  });

  test(
      'once per session: after a replacement it is not offered again, until '
      'the next sign-in', () async {
    final auth = await newAuth();
    await auth.login(wallet, _old, ProfileType.json, skipDriveCheck: true);
    await auth.replaceSignInPassword(_new);

    expect(await auth.canReplaceSignInPassword(ownsDatabase: true), isFalse,
        reason: 'a drive keyed with the first new password may still be on '
            'its way to Arweave');

    await auth.logout();
    await auth.login(wallet, _new, ProfileType.json, skipDriveCheck: true);
    expect(await auth.canReplaceSignInPassword(ownsDatabase: true), isTrue);
  });

  test(
      'a balance refreshed while the profile is rewritten is kept, with the '
      'new password and key', () async {
    final auth = await newAuth();
    final user =
        await auth.login(wallet, _old, ProfileType.json, skipDriveCheck: true);
    final rewrite = Completer<SecretKey>();
    final slow = _MockUserRepository();
    when(() => slow.replacePassword(
          currentPassword: any(named: 'currentPassword'),
          newPassword: any(named: 'newPassword'),
        )).thenAnswer((_) => rewrite.future);
    final replacing = await newAuth(repository: slow);
    replacing.currentUser = user;

    final done = replacing.replaceSignInPassword(_new);
    // The background balance refresh lands meanwhile.
    replacing.currentUser = user.copyWith(walletBalance: BigInt.from(42));
    final newKey = SecretKey([7, 7, 7]);
    rewrite.complete(newKey);
    final updated = await done;

    expect(updated.walletBalance, BigInt.from(42));
    expect(updated.password, _new);
    expect(updated.cipherKey, same(newKey));
    expect(replacing.currentUser, updated);
  });

  /// An auth signed in with [_old] whose profile rewrite waits for [rewrite].
  Future<ArDriveAuthImpl> replacingSlowly(Completer<SecretKey> rewrite,
      {bool signOutFails = false}) async {
    final auth = await newAuth();
    final user =
        await auth.login(wallet, _old, ProfileType.json, skipDriveCheck: true);
    final slow = _MockUserRepository();
    when(() => slow.replacePassword(
          currentPassword: any(named: 'currentPassword'),
          newPassword: any(named: 'newPassword'),
        )).thenAnswer((_) => rewrite.future);
    when(() => slow.deleteUser()).thenAnswer((_) async {
      if (signOutFails) throw StateError('locked');
    });
    final replacing = await newAuth(repository: slow);
    replacing.currentUser = user;
    return replacing;
  }

  test(
      'a second replacement is refused while one is running, and one that '
      'fails can be tried again', () async {
    final rewrite = Completer<SecretKey>();
    final auth = await replacingSlowly(rewrite);

    final first = auth.replaceSignInPassword(_new);
    await expectLater(
        auth.replaceSignInPassword('Copper meadow 92 kites'), throwsStateError);

    final failed = expectLater(first, throwsA(isA<Exception>()));
    rewrite.completeError(Exception('disk full'));
    await failed;
    // Past the guard again: the rewrite itself is what fails now.
    await expectLater(
        auth.replaceSignInPassword(_new), throwsA(isA<Exception>()));
  });

  test(
      'a sign-out while the profile is rewritten: nothing is saved or said '
      'for the account that left', () async {
    when(() => biometrics.isEnabled()).thenAnswer((_) async => true);
    final rewrite = Completer<SecretKey>();
    final auth = await replacingSlowly(rewrite);

    final replaced =
        expectLater(auth.replaceSignInPassword(_new), throwsStateError);
    await auth.logout();
    final events = <User?>[];
    final sub = auth.onAuthStateChanged().listen(events.add);
    addTearDown(sub.cancel);
    rewrite.complete(SecretKey([7, 7, 7]));
    await replaced;
    await pumpEventQueue();

    expect(events.whereType<User>(), isEmpty);
    verifyNever(() => secure.putString('password', _new));
  });

  test(
      'a sign-out that fails while the profile is rewritten: still signed in, '
      'with the new password and key', () async {
    final rewrite = Completer<SecretKey>();
    final auth = await replacingSlowly(rewrite, signOutFails: true);

    final replaced = auth.replaceSignInPassword(_new);
    await expectLater(auth.logout(), throwsA(anything));
    final newKey = SecretKey([7, 7, 7]);
    rewrite.complete(newKey);
    await replaced;

    expect(auth.currentUser.password, _new);
    expect(auth.currentUser.cipherKey, same(newKey));
    expect(await auth.canReplaceSignInPassword(ownsDatabase: true), isFalse);
  });

  test(
      'a sign-out while biometrics are updated: the new password does not '
      'stay stored, and no user is announced', () async {
    when(() => biometrics.isEnabled()).thenAnswer((_) async => true);
    final rewrite = Completer<SecretKey>()..complete(SecretKey([7, 7, 7]));
    final auth = await replacingSlowly(rewrite);
    final saving = Completer<bool>();
    final started = Completer<void>();
    final order = <String>[];
    when(() => secure.putString('password', _new)).thenAnswer((_) {
      started.complete();
      return saving.future.whenComplete(() => order.add('saved'));
    });
    when(() => secure.remove('password')).thenAnswer((_) async {
      order.add('removed');
      return true;
    });

    final replaced =
        expectLater(auth.replaceSignInPassword(_new), throwsStateError);
    await started.future;
    await auth.logout();
    final events = <User?>[];
    final sub = auth.onAuthStateChanged().listen(events.add);
    addTearDown(sub.cancel);
    saving.complete(true);
    await replaced;
    await pumpEventQueue();

    expect(order.last, 'removed');
    expect(events.whereType<User>(), isEmpty);
  });

  group('can be replaced', () {
    test('not in a tab that does not own the database', () async {
      final auth = await newAuth();
      await auth.login(wallet, _old, ProfileType.json, skipDriveCheck: true);

      expect(await auth.canReplaceSignInPassword(ownsDatabase: false), isFalse);
    });

    test('not for an account a browser wallet opens', () async {
      final auth = await newAuth();
      await auth.loginWithWallet(
        wallet,
        ProfileType.json,
        DeviceSecretSource.fromSecret(
            DeviceUnlockMethod.wander, Uint8List.fromList(List.filled(64, 7))),
        password: 'a MetaMask password',
        skipDriveCheck: true,
      );

      expect(await auth.canReplaceSignInPassword(ownsDatabase: true), isFalse);
    });

    test('not when signed out', () async {
      final auth = await newAuth();
      expect(await auth.canReplaceSignInPassword(ownsDatabase: true), isFalse);
    });
  });
}
