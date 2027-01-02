import 'dart:convert';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/device_unlock/domain/device_key.dart';
import 'package:ardrive/device_unlock/domain/device_unlocker.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arconnect/arconnect.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_logger/ardrive_logger.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

part 'profile_dao.g.dart';

class ProfilePasswordIncorrectException implements UntrackedException {}

/// A device key that does not open the profile: a wallet whose signature
/// changed, or a profile that was never unlocked that way.
class DeviceKeyMismatchException implements UntrackedException {
  const DeviceKeyMismatchException();
}

/// The profile is unlocked by something other than a password, or by a
/// method this build does not know.
class ProfileUnlockMethodException implements UntrackedException {
  const ProfileUnlockMethodException(this.method);

  final String? method;

  @override
  String toString() => 'ProfileUnlockMethodException($method)';
}

/// The profile was saved in a format this build does not know: by a newer
/// ArDrive, so this tab is running an older one. Reloading gets the newer
/// build. Nothing here may offer to sign out or forget the account: that
/// would delete a wallet this build simply can't read.
class ProfileFormatTooNewException implements UntrackedException {
  const ProfileFormatTooNewException(this.formatVersion);

  final int formatVersion;

  @override
  String toString() => 'ProfileFormatTooNewException($formatVersion)';
}

/// The profile was rewritten in the current format by another unlock while
/// this one was rewriting it.
class ProfileAlreadyMigratedException implements Exception {
  const ProfileAlreadyMigratedException();
}

/// The local profile format this build writes.
///
/// 1, before 3.0: the wallet and the public key encrypted with AES-GCM under
/// PBKDF2(password, keySalt), both with keySalt as the nonce. One nonce for
/// two messages under one key, and the public key is also stored in plain
/// text, so XOR gives the first bytes of the wallet's JSON, the private
/// exponent among them, without the password. Every copy of a format 1
/// profile must go: see [ProfileDao.needsOlderCopiesCleared].
///
/// 2: a random device salt and an unlock method. The device key is
/// HKDF(secret, deviceSalt, method) ([deriveDeviceKey]), where the secret is
/// PBKDF2(password, keySalt) for a password and a wallet signature
/// otherwise. Each kind of value has its own subkey ([deviceSubkey]): the
/// public key and the wallet are each sealed with a fresh random nonce
/// (`nonce || ciphertext || mac`), beside a key check, and drive keys on
/// drive rows are wrapped with the drive-key subkey, a fresh nonce and their
/// drive ID as AAD ([wrapDriveKey]).
///
/// Any other value is from a newer build: [ProfileFormatTooNewException].
const currentProfileFormat = 2;

@DriftAccessor(include: {'../queries/profile_queries.drift'})
class ProfileDao extends DatabaseAccessor<Database> with _$ProfileDaoMixin {
  ProfileDao(super.db);

  /// Loads the default profile with [password], the device password.
  ///
  /// A profile in the format before 3.0 is read with the code that wrote it
  /// and, once that has proven the password, rewritten in the current format
  /// ([migrateToCurrentFormat]). If the rewrite fails the profile is left as
  /// it was and still opens; it is tried again on the next unlock.
  ///
  /// The key returned, [ProfileLoadDetails.key], is what wraps drive keys on
  /// this device: the drive-key subkey in the current format, the password's
  /// key in the old one.
  ///
  /// Throws a [ProfilePasswordIncorrectException] if the password is wrong,
  /// and [ProfileFormatTooNewException] for a profile a newer build saved.
  Future<ProfileLoadDetails> loadDefaultProfile(String password) async {
    final profile = await defaultProfile().getSingle();

    switch (profile.formatVersion) {
      case 1:
        return _loadFormat1AndMigrate(profile, password);
      case currentProfileFormat:
        return _loadCurrentFormat(profile, password);
      default:
        throw ProfileFormatTooNewException(profile.formatVersion);
    }
  }

  Future<ProfileLoadDetails> _loadCurrentFormat(
    Profile profile,
    String password,
  ) async {
    final method = DeviceUnlockMethod.fromValue(profile.unlockMethod);
    if (method != DeviceUnlockMethod.password) {
      throw ProfileUnlockMethodException(profile.unlockMethod);
    }

    final passwordKey = await _passwordKey(password, profile.keySalt);
    final deviceKey = await deriveDeviceKey(
      secret: passwordKey,
      deviceSalt: profile.deviceSalt!,
      method: DeviceUnlockMethod.password,
    );

    return _openCurrentFormat(
      profile,
      deviceKey,
      onWrongKey: ProfilePasswordIncorrectException.new,
    );
  }

  /// Loads a current-format profile whose device key comes from a wallet
  /// ([DeviceUnlockMethod.wander], `solana` or `ethereum`): the key from
  /// `DeviceUnlocker`.
  ///
  /// Throws [DeviceKeyMismatchException] when [deviceKey] does not open it,
  /// as with a wallet whose signature changed: nothing is read with a wrong
  /// key.
  Future<ProfileLoadDetails> loadDefaultProfileWithDeviceKey(
    SecretKey deviceKey,
  ) async {
    final profile = await defaultProfile().getSingle();
    if (profile.formatVersion > currentProfileFormat) {
      throw ProfileFormatTooNewException(profile.formatVersion);
    }
    final keyCheck = profile.keyCheck;
    if (profile.formatVersion != currentProfileFormat ||
        keyCheck == null ||
        !await keyCheckMatches(deviceKey, keyCheck)) {
      throw const DeviceKeyMismatchException();
    }
    return _openCurrentFormat(
      profile,
      deviceKey,
      onWrongKey: DeviceKeyMismatchException.new,
    );
  }

  /// What a current-format profile keeps about its device key.
  Future<DeviceRecord?> deviceRecord() async {
    final profile = await getDefaultProfile();
    if (profile == null || profile.formatVersion != currentProfileFormat) {
      return null;
    }
    final method = DeviceUnlockMethod.fromValue(profile.unlockMethod);
    if (method == null || profile.deviceSalt == null) return null;
    return DeviceRecord(
      method: method,
      deviceSalt: profile.deviceSalt!,
      keyCheck: profile.keyCheck,
    );
  }

  Future<ProfileLoadDetails> _openCurrentFormat(
    Profile profile,
    SecretKey deviceKey, {
    required Exception Function() onWrongKey,
  }) async {
    final String publicKey;
    try {
      publicKey = utf8.decode(await openSealed(
        await deviceSubkey(deviceKey, DeviceKeyPurpose.publicKey),
        profile.encryptedPublicKey,
      ));
    } on SecretBoxAuthenticationError catch (_) {
      throw onWrongKey();
    }

    final driveKeyWrap =
        await deviceSubkey(deviceKey, DeviceKeyPurpose.driveKey);

    switch (ProfileType.values[profile.profileType]) {
      case ProfileType.json:
        final Map<String, dynamic> walletJwk;
        try {
          walletJwk = json.decode(utf8.decode(await openSealed(
            await deviceSubkey(deviceKey, DeviceKeyPurpose.wallet),
            profile.encryptedWallet,
          )));
        } on SecretBoxAuthenticationError catch (_) {
          throw onWrongKey();
        }
        return ProfileLoadDetails(
          details: profile,
          wallet: Wallet.fromJwk(walletJwk),
          key: driveKeyWrap,
          deviceKey: deviceKey,
          walletPublicKey: publicKey,
        );
      case ProfileType.arConnect:
        return ProfileLoadDetails(
          details: profile,
          // Knows its address from the key just unlocked, so unlocking never
          // asks Wander, which may be locked.
          wallet: ArConnectWallet(ArConnectService(), publicKey: publicKey),
          key: driveKeyWrap,
          deviceKey: deviceKey,
          walletPublicKey: publicKey,
        );
    }
  }

  /// The format before 3.0, read exactly as it was written, then rewritten.
  Future<ProfileLoadDetails> _loadFormat1AndMigrate(
    Profile profile,
    String password,
  ) async {
    final profileSalt = profile.keySalt;
    final profileKdRes =
        await compute<Map<String, dynamic>, ProfileKeyDerivationResult>(
            deriveKey, {
      'password': password,
      'salt': profileSalt,
    });

    // Checks the password for both JSON and ArConnect by decrypting the
    // stored public key.
    String publicKey;

    try {
      publicKey = await compute(decodeAndDecryptWithAeGsm, {
        'data': profile.encryptedPublicKey,
        'nonce': profileSalt,
        'key': profileKdRes.key,
      });
    } on SecretBoxAuthenticationError catch (_) {
      throw ProfilePasswordIncorrectException();
    }

    final parsedProfileType = ProfileType.values[profile.profileType];
    String? walletJson;
    final Wallet wallet;

    switch (parsedProfileType) {
      case ProfileType.json:
        try {
          walletJson = await compute(decodeAndDecryptWithAeGsm, {
            'data': profile.encryptedWallet,
            'nonce': profileSalt,
            'key': profileKdRes.key,
          });
        } on SecretBoxAuthenticationError catch (_) {
          throw ProfilePasswordIncorrectException();
        }
        wallet = Wallet.fromJwk(json.decode(walletJson!));
      case ProfileType.arConnect:
        wallet = ArConnectWallet(ArConnectService(), publicKey: publicKey);
    }

    try {
      final deviceKey = await migrateToCurrentFormat(
        profile: profile,
        format1Key: profileKdRes.key,
        publicKey: publicKey,
        walletJson: walletJson,
      );
      logger.i('The local profile was rewritten in format '
          '$currentProfileFormat');
      return ProfileLoadDetails(
        details: await defaultProfile().getSingle(),
        wallet: wallet,
        key: await deviceSubkey(deviceKey, DeviceKeyPurpose.driveKey),
        deviceKey: deviceKey,
        walletPublicKey: publicKey,
      );
    } catch (e) {
      // The transaction rolled back. Another unlock (another tab, a second
      // tap) may have rewritten the profile meanwhile: then it opens the
      // current way, with the same password.
      final now = await defaultProfile().getSingle();
      if (now.formatVersion == currentProfileFormat) {
        return _loadCurrentFormat(now, password);
      }
      // Otherwise the profile and every drive key are as they were, and the
      // profile still opens with the old format.
      logger.w('Could not rewrite the local profile in the current format; '
          'keeping the old one: ${e.runtimeType}');
    }

    return ProfileLoadDetails(
      details: await defaultProfile().getSingle(),
      wallet: wallet,
      key: profileKdRes.key,
      walletPublicKey: publicKey,
    );
  }

  /// Rewrites a format 1 profile in the current format, in one transaction,
  /// and returns its device key:
  ///
  /// - a new random device salt, and the device key from it and the
  ///   password's key ([format1Key], already proven);
  /// - the public key and the wallet sealed again under their subkeys, each
  ///   with its own random nonce, and a key check;
  /// - every drive key stored on this device unwrapped with the old key and
  ///   wrapped with the drive-key subkey and its drive ID.
  ///
  /// A stored drive key the old key can't open is useless anyway: it is
  /// dropped, and the drive marked so the next session starts with it locked
  /// (its password opens it again). It must not keep the account in format
  /// 1. Anything else that fails throws and rolls the whole of it back, as
  /// does a profile another unlock has rewritten meanwhile
  /// ([ProfileAlreadyMigratedException]).
  @visibleForTesting
  Future<SecretKey> migrateToCurrentFormat({
    required Profile profile,
    required SecretKey format1Key,
    required String publicKey,
    required String? walletJson,
  }) async {
    final deviceSalt = newDeviceSalt();
    final deviceKey = await deriveDeviceKey(
      secret: await format1Key.extractBytes(),
      deviceSalt: deviceSalt,
      method: DeviceUnlockMethod.password,
    );
    final driveKeyWrap =
        await deviceSubkey(deviceKey, DeviceKeyPurpose.driveKey);

    final sealedPublicKey = await seal(
      await deviceSubkey(deviceKey, DeviceKeyPurpose.publicKey),
      utf8.encode(publicKey),
    );
    final sealedWallet = walletJson == null
        ? Uint8List(0)
        : await seal(
            await deviceSubkey(deviceKey, DeviceKeyPurpose.wallet),
            utf8.encode(walletJson),
          );
    final keyCheck = await makeKeyCheck(deviceKey);

    await transaction(() async {
      await _rewrapDriveKeys(from: format1Key, to: driveKeyWrap);

      final updated = await (update(profiles)
            ..where((p) => p.id.equals(profile.id) & p.formatVersion.equals(1)))
          .write(ProfilesCompanion(
        formatVersion: const Value(currentProfileFormat),
        deviceSalt: Value(deviceSalt),
        unlockMethod: Value(DeviceUnlockMethod.password.value),
        encryptedPublicKey: Value(sealedPublicKey),
        encryptedWallet: Value(sealedWallet),
        keyCheck: Value(keyCheck),
        olderCopiesCleared: const Value(false),
      ));
      // Another unlock rewrote it first: this whole transaction, the drive
      // keys it rewrapped or dropped included, rolls back.
      if (updated != 1) {
        throw const ProfileAlreadyMigratedException();
      }
    });

    return deviceKey;
  }

  /// Password changes saved to finish ([DriveDao.saveKeyChange]) are sealed
  /// with the profile key too: left behind, a change would never finish. One
  /// the old key doesn't open was unreadable already, and is left as it is.
  Future<void> _rewrapKeyChanges({
    required SecretKey from,
    required SecretKey to,
  }) async {
    final db = attachedDatabase;
    for (final row in await select(db.driveKeyChanges).get()) {
      final binding = DriveDao.keyChangeBinding(row.driveId, row.keyId);
      final List<int> key;
      try {
        key = await unwrapDriveKey(
          encryptedKey: row.encryptedKey,
          iv: row.keyEncryptionIv,
          wrapKey: from,
          driveId: binding,
        );
      } on SecretBoxAuthenticationError {
        logger.w('A saved password change the profile key does not open');
        continue;
      }
      final box = await wrapDriveKey(key, to, binding);
      await (update(db.driveKeyChanges)
            ..where((c) => c.driveId.equals(row.driveId)))
          .write(DriveKeyChangesCompanion(
        encryptedKey: Value(box.concatenation(nonce: false)),
        keyEncryptionIv: Value(Uint8List.fromList(box.nonce)),
      ));
    }
  }

  /// The same for the earlier keys of drives whose password was changed
  /// (`drive_keys`). A ring is only useful whole: if one of a drive's keys
  /// can't be opened, all of that drive's stored keys go and it starts
  /// locked. Returns how many drives that happened to.
  Future<int> _rewrapEarlierDriveKeys({
    required SecretKey from,
    required SecretKey to,
  }) async {
    final db = attachedDatabase;
    final rows = await select(db.driveKeys).get();
    final byDrive = <String, List<StoredDriveKey>>{};
    for (final row in rows) {
      byDrive.putIfAbsent(row.driveId, () => []).add(row);
    }

    var dropped = 0;
    for (final entry in byDrive.entries) {
      final driveId = entry.key;
      final stillStored = await (select(db.drives)
            ..where((d) => d.id.equals(driveId) & d.encryptedKey.isNotNull()))
          .getSingleOrNull();
      try {
        // A drive whose current key was just dropped keeps none.
        if (stillStored == null) throw SecretBoxAuthenticationError();
        final rewrapped = [
          for (final row in entry.value)
            (
              row.keyId,
              await wrapDriveKey(
                await unwrapDriveKey(
                  encryptedKey: row.encryptedKey,
                  iv: row.keyEncryptionIv,
                  wrapKey: from,
                  driveId: '$driveId/${row.keyId}',
                ),
                to,
                '$driveId/${row.keyId}',
              ),
            ),
        ];
        for (final (keyId, box) in rewrapped) {
          await (update(db.driveKeys)
                ..where(
                    (k) => k.driveId.equals(driveId) & k.keyId.equals(keyId)))
              .write(DriveKeysCompanion(
            encryptedKey: Value(box.concatenation(nonce: false)),
            keyEncryptionIv: Value(Uint8List.fromList(box.nonce)),
          ));
        }
      } on SecretBoxAuthenticationError {
        await (delete(db.driveKeys)..where((k) => k.driveId.equals(driveId)))
            .go();
        if (stillStored != null) {
          dropped++;
          await (update(db.drives)..where((d) => d.id.equals(driveId)))
              .write(const DrivesCompanion(
            encryptedKey: Value(null),
            keyEncryptionIv: Value(null),
            currentKeyId: Value(null),
          ));
          await into(db.forgottenDrives).insert(
            ForgottenDrivesCompanion.insert(driveId: driveId),
            mode: InsertMode.insertOrIgnore,
          );
        }
      }
    }
    return dropped;
  }

  /// Wraps every drive key stored on this device with [to] instead of
  /// [from]. Run inside the transaction that changes the profile's key.
  ///
  /// A stored drive key [from] can't open is useless anyway: it is dropped,
  /// and the drive marked so the next session starts with it locked (its
  /// password opens it again).
  Future<void> _rewrapDriveKeys({
    required SecretKey from,
    required SecretKey to,
  }) async {
    final withKeys = await (select(attachedDatabase.drives)
          ..where((d) => d.encryptedKey.isNotNull()))
        .get();

    var dropped = 0;
    for (final drive in withKeys) {
      final List<int> driveKey;
      try {
        driveKey = await unwrapDriveKey(
          encryptedKey: drive.encryptedKey!,
          iv: drive.keyEncryptionIv!,
          wrapKey: from,
          driveId: drive.id,
        );
      } on SecretBoxAuthenticationError {
        dropped++;
        await (update(attachedDatabase.drives)
              ..where((d) => d.id.equals(drive.id)))
            .write(const DrivesCompanion(
          encryptedKey: Value(null),
          keyEncryptionIv: Value(null),
          currentKeyId: Value(null),
        ));
        await into(attachedDatabase.forgottenDrives).insert(
          ForgottenDrivesCompanion.insert(driveId: drive.id),
          mode: InsertMode.insertOrIgnore,
        );
        continue;
      }
      final box = await wrapDriveKey(driveKey, to, drive.id);
      await (update(attachedDatabase.drives)
            ..where((d) => d.id.equals(drive.id)))
          .write(DrivesCompanion(
        encryptedKey: Value(box.concatenation(nonce: false)),
        keyEncryptionIv: Value(Uint8List.fromList(box.nonce)),
      ));
    }
    dropped += await _rewrapEarlierDriveKeys(from: from, to: to);
    await _rewrapKeyChanges(from: from, to: to);
    if (dropped > 0) {
      logger.w('Dropped $dropped stored drive keys the profile key could '
          'not open; those drives start locked');
    }
  }

  /// Whether this device may still hold format 1 copies of the profile to
  /// clear: older database stores, reset copies, free pages. True for a
  /// current-format profile until [markOlderCopiesCleared].
  Future<bool> needsOlderCopiesCleared() async {
    final profile = await getDefaultProfile();
    return profile != null &&
        profile.formatVersion == currentProfileFormat &&
        !profile.olderCopiesCleared;
  }

  Future<void> markOlderCopiesCleared() =>
      update(profiles).write(const ProfilesCompanion(
        olderCopiesCleared: Value(true),
      ));

  Future<List<int>> _passwordKey(String password, List<int> keySalt) async {
    final derived =
        await compute<Map<String, dynamic>, ProfileKeyDerivationResult>(
            deriveKey, {
      'password': password,
      'salt': keySalt,
    });
    return derived.key.extractBytes();
  }

  Future<Profile?> getDefaultProfile() async {
    final profile = await (select(profiles)..limit(1)).getSingleOrNull();
    return profile;
  }

  Future<void> deleteProfile() async {
    final profile = await defaultProfile().getSingle();

    await (delete(profiles)..where((p) => p.id.equals(profile.id))).go();
  }

  /// Adds a profile for [wallet], in the current format, unlocked on this
  /// device by [password]. Returns the key that wraps the drive keys this
  /// device remembers (the drive-key subkey of the device key).
  Future<SecretKey> addProfile(
    String username,
    String password,
    Wallet wallet,
    ProfileType profileType, {
    String? sourceWalletAddress,
  }) async {
    logger.d('Adding profile with type $profileType');

    final lock = await _newPasswordLock(password);

    await _insertProfile(
      username: username,
      wallet: wallet,
      profileType: profileType,
      keySalt: lock.keySalt,
      record: lock.record,
      deviceKey: lock.deviceKey,
      sourceWalletAddress: sourceWalletAddress,
    );

    return deviceSubkey(lock.deviceKey, DeviceKeyPurpose.driveKey);
  }

  /// A new device key for [password]: a fresh password salt and device salt,
  /// and the key check that goes with them. What [addProfile] and
  /// [replacePassword] lock a profile with.
  Future<_PasswordLock> _newPasswordLock(String password) async {
    final keySalt = randomBytes(16);
    final deviceSalt = newDeviceSalt();
    final deviceKey = await deriveDeviceKey(
      secret: await _passwordKey(password, keySalt),
      deviceSalt: deviceSalt,
      method: DeviceUnlockMethod.password,
    );
    return _PasswordLock(
      keySalt: keySalt,
      deviceKey: deviceKey,
      record: DeviceRecord(
        method: DeviceUnlockMethod.password,
        deviceSalt: deviceSalt,
        keyCheck: await makeKeyCheck(deviceKey),
      ),
    );
  }

  /// Locks the profile on this device with [newPassword] instead of
  /// [currentPassword], which must open it. Returns the new key that wraps
  /// the drive keys this device remembers (see [addProfile]).
  ///
  /// The profile is sealed again exactly as [addProfile] seals a new one,
  /// under a new password salt and device salt, and every stored drive key is
  /// wrapped again with the new key, all in one transaction: on any failure
  /// the profile and the drive keys are as they were, and [currentPassword]
  /// still opens it.
  ///
  /// Only for a current-format profile unlocked by a password. Throws
  /// [ProfilePasswordIncorrectException] for a [currentPassword] that doesn't
  /// open it, and [ProfileUnlockMethodException] for any other profile.
  Future<SecretKey> replacePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    final profile = await defaultProfile().getSingle();
    if (profile.formatVersion != currentProfileFormat) {
      throw ProfileUnlockMethodException(profile.unlockMethod);
    }
    // Opened first: proves the current password, and gives the wallet and
    // the key the stored drive keys are wrapped with now.
    final current = await _loadCurrentFormat(profile, currentPassword);

    final lock = await _newPasswordLock(newPassword);
    final sealed = await _sealProfile(
      deviceKey: lock.deviceKey,
      wallet: current.wallet,
      profileType: ProfileType.values[profile.profileType],
      publicKey: current.walletPublicKey,
    );
    final driveKeyWrap =
        await deviceSubkey(lock.deviceKey, DeviceKeyPurpose.driveKey);

    await transaction(() async {
      await _rewrapDriveKeys(from: current.key, to: driveKeyWrap);

      final updated = await (update(profiles)
            ..where((p) =>
                p.id.equals(profile.id) &
                p.keySalt.equals(profile.keySalt) &
                p.formatVersion.equals(currentProfileFormat)))
          .write(ProfilesCompanion(
        keySalt: Value(lock.keySalt),
        deviceSalt: Value(lock.record.deviceSalt),
        keyCheck: Value(lock.record.keyCheck),
        encryptedPublicKey: Value(sealed.publicKey),
        encryptedWallet: Value(sealed.wallet),
      ));
      // Changed by something else meanwhile: all of this rolls back.
      if (updated != 1) {
        throw StateError('The profile changed while its password was being '
            'replaced');
      }
      // Last, in the transaction: a key write waiting on it wraps with the
      // new key, whatever profile it took before.
      await RetiredWrapKeys.retire(current.key, driveKeyWrap);
    }).catchError((Object e) async {
      await RetiredWrapKeys.restore(current.key);
      throw e;
    });

    return driveKeyWrap;
  }

  /// Adds a profile whose device key comes from a wallet: [record] holds the
  /// method, device salt and key check that `DeviceUnlocker` made with
  /// [deviceKey]. For signing in without a password.
  Future<void> addProfileWithDeviceKey({
    required Wallet wallet,
    required ProfileType profileType,
    required DeviceRecord record,
    required SecretKey deviceKey,
    String? sourceWalletAddress,
  }) {
    assert(record.method != DeviceUnlockMethod.password);
    return _insertProfile(
      username: 'user.username',
      wallet: wallet,
      profileType: profileType,
      // No password, so no password salt. The column is not null.
      keySalt: Uint8List(0),
      record: record,
      deviceKey: deviceKey,
      sourceWalletAddress: sourceWalletAddress,
    );
  }

  Future<void> _insertProfile({
    required String username,
    required Wallet wallet,
    required ProfileType profileType,
    required Uint8List keySalt,
    required DeviceRecord record,
    required SecretKey deviceKey,
    String? sourceWalletAddress,
  }) async {
    final publicKey = await wallet.getOwner();
    final sealed = await _sealProfile(
      deviceKey: deviceKey,
      wallet: wallet,
      profileType: profileType,
      publicKey: publicKey,
    );

    await into(profiles).insert(
      ProfilesCompanion.insert(
        id: await wallet.getAddress(),
        username: username,
        encryptedWallet: sealed.wallet,
        keySalt: keySalt,
        profileType: profileType.index,
        walletPublicKey: publicKey,
        encryptedPublicKey: sealed.publicKey,
        sourceWalletAddress: Value(sourceWalletAddress),
        formatVersion: const Value(currentProfileFormat),
        deviceSalt: Value(record.deviceSalt),
        unlockMethod: Value(record.method.value),
        keyCheck: Value(record.keyCheck),
      ),
    );
  }

  /// The wallet and its public key sealed under [deviceKey]'s subkeys, each
  /// with a fresh random nonce.
  Future<({Uint8List wallet, Uint8List publicKey})> _sealProfile({
    required SecretKey deviceKey,
    required Wallet wallet,
    required ProfileType profileType,
    required String publicKey,
  }) async {
    final sealedWallet = switch (profileType) {
      ProfileType.json => await seal(
          await deviceSubkey(deviceKey, DeviceKeyPurpose.wallet),
          utf8.encode(json.encode(wallet.toJwk())),
        ),
      // Wander keeps the key; the profile holds no wallet.
      ProfileType.arConnect => Uint8List(0),
    };
    return (
      wallet: sealedWallet,
      publicKey: await seal(
        await deviceSubkey(deviceKey, DeviceKeyPurpose.publicKey),
        utf8.encode(publicKey),
      ),
    );
  }
}

/// A password's device key, with what the profile stores beside it.
class _PasswordLock {
  const _PasswordLock({
    required this.keySalt,
    required this.deviceKey,
    required this.record,
  });

  final Uint8List keySalt;
  final SecretKey deviceKey;
  final DeviceRecord record;
}

class ProfileLoadDetails {
  final Profile details;
  final Wallet wallet;

  /// What wraps drive keys on this device: the drive-key subkey of the device
  /// key, or for a format 1 profile that could not be rewritten, the
  /// password's key.
  final SecretKey key;

  /// The device key itself, for a current-format profile.
  final SecretKey? deviceKey;
  final String walletPublicKey;
  ProfileLoadDetails({
    required this.details,
    required this.wallet,
    required this.key,
    required this.walletPublicKey,
    this.deviceKey,
  });
}

Future<String> decodeAndDecryptWithAeGsm(
  Map<String, dynamic> args,
) async {
  ArDriveCrypto crypto = ArDriveCrypto();

  return utf8.decode(
    await aesGcm.decrypt(
      crypto.secretBoxFromDataWithMacConcatenation(
        args['data'] as Uint8List,
        nonce: args['nonce'] as Uint8List,
      ),
      secretKey: args['key'] as SecretKey,
    ),
  );
}

Future<ProfileKeyDerivationResult> deriveKey(
  Map<String, dynamic> args,
) {
  ArDriveCrypto crypto = ArDriveCrypto();

  return crypto.deriveProfileKey(
      args['password'] as String, args['salt'] as List<int>?);
}
