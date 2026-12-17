import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/services/arweave/graphql/graphql.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_crypto/ardrive_crypto.dart' show Cipher;
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/utils.dart' as utils;

/// Thrown when an account's `drive-key` records couldn't be read. Says
/// nothing about a password, and a drive is never opened for writing on it:
/// a gateway that hides the records must not make the app use an old key.
class DriveKeyRecordsUnreadException implements Exception {
  const DriveKeyRecordsUnreadException(this.reason);

  final String reason;

  @override
  String toString() => 'DriveKeyRecordsUnreadException($reason)';
}

/// One page of `drive-key` record transactions, newest first.
typedef DriveKeyRecordPage = ({
  List<TransactionCommonMixin> transactions,
  String? nextCursor,
});

/// Reads a page of [owner]'s records: all of them, or with [driveId] only
/// that drive's. [nextCursor] is null on the last page.
typedef DriveKeyRecordPageReader = Future<DriveKeyRecordPage> Function(
  String owner, {
  String? driveId,
  required String after,
});

/// A `drive-key` record as posted: sealed, with the transaction it is in.
class PostedDriveKeyRecord {
  PostedDriveKeyRecord(this.txId, this.driveId, this.sealed, {this.minedAt});

  final String txId;
  final String driveId;
  final SealedDriveKeyRecord sealed;

  /// When its block was mined; null while pending.
  final DateTime? minedAt;
}

/// The `drive-key` records of an account (docs/ArweaveFS.md, "Drive key
/// versions"): what a private drive's password change writes.
///
/// One listing per sync for the whole account, by owner, not one per drive.
/// An account with more than [maxListed] records is read drive by drive
/// instead. A record never changes once posted, so each body is fetched
/// once in a session.
class DriveKeyRecordReader {
  DriveKeyRecordReader({
    required DriveKeyRecordPageReader page,
    required Future<Uint8List> Function(String txId) body,
    Future<int?> Function(String txId)? declaredSize,
    Future<Set<String>> Function(String driveId)? keyIdsInUse,
    Future<Set<String>> Function(
            String owner, String driveId, Iterable<String> keyIds)?
        keyIdsNamedOnChain,
    DateTime Function()? now,
  })  : _page = page,
        _body = body,
        _declaredSize = declaredSize,
        _keyIdsInUse = keyIdsInUse,
        _keyIdsNamedOnChain = keyIdsNamedOnChain,
        _now = now ?? DateTime.now;

  /// The key ids [driveId]'s entries, files, folders and this device use
  /// here. Not enough alone: a device that hasn't synced since a change
  /// (or a new one) uses none of the new keys yet.
  final Future<Set<String>> Function(String driveId)? _keyIdsInUse;

  /// Which of the given key ids a drive entry of the drive names on chain:
  /// a finished change always posts one. A record whose key neither this
  /// device nor any drive entry uses, mined over [orphanAfter] ago, is an
  /// orphan: left out.
  final Future<Set<String>> Function(
          String owner, String driveId, Iterable<String> keyIds)?
      _keyIdsNamedOnChain;
  final DateTime Function() _now;

  /// How long a record's key may go unused before the record is an orphan:
  /// a change in progress posts its drive entry within minutes of its
  /// record.
  ///
  /// Two devices that changed one password at once leave the loser's record
  /// behind, its key never written with. Counted, it would make the drive
  /// read-only and block every later change. Only the owner's wallet posts
  /// records, so leaving them out gives no one else a say; and the check is
  /// made on every read, never stored, so a record whose key turns up in use
  /// counts again.
  static const orphanAfter = Duration(hours: 1);

  /// The orphans among [listed]: records of keys used neither on this
  /// device nor by any drive entry on chain, mined over [orphanAfter] ago.
  /// None when either can't be told (no callbacks, or the chain couldn't be
  /// asked): not knowing, nothing is left out.
  Future<Set<String>> _orphanKeyIds(
      String owner, String driveId, List<TransactionCommonMixin> listed) async {
    final local = _keyIdsInUse;
    final onChain = _keyIdsNamedOnChain;
    if (local == null || onChain == null || listed.isEmpty) return const {};
    final inUse = await local(driveId);
    // A key with any record pending or within the hour (a repost of the
    // same bytes, say) is no orphan, however old its other records.
    final young = {
      for (final tx in listed)
        if (_wellFormed(tx, owner, driveId) case (:final keyId, iv: _))
          if (!_isOld(_minedAt(tx))) keyId,
    };
    final candidates = {
      for (final tx in listed)
        if (_wellFormed(tx, owner, driveId) case (:final keyId, iv: _))
          if (!inUse.contains(keyId) && !young.contains(keyId)) keyId,
    };
    if (candidates.isEmpty) return const {};
    try {
      final named = await onChain(owner, driveId, candidates);
      return candidates.difference(named);
    } catch (e) {
      logger.w('Could not check which keys $driveId uses; keeping all: $e');
      return const {};
    }
  }

  /// Which of [keyIds] a drive entry of [driveId] names on chain: keys of a
  /// finished password change. None when that can't be asked here; throws
  /// when the chain couldn't answer.
  Future<Set<String>> keyIdsNamedOnChain(
      String owner, String driveId, Iterable<String> keyIds) async {
    final onChain = _keyIdsNamedOnChain;
    if (onChain == null || keyIds.isEmpty) return const {};
    return onChain(owner, driveId.toLowerCase(), keyIds);
  }

  bool _isOld(DateTime? minedAt) =>
      minedAt != null && _now().difference(minedAt) > orphanAfter;

  static DateTime? _minedAt(TransactionCommonMixin tx) {
    final seconds = tx.block?.timestamp;
    return seconds == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
  }

  final DriveKeyRecordPageReader _page;
  final Future<Uint8List> Function(String txId) _body;

  /// The size of a transaction's data as indexed, to tell a record that is
  /// too big on chain (junk) from a gateway that sent too much.
  final Future<int?> Function(String txId)? _declaredSize;

  /// The most records one listing reads: ten pages.
  static const maxListed = 1000;
  static const _pageSize = 100;

  /// The largest record body: docs/ArweaveFS.md gives 1 MiB.
  static const maxRecordLength = 1024 * 1024;

  static const _nilKeyId = '00000000-0000-0000-0000-000000000000';

  final _bodies = <String, Uint8List>{};

  /// Records whose body is over [maxRecordLength] on chain: junk, left out
  /// of what [keyIdsOf] names as well as of [recordsOf].
  final _junk = <String>{};

  // The account listing in use: null until [refresh], and again after a
  // sign-out ([clear]).
  String? _owner;
  Future<({Map<String, List<TransactionCommonMixin>> byDrive, bool complete})>?
      _listing;

  /// Starts a new listing: call once at the start of a sync, and when the
  /// user acts (Unlock). Nothing is read until a drive asks.
  void refresh() => _listing = null;

  /// Drops the bodies of [txIds], so the next read fetches them again: a
  /// record that didn't open may have come back cut short.
  void forgetBodies(Iterable<String> txIds) => txIds.forEach(_bodies.remove);

  /// Forgets everything. Called on sign-out.
  void clear() {
    _owner = null;
    _listing = null;
    _bodies.clear();
    _junk.clear();
  }

  /// Every well-formed record of [driveId] that [owner] posted, newest
  /// first. Empty when the drive's password was never changed.
  ///
  /// Throws [DriveKeyRecordsUnreadException] when the listing or a record's
  /// body couldn't be read: "none" is never claimed on a failure.
  Future<List<PostedDriveKeyRecord>> recordsOf(
    String owner,
    String driveId,
  ) async {
    driveId = driveId.toLowerCase();
    final listed = await _listed(owner, driveId);
    final orphans = await _orphanKeyIds(owner, driveId, listed);
    final records = <PostedDriveKeyRecord>[];
    for (final tx in listed) {
      final keyId = _wellFormed(tx, owner, driveId)?.keyId;
      if (keyId != null && orphans.contains(keyId)) continue;
      final record = await _read(tx, owner, driveId);
      if (record != null) records.add(record);
    }
    return records;
  }

  /// The key id of each of [driveId]'s records, by transaction id, from
  /// the listing alone: no body is read. Throws
  /// [DriveKeyRecordsUnreadException] only when the listing couldn't be
  /// read.
  Future<Map<String, String>> keyIdsOf(String owner, String driveId) async {
    driveId = driveId.toLowerCase();
    final listed = await _listed(owner, driveId);
    final orphans = await _orphanKeyIds(owner, driveId, listed);
    return {
      for (final tx in listed)
        if (!_junk.contains(tx.id))
          if (_wellFormed(tx, owner, driveId) case (:final keyId, iv: _))
            if (!orphans.contains(keyId)) tx.id: keyId,
    };
  }

  /// Whether the listing has records of [driveId] and every one was found
  /// to be junk when read ([recordsOf]). False for a listing with none.
  /// Whether every one of [txIds] was read and found to be junk (too big
  /// on chain). False for none: no evidence is not evidence of junk.
  bool areJunk(Iterable<String> txIds) =>
      txIds.isNotEmpty && txIds.every(_junk.contains);

  Future<List<TransactionCommonMixin>> _listed(
      String owner, String driveId) async {
    if (_owner != owner) {
      _owner = owner;
      refresh();
    }

    final List<TransactionCommonMixin> transactions;
    final pending = _listing ??= _list(owner);
    // Not kept: the next drive, or the next try, asks again. Only this
    // listing is dropped: a newer one a refresh started stays.
    void drop() {
      if (identical(_listing, pending)) _listing = null;
    }

    try {
      final listing = await pending;
      transactions = listing.complete
          ? listing.byDrive[driveId] ?? const []
          : (await _readAll(owner, driveId: driveId)).transactions;
    } on DriveKeyRecordsUnreadException {
      drop();
      rethrow;
    } catch (e) {
      drop();
      throw DriveKeyRecordsUnreadException('listing failed: $e');
    }
    return transactions;
  }

  Future<({Map<String, List<TransactionCommonMixin>> byDrive, bool complete})>
      _list(String owner) async {
    final all = await _readAll(owner);
    final byDrive = <String, List<TransactionCommonMixin>>{};
    for (final tx in all.transactions) {
      final driveId = tx.getTag(EntityTag.driveId)?.toLowerCase();
      if (driveId != null) byDrive.putIfAbsent(driveId, () => []).add(tx);
    }
    return (byDrive: byDrive, complete: all.complete);
  }

  Future<({List<TransactionCommonMixin> transactions, bool complete})> _readAll(
      String owner,
      {String? driveId}) async {
    final transactions = <TransactionCommonMixin>[];
    final seen = <String>{};
    var cursor = '';
    final asked = <String>{cursor};
    for (var page = 0; page < maxListed ~/ _pageSize; page++) {
      final read = await _page(owner, driveId: driveId, after: cursor);
      for (final tx in read.transactions) {
        if (seen.add(tx.id)) transactions.add(tx);
      }
      final next = read.nextCursor;
      if (read.transactions.isEmpty || next == null) {
        return (transactions: transactions, complete: true);
      }
      // A page that says more follow but hands back a cursor already asked
      // for has gone round: asking again could end on a page that looks
      // final, with the rest never read.
      if (!asked.add(next)) {
        throw const DriveKeyRecordsUnreadException(
            'the listing did not move on');
      }
      cursor = next;
    }
    // One drive with more records than this is not a drive anyone made by
    // changing a password: refuse rather than choose a key from a part.
    if (driveId != null) {
      throw DriveKeyRecordsUnreadException(
          'more than $maxListed records for $driveId');
    }
    return (transactions: transactions, complete: false);
  }

  /// The key id and IV of a transaction whose tags make it a record of
  /// [driveId] by [owner]; null for junk.
  ({String keyId, Uint8List iv})? _wellFormed(
    TransactionCommonMixin tx,
    String owner,
    String driveId,
  ) {
    if (tx.owner.address != owner ||
        tx.getTag(EntityTag.entityType) != EntityTypeTag.driveKey ||
        tx.getTag(EntityTag.driveId)?.toLowerCase() != driveId ||
        tx.getTag(EntityTag.cipher) != Cipher.aes256gcm) {
      return null;
    }
    // docs/ArweaveFS.md: a reader lowercases the tags before comparing.
    final keyId = tx.getTag(driveKeyIdTag)?.toLowerCase();
    final cipherIv = tx.getTag(EntityTag.cipherIv);
    if (keyId == null ||
        cipherIv == null ||
        keyId == originalDriveKeyId ||
        keyId == _nilKeyId) {
      return null;
    }

    final Uint8List iv;
    try {
      // Refuses an id that isn't a lowercase v4 uuid, the nil one included.
      DriveKeyVersion(keyId, Uint8List(32));
      iv = utils.decodeBase64ToBytes(cipherIv);
    } catch (_) {
      return null;
    }
    if (iv.length != 12) return null;
    return (keyId: keyId, iv: iv);
  }

  /// Null for a transaction that isn't a record of [driveId] by [owner]:
  /// junk, which never stops the records beside it from being read.
  Future<PostedDriveKeyRecord?> _read(
    TransactionCommonMixin tx,
    String owner,
    String driveId,
  ) async {
    final formed = _wellFormed(tx, owner, driveId);
    if (formed == null) return null;
    final (:keyId, :iv) = formed;

    var data = _bodies[tx.id];
    if (data == null) {
      try {
        data = await _body(tx.id);
      } catch (e) {
        logger.w('Could not read the drive key record ${tx.id}: $e');
        throw DriveKeyRecordsUnreadException('record ${tx.id} not read');
      }
      if (data.length > maxRecordLength) {
        // Junk only if it is that big on chain. A gateway can hand back more
        // than was posted, and a record that vanished could leave an older
        // password opening the drive: then it is a read that failed.
        int? declared;
        try {
          declared = await _declaredSize?.call(tx.id);
        } catch (e) {
          logger.w('Could not read the size of the drive key record '
              '${tx.id}: $e');
        }
        if (declared != null && declared > maxRecordLength) {
          _junk.add(tx.id);
          return null;
        }
        throw DriveKeyRecordsUnreadException(
            'record ${tx.id} came back larger than it was posted');
      }
      _bodies[tx.id] = data;
    }
    return PostedDriveKeyRecord(
        tx.id, driveId, SealedDriveKeyRecord(keyId, iv, data),
        minedAt: _minedAt(tx));
  }
}

/// What a password made of a drive's records.
sealed class DriveKeyRecordsOutcome {
  const DriveKeyRecordsOutcome();
}

/// At least one record opened: [ring] holds every key the opened records
/// give, and its current key is the one new writes use.
class DriveKeyRecordsOpened extends DriveKeyRecordsOutcome {
  const DriveKeyRecordsOpened(
    this.ring, {
    required this.unopened,
    this.failedTxIds = const [],
  });

  final DriveKeyRing ring;

  /// Records of the drive this password didn't open: another password's
  /// (two devices changed it at once), or junk. The drive stays read-only
  /// while there are any, until the user resolves them. Transaction id to
  /// the key ID it names.
  final Map<String, String> unopened;

  List<String> get unopenedTxIds => unopened.keys.toList();

  /// Every record that didn't open, [unopened] and those under a key id
  /// another record did open. Either may have come back cut short, and read
  /// whole it may contradict the others.
  final List<String> failedTxIds;
}

/// No record opened.
class DriveKeyRecordsNotOpened extends DriveKeyRecordsOutcome {
  const DriveKeyRecordsNotOpened();
}

/// The opened records contradict each other: one id with two keys, one key
/// with two ids, or two that each list the other. Nothing is chosen.
class DriveKeyRecordsContradict extends DriveKeyRecordsOutcome {
  const DriveKeyRecordsContradict(this.reason);

  final String reason;
}

bool _sameEarlier(OpenedDriveKeyRecord a, OpenedDriveKeyRecord b) {
  String of(OpenedDriveKeyRecord r) => ([
        for (final k in r.earlier) '${k.id}:${base64Url.encode(k.bytes)}'
      ]..sort())
          .join(',');
  return of(a) == of(b);
}

/// Tries one password on every record of a drive.
///
/// [stretched] is the Argon2id of the password and [signature] the wallet's
/// v2 signature for the drive, as for an `argon2id-v1` drive key. Every
/// record is tried, whatever opened before it.
///
/// [held] is the ring this device already reads the drive with, when it
/// does. A record the password doesn't open is tried with the held key of
/// its id too: after two changes at once, the user enters the other
/// password, and the ring is then both passwords' keys (docs/ArweaveFS.md,
/// "Two changes at once"). The password must open a record itself: held
/// keys alone never make it right.
Future<DriveKeyRecordsOutcome> openDriveKeyRecords({
  required String driveId,
  required List<PostedDriveKeyRecord> records,
  required Uint8List stretched,
  required Uint8List signature,
  DriveKeyRing? held,
}) async {
  final opened = <DriveKeyVersion, OpenedDriveKeyRecord>{};
  var passwordOpened = false;
  final unopened = <String, String>{};
  final failed = <String>[];

  final unopenedByKeyId = <String, List<String>>{};
  // One derivation per key id; every record is still opened.
  final keys = <String, DriveKeyVersion>{};
  // Records neither the password nor a held key opened, tried again below
  // with the keys the opened records carry.
  final notYet = <(PostedDriveKeyRecord, DriveKeyVersion)>[];

  for (final record in records) {
    final key = keys[record.sealed.keyId] ??= await DriveKeyVersions.key(
      stretched: stretched,
      walletSignature: signature,
      driveId: driveId,
      keyId: record.sealed.keyId,
    );
    Future<OpenedDriveKeyRecord?> openWith(DriveKeyVersion key) async {
      try {
        return await DriveKeyVersions.open(
          driveId: driveId,
          key: key,
          iv: record.sealed.iv,
          data: record.sealed.data,
        );
      } on DriveKeyRecordException {
        return null;
      }
    }

    var openedBy = key;
    var contents = await openWith(key);
    if (contents != null) {
      passwordOpened = true;
    } else {
      final heldKey = held?.byId(record.sealed.keyId);
      if (heldKey != null && !_sameBytes(heldKey.bytes, key.bytes)) {
        openedBy = heldKey;
        contents = await openWith(heldKey);
      }
    }
    if (contents == null) {
      notYet.add((record, key));
      continue;
    }
    if (!_add(opened, openedBy, contents)) {
      return const DriveKeyRecordsContradict(
          'two records for one key id disagree');
    }
  }

  // An earlier change's record is sealed with that change's key, which the
  // newer records list as earlier: the ring opens it, so it isn't another
  // password's. Again until nothing more opens, as each opened record can
  // carry the key of another.
  for (var progress = true; progress && notYet.isNotEmpty;) {
    progress = false;
    final learned = {
      for (final contents in opened.values)
        for (final k in contents.earlier) k.id: k,
    };
    for (final entry in [...notYet]) {
      final (record, _) = entry;
      final learnedKey = learned[record.sealed.keyId];
      if (learnedKey == null) continue;
      final OpenedDriveKeyRecord contents;
      try {
        contents = await DriveKeyVersions.open(
          driveId: driveId,
          key: learnedKey,
          iv: record.sealed.iv,
          data: record.sealed.data,
        );
      } on DriveKeyRecordException {
        continue;
      }
      notYet.remove(entry);
      progress = true;
      if (!_add(opened, learnedKey, contents)) {
        return const DriveKeyRecordsContradict(
            'two records for one key id disagree');
      }
    }
  }
  for (final (record, key) in notYet) {
    unopenedByKeyId.putIfAbsent(key.id, () => []).add(record.txId);
    failed.add(record.txId);
  }
  // A record that didn't open under a key id whose record did open is not
  // another password's: this password makes that id's key. It is junk.
  for (final MapEntry(key: keyId, value: txIds) in unopenedByKeyId.entries) {
    if (!opened.keys.any((k) => k.id == keyId)) {
      for (final txId in txIds) {
        unopened[txId] = keyId;
      }
    }
  }

  if (opened.isEmpty || !passwordOpened) {
    return const DriveKeyRecordsNotOpened();
  }
  try {
    return DriveKeyRecordsOpened(
      DriveKeyRing.fromRecords(opened),
      unopened: unopened,
      failedTxIds: failed,
    );
  } on DriveKeyRecordException catch (e) {
    return DriveKeyRecordsContradict(e.reason);
  }
}

/// Adds [contents], opened by [key], to [opened]. The same change posted
/// twice counts once; false when two different records for one key id
/// disagree, which is a faulty writer's.
bool _add(
  Map<DriveKeyVersion, OpenedDriveKeyRecord> opened,
  DriveKeyVersion key,
  OpenedDriveKeyRecord contents,
) {
  final earlier = opened[key];
  if (earlier == null) {
    opened[key] = contents;
    return true;
  }
  return _sameEarlier(earlier, contents);
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
