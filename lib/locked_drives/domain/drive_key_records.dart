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
  PostedDriveKeyRecord(this.txId, this.driveId, this.sealed);

  final String txId;
  final String driveId;
  final SealedDriveKeyRecord sealed;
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
  })  : _page = page,
        _body = body;

  final DriveKeyRecordPageReader _page;
  final Future<Uint8List> Function(String txId) _body;

  /// The most records one listing reads: ten pages.
  static const maxListed = 1000;
  static const _pageSize = 100;

  /// The largest record body: docs/ArweaveFS.md gives 1 MiB.
  static const maxRecordLength = 1024 * 1024;

  static const _nilKeyId = '00000000-0000-0000-0000-000000000000';

  final _bodies = <String, Uint8List>{};

  // The account listing in use: null until [refresh], and again after a
  // sign-out ([clear]).
  String? _owner;
  Future<({Map<String, List<TransactionCommonMixin>> byDrive, bool complete})>?
      _listing;

  /// Starts a new listing: call once at the start of a sync, and when the
  /// user acts (Unlock). Nothing is read until a drive asks.
  void refresh() => _listing = null;

  /// Forgets everything. Called on sign-out.
  void clear() {
    _owner = null;
    _listing = null;
    _bodies.clear();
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
    if (_owner != owner) {
      _owner = owner;
      refresh();
    }

    final List<TransactionCommonMixin> transactions;
    try {
      final listing = await (_listing ??= _list(owner));
      transactions = listing.complete
          ? listing.byDrive[driveId] ?? const []
          : (await _readAll(owner, driveId: driveId)).transactions;
    } on DriveKeyRecordsUnreadException {
      // Not kept: the next drive, or the next try, asks again.
      _listing = null;
      rethrow;
    } catch (e) {
      _listing = null;
      throw DriveKeyRecordsUnreadException('listing failed: $e');
    }

    final records = <PostedDriveKeyRecord>[];
    for (final tx in transactions) {
      final record = await _read(tx, owner, driveId);
      if (record != null) records.add(record);
    }
    return records;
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
    for (var page = 0; page < maxListed ~/ _pageSize; page++) {
      final read = await _page(owner, driveId: driveId, after: cursor);
      for (final tx in read.transactions) {
        if (seen.add(tx.id)) transactions.add(tx);
      }
      final next = read.nextCursor;
      if (read.transactions.isEmpty || next == null) {
        return (transactions: transactions, complete: true);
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

  /// Null for a transaction that isn't a record of [driveId] by [owner]:
  /// junk, which never stops the records beside it from being read.
  Future<PostedDriveKeyRecord?> _read(
    TransactionCommonMixin tx,
    String owner,
    String driveId,
  ) async {
    if (tx.owner.address != owner ||
        tx.getTag(EntityTag.entityType) != EntityTypeTag.driveKey ||
        tx.getTag(EntityTag.driveId)?.toLowerCase() != driveId ||
        tx.getTag(EntityTag.cipher) != Cipher.aes256gcm) {
      return null;
    }
    final keyId = tx.getTag(driveKeyIdTag);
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

    var data = _bodies[tx.id];
    if (data == null) {
      try {
        data = await _body(tx.id);
      } catch (e) {
        logger.w('Could not read the drive key record ${tx.id}: $e');
        throw DriveKeyRecordsUnreadException('record ${tx.id} not read');
      }
      if (data.length > maxRecordLength) return null;
      _bodies[tx.id] = data;
    }
    return PostedDriveKeyRecord(
        tx.id, driveId, SealedDriveKeyRecord(keyId, iv, data));
  }
}

/// What a password made of a drive's records.
sealed class DriveKeyRecordsOutcome {
  const DriveKeyRecordsOutcome();
}

/// At least one record opened: [ring] holds every key the opened records
/// give, and its current key is the one new writes use.
class DriveKeyRecordsOpened extends DriveKeyRecordsOutcome {
  const DriveKeyRecordsOpened(this.ring, {required this.unopenedTxIds});

  final DriveKeyRing ring;

  /// Records of the drive this password didn't open: another password's
  /// (two devices changed it at once), or junk. The drive stays read-only
  /// while there are any, until the user resolves them.
  final List<String> unopenedTxIds;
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

/// Tries one password on every record of a drive.
///
/// [stretched] is the Argon2id of the password and [signature] the wallet's
/// v2 signature for the drive, as for an `argon2id-v1` drive key. Every
/// record is tried, whatever opened before it.
Future<DriveKeyRecordsOutcome> openDriveKeyRecords({
  required String driveId,
  required List<PostedDriveKeyRecord> records,
  required Uint8List stretched,
  required Uint8List signature,
}) async {
  final opened = <DriveKeyVersion, OpenedDriveKeyRecord>{};
  final unopened = <String>[];

  final unopenedByKeyId = <String, List<String>>{};

  for (final record in records) {
    // The same record posted twice (a change that was sent again): once.
    if (opened.keys.any((k) => k.id == record.sealed.keyId)) continue;
    final key = await DriveKeyVersions.key(
      stretched: stretched,
      walletSignature: signature,
      driveId: driveId,
      keyId: record.sealed.keyId,
    );
    try {
      opened[key] = await DriveKeyVersions.open(
        driveId: driveId,
        key: key,
        iv: record.sealed.iv,
        data: record.sealed.data,
      );
    } on DriveKeyRecordException {
      unopenedByKeyId.putIfAbsent(key.id, () => []).add(record.txId);
    }
  }
  // A record that didn't open under a key id whose record did open is not
  // another password's: this password makes that id's key. It is junk.
  for (final MapEntry(key: keyId, value: txIds) in unopenedByKeyId.entries) {
    if (!opened.keys.any((k) => k.id == keyId)) unopened.addAll(txIds);
  }

  if (opened.isEmpty) return const DriveKeyRecordsNotOpened();
  try {
    return DriveKeyRecordsOpened(
      DriveKeyRing.fromRecords(opened),
      unopenedTxIds: unopened,
    );
  } on DriveKeyRecordException catch (e) {
    return DriveKeyRecordsContradict(e.reason);
  }
}
