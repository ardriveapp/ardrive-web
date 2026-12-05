import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:flutter_test/flutter_test.dart';

/// The vectors freeze "Drive key versions" (docs/ArweaveFS.md). They were
/// made with Node's own HKDF and AES-GCM; every ArDrive app must match them.
String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
Uint8List _unhex(String t) => Uint8List.fromList([
      for (var i = 0; i < t.length; i += 2)
        int.parse(t.substring(i, i + 2), radix: 16),
    ]);

void main() {
  Map<String, dynamic> load(String name) =>
      jsonDecode(File('test/core/crypto/$name').readAsStringSync())
          as Map<String, dynamic>;
  final v = load('drive_key_versions_vectors.json');
  final passwords =
      (load('drive_key_argon2id_vectors.json')['rows'] as List).cast<Map>();
  final driveId = v['driveId'] as String;
  final sig = _unhex(v['sig'] as String);
  final original = _unhex(v['original'] as String);
  final records = (v['records'] as List).cast<Map<String, dynamic>>();
  const otherDrive = '11111111-2222-4333-8444-555555555555';

  Future<DriveKeyVersion> keyOf(Map r) => DriveKeyVersions.key(
        stretched: _unhex(passwords[r['passwordRow'] as int]['stretched']),
        walletSignature: sig,
        driveId: driveId,
        keyId: r['keyId'] as String,
      );

  List<DriveKeyVersion> earlierOf(Map r, List<DriveKeyVersion> made) => [
        DriveKeyVersion(originalDriveKeyId, original),
        ...made,
      ];

  test('keys, records and their bytes match the vectors', () async {
    final made = <DriveKeyVersion>[];
    for (final r in records) {
      final key = await keyOf(r);
      expect(_hex(key.bytes), r['key']);

      final sealed = await DriveKeyVersions.seal(
        driveId: driveId,
        key: key,
        earlier: earlierOf(r, made),
        iv: _unhex(r['iv'] as String),
      );
      expect(_hex(sealed.data), r['ct']);
      expect(sealed.data.length % 1024, 16, reason: 'padded, plus the tag');

      final opened = await DriveKeyVersions.open(
        driveId: driveId,
        key: key,
        iv: _unhex(r['iv'] as String),
        data: _unhex(r['ct'] as String),
      );
      expect(opened.earlier.map((k) => k.id),
          [originalDriveKeyId, ...made.map((k) => k.id)]);
      expect(_hex(opened.earlier.first.bytes), v['original']);
      made.add(key);
    }
  });

  test('the same password under another key id is another key', () async {
    final other = v['samePasswordOtherId'] as Map<String, dynamic>;
    expect(_hex((await keyOf(other)).bytes), other['key']);
    expect(other['key'], isNot(records[0]['key']));
  });

  test('a record opens only with its key, for its drive and its key id',
      () async {
    final r = records[0];
    final key = await keyOf(r);
    final iv = _unhex(r['iv'] as String);
    final ct = _unhex(r['ct'] as String);
    Future<void> refused(Future<Object?> f) =>
        expectLater(f, throwsA(isA<DriveKeyRecordException>()));

    await refused(DriveKeyVersions.open(
        driveId: driveId, key: await keyOf(records[1]), iv: iv, data: ct));
    await refused(
        DriveKeyVersions.open(driveId: otherDrive, key: key, iv: iv, data: ct));
    // The right key bytes under another id: the id is bound too.
    await refused(DriveKeyVersions.open(
        driveId: driveId,
        key: DriveKeyVersion(records[1]['keyId'] as String, key.bytes),
        iv: iv,
        data: ct));
    await refused(DriveKeyVersions.open(
        driveId: driveId,
        key: DriveKeyVersion(r['keyId'] as String, original),
        iv: iv,
        data: ct));
    await refused(DriveKeyVersions.open(
        driveId: driveId, key: key, iv: iv, data: ct.sublist(0, 8)));
    final flipped = Uint8List.fromList(ct)..[40] ^= 1;
    await refused(DriveKeyVersions.open(
        driveId: driveId, key: key, iv: iv, data: flipped));
  });

  test('a record is not made for the original key or without earlier keys',
      () async {
    final key = await keyOf(records[0]);
    expect(
        () => DriveKeyVersions.seal(
            driveId: driveId,
            key: DriveKeyVersion(originalDriveKeyId, original),
            earlier: [key]),
        throwsA(isA<DriveKeyRecordException>()));
    expect(() => DriveKeyVersions.seal(driveId: driveId, key: key, earlier: []),
        throwsA(isA<DriveKeyRecordException>()));
    expect(
        () => DriveKeyVersions.seal(driveId: driveId, key: key, earlier: [key]),
        throwsA(isA<DriveKeyRecordException>()));
    expect(
        () => DriveKeyVersion('00000000-0000-0000-0000-000000000000', original),
        throwsA(isA<DriveKeyRecordException>()));
    expect(() => DriveKeyVersion('nonsense', original),
        throwsA(isA<DriveKeyRecordException>()));
  });

  group('ring', () {
    late DriveKeyVersion k1, k2;
    late OpenedDriveKeyRecord r1, r2;
    final orig = DriveKeyVersion(originalDriveKeyId, original);

    setUp(() async {
      k1 = await keyOf(records[0]);
      k2 = await keyOf(records[1]);
      r1 = OpenedDriveKeyRecord(k1.id, [orig]);
      r2 = OpenedDriveKeyRecord(k2.id, [orig, k1]);
    });

    test('no change: the original key is current', () {
      final ring = DriveKeyRing.original(original);
      expect(ring.current.id, originalDriveKeyId);
      expect(DriveKeyRing.fromRecords(opened: {}), isNull);
    });

    test('the current key is the one no record lists as earlier', () {
      final ring = DriveKeyRing.fromRecords(opened: {k1: r1, k2: r2})!;
      expect(ring.current.id, k2.id);
      expect(ring.keys.map((k) => k.id), [originalDriveKeyId, k1.id, k2.id]);

      // One record is enough: it carries everything before it.
      final fromNewest = DriveKeyRing.fromRecords(opened: {k2: r2})!;
      expect(fromNewest.current.id, k2.id);
      expect(fromNewest.keys.length, 3);

      // Only the older record opens (the password of the first change):
      // the ring has what that record gives, and no key it can't make.
      final stale = DriveKeyRing.fromRecords(opened: {k1: r1})!;
      expect(stale.current.id, k1.id);
      expect(stale.holds(k2.bytes), isFalse);
    });

    test('two changes at once: every client picks the same key', () {
      final a = OpenedDriveKeyRecord(k1.id, [orig]);
      final b = OpenedDriveKeyRecord(k2.id, [orig]);
      final one = DriveKeyRing.fromRecords(opened: {k1: a, k2: b})!;
      final other = DriveKeyRing.fromRecords(opened: {k2: b, k1: a})!;
      expect(one.current.id, other.current.id);
      expect(one.current.id, k1.id.compareTo(k2.id) > 0 ? k1.id : k2.id);
      expect(one.keys.length, 3);
    });

    test('keys are tried hint first, then current, then the rest', () {
      final ring = DriveKeyRing.fromRecords(opened: {k1: r1, k2: r2})!;
      expect(ring.inTrialOrder(k1.id).map((k) => k.id),
          [k1.id, k2.id, originalDriveKeyId]);
      expect(ring.inTrialOrder(null).map((k) => k.id),
          [originalDriveKeyId, k2.id, k1.id]);
      expect(ring.inTrialOrder('3f0e6c1a-0000-4000-8000-000000000000').first.id,
          k2.id);
    });
  });
}
