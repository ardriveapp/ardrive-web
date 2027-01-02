import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

/// The vectors in `drive_key_argon2id_vectors.json` freeze `argon2id-v1`
/// (docs/ArweaveFS.md, "Drive privacy"). Every ArDrive app must make these
/// exact keys; core-js matched them with Node's own Argon2id and HKDF.
/// Hex, without a package for it.
final hex = (
  encode: (List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
  decode: (String text) => [
        for (var i = 0; i < text.length; i += 2)
          int.parse(text.substring(i, i + 2), radix: 16),
      ],
);

void main() {
  final vectors = jsonDecode(
      File('test/core/crypto/drive_key_argon2id_vectors.json')
          .readAsStringSync()) as Map<String, dynamic>;
  final rows = (vectors['rows'] as List).cast<Map<String, dynamic>>();
  final driveId = vectors['driveId'] as String;
  final signature = Uint8List.fromList(hex.decode(vectors['sig'] as String));
  // The vectors give the address as hex; the app holds it as base64url.
  final address = base64Url
      .encode(hex.decode(vectors['address'] as String))
      .replaceAll('=', '');

  setUp(DriveKeyArgon2id.clearCache);

  test('the salt is SHA-256 of the prefix and the address bytes', () async {
    expect(hex.encode(await DriveKeyArgon2id.salt(address)), vectors['salt']);
  });

  for (final row in rows) {
    final password = row['password'] as String;
    final label = password.length > 24
        ? '${password.substring(0, 24)}... (${password.length})'
        : password;

    test('matches the vector for "$label"', () async {
      final kdf = DriveKeyArgon2id();
      final stretched = await kdf.stretch(password, address);
      expect(hex.encode(stretched), row['stretched']);

      final key = await kdf.driveKey(
          stretched: stretched, walletSignature: signature, driveId: driveId);
      expect(hex.encode(await key.key.extractBytes()), row['key']);

      // The vector's ciphertext opens with it, and with nothing else.
      final ct = Uint8List.fromList(hex.decode(row['ct'] as String));
      final iv = Uint8List.fromList(hex.decode(row['iv'] as String));
      await ArDriveCrypto().decrypt(ct, key.key, iv);
      final hkdfKey = await ArDriveCrypto().driveKeyFromSignature(
          signature, utf8.encode(password),
          generated: true);
      expect(() => ArDriveCrypto().decrypt(ct, hkdfKey.key, iv),
          throwsA(isA<SecretBoxAuthenticationError>()));
    });
  }

  test('one hash per password and wallet, however many drives', () async {
    final counting = _CountingArgon2id();
    final kdf = DriveKeyArgon2id(sealing: Sealing(argon2id: counting));
    await Future.wait([
      kdf.stretch('same password', address),
      kdf.stretch('same password', address),
    ]);
    await kdf.stretch('same password', address);
    expect(counting.calls, 1);

    await kdf.stretch('another password', address);
    expect(counting.calls, 2);

    DriveKeyArgon2id.clearCache();
    await kdf.stretch('same password', address);
    expect(counting.calls, 3);
  });

  test('a sign-out during an attempt leaves nothing cached', () async {
    final counting = _CountingArgon2id();
    final kdf = DriveKeyArgon2id(sealing: Sealing(argon2id: counting));

    // Cleared while the hash runs.
    final during = kdf.stretch('pw', address);
    DriveKeyArgon2id.clearCache();
    await during;
    await kdf.stretch('pw', address);
    expect(counting.calls, 2);

    // An attempt that began before the sign-out and hashes after it.
    final before = DriveKeyArgon2id.generation;
    DriveKeyArgon2id.clearCache();
    await kdf.stretch('other', address, generation: before);
    await kdf.stretch('other', address);
    expect(counting.calls, 4);
  });

  test('a failed hash is reported as such and not kept', () async {
    final failing = _CountingArgon2id(fail: true);
    final kdf = DriveKeyArgon2id(sealing: Sealing(argon2id: failing));
    await expectLater(
        kdf.stretch('pw', address), throwsA(isA<DrivePasswordHashException>()));
    await expectLater(
        kdf.stretch('pw', address), throwsA(isA<DrivePasswordHashException>()));
    expect(failing.calls, 2);
  });

  test('an empty password is refused', () async {
    await expectLater(DriveKeyArgon2id().stretch('', address),
        throwsA(isA<DrivePasswordHashException>()));
  });
}

class _CountingArgon2id implements Argon2idKdf {
  _CountingArgon2id({this.fail = false});

  final bool fail;
  int calls = 0;

  @override
  Future<Uint8List> derive({
    required List<int> password,
    required List<int> salt,
    required Argon2Settings settings,
  }) async {
    calls++;
    await Future<void>.delayed(Duration.zero);
    if (fail) throw StateError('Argon2id did not load');
    return Uint8List(32)..[0] = password.length;
  }
}
