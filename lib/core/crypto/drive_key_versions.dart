import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:uuid/uuid.dart';

/// The tag that names the drive key an entity was encrypted with, and the key
/// a `drive-key` record introduces (docs/ArweaveFS.md, "Drive key versions").
/// Only a hint: a reader tries every key it holds.
const driveKeyIdTag = 'Drive-Key-Id';

/// `Entity-Type` of the record written when a drive's password changes.
const driveKeyEntityType = 'drive-key';

/// The id, inside a record, of the key a drive was created with. Entities
/// under that key carry no `Drive-Key-Id`.
const originalDriveKeyId = 'original';

const _keyInfoPrefix = 'ArDrive drive key version argon2id-v1';
const _recordLabel = 'ArDrive drive key record v1';
const _padTo = 1024;
const _ivLength = 12;

/// No real record comes near this: a key is about 80 bytes of it.
const _maxRecordLength = 1024 * 1024;

/// A record that didn't open, or opened and isn't the record it claims to be.
class DriveKeyRecordException implements Exception {
  const DriveKeyRecordException(this.reason);

  final String reason;

  @override
  String toString() => 'DriveKeyRecordException($reason)';
}

/// One key of a drive: [id] is [originalDriveKeyId] or a `Drive-Key-Id`.
class DriveKeyVersion {
  DriveKeyVersion(this.id, List<int> bytes)
      : bytes = Uint8List.fromList(bytes) {
    if (this.bytes.length != keyByteLength) {
      throw const DriveKeyRecordException('a drive key is 32 bytes');
    }
    if (id != originalDriveKeyId) {
      _uuidBytes(id);
      // One spelling of an id, so ids compare as text.
      if (id != id.toLowerCase()) {
        throw const DriveKeyRecordException('a key id is lowercase');
      }
    }
  }

  final String id;
  final Uint8List bytes;

  SecretKey get key => SecretKey(bytes);
}

/// A `drive-key` record's contents once opened: the key it introduces is
/// the one that opened it, and [earlier] are all the keys before it.
class OpenedDriveKeyRecord {
  OpenedDriveKeyRecord(this.keyId, this.earlier);

  final String keyId;
  final List<DriveKeyVersion> earlier;
}

/// A record ready to post: [data] is the ciphertext and tag, [iv] goes in
/// `Cipher-IV`.
class SealedDriveKeyRecord {
  SealedDriveKeyRecord(this.keyId, this.iv, this.data);

  final String keyId;
  final Uint8List iv;
  final Uint8List data;
}

/// Every key of one drive that this device can make or was given.
class DriveKeyRing {
  DriveKeyRing._(this.keys, this.current);

  /// Oldest knowledge first; no two entries share key bytes.
  final List<DriveKeyVersion> keys;

  /// The key every new write uses.
  final DriveKeyVersion current;

  /// A drive whose password never changed.
  factory DriveKeyRing.original(List<int> key) {
    final only = DriveKeyVersion(originalDriveKeyId, key);
    return DriveKeyRing._([only], only);
  }

  /// A ring read back from where this device keeps it: [current] and the
  /// keys before it, as [DriveKeyRing.fromRecords] once made them.
  factory DriveKeyRing.stored({
    required DriveKeyVersion current,
    required List<DriveKeyVersion> earlier,
  }) {
    final keys = <DriveKeyVersion>[];
    for (final k in [...earlier, current]) {
      if (keys.any((e) => e.id == k.id || _same(e.bytes, k.bytes))) {
        throw const DriveKeyRecordException('the stored keys disagree');
      }
      keys.add(k);
    }
    return DriveKeyRing._(keys, current);
  }

  /// Whether [key] is this ring's current key.
  bool holdsAsCurrent(List<int> key) => _same(current.bytes, key);

  /// Whether this ring holds every key of [other], each under the same id.
  bool holdsAll(DriveKeyRing other) => other.keys.every((k) {
        final mine = byId(k.id);
        return mine != null && _same(mine.bytes, k.bytes);
      });

  /// Every key but [current].
  List<DriveKeyVersion> get earlier => [
        for (final k in keys)
          if (!identical(k, current)) k
      ];

  /// Whether the drive's password was ever changed.
  bool get hasVersions => keys.length > 1 || current.id != originalDriveKeyId;

  /// The ring from every record that opened, each with the key that opened
  /// it. Every record lists the drive's original key, so a ring made here
  /// always holds it.
  ///
  /// The current key is the one no opened record lists as earlier. Two
  /// devices that changed the password at once leave two such keys: the one
  /// whose record lists more keys wins, then the greater id, so every client
  /// picks the same one without trusting a public time tag.
  ///
  /// Throws [DriveKeyRecordException] when the records contradict each
  /// other: one id with two keys, one key with two ids, or records that list
  /// each other. Only a faulty writer that holds the password makes those.
  factory DriveKeyRing.fromRecords(
    Map<DriveKeyVersion, OpenedDriveKeyRecord> opened,
  ) {
    if (opened.isEmpty) {
      throw const DriveKeyRecordException('no record opened');
    }
    final keys = <DriveKeyVersion>[];
    void add(DriveKeyVersion k) {
      for (final e in keys) {
        final sameId = e.id == k.id;
        final sameBytes = _same(e.bytes, k.bytes);
        if (sameId && sameBytes) return;
        if (sameId || sameBytes) {
          throw const DriveKeyRecordException('the records disagree');
        }
      }
      keys.add(k);
    }

    for (final entry in opened.entries) {
      entry.value.earlier.forEach(add);
      add(entry.key);
    }
    // The same list whatever order the records came in.
    keys.sort((a, b) => a.id == b.id
        ? 0
        : a.id == originalDriveKeyId
            ? -1
            : b.id == originalDriveKeyId
                ? 1
                : a.id.compareTo(b.id));

    final listed = {
      for (final record in opened.values)
        for (final k in record.earlier) k.id,
    };
    // Records that list each other, directly or round a longer loop, are
    // refused even when another record stands apart from them.
    final lists = {
      for (final e in opened.entries)
        e.key.id: {for (final k in e.value.earlier) k.id},
    };
    final done = <String>{};
    bool loops(String id, Set<String> path) {
      if (path.contains(id)) return true;
      if (!done.add(id)) return false;
      path.add(id);
      for (final next in lists[id] ?? const <String>{}) {
        if (lists.containsKey(next) && loops(next, path)) return true;
      }
      path.remove(id);
      return false;
    }

    for (final id in lists.keys) {
      if (loops(id, <String>{})) {
        throw const DriveKeyRecordException('the records list each other');
      }
    }
    final leaves =
        opened.entries.where((e) => !listed.contains(e.key.id)).toList();
    if (leaves.isEmpty) {
      throw const DriveKeyRecordException('the records list each other');
    }
    leaves.sort((a, b) {
      final byCount = b.value.earlier.length.compareTo(a.value.earlier.length);
      return byCount != 0 ? byCount : b.key.id.compareTo(a.key.id);
    });
    final current = keys.firstWhere((k) => k.id == leaves.first.key.id);
    return DriveKeyRing._(keys, current);
  }

  DriveKeyVersion? byId(String? id) {
    final wanted = id ?? originalDriveKeyId;
    for (final k in keys) {
      if (k.id == wanted) return k;
    }
    return null;
  }

  /// [hint] first (the entity's `Drive-Key-Id`, null for none), then the
  /// current key, then the rest: the order a reader tries keys in.
  List<DriveKeyVersion> inTrialOrder(String? hint) {
    final first = byId(hint);
    return [
      if (first != null) first,
      if (!identical(current, first)) current,
      for (final k in keys)
        if (!identical(k, first) && !identical(k, current)) k,
    ];
  }

  bool holds(List<int> key) => keys.any((k) => _same(k.bytes, key));
}

/// Keys and records of "Drive key versions".
class DriveKeyVersions {
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: keyByteLength);
  static final _aesGcm = AesGcm.with256bits();

  /// A new `Drive-Key-Id`.
  static String newKeyId() => const Uuid().v4();

  /// The drive key a password change introduces: HKDF-SHA256 of the
  /// stretched password and the wallet's v2 signature, bound to the drive
  /// and to [keyId].
  static Future<DriveKeyVersion> key({
    required Uint8List stretched,
    required Uint8List walletSignature,
    required String driveId,
    required String keyId,
  }) async {
    final key = await _hkdf.deriveKey(
      secretKey: SecretKey([...stretched, ...walletSignature]),
      nonce: Uint8List(32),
      info: [
        ...utf8.encode(_keyInfoPrefix),
        ..._uuidBytes(driveId),
        ..._uuidBytes(keyId),
      ],
    );
    return DriveKeyVersion(keyId, await key.extractBytes());
  }

  /// Encrypts the record that introduces [key] and carries [earlier], every
  /// key the drive had before it.
  static Future<SealedDriveKeyRecord> seal({
    required String driveId,
    required DriveKeyVersion key,
    required List<DriveKeyVersion> earlier,
    @visibleForTesting List<int>? iv,
  }) async {
    if (iv != null && iv.length != _ivLength) {
      throw const DriveKeyRecordException('the IV is 12 bytes');
    }
    if (key.id == originalDriveKeyId) {
      throw const DriveKeyRecordException('the original key has no record');
    }
    _checkEarlier(key, earlier);
    driveId = driveId.toLowerCase();
    final json = utf8.encode(jsonEncode({
      'driveId': driveId,
      'keyId': key.id,
      'keys': [
        for (final k in earlier) {'id': k.id, 'key': _b64u(k.bytes)},
      ],
    }));
    final size = ((4 + json.length + _padTo - 1) ~/ _padTo) * _padTo;
    final plain = Uint8List(size);
    ByteData.sublistView(plain).setUint32(0, json.length);
    plain.setRange(4, 4 + json.length, json);

    final box = await _aesGcm.encrypt(
      plain,
      secretKey: await _recordKey(key),
      nonce: iv ?? _aesGcm.newNonce(),
      aad: _aad(driveId, key.id),
    );
    return SealedDriveKeyRecord(
      key.id,
      Uint8List.fromList(box.nonce),
      Uint8List.fromList(box.concatenation(nonce: false)),
    );
  }

  /// Opens a record with [key], the key its `Drive-Key-Id` tag names.
  ///
  /// Throws [DriveKeyRecordException] when [key] isn't its key, or when the
  /// record was made for another drive or key id.
  static Future<OpenedDriveKeyRecord> open({
    required String driveId,
    required DriveKeyVersion key,
    required List<int> iv,
    required Uint8List data,
  }) async {
    driveId = driveId.toLowerCase();
    if (iv.length != _ivLength ||
        data.length <= 16 ||
        data.length > _maxRecordLength) {
      throw const DriveKeyRecordException('not a record');
    }
    final Uint8List plain;
    try {
      plain = Uint8List.fromList(await _aesGcm.decrypt(
        SecretBox(
          data.sublist(0, data.length - 16),
          nonce: iv,
          mac: Mac(data.sublist(data.length - 16)),
        ),
        secretKey: await _recordKey(key),
        aad: _aad(driveId, key.id),
      ));
    } on SecretBoxAuthenticationError {
      throw const DriveKeyRecordException('not this record\'s key');
    } on ArgumentError {
      throw const DriveKeyRecordException('not a record');
    }
    try {
      final length = ByteData.sublistView(plain).getUint32(0);
      final body = jsonDecode(utf8.decode(plain.sublist(4, 4 + length)))
          as Map<String, dynamic>;
      if (body['driveId'] != driveId || body['keyId'] != key.id) {
        throw const DriveKeyRecordException('made for another drive or key');
      }
      final earlier = [
        for (final k in (body['keys'] as List).cast<Map<String, dynamic>>())
          DriveKeyVersion(k['id'] as String, _unb64u(k['key'] as String)),
      ];
      _checkEarlier(key, earlier);
      return OpenedDriveKeyRecord(key.id, earlier);
    } on DriveKeyRecordException {
      rethrow;
    } catch (e) {
      throw DriveKeyRecordException('unreadable: ${e.runtimeType}');
    }
  }

  static Future<SecretKey> _recordKey(DriveKeyVersion key) => _hkdf.deriveKey(
        secretKey: key.key,
        nonce: Uint8List(32),
        info: utf8.encode(_recordLabel),
      );

  static List<int> _aad(String driveId, String keyId) => [
        ...utf8.encode(_recordLabel),
        ..._uuidBytes(driveId),
        ..._uuidBytes(keyId),
      ];
}

/// What a record's list of earlier keys must be: the drive's original key
/// first, then keys with their own ids, none of them twice and none of them
/// the record's own key.
void _checkEarlier(DriveKeyVersion key, List<DriveKeyVersion> earlier) {
  if (earlier.isEmpty || earlier.first.id != originalDriveKeyId) {
    throw const DriveKeyRecordException('the original key comes first');
  }
  for (var i = 0; i < earlier.length; i++) {
    final k = earlier[i];
    if (k.id == key.id || _same(k.bytes, key.bytes)) {
      throw const DriveKeyRecordException('a record does not list its key');
    }
    for (var j = 0; j < i; j++) {
      if (earlier[j].id == k.id || _same(earlier[j].bytes, k.bytes)) {
        throw const DriveKeyRecordException('a key is listed twice');
      }
    }
  }
}

Uint8List _uuidBytes(String id) {
  try {
    final bytes = Uuid.parse(id);
    if (bytes.every((b) => b == 0)) throw const FormatException('nil');
    return Uint8List.fromList(bytes);
  } catch (_) {
    throw const DriveKeyRecordException('not a key or drive id');
  }
}

String _b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List _unb64u(String text) => base64Url.decode(base64Url.normalize(text));

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// The id of the key on [ring] whose file key for [fileId] is [dataKey]
/// (base64url), or null when none is: a `dataKey` read from a file's
/// metadata, by sync or from a drive state artifact.
Future<String?> ringKeyIdOfDataKey(
  String dataKey, {
  required String fileId,
  required DriveKeyRing? ring,
  ArDriveCrypto? crypto,
}) async {
  final List<int> bytes;
  try {
    bytes = base64Url.decode(base64Url.normalize(dataKey));
  } on FormatException {
    return null;
  }
  crypto ??= ArDriveCrypto();
  for (final k in ring?.keys ?? const <DriveKeyVersion>[]) {
    final derived =
        await (await crypto.deriveFileKey(k.key, fileId)).extractBytes();
    if (_same(derived, bytes)) return k.id;
  }
  return null;
}
