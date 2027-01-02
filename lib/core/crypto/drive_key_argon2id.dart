import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show Argon2Settings;
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:arweave/arweave.dart' show Tag;
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart';
import 'package:uuid/uuid.dart';

/// The tag that names how a private drive's key is made (ArFS 0.16). Only a
/// hint: a reader tries every derivation it knows before it calls a password
/// wrong, because a tool that doesn't know the tag may drop it on a rename.
const driveKeyDerivationTag = 'Drive-Key-Derivation';

/// The drive key in `docs/ArweaveFS.md`, "Drive privacy": the password is
/// stretched with Argon2id before it is mixed with the wallet's signature.
const driveKeyArgon2idV1 = 'argon2id-v1';

/// The tags an `argon2id-v1` drive's metadata carries, besides ArFS's own.
final driveKeyArgon2idTags = [Tag(driveKeyDerivationTag, driveKeyArgon2idV1)];

/// Fixed by the spec. A drive made with these is read with these forever.
const driveKeyArgon2idSettings = Argon2Settings(m: 65536, t: 3, p: 1);

const _saltPrefix = 'ArDrive drive password v1';
const _infoPrefix = 'ArDrive drive key argon2id-v1';

/// Thrown when Argon2id couldn't run (its module didn't load, or the browser
/// ran out of memory). Says nothing about the password.
class DrivePasswordHashException implements Exception {
  const DrivePasswordHashException(this.cause);

  final Object cause;

  @override
  String toString() => 'DrivePasswordHashException($cause)';
}

/// `argon2id-v1` drive keys.
///
/// The slow step, [stretch], depends only on the password and the wallet, so
/// it runs once per password tried in a session, never once per drive: its
/// result is kept in memory (never on disk) until [clearCache], which
/// sign-out calls.
class DriveKeyArgon2id {
  DriveKeyArgon2id({Sealing? sealing}) : _sealing = sealing ?? Sealing();

  final Sealing _sealing;

  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: keyByteLength);

  static final _cache = <String, Future<Uint8List>>{};
  static var _generation = 0;

  /// Changes at every [clearCache]. An attempt that began before a sign-out
  /// passes the value it began with to [stretch], which then keeps nothing.
  static int get generation => _generation;

  /// Forgets every stretched password. Called on sign-out.
  static void clearCache() {
    _generation++;
    _cache.clear();
  }

  /// SHA-256 of "ArDrive drive password v1" and the owner's address as its
  /// 32 decoded bytes.
  static Future<Uint8List> salt(String ownerAddress) async {
    final address = utils.decodeBase64ToBytes(ownerAddress);
    final hash = await Sha256().hash([...utf8.encode(_saltPrefix), ...address]);
    return Uint8List.fromList(hash.bytes);
  }

  /// Argon2id of the NFC-normalised password, salted by the owner's address.
  ///
  /// Throws [DrivePasswordHashException] when Argon2id couldn't run.
  ///
  /// [generation] is [DriveKeyArgon2id.generation] when the caller's attempt
  /// began. If the cache was cleared since (a sign-out), the hash is made but
  /// neither read from nor kept in the cache.
  Future<Uint8List> stretch(
    String password,
    String ownerAddress, {
    int? generation,
  }) async {
    final startedIn = generation ?? _generation;
    final cacheKey = await _cacheKey(password, ownerAddress);
    final current = startedIn == _generation;
    final cached = current ? _cache[cacheKey] : null;
    if (cached != null) return cached;

    final pending = () async {
      try {
        return await _sealing.passwordKek(
          password,
          salt: await salt(ownerAddress),
          settings: driveKeyArgon2idSettings,
        );
      } catch (e) {
        throw DrivePasswordHashException(e);
      }
    }();
    // Checked again with no await between it and the insert: a sign-out
    // during the hash above clears the map, so nothing outlives it.
    if (!current) return pending;
    _cache[cacheKey] = pending;
    try {
      return await pending;
    } catch (_) {
      // Not kept: a later try may load Argon2id.
      if (identical(_cache[cacheKey], pending)) _cache.remove(cacheKey);
      rethrow;
    }
  }

  /// HKDF-SHA256 of the stretched password and the wallet's v2 signature for
  /// [driveId], with 32 zero bytes of salt.
  Future<DriveKey> driveKey({
    required Uint8List stretched,
    required Uint8List walletSignature,
    required String driveId,
  }) async {
    final key = await _hkdf.deriveKey(
      secretKey: SecretKey([...stretched, ...walletSignature]),
      nonce: Uint8List(32),
      info: [...utf8.encode(_infoPrefix), ...Uuid.parse(driveId)],
    );
    return DriveKey(key, true);
  }

  /// The password itself never becomes a map key.
  static Future<String> _cacheKey(String password, String ownerAddress) async {
    final hash = await Sha256()
        .hash([...utf8.encode(ownerAddress), 0, ...utf8.encode(password)]);
    return base64.encode(hash.bytes);
  }
}
