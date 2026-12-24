import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/locked_drives/domain/drive_key_records.dart';
import 'package:ardrive/services/arweave/graphql/graphql.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:flutter_test/flutter_test.dart';

/// Listing and opening a drive's `drive-key` records (docs/ArweaveFS.md,
/// "Drive key versions"). Records decide which key is current; a failure to
/// read them is never "none" and never "wrong password".
void main() {
  const owner = 'owner-address';
  const driveId = '5f0c4d0a-1b2c-4d3e-8f90-a1b2c3d4e5f6';
  const otherDrive = '6a1d5e1b-2c3d-4e4f-9a01-b2c3d4e5f6a7';
  const keyId1 = '11111111-1111-4111-8111-111111111111';
  const keyId2 = '22222222-2222-4222-8222-222222222222';
  const keyId3 = '33333333-3333-4333-8333-333333333333';

  final signature = Uint8List.fromList(List.filled(512, 5));
  Uint8List stretchedOf(int password) =>
      Uint8List.fromList(List.filled(32, password));
  final original = DriveKeyVersion(originalDriveKeyId, List.filled(32, 7));
  final junkBody = Uint8List(64);

  Future<DriveKeyVersion> keyOf(int password, String keyId,
          {String drive = driveId}) =>
      DriveKeyVersions.key(
        stretched: stretchedOf(password),
        walletSignature: signature,
        driveId: drive,
        keyId: keyId,
      );

  var txCount = 0;
  final bodies = <String, Uint8List>{};

  /// A posted transaction tagged as a record. With [sealed] it is a real
  /// one; otherwise its body is [body].
  TransactionCommonMixin tx(
    String keyId, {
    SealedDriveKeyRecord? sealed,
    Uint8List? body,
    String drive = driveId,
    String from = owner,
    String? cipher = 'AES256-GCM',
    String? iv,
    int? minedAt = 1700000000,
  }) {
    final id = 'record-${txCount++}';
    bodies[id] = body ?? sealed?.data ?? junkBody;
    return DriveEntityHistory$Query$TransactionConnection$TransactionEdge$Transaction
        .fromJson({
      'id': id,
      'owner': {'address': from},
      'bundledIn': null,
      'tags': <dynamic>[
        {'name': EntityTag.entityType, 'value': EntityTypeTag.driveKey},
        {'name': EntityTag.driveId, 'value': drive},
        {'name': driveKeyIdTag, 'value': keyId},
        if (cipher != null) {'name': EntityTag.cipher, 'value': cipher},
        {
          'name': EntityTag.cipherIv,
          'value': iv ??
              base64Url
                  .encode(sealed?.iv ?? List.filled(12, 1))
                  .replaceAll('=', ''),
        },
      ],
      'block': minedAt == null ? null : {'height': 100, 'timestamp': minedAt},
    });
  }

  /// A record that [password] opens, introducing [keyId] after [earlier].
  Future<SealedDriveKeyRecord> seal(
    int password,
    String keyId,
    List<DriveKeyVersion> earlier, {
    String drive = driveId,
  }) async =>
      DriveKeyVersions.seal(
        driveId: drive,
        key: await keyOf(password, keyId, drive: drive),
        earlier: earlier,
      );

  Future<TransactionCommonMixin> record(
    int password,
    String keyId,
    List<DriveKeyVersion> earlier, {
    String drive = driveId,
  }) async =>
      tx(keyId,
          sealed: await seal(password, keyId, earlier, drive: drive),
          drive: drive);

  late List<TransactionCommonMixin> posted;
  late int listings;
  late int perDriveListings;
  late int bodyReads;
  late bool listingFails;
  // A gateway that says more pages follow and hands back the cursor it was
  // asked for, then answers that cursor with an empty last page.
  late bool stuckCursor;
  var stuckPages = 0;
  // A gateway whose cursors go round, A to B to A, then end the listing.
  late bool cycleCursor;
  late Set<String> unreadableBodies;
  // The data sizes the network indexed; null for no lookup at all.
  late Map<String, int>? declaredSizes;

  // Key ids a drive entry names on chain; null: the chain can't be asked.
  Set<String>? namedOnChain = {};

  DriveKeyRecordReader reader(
          {Future<Set<String>> Function(String)? keyIdsInUse,
          DateTime Function()? now}) =>
      DriveKeyRecordReader(
        keyIdsInUse: keyIdsInUse,
        keyIdsNamedOnChain: (owner, driveId, ids) async {
          final named = namedOnChain;
          if (named == null) throw Exception('offline');
          return ids.where(named.contains).toSet();
        },
        now: now,
        page: (owner, {driveId, required after}) async {
          if (listingFails) throw Exception('offline');
          if (after.isEmpty) {
            driveId == null ? listings++ : perDriveListings++;
          }
          final all = [
            for (final t in posted)
              if (driveId == null || t.getTag(EntityTag.driveId) == driveId) t,
          ];
          if (cycleCursor) {
            final page = switch (after) {
              '' => (all.take(1).toList(), 'A'),
              'A' when stuckPages++ == 0 => (all.take(1).toList(), 'B'),
              'B' => (all.take(1).toList(), 'A'),
              _ => (<TransactionCommonMixin>[], null),
            };
            return (transactions: page.$1, nextCursor: page.$2);
          }
          if (stuckCursor) {
            return stuckPages++ == 0
                ? (transactions: all.take(1).toList(), nextCursor: after)
                : (transactions: <TransactionCommonMixin>[], nextCursor: null);
          }
          final start = after.isEmpty ? 0 : int.parse(after);
          final end = (start + 100).clamp(0, all.length);
          return (
            transactions: all.sublist(start, end),
            nextCursor: end < all.length ? '$end' : null,
          );
        },
        body: (txId) async {
          bodyReads++;
          if (unreadableBodies.contains(txId)) throw Exception('offline');
          return bodies[txId]!;
        },
        declaredSize:
            declaredSizes == null ? null : (txId) async => declaredSizes![txId],
      );

  setUp(() {
    txCount = 0;
    bodies.clear();
    posted = [];
    listings = 0;
    perDriveListings = 0;
    bodyReads = 0;
    listingFails = false;
    stuckCursor = false;
    stuckPages = 0;
    cycleCursor = false;
    unreadableBodies = {};
    declaredSizes = null;
  });

  group('listing', () {
    test('one listing for the account serves every drive', () async {
      posted = [
        await record(1, keyId1, [original]),
        await record(1, keyId2, [original], drive: otherDrive),
      ];
      final r = reader();

      expect((await r.recordsOf(owner, driveId)).single.sealed.keyId, keyId1);
      expect(
          (await r.recordsOf(owner, otherDrive)).single.sealed.keyId, keyId2);
      expect(await r.recordsOf(owner, 'a-drive-with-none'), isEmpty);
      expect(listings, 1);

      // A record never changes: its body is read once.
      await r.recordsOf(owner, driveId);
      expect(bodyReads, 2);

      r.refresh();
      await r.recordsOf(owner, driveId);
      expect(listings, 2);
      expect(bodyReads, 2);
    });

    test('a listing that fails is not "none", and is asked again', () async {
      posted = [
        await record(1, keyId1, [original])
      ];
      final r = reader();
      listingFails = true;

      await expectLater(r.recordsOf(owner, driveId),
          throwsA(isA<DriveKeyRecordsUnreadException>()));

      listingFails = false;
      expect(await r.recordsOf(owner, driveId), hasLength(1));
    });

    test('a record whose body cannot be read is not skipped', () async {
      posted = [
        await record(1, keyId1, [original])
      ];
      unreadableBodies = {posted.single.id};

      await expectLater(reader().recordsOf(owner, driveId),
          throwsA(isA<DriveKeyRecordsUnreadException>()));
    });

    test(
        'an account with more records than one listing reads is read '
        'drive by drive', () async {
      final mine = await record(1, keyId1, [original]);
      posted = [
        for (var i = 0; i < DriveKeyRecordReader.maxListed + 1; i++)
          tx(keyId2, drive: otherDrive),
        mine,
      ];
      final r = reader();

      expect((await r.recordsOf(owner, driveId)).single.txId, mine.id);
      expect(listings, 1);
      expect(perDriveListings, 1);
      // One drive with that many is refused, not read in part.
      await expectLater(r.recordsOf(owner, otherDrive),
          throwsA(isA<DriveKeyRecordsUnreadException>()));
    });

    test('junk is left out and stops nothing', () async {
      final good = await record(1, keyId1, [original]);
      posted = [
        tx('not-a-uuid'),
        tx(originalDriveKeyId),
        tx('00000000-0000-0000-0000-000000000000'),
        tx(keyId2, cipher: 'AES256-CTR'),
        tx(keyId2, cipher: null),
        tx(keyId2, iv: 'AAAA'),
        tx(keyId2, from: 'someone-else'),
        good,
      ];

      final records = await reader().recordsOf(owner, driveId);

      expect([for (final r in records) r.txId], [good.id]);
    });

    test('a key id tag in upper case is read in lower case, as the spec says',
        () async {
      const keyId = 'abcdef12-3456-4789-8abc-def123456789';
      posted = [tx(keyId.toUpperCase())];

      final records = await reader().recordsOf(owner, driveId);

      expect(records.single.sealed.keyId, keyId);
    });

    test('a page that says more follow but repeats its cursor is unread',
        () async {
      posted = [
        await record(1, keyId1, [original]),
        await record(2, keyId2, [original]),
      ];
      stuckCursor = true;

      await expectLater(reader().recordsOf(owner, driveId),
          throwsA(isA<DriveKeyRecordsUnreadException>()));
    });

    test('cursors that go round are unread, not a listing that ended',
        () async {
      posted = [
        await record(1, keyId1, [original]),
        await record(2, keyId2, [original]),
      ];
      cycleCursor = true;

      await expectLater(reader().recordsOf(owner, driveId),
          throwsA(isA<DriveKeyRecordsUnreadException>()));
    });

    group('a body over the limit', () {
      late TransactionCommonMixin good;
      late TransactionCommonMixin big;
      setUp(() async {
        good = await record(1, keyId1, [original]);
        big = tx(keyId2,
            body: Uint8List(DriveKeyRecordReader.maxRecordLength + 1));
        posted = [big, good];
      });

      test('that big on chain is junk, left out', () async {
        declaredSizes = {big.id: DriveKeyRecordReader.maxRecordLength + 1};

        final records = await reader().recordsOf(owner, driveId);

        expect([for (final r in records) r.txId], [good.id]);
      });

      test('once found junk, its key id is not named either', () async {
        declaredSizes = {big.id: DriveKeyRecordReader.maxRecordLength + 1};
        final r = reader();
        expect(
            await r.keyIdsOf(owner, driveId), {big.id: keyId2, good.id: keyId1},
            reason: 'not yet read: still named');

        await r.recordsOf(owner, driveId);

        expect(await r.keyIdsOf(owner, driveId), {good.id: keyId1});
      });

      test('posted smaller is a read that failed, never junk', () async {
        declaredSizes = {big.id: 300};

        await expectLater(reader().recordsOf(owner, driveId),
            throwsA(isA<DriveKeyRecordsUnreadException>()));
      });

      test('with no size to check it against is a read that failed', () async {
        await expectLater(reader().recordsOf(owner, driveId),
            throwsA(isA<DriveKeyRecordsUnreadException>()));
      });
    });

    test('key ids come from the listing: an unreadable body still names one',
        () async {
      posted = [
        await record(1, keyId1, [original]),
        tx(keyId2),
        tx('not-a-uuid'),
      ];
      unreadableBodies = {posted[1].id};

      expect(await reader().keyIdsOf(owner, driveId),
          {posted[0].id: keyId1, posted[1].id: keyId2});
      expect(bodyReads, 0);
    });

    test('a listing that fails does not drop a newer one a refresh started',
        () async {
      posted = [
        await record(1, keyId1, [original])
      ];
      final r = reader();
      listingFails = true;
      final failing = r.recordsOf(owner, driveId);
      // A refresh while the first listing is out; the next one succeeds.
      r.refresh();
      listingFails = false;
      final fresh = r.recordsOf(owner, driveId);

      await expectLater(
          failing, throwsA(isA<DriveKeyRecordsUnreadException>()));
      expect(await fresh, hasLength(1));
      // Another drive shares the newer listing rather than listing again
      // (a failed listing is not counted).
      await r.recordsOf(owner, otherDrive);
      expect(listings, 1);
    });
  });

  // Two devices that change one password at once leave the loser's record
  // behind, its key never used. Counted, it would make the drive read-only
  // and block every later change.
  group('orphans', () {
    setUp(() => namedOnChain = {});
    // 1700000000 is 2023-11-14 22:13:20 UTC.
    final mined = DateTime.utc(2023, 11, 14, 22, 13, 20);
    DateTime Function() at(Duration after) => () => mined.add(after);
    Future<Set<String>> Function(String) using(Set<String> ids) =>
        (_) async => ids;

    test('a record whose key nothing uses, an hour on, is left out', () async {
      final k1 = await keyOf(1, keyId1);
      posted = [
        await record(2, keyId2, [original, k1]),
        await record(1, keyId1, [original]),
      ];
      final read = reader(
          keyIdsInUse: using({keyId1}),
          now: at(const Duration(hours: 1, minutes: 1)));

      expect([
        for (final r in await read.recordsOf(owner, driveId)) r.sealed.keyId
      ], [
        keyId1
      ]);
      expect((await read.keyIdsOf(owner, driveId)).values, [keyId1]);
    });

    test(
        'a finished change counts on a device that uses none of its keys '
        '(new, or not synced since): its drive entry names the key', () async {
      posted = [
        await record(2, keyId2, [original])
      ];
      namedOnChain = {keyId2};
      final read =
          reader(keyIdsInUse: using({}), now: at(const Duration(days: 30)));

      expect(await read.recordsOf(owner, driveId), hasLength(1));
      expect((await read.keyIdsOf(owner, driveId)).values, [keyId2]);
    });

    test('an old record and a pending repost of its key: both count', () async {
      final sealed = await seal(2, keyId2, [original]);
      posted = [
        tx(keyId2, sealed: sealed, minedAt: null),
        await record(2, keyId2, [original]),
      ];
      final read =
          reader(keyIdsInUse: using({}), now: at(const Duration(days: 30)));

      expect(await read.keyIdsOf(owner, driveId), hasLength(2));
      expect(await read.recordsOf(owner, driveId), isNotEmpty);
    });

    test('when the chain can\'t be asked, nothing is left out', () async {
      posted = [
        await record(2, keyId2, [original])
      ];
      namedOnChain = null;
      final read =
          reader(keyIdsInUse: using({}), now: at(const Duration(days: 30)));

      expect(await read.recordsOf(owner, driveId), hasLength(1));
      expect(await read.keyIdsOf(owner, driveId), hasLength(1));
    });

    test('within the hour, a change under way elsewhere, it counts', () async {
      posted = [
        await record(2, keyId2, [original])
      ];
      final read =
          reader(keyIdsInUse: using({}), now: at(const Duration(minutes: 59)));

      expect(await read.recordsOf(owner, driveId), hasLength(1));
      expect(await read.keyIdsOf(owner, driveId), hasLength(1));
    });

    test('still pending, it counts', () async {
      posted = [
        tx(keyId2, sealed: await seal(2, keyId2, [original]), minedAt: null)
      ];
      final read =
          reader(keyIdsInUse: using({}), now: at(const Duration(days: 30)));

      expect(await read.recordsOf(owner, driveId), hasLength(1));
    });

    test('a key in use counts, however old its record', () async {
      posted = [
        await record(2, keyId2, [original])
      ];
      final read = reader(
          keyIdsInUse: using({keyId2}), now: at(const Duration(days: 30)));

      expect(await read.recordsOf(owner, driveId), hasLength(1));
      expect(await read.keyIdsOf(owner, driveId), hasLength(1));
    });

    test('is asked again on every read: a key that comes into use counts',
        () async {
      posted = [
        await record(2, keyId2, [original])
      ];
      var inUse = <String>{};
      final read = reader(
          keyIdsInUse: (_) async => inUse, now: at(const Duration(days: 30)));

      expect(await read.recordsOf(owner, driveId), isEmpty);
      inUse = {keyId2};
      expect(await read.recordsOf(owner, driveId), hasLength(1));
    });

    test('another wallet\'s records are junk whatever their age', () async {
      posted = [
        tx(keyId2,
            sealed: await seal(2, keyId2, [original]), from: 'someone-else')
      ];
      final read = reader(
          keyIdsInUse: using({keyId2}), now: at(const Duration(minutes: 1)));

      expect(await read.recordsOf(owner, driveId), isEmpty);
    });
  });

  group('opening', () {
    Future<DriveKeyRecordsOutcome> open(int password) async =>
        openDriveKeyRecords(
          driveId: driveId,
          records: await reader().recordsOf(owner, driveId),
          stretched: stretchedOf(password),
          signature: signature,
        );

    test('the newest record gives the current key and every earlier one',
        () async {
      final k1 = await keyOf(1, keyId1);
      posted = [
        await record(2, keyId2, [original, k1]),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(2) as DriveKeyRecordsOpened;

      expect(outcome.ring.current.id, keyId2);
      expect({for (final k in outcome.ring.keys) k.id},
          {originalDriveKeyId, keyId1, keyId2});
      // The first change's record is sealed with a key the newest lists:
      // the ring opens it, so nothing is left for another password.
      expect(outcome.unopenedTxIds, isEmpty);
    });

    test(
        'three changes, each with its own password: the newest password '
        'opens every record through the keys each one lists', () async {
      final k1 = await keyOf(1, keyId1);
      final k2 = await keyOf(2, keyId2);
      posted = [
        await record(3, keyId3, [original, k1, k2]),
        await record(2, keyId2, [original, k1]),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(3) as DriveKeyRecordsOpened;

      expect(outcome.ring.current.id, keyId3);
      expect(outcome.unopenedTxIds, isEmpty);
    });

    test(
        'a key learned from a record opened through a learned key opens the '
        'next one back', () async {
      final k1 = await keyOf(1, keyId1);
      final k2 = await keyOf(2, keyId2);
      posted = [
        // Written knowing only the second change's key.
        await record(3, keyId3, [original, k2]),
        await record(2, keyId2, [original, k1]),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(3) as DriveKeyRecordsOpened;

      expect(outcome.ring.current.id, keyId3);
      expect(outcome.unopenedTxIds, isEmpty);
    });

    test(
        'a record whose key no opened record lists stays unopened: another '
        'device changed it with another password', () async {
      final k1 = await keyOf(1, keyId1);
      posted = [
        // The other device's change from the first one, with password 3.
        await record(3, keyId3, [original, k1]),
        await record(2, keyId2, [original, k1]),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(2) as DriveKeyRecordsOpened;

      expect(outcome.unopenedTxIds, [posted[0].id]);
    });

    test('the same password on both changes opens both', () async {
      final k1 = await keyOf(1, keyId1);
      posted = [
        await record(1, keyId2, [original, k1]),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(1) as DriveKeyRecordsOpened;

      expect(outcome.ring.current.id, keyId2);
      expect(outcome.unopenedTxIds, isEmpty);
    });

    test(
        'an old password that opens only an earlier record is told a record '
        'stays unopened', () async {
      final k1 = await keyOf(1, keyId1);
      posted = [
        await record(2, keyId2, [original, k1]),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(1) as DriveKeyRecordsOpened;

      // The caller keeps the drive read-only on this.
      expect(outcome.ring.current.id, keyId1);
      expect(outcome.unopenedTxIds, [posted[0].id]);
    });

    test('no record opens', () async {
      posted = [
        await record(1, keyId1, [original])
      ];

      expect(await open(9), isA<DriveKeyRecordsNotOpened>());
    });

    test('a record copied from another drive does not open here', () async {
      final elsewhere = await seal(1, keyId1, [original], drive: otherDrive);
      posted = [tx(keyId1, sealed: elsewhere)];

      expect(await open(1), isA<DriveKeyRecordsNotOpened>());
    });

    test('a record posted twice counts once', () async {
      final sealed = await seal(1, keyId1, [original]);
      posted = [tx(keyId1, sealed: sealed), tx(keyId1, sealed: sealed)];

      final outcome = await open(1) as DriveKeyRecordsOpened;

      expect(outcome.ring.current.id, keyId1);
      expect(outcome.unopenedTxIds, isEmpty);
    });

    test(
        'junk under a key id whose real record opened is not held against '
        'the drive', () async {
      posted = [
        tx(keyId1),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(1) as DriveKeyRecordsOpened;

      expect(outcome.unopenedTxIds, isEmpty);
    });

    test('junk under its own key id leaves the drive with an unopened record',
        () async {
      posted = [
        tx(keyId3),
        await record(1, keyId1, [original]),
      ];

      final outcome = await open(1) as DriveKeyRecordsOpened;

      expect(outcome.ring.current.id, keyId1);
      expect(outcome.unopenedTxIds, [posted[0].id]);
    });

    test('two changes at once with one password: every app picks the same key',
        () async {
      posted = [
        await record(1, keyId1, [original]),
        await record(1, keyId2, [original]),
      ];

      final outcome = await open(1) as DriveKeyRecordsOpened;

      // Neither lists the other: the greater id.
      expect(outcome.ring.current.id, keyId2);
      expect(outcome.ring.keys, hasLength(3));
    });

    test(
        'two different records under one key id are refused; the same one '
        'posted twice is not', () async {
      final k2 = await keyOf(1, keyId2);
      posted = [
        await record(1, keyId1, [original]),
        await record(1, keyId1, [original, k2]),
      ];

      expect(await open(1), isA<DriveKeyRecordsContradict>());
    });

    test(
        'records that list each other are refused even beside one that '
        'stands apart', () async {
      final k1 = await keyOf(1, keyId1);
      final k2 = await keyOf(1, keyId2);
      posted = [
        await record(1, keyId1, [original, k2]),
        await record(1, keyId2, [original, k1]),
        await record(1, keyId3, [original]),
      ];

      expect(await open(1), isA<DriveKeyRecordsContradict>());
    });

    test('records that list each other are refused', () async {
      final k1 = await keyOf(1, keyId1);
      final k2 = await keyOf(1, keyId2);
      posted = [
        await record(1, keyId1, [original, k2]),
        await record(1, keyId2, [original, k1]),
      ];

      expect(await open(1), isA<DriveKeyRecordsContradict>());
    });
  });
}
