import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:unorm_dart/unorm_dart.dart' as unorm;

import 'seal_codec.dart';
import 'sealing.dart';

/// Off the web (tests, mobile): Argon2id in Dart, and unorm's NFC.
Argon2idKdf argon2id() => _DartArgon2id();

/// NFC as the browser and Node compute it. unorm differs in one known place:
/// it reads U+D7A4, unassigned, as a Hangul syllable, and so decomposes it and
/// composes a following jamo into it. U+D7A4 has no decomposition and
/// composes with nothing, so text is normalised in pieces on either side of
/// it, and it passes through as it is.
String nfc(String text) {
  if (!text.contains('\uD7A4')) return unorm.nfc(text);
  return text.split('\uD7A4').map(unorm.nfc).join('\uD7A4');
}

class _DartArgon2id implements Argon2idKdf {
  @override
  Future<Uint8List> derive({
    required List<int> password,
    required List<int> salt,
    required Argon2Settings settings,
  }) {
    // On its own isolate: at the drive-key settings it takes most of a
    // second, which would freeze the app's UI on mobile and desktop.
    final (m, t, p) = (settings.m, settings.t, settings.p);
    final pw = List<int>.of(password);
    final s = List<int>.of(salt);
    return Isolate.run(() async {
      final key = await DartArgon2id(
        parallelism: p,
        memory: m,
        iterations: t,
        hashLength: keyBytes,
      ).deriveKey(secretKey: SecretKey(pw), nonce: s);
      return Uint8List.fromList(await key.extractBytes());
    });
  }
}
