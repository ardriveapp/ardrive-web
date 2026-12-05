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
    final orig = DriveKeyVersion(originalDriveKeyId, original);
    final other = await keyOf(records[1]);
    Future<void> refused(List<DriveKeyVersion> earlier, {List<int>? iv}) =>
        expectLater(
            () => DriveKeyVersions.seal(
                driveId: driveId, key: key, earlier: earlier, iv: iv),
            throwsA(isA<DriveKeyRecordException>()));
    await refused([other]); // no original
    await refused([other, orig]); // original not first
    await refused([orig, other, other]);
    await refused([
      orig,
      DriveKeyVersion(other.id, Uint8List(32)..[0] = 1),
      DriveKeyVersion(other.id, Uint8List(32)),
    ]);
    await refused([orig, DriveKeyVersion(key.id, Uint8List(32))]);
    await refused([orig], iv: Uint8List(0));
    await refused([orig], iv: Uint8List(16));
    expect(() => DriveKeyVersion(key.id.toUpperCase(), original),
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

  test('ids are one spelling; the drive id may come in either case', () async {
    final r = records[0];
    final opened = await DriveKeyVersions.open(
      driveId: driveId.toUpperCase(),
      key: await keyOf(r),
      iv: _unhex(r['iv'] as String),
      data: _unhex(r['ct'] as String),
    );
    expect(opened.earlier.single.id, originalDriveKeyId);
  });

  test('a record of the wrong shape is refused, whatever is in it', () async {
    final r = records[0];
    final key = await keyOf(r);
    final ct = _unhex(r['ct'] as String);
    Future<void> refused(List<int> iv, Uint8List data) => expectLater(
        DriveKeyVersions.open(driveId: driveId, key: key, iv: iv, data: data),
        throwsA(isA<DriveKeyRecordException>()));
    await refused(Uint8List(8), ct);
    await refused(_unhex(r['iv'] as String), Uint8List(1024 * 1024 + 1));
    await refused(_unhex(r['iv'] as String), Uint8List(16));
  });

  test('padding: whole blocks, and every size opens', () async {
    final key = await keyOf(records[0]);
    final sizes = <int>{};
    for (var n = 1; n <= 12; n++) {
      final earlier = [
        DriveKeyVersion(originalDriveKeyId, original),
        for (var i = 1; i < n; i++)
          DriveKeyVersion(
              '00000000-0000-4000-8000-${i.toRadixString(16).padLeft(12, '0')}',
              Uint8List(32)..[0] = i),
      ];
      final sealed = await DriveKeyVersions.seal(
          driveId: driveId, key: key, earlier: earlier);
      sizes.add(sealed.data.length);
      expect((sealed.data.length - 16) % 1024, 0);
      final opened = await DriveKeyVersions.open(
          driveId: driveId, key: key, iv: sealed.iv, data: sealed.data);
      expect(opened.earlier.length, n);
    }
    expect(sizes, {1040, 2064});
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
      expect(() => DriveKeyRing.fromRecords({}),
          throwsA(isA<DriveKeyRecordException>()));
    });

    test('the current key is the one no record lists as earlier', () {
      final ring = DriveKeyRing.fromRecords({k1: r1, k2: r2});
      expect(ring.current.id, k2.id);
      expect(ring.keys.map((k) => k.id), [originalDriveKeyId, k1.id, k2.id]);

      // One record is enough: it carries everything before it.
      final fromNewest = DriveKeyRing.fromRecords({k2: r2});
      expect(fromNewest.current.id, k2.id);
      expect(fromNewest.keys.length, 3);

      // The same list whichever record came first.
      expect(DriveKeyRing.fromRecords({k2: r2, k1: r1}).keys.map((k) => k.id),
          ring.keys.map((k) => k.id));

      // Only the older record opens (the password of the first change):
      // the ring has what that record gives, and no key it can't make.
      final stale = DriveKeyRing.fromRecords({k1: r1});
      expect(stale.current.id, k1.id);
      expect(stale.holds(k2.bytes), isFalse);
    });

    test('two changes at once: every client picks the same key', () {
      final a = OpenedDriveKeyRecord(k1.id, [orig]);
      final b = OpenedDriveKeyRecord(k2.id, [orig]);
      final one = DriveKeyRing.fromRecords({k1: a, k2: b});
      final other = DriveKeyRing.fromRecords({k2: b, k1: a});
      expect(one.current.id, other.current.id);
      expect(one.current.id, k1.id.compareTo(k2.id) > 0 ? k1.id : k2.id);
      expect(one.keys.length, 3);
    });

    test('three changes at once, in any order', () async {
      final k3 = await keyOf(v['samePasswordOtherId'] as Map);
      // It shares k2's id in the vectors: give it its own.
      final third =
          DriveKeyVersion('ffffffff-ffff-4fff-8fff-ffffffffffff', k3.bytes);
      final a = OpenedDriveKeyRecord(k1.id, [orig]);
      final b = OpenedDriveKeyRecord(k2.id, [orig]);
      final c = OpenedDriveKeyRecord(third.id, [orig]);
      final rings = [
        DriveKeyRing.fromRecords({k1: a, k2: b, third: c}),
        DriveKeyRing.fromRecords({third: c, k2: b, k1: a}),
        DriveKeyRing.fromRecords({k2: b, third: c, k1: a}),
      ];
      for (final ring in rings) {
        expect(ring.current.id, third.id);
        expect(ring.keys.map((k) => k.id), [
          originalDriveKeyId,
          ...([k1.id, k2.id, third.id]..sort()),
        ]);
      }
    });

    test('records that contradict each other open nothing', () {
      final refused = throwsA(isA<DriveKeyRecordException>());
      final otherOriginal =
          DriveKeyVersion(originalDriveKeyId, Uint8List(32)..[0] = 9);
      // Two originals.
      expect(
          () => DriveKeyRing.fromRecords({
                k1: r1,
                k2: OpenedDriveKeyRecord(k2.id, [otherOriginal, k1]),
              }),
          refused);
      // One key under two ids.
      expect(
          () => DriveKeyRing.fromRecords({
                k1: r1,
                k2: OpenedDriveKeyRecord(k2.id, [
                  orig,
                  DriveKeyVersion(
                      'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee', k1.bytes),
                ]),
              }),
          refused);
      // Each lists the other.
      expect(
          () => DriveKeyRing.fromRecords({
                k1: OpenedDriveKeyRecord(k1.id, [orig, k2]),
                k2: OpenedDriveKeyRecord(k2.id, [orig, k1]),
              }),
          refused);
    });

    test('keys are tried hint first, then current, then the rest', () {
      final ring = DriveKeyRing.fromRecords({k1: r1, k2: r2});
      expect(ring.inTrialOrder(k1.id).map((k) => k.id),
          [k1.id, k2.id, originalDriveKeyId]);
      expect(ring.inTrialOrder(null).map((k) => k.id),
          [originalDriveKeyId, k2.id, k1.id]);
      expect(ring.inTrialOrder('3f0e6c1a-0000-4000-8000-000000000000').first.id,
          k2.id);
    });
  });
}
