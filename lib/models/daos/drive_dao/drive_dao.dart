import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:ardrive/utils/snapshots/misdecoded_text.dart';
import 'package:ardrive/utils/preview_byte_cache.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/device_unlock/domain/device_key.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/daos/drive_dao/exception.dart';
import 'package:ardrive/models/license.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/search/search_result.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:rxdart/rxdart.dart';
import 'package:stash/stash_api.dart';
import 'package:stash_memory/stash_memory.dart';
import 'package:uuid/uuid.dart';

import '../../../utils/compare_alphabetically_and_natural.dart';

part 'create_drive_result.dart';
part 'drive_dao.g.dart';
part 'drive_order.dart';
part 'folder_node.dart';
part 'folder_with_contents.dart';

/// Which of a drive's keys a file's metadata and data are under: a
/// `Drive-Key-Id`, null for the original key. [dataDriveKeyId] null means
/// the data is under the metadata's key.
typedef FileKeyIds = ({String? driveKeyId, String? dataDriveKeyId});

@DriftAccessor(include: {'../../queries/drive_queries.drift'})
class DriveDao extends DatabaseAccessor<Database> with _$DriveDaoMixin {
  final _uuid = const Uuid();

  late Vault<DriveKey> _driveKeyVault;

  /// Completes once [_driveKeyVault] exists. Every use of the vault waits for
  /// it: the constructor cannot await, and a drive key stored in the moment
  /// after start-up used to reach for a vault that was not there yet.
  late final Future<void> _vaultsReady;

  /// Recently previewed bytes, held to a total size. See [PreviewByteCache].
  final PreviewByteCache _previewCache = PreviewByteCache();

  final ArDriveCrypto _crypto = ArDriveCrypto();
  final DriveKeyArgon2id _argon2id = DriveKeyArgon2id();

  DriveDao(
    super.db,
  ) {
    _vaultsReady = _initVaults();
  }

  Future<void> _initVaults() async {
    // Creates a store
    final store = await newMemoryVaultStore();

    // Creates a vault from the previously created store
    _driveKeyVault = await store.vault<DriveKey>(name: 'driveKeyVault');
  }

  Future<void> deleteSharedPrivateDrives(String? owner) async {
    try {
      final drives = (await allDrives().get()).where(
        (drive) =>
            drive.ownerAddress != owner &&
            drive.privacy == DrivePrivacyTag.private,
      );
      for (var drive in drives) {
        await detachDrive(drive.id);
      }
    } catch (e) {
      logger.e('Error deleting shared private drives', e);
    }
  }

  /// Which of [txIds] this device holds as a transaction already: read by a
  /// sync, or written here and not yet read back.
  Future<Set<String>> knownTransactionIds(List<String> txIds) async {
    if (txIds.isEmpty) return const {};
    final rows = await (select(networkTransactions)
          ..where((tx) => tx.id.isIn(txIds)))
        .get();
    return {for (final row in rows) row.id};
  }

  Future<void> detachDrive(String driveId) async {
    try {
      await db.transaction(() async {
        await deleteDriveById(driveId: driveId);
        await deleteAllDriveRevisionsByDriveId(driveId: driveId);
        await deleteFoldersByDriveId(driveId: driveId);
        await deleteFolderRevisionsByDriveId(driveId: driveId);
        await deleteFilesForDriveId(driveId: driveId);
        await deleteFileRevisionsByDriveId(driveId: driveId);
        await deleteLicensesByDriveId(driveId: driveId);
        await _deleteStoredEarlierKeys(driveId);
        await _deleteStoredKeyChange(driveId);
      });
      // Once committed: a detach that rolls back keeps its ring and its
      // change. A read in between finds no row, so the ring left here gives
      // nothing.
      _ringsInMemory.remove(driveId);
      _keyChangesInMemory.remove(driveId);
      _keyChangesMoving.remove(driveId);
    } catch (e) {
      throw _handleError('Error detaching drive', e);
    }
  }

  Future<DriveKey?> getDriveKeyFromMemory(DriveID driveID) async {
    try {
      await _vaultsReady;
      return await _driveKeyVault.get(driveID);
    } catch (e) {
      throw _handleError('Error getting drive key from memory', e);
    }
  }

  /// [driveId]'s key and ring as memory holds them now, for
  /// [restoreDriveKeyMemory] to put back.
  Future<({DriveKey? key, DriveKeyRing? ring})> driveKeyMemory(
      DriveID driveId) async {
    await _vaultsReady;
    return (
      key: await _driveKeyVault.get(driveId),
      ring: _ringsInMemory[driveId],
    );
  }

  /// Puts back what [driveKeyMemory] read: a write that rolled back leaves
  /// memory as it found it.
  ///
  /// Nothing is put back once [onlyIf] fails (signed out meanwhile).
  Future<void> restoreDriveKeyMemory(
      DriveID driveId, ({DriveKey? key, DriveKeyRing? ring}) held,
      {bool Function()? onlyIf}) async {
    await _vaultsReady;
    if (!(onlyIf?.call() ?? true)) return;
    final ring = held.ring;
    if (ring == null) {
      _ringsInMemory.remove(driveId);
    } else {
      _ringsInMemory[driveId] = ring;
    }
    final key = held.key;
    if (key == null) {
      await _driveKeyVault.remove(driveId);
    } else {
      await _driveKeyVault.put(driveId, key);
    }
    // Signed out while the vault was written: what went back goes again.
    if (!(onlyIf?.call() ?? true)) {
      _ringsInMemory.remove(driveId);
      await _driveKeyVault.remove(driveId);
    }
  }

  /// Drops [driveId]'s key and ring from memory: a key found no longer
  /// current must not be the one a write picks up.
  Future<void> dropDriveKeyFromMemory(DriveID driveId) async {
    try {
      await _vaultsReady;
      await _driveKeyVault.remove(driveId);
      _ringsInMemory.remove(driveId);
    } catch (e) {
      throw _handleError('Error dropping drive key from memory', e);
    }
  }

  /// [driveId]'s password was changed in another tab: every key of it
  /// this tab holds is an old one. They go, stored and in memory, so the
  /// drive is locked here and nothing is written under them; entering the
  /// new password opens it again. Unlike "Forget on this device", the drive
  /// is not marked forgotten, and nothing is kept for the session.
  Future<void> lockDriveForChangedKey(DriveID driveId) async {
    try {
      await transaction(() async {
        await (update(drives)..where((d) => d.id.equals(driveId))).write(
          const DrivesCompanion(
            encryptedKey: Value(null),
            keyEncryptionIv: Value(null),
            currentKeyId: Value(null),
          ),
        );
        await _deleteStoredEarlierKeys(driveId);
        await _deleteStoredKeyChange(driveId);
        // Known changed from now on: a sync that finds no key records (an
        // index behind) must not open the drive with its original key
        // from the old password.
        await markKeyVersions(driveId);
      });
      await _vaultsReady;
      await _driveKeyVault.remove(driveId);
      _ringsInMemory.remove(driveId);
      _keyChangesInMemory.remove(driveId);
      _keyChangesMoving.remove(driveId);
    } catch (e) {
      throw _handleError('Error locking a drive whose key changed', e);
    }
  }

  Future<void> putDriveKeyInMemory({
    required DriveID driveID,
    required DriveKey driveKey,
  }) async {
    try {
      await _vaultsReady;
      return await _driveKeyVault.put(driveID, driveKey);
    } catch (e) {
      throw _handleError('Error putting drive key in memory', e);
    }
  }

  /// The rings of drives whose password was changed, for this session. The
  /// current key is also where a drive's one key always was: its row, or
  /// [_driveKeyVault]. Cleared with it.
  ///
  /// A ring here describes a drive only while the drive's current key is
  /// this ring's current key ([_keyRingOf]): a drive re-attached with another
  /// key is not this ring's drive any more.
  final Map<DriveID, DriveKeyRing> _ringsInMemory = {};

  /// Detaching a drive from the drives list: its row goes, and with it, in
  /// one transaction, the earlier keys kept beside it. Not the mark that its
  /// password was changed ([hasKeyVersions]), and not its folders and files,
  /// which [detachDrive] deletes.
  Future<void> deleteDriveRow(DriveID driveId) async {
    await transaction(() async {
      await deleteDriveById(driveId: driveId);
      await _deleteStoredEarlierKeys(driveId);
      await _deleteStoredKeyChange(driveId);
    });
    // Once committed, as in [detachDrive].
    _ringsInMemory.remove(driveId);
    _keyChangesInMemory.remove(driveId);
    _keyChangesMoving.remove(driveId);
  }

  // Password changes in progress (drive_key_changes). A drive kept for this
  // session only, or a device with no profile key, keeps its change here.
  late final Map<DriveID, DriveKeyChangeInProgress> _keyChangesInMemory =
      _NotifyingMap(() => _keyChangesInMemoryMoved.add(null));

  /// Each write to [_keyChangesInMemory]: no table event says so.
  final _keyChangesInMemoryMoved = StreamController<void>.broadcast();

  /// What wraps the new key of a change in progress: bound to the drive and
  /// the key's id, and apart from the bindings of keys on a ring.
  static String keyChangeBinding(DriveID driveId, String keyId) =>
      '$driveId/change/$keyId';

  /// Saves [change] before anything of it is sent: on disk, its new key
  /// wrapped by [profileKey], or in memory for a drive kept for this
  /// session only, a forgotten one, or with no [profileKey]. Replaces any
  /// change saved for the drive.
  ///
  /// Saved only while [onlyIf] holds, checked where it is written; returns
  /// whether it was saved.
  Future<bool> saveKeyChange(
    DriveKeyChangeInProgress change, {
    SecretKey? profileKey,
    bool Function()? onlyIf,
  }) async {
    final driveId = change.driveId;
    final onDisk = profileKey != null &&
        !_sessionHeldDriveIds.contains(driveId) &&
        !(await forgottenDriveIds()).contains(driveId);
    if (!onDisk) {
      if (!await _isAttached(driveId) || !(onlyIf?.call() ?? true)) {
        return false;
      }
      await _deleteStoredKeyChange(driveId);
      // Checked again with nothing awaited before the write: a sign-out
      // during the delete cleared memory, and nothing is put back.
      if (!(onlyIf?.call() ?? true)) return false;
      _keyChangesInMemory[driveId] = change;
      // Then the drive again: a detach that committed meanwhile dropped
      // memory before this write, so this one is taken back.
      if (!await _isAttached(driveId)) {
        if (identical(_keyChangesInMemory[driveId], change)) {
          _keyChangesInMemory.remove(driveId);
          _keyChangesMoving.remove(driveId);
        }
        return false;
      }
      return true;
    }
    return transaction(() async {
      // A sign-out's wipe is a transaction too: it lands before this (and
      // [onlyIf] fails) or after (and deletes it).
      if (!(onlyIf?.call() ?? true)) return false;
      // Detached meanwhile: no change is kept for a drive that isn't here.
      if (!await _isAttached(driveId)) return false;
      // Decided again here, in one transaction with Forget: forgotten
      // while the key was wrapped, the change stays in memory.
      if (_sessionHeldDriveIds.contains(driveId) ||
          (await forgottenDriveIds()).contains(driveId)) {
        await _deleteStoredKeyChange(driveId);
        _keyChangesInMemory[driveId] = change;
        return true;
      }
      _keyChangesInMemory.remove(driveId);
      _keyChangesMoving.remove(driveId);
      // Wrapped here, in the transaction that stores it: a sign-in password
      // change rewraps either before it or after it, never between.
      final box = await wrapDriveKey(change.key.bytes, profileKey,
          keyChangeBinding(driveId, change.key.id));
      await _insertKeyChange(change, box);
      return true;
    });
  }

  /// Saves [changes] together ([saveKeyChange]): all of them, or on a failure
  /// none, so a password change cut short never leaves some drives without
  /// theirs. Returns the drives whose change was saved. Left out: one
  /// detached meanwhile, and one another call saved a change for first.
  Future<Set<DriveID>> saveKeyChanges(
    List<DriveKeyChangeInProgress> changes, {
    SecretKey? profileKey,
    bool Function()? onlyIf,
  }) async {
    final saved = <DriveID>{};
    try {
      await transaction(() async {
        for (final change in changes) {
          final free = await keyChangeKeyId(change.driveId) == null;
          if (free &&
              await saveKeyChange(change,
                  profileKey: profileKey, onlyIf: onlyIf)) {
            saved.add(change.driveId);
          }
        }
      });
    } catch (_) {
      // Memory doesn't roll back with the transaction.
      for (final change in changes) {
        if (identical(_keyChangesInMemory[change.driveId], change)) {
          _keyChangesInMemory.remove(change.driveId);
        }
      }
      rethrow;
    }
    return saved;
  }

  Future<void> _insertKeyChange(
      DriveKeyChangeInProgress change, SecretBox box) async {
    final driveId = change.driveId;
    await into(attachedDatabase.driveKeyChanges).insertOnConflictUpdate(
      DriveKeyChangesCompanion.insert(
        driveId: driveId,
        keyId: change.key.id,
        encryptedKey: box.concatenation(nonce: false),
        keyEncryptionIv: Uint8List.fromList(box.nonce),
        recordIv: change.record.iv,
        recordData: change.record.data,
        recordTxId: Value(change.recordTxId),
        postedAt: Value(change.postedAt),
        step: change.step.name,
        createdAt: change.createdAt,
      ),
    );
  }

  /// Moves [driveId]'s change on to [step], posted in [recordTxId] at
  /// [postedAt] when given. Nothing when no change is saved for it.
  ///
  /// Returns false when [driveId] has no change to move on (detached, or
  /// finished, meanwhile).
  Future<bool> setKeyChangeStep(
    DriveID driveId,
    DriveKeyChangeStep step, {
    String? recordTxId,
    DateTime? postedAt,
  }) =>
      transaction(() async {
        // In memory, or being moved there by Forget (staged before its row
        // is deleted): the copy that will be kept.
        bool onCopy() {
          final inMemory = _keyChangesInMemory[driveId];
          if (inMemory != null) {
            _keyChangesInMemory[driveId] = inMemory.copyWith(
                step: step, recordTxId: recordTxId, postedAt: postedAt);
            return true;
          }
          final moving = _keyChangesMoving[driveId];
          if (moving != null) {
            _keyChangesMoving[driveId] = moving.copyWith(
                step: step, recordTxId: recordTxId, postedAt: postedAt);
            return true;
          }
          return false;
        }

        if (onCopy()) return true;
        final updated = await (update(attachedDatabase.driveKeyChanges)
              ..where((c) => c.driveId.equals(driveId)))
            .write(DriveKeyChangesCompanion(
          step: Value(step.name),
          recordTxId:
              recordTxId != null ? Value(recordTxId) : const Value.absent(),
          postedAt: postedAt != null ? Value(postedAt) : const Value.absent(),
        ));
        // No row: Forget deleted it meanwhile, after staging its copy.
        return updated > 0 || onCopy();
      });

  /// The changes in progress on this device. One saved on disk that
  /// [profileKey] doesn't open (another device key's, or damaged) is left
  /// out, and kept: it may be another sign-in's.
  Future<List<DriveKeyChangeInProgress>> keyChanges({
    SecretKey? profileKey,
  }) async {
    final changes = [..._keyChangesInMemory.values];
    if (profileKey == null) return changes;
    for (final row in await select(attachedDatabase.driveKeyChanges).get()) {
      if (_keyChangesInMemory.containsKey(row.driveId)) continue;
      final List<int> key;
      try {
        key = await unwrapDriveKey(
          encryptedKey: row.encryptedKey,
          iv: row.keyEncryptionIv,
          wrapKey: profileKey,
          driveId: keyChangeBinding(row.driveId, row.keyId),
        );
      } catch (_) {
        continue;
      }
      final step = DriveKeyChangeStep.values
          .where((s) => s.name == row.step)
          .firstOrNull;
      // A step this app doesn't know: start that change over from the
      // beginning, which reposts the same bytes at worst.
      changes.add(DriveKeyChangeInProgress(
        driveId: row.driveId,
        key: DriveKeyVersion(row.keyId, key),
        record: SealedDriveKeyRecord(row.keyId, row.recordIv, row.recordData),
        step: step ?? DriveKeyChangeStep.saved,
        recordTxId: row.recordTxId,
        postedAt: row.postedAt,
        createdAt: row.createdAt,
      ));
    }
    return changes;
  }

  /// The change in progress on [driveId], if any. See [keyChanges].
  Future<DriveKeyChangeInProgress?> keyChange(
    DriveID driveId, {
    SecretKey? profileKey,
  }) async =>
      (await keyChanges(profileKey: profileKey))
          .where((c) => c.driveId == driveId)
          .firstOrNull;

  /// The new key's id of the change saved for [driveId], read or not: its
  /// record is this device's own, on its way, never a password changed
  /// elsewhere.
  Future<String?> keyChangeKeyId(DriveID driveId) async =>
      _keyChangesInMemory[driveId]?.key.id ??
      (await (select(attachedDatabase.driveKeyChanges)
                ..where((c) => c.driveId.equals(driveId)))
              .getSingleOrNull())
          ?.keyId;

  /// Whether a change is saved for [driveId], read or not.
  Future<bool> hasKeyChange(DriveID driveId) async =>
      _keyChangesInMemory.containsKey(driveId) ||
      await (select(attachedDatabase.driveKeyChanges)
                ..where((c) => c.driveId.equals(driveId)))
              .getSingleOrNull() !=
          null;

  /// Whether any of [ownerAddress]'s drives has a password change on this
  /// device that [profileKey] opens, as it changes: Account and security
  /// says one is still finishing. One held only in memory (Remember off)
  /// counts too. One [profileKey] can't open is left out: nothing can
  /// finish it, so nothing offers to.
  Stream<bool> watchHasKeyChange({
    required String ownerAddress,
    required SecretKey profileKey,
  }) {
    final changes = attachedDatabase.driveKeyChanges;
    final owned = select(changes).join([
      innerJoin(drives, drives.id.equalsExp(changes.driveId)),
    ]);
    return Rx.merge<void>([
      owned.watch(),
      _keyChangesInMemoryMoved.stream,
    ]).asyncMap((_) async {
      final readable = await keyChanges(profileKey: profileKey);
      if (readable.isEmpty) return false;
      final ids = {for (final c in readable) c.driveId};
      final mine = await (select(drives)
            ..where(
                (d) => d.id.isIn(ids) & d.ownerAddress.equals(ownerAddress)))
          .get();
      return mine.isNotEmpty;
    }).distinct();
  }

  /// Whether [driveId]'s change is saved on disk where [profileKey] opens
  /// it, so it finishes on a later sync even after this tab closes. One held
  /// in memory ends with the tab, and one [profileKey] doesn't open never
  /// finishes.
  Future<bool> isKeyChangeOnDisk(
    DriveID driveId, {
    required SecretKey profileKey,
  }) async {
    if (_keyChangesInMemory.containsKey(driveId)) return false;
    final change = await keyChange(driveId, profileKey: profileKey);
    // Moved to memory while the row was read (a Forget): not on disk.
    return change != null && !_keyChangesInMemory.containsKey(driveId);
  }

  /// The last of the calls that move key changes between disk and memory,
  /// or rely on where they are: each waits for the one before to end.
  Future<void> _keyChangesPlace = Future.value();

  /// Runs [body] after every earlier [whileKeyChangesOnDisk], Forget and
  /// session-only keep has ended, and before any later one starts: a
  /// decision that rests on a change being on disk can't overlap a move.
  Future<T> _whereKeyChangesStay<T>(Future<T> Function() body) {
    final previous = _keyChangesPlace;
    final ended = Completer<void>();
    _keyChangesPlace = ended.future;
    return previous.then((_) => body()).whenComplete(ended.complete);
  }

  /// Runs [run] only if the changes of [driveIds] are all on disk where
  /// [profileKey] opens them, and keeps them there until it ends: nothing
  /// moves one to memory meanwhile. A Forget (here, or one another tab
  /// announces) or a session-only keep already under way ends first; one
  /// that starts later waits. Null, without running it, if one isn't on
  /// disk.
  Future<T?> whileKeyChangesOnDisk<T>(
    Iterable<DriveID> driveIds, {
    required SecretKey profileKey,
    required Future<T> Function() run,
  }) =>
      _whereKeyChangesStay(() async {
        for (final driveId in driveIds) {
          if (!await isKeyChangeOnDisk(driveId, profileKey: profileKey)) {
            return null;
          }
        }
        return await run();
      });

  /// Drops [driveId]'s change: done, given up, or its drive forgotten.
  Future<void> deleteKeyChange(DriveID driveId) async {
    // The row first: if deleting it fails, the change in memory stays for
    // the next try.
    await _deleteStoredKeyChange(driveId);
    _keyChangesInMemory.remove(driveId);
    _keyChangesMoving.remove(driveId);
  }

  Future<bool> _isAttached(DriveID driveId) async =>
      await driveById(driveId: driveId).getSingleOrNull() != null;

  Future<void> _deleteStoredKeyChange(DriveID driveId) =>
      (delete(attachedDatabase.driveKeyChanges)
            ..where((c) => c.driveId.equals(driveId)))
          .go();

  /// What wraps one of a drive's earlier keys: bound to the drive and to
  /// the key's id, so a row moved to another drive or id opens nothing.
  static String _earlierKeyBinding(DriveID driveId, String keyId) =>
      '$driveId/$keyId';

  /// Whether this device has seen [driveId]'s password changed. It stays
  /// true when the drive is detached or its keys are forgotten, so nothing
  /// here ever writes to such a drive with its original key again.
  Future<bool> hasKeyVersions(DriveID driveId) async =>
      await (select(attachedDatabase.drivesWithKeyVersions)
            ..where((d) => d.driveId.equals(driveId)))
          .getSingleOrNull() !=
      null;

  Future<void> markKeyVersions(DriveID driveId) =>
      into(attachedDatabase.drivesWithKeyVersions).insert(
        DrivesWithKeyVersionsCompanion.insert(driveId: driveId),
        mode: InsertMode.insertOrIgnore,
      );

  /// The transactions of [driveId] its key didn't open, that no sync has
  /// read and opened since (SyncRepository), with the key ID each names.
  /// The drive is held while there are any.
  Future<Map<String, String>> heldTxs(DriveID driveId) async => {
        for (final row in await (select(attachedDatabase.drivesHeldForKeys)
              ..where((d) => d.driveId.equals(driveId)))
            .get())
          row.txId: row.keyId,
      };

  /// The ids of [heldTxs].
  Future<Set<String>> heldTxIds(DriveID driveId) async =>
      (await heldTxs(driveId)).keys.toSet();

  /// Adds to [driveId]'s held transactions (id to key ID), keeping those
  /// already held.
  ///
  /// One under an ignored key ID is not added: a sync that read its holds
  /// before Ignore these would otherwise write them back as it ends.
  Future<void> addHeldTxs(DriveID driveId, Map<String, String> txs) =>
      transaction(() async {
        final ignored = await ignoredKeyIds(driveId);
        await batch((b) => b.insertAll(
              attachedDatabase.drivesHeldForKeys,
              [
                for (final tx in txs.entries)
                  if (!ignored.contains(tx.value))
                    DrivesHeldForKeysCompanion.insert(
                        driveId: driveId, txId: tx.key, keyId: tx.value),
              ],
              mode: InsertMode.insertOrIgnore,
            ));
      });

  /// Makes [txs] the transactions holding [driveId]: none lifts the hold.
  Future<void> setHeldTxs(DriveID driveId, Map<String, String> txs) =>
      transaction(() async {
        await (delete(attachedDatabase.drivesHeldForKeys)
              ..where((d) => d.driveId.equals(driveId)))
            .go();
        await addHeldTxs(driveId, txs);
      });

  /// The drive-key records of [driveId] the password last entered for it
  /// didn't open, id to key ID, leaving out ignored key IDs.
  Future<Map<String, String>> unopenedKeyRecords(DriveID driveId) async {
    final ignored = await ignoredKeyIds(driveId);
    return {
      for (final row in await (select(attachedDatabase.driveKeyRecordsUnopened)
            ..where((d) => d.driveId.equals(driveId)))
          .get())
        if (!ignored.contains(row.keyId)) row.txId: row.keyId,
    };
  }

  /// Makes [records] (id to key ID) the records of [driveId] that the
  /// password just entered didn't open.
  Future<void> setUnopenedKeyRecords(
          DriveID driveId, Map<String, String> records) =>
      transaction(() async {
        await (delete(attachedDatabase.driveKeyRecordsUnopened)
              ..where((d) => d.driveId.equals(driveId)))
            .go();
        await batch((b) => b.insertAll(
              attachedDatabase.driveKeyRecordsUnopened,
              [
                for (final r in records.entries)
                  DriveKeyRecordsUnopenedCompanion.insert(
                      driveId: driveId, txId: r.key, keyId: r.value),
              ],
              mode: InsertMode.insertOrIgnore,
            ));
      });

  /// Every key id [driveId] is known to use on this device: named by its
  /// stored entries, files and folders (as their own key or their
  /// contents'), by items held for a key, by the keys this device holds,
  /// and by a password change in progress here. A drive key record whose
  /// key is none of these may be an orphan ([DriveKeyRecordReader]).
  Future<Set<String>> keyIdsInUse(DriveID driveId) async {
    final rows = await customSelect(
      'SELECT driveKeyId AS id FROM drive_revisions WHERE driveId = ?1'
      ' UNION SELECT driveKeyId FROM folder_revisions WHERE driveId = ?1'
      ' UNION SELECT driveKeyId FROM file_revisions WHERE driveId = ?1'
      ' UNION SELECT dataDriveKeyId FROM file_revisions WHERE driveId = ?1'
      ' UNION SELECT keyId FROM drives_held_for_keys WHERE driveId = ?1',
      variables: [Variable.withString(driveId)],
      readsFrom: {
        driveRevisions,
        folderRevisions,
        fileRevisions,
        attachedDatabase.drivesHeldForKeys,
      },
    ).get();
    return {
      for (final r in rows)
        if (r.readNullable<String>('id') case final String id) id,
      ...?_ringsInMemory[driveId]?.keys.map((k) => k.id),
      ...await _storedKeyIds(driveId),
      if (await keyChangeKeyId(driveId) case final String id) id,
    };
  }

  /// The key IDs the person chose to ignore on [driveId] (Ignore these).
  Future<Set<String>> ignoredKeyIds(DriveID driveId) async => {
        for (final row in await (select(attachedDatabase.driveKeyIdsIgnored)
              ..where((d) => d.driveId.equals(driveId)))
            .get())
          row.keyId,
      };

  /// Stops ignoring [keyIds] on [driveId]: a drive entry names them, so they
  /// are a finished password change, not a stray one.
  ///
  /// Their records stored as unopened while ignored are dropped too: kept,
  /// they would count as known, and a write under the old key would pass.
  /// Dropped, they are a change made elsewhere, and the new password is
  /// asked for.
  Future<void> stopIgnoringKeyIds(DriveID driveId, Set<String> keyIds) =>
      transaction(() async {
        await (delete(attachedDatabase.driveKeyIdsIgnored)
              ..where((d) => d.driveId.equals(driveId) & d.keyId.isIn(keyIds)))
            .go();
        await (delete(attachedDatabase.driveKeyRecordsUnopened)
              ..where((d) => d.driveId.equals(driveId) & d.keyId.isIn(keyIds)))
            .go();
      });

  /// The key IDs [driveId]'s unopened records and held items name: what
  /// Ignore these would ignore.
  Future<Set<String>> unreadKeyIds(DriveID driveId) async => {
        for (final r in await (select(attachedDatabase.driveKeyRecordsUnopened)
              ..where((d) => d.driveId.equals(driveId)))
            .get())
          r.keyId,
        ...(await heldTxs(driveId)).values,
      };

  /// Ignore these: every key ID [driveId] has unopened records or held
  /// items for is ignored from now on, and those records and items are
  /// dropped, so they neither make the drive read-only nor hold its sync.
  ///
  /// With [only], just those of them: a key ID found since they were
  /// checked is left as it is.
  Future<void> ignoreUnreadKeys(DriveID driveId, {Set<String>? only}) =>
      transaction(() async {
        var keyIds = await unreadKeyIds(driveId);
        if (only != null) keyIds = keyIds.intersection(only);
        if (keyIds.isEmpty) return;
        await batch((b) => b.insertAll(
              attachedDatabase.driveKeyIdsIgnored,
              [
                for (final keyId in keyIds)
                  DriveKeyIdsIgnoredCompanion.insert(
                      driveId: driveId, keyId: keyId),
              ],
              mode: InsertMode.insertOrIgnore,
            ));
        await (delete(attachedDatabase.driveKeyRecordsUnopened)
              ..where((d) => d.driveId.equals(driveId) & d.keyId.isIn(keyIds)))
            .go();
        await (delete(attachedDatabase.drivesHeldForKeys)
              ..where((d) => d.driveId.equals(driveId) & d.keyId.isIn(keyIds)))
            .go();
      });

  /// The drives with records the password entered didn't open, their key
  /// IDs not ignored: read-only on this device until another password opens
  /// them or they are ignored.
  Stream<Set<String>> watchDriveIdsNeedingAnotherPassword() => customSelect(
        'SELECT DISTINCT u.driveId AS driveId '
        'FROM drive_key_records_unopened u '
        'WHERE NOT EXISTS (SELECT 1 FROM drive_key_ids_ignored i '
        'WHERE i.driveId = u.driveId AND i.keyId = u.keyId)',
        readsFrom: {
          attachedDatabase.driveKeyRecordsUnopened,
          attachedDatabase.driveKeyIdsIgnored,
        },
      )
          .watch()
          .map((rows) => {for (final r in rows) r.read<String>('driveId')});

  /// The folders [driveId]'s stored files and folders name as their parent
  /// that the drive doesn't have: what ghost folders stand in for.
  Future<List<String>> missingParentFolderIds(DriveID driveId) async {
    final rows = await customSelect(
      'SELECT DISTINCT parentFolderId AS id FROM ('
      ' SELECT parentFolderId FROM file_entries WHERE driveId = ?1'
      ' UNION ALL'
      ' SELECT parentFolderId FROM folder_entries'
      ' WHERE driveId = ?1 AND parentFolderId IS NOT NULL'
      ') WHERE parentFolderId NOT IN'
      ' (SELECT id FROM folder_entries WHERE driveId = ?1)',
      variables: [Variable.withString(driveId)],
      readsFrom: {attachedDatabase.fileEntries, attachedDatabase.folderEntries},
    ).get();
    return [for (final r in rows) r.read<String>('id')];
  }

  /// Keeps the rest of [ring] beside the drive's current key, which the
  /// caller stores as it stores any drive key ([writeDriveEntity],
  /// [putDriveKeyInMemory] or [keepDriveKeyForSession]), before or after
  /// this.
  ///
  /// The earlier keys go on disk, wrapped by [profileKey], only beside a row
  /// that stores this ring's current key. Never for a drive kept for this
  /// session only, a forgotten one, or without a profile. A row that stores
  /// another key, or one [profileKey] doesn't open, is left exactly as it
  /// is. The ring is always kept in memory.
  Future<void> putDriveKeyRing({
    required DriveID driveId,
    required DriveKeyRing ring,
    SecretKey? profileKey,
  }) async {
    final held = _ringsInMemory[driveId];
    // An older link for the same current key may list fewer keys than memory
    // holds: the fuller ring stays.
    if (held != null &&
        held.holdsAsCurrent(ring.current.bytes) &&
        held.holdsAll(ring)) {
      ring = held;
    }
    final known = {
      ...?held?.keys.map((k) => k.id),
      ...await _storedKeyIds(driveId),
    };
    _ringsInMemory[driveId] = ring;
    if (ring.hasVersions) await markKeyVersions(driveId);
    // A key this device didn't have may be the one a file's contents were
    // written with: rows recorded as unmatched are read again.
    if (ring.keys.any((k) => !known.contains(k.id))) {
      await _rewalkIfUnmatched(driveId);
    }
    if (profileKey == null) return;

    await transaction(() async {
      // Decided here, from the row and the keys beside it as this
      // transaction sees them.
      if (_sessionHeldDriveIds.contains(driveId) ||
          (await forgottenDriveIds()).contains(driveId)) {
        return;
      }
      final stored = await _storedKeys(driveId, profileKey);
      final current = stored.current;
      if (current == null ||
          !stored.readable ||
          !ring.holdsAsCurrent(current)) {
        return;
      }
      // A ring that knows less than what is stored for this same key is
      // behind: nothing stored is dropped for it.
      if (!stored.earlier.every((key) => ring.holds(key.bytes))) return;

      final earlier = await _wrapEarlierKeys(driveId, ring, profileKey);
      await (update(drives)..where((d) => d.id.equals(driveId)))
          .write(DrivesCompanion(currentKeyId: Value(_idOnRow(ring))));
      await _deleteStoredEarlierKeys(driveId);
      for (final key in earlier) {
        await into(attachedDatabase.driveKeys).insert(key);
      }
    });
  }

  /// The ids of [driveId]'s keys stored on this device, read without
  /// opening them.
  Future<Set<String>> _storedKeyIds(DriveID driveId) async {
    final row = await driveById(driveId: driveId).getSingleOrNull();
    final rows = await (select(attachedDatabase.driveKeys)
          ..where((k) => k.driveId.equals(driveId)))
        .get();
    return {
      if (row?.encryptedKey != null) row!.currentKeyId ?? originalDriveKeyId,
      for (final r in rows) r.keyId,
    };
  }

  /// When [driveId] has a file whose contents' key no key on its ring
  /// matched ([FileEntity.dataKeyUnmatched]), its sync position goes back to
  /// the start, so the next sync reads its history again with the ring it
  /// has now and records the key it finds. The device never stores the
  /// `dataKey` itself, so reading again is the only way to match it.
  ///
  /// Rare: only a drive with such a row, and only when a key joins its
  /// ring. A row still unmatched after that stays so until another key
  /// joins.
  /// How many times [_rewalkIfUnmatched] sent [driveId] back to the start in
  /// this session; null for none. A sync that began before one must not
  /// write its own position over it.
  int? rewalksOf(DriveID driveId) => _rewalks[driveId];

  /// [rewalksOf] every drive, as it is now.
  Map<DriveID, int> rewalksSnapshot() => Map.of(_rewalks);
  final _rewalks = <DriveID, int>{};

  /// Whether any of [driveId]'s file revisions is stored as
  /// [FileEntity.dataKeyUnmatched]: its contents key is not known yet, and
  /// only reading its history again, with a key that matches, records it.
  Future<bool> hasUnmatchedDataKeys(DriveID driveId) async {
    final unmatched = await (select(fileRevisions)
          ..where((r) =>
              r.driveId.equals(driveId) &
              r.dataDriveKeyId.equals(FileEntity.dataKeyUnmatched))
          ..limit(1))
        .get();
    return unmatched.isNotEmpty;
  }

  Future<void> _rewalkIfUnmatched(DriveID driveId) async {
    if (!await hasUnmatchedDataKeys(driveId)) return;
    await (update(drives)..where((d) => d.id.equals(driveId))).write(
      const DrivesCompanion(
        lastBlockHeight: Value(0),
        syncCursor: Value(null),
      ),
    );
    _rewalks[driveId] = (_rewalks[driveId] ?? 0) + 1;
  }

  /// Records the key ids a sync found ([matched], metadata transaction id to
  /// key id) on [driveId]'s file revisions stored as
  /// [FileEntity.dataKeyUnmatched]. Others are left as they are.
  Future<void> matchUnmatchedDataKeys(
      DriveID driveId, Map<String, String> matched) async {
    if (matched.isEmpty) return;
    final unmatched = await (selectOnly(fileRevisions)
          ..addColumns([fileRevisions.metadataTxId])
          ..where(fileRevisions.driveId.equals(driveId) &
              fileRevisions.dataDriveKeyId.equals(FileEntity.dataKeyUnmatched)))
        .map((r) => r.read(fileRevisions.metadataTxId)!)
        .get();
    final found = unmatched.where(matched.containsKey).toSet();
    if (found.isEmpty) return;
    await transaction(() async {
      for (final txId in found) {
        await (update(fileRevisions)
              ..where((r) =>
                  r.driveId.equals(driveId) &
                  r.metadataTxId.equals(txId) &
                  r.dataDriveKeyId.equals(FileEntity.dataKeyUnmatched)))
            .write(
                FileRevisionsCompanion(dataDriveKeyId: Value(matched[txId])));
      }
    });
  }

  /// A drive's row and the keys stored beside it as one transaction sees
  /// them, opened with [profileKey] as far as it opens them.
  Future<_StoredKeys> _storedKeys(DriveID driveId, SecretKey profileKey) async {
    final row = await driveById(driveId: driveId).getSingleOrNull();
    final rows = await (select(attachedDatabase.driveKeys)
          ..where((k) => k.driveId.equals(driveId))
          ..orderBy([(k) => OrderingTerm(expression: k.keyId)]))
        .get();
    final hasKey = row?.encryptedKey != null;
    final current = hasKey ? await _tryUnwrapStoredKey(row!, profileKey) : null;
    final earlier = <DriveKeyVersion>[];
    var readable = !hasKey || current != null;
    for (final key in rows) {
      try {
        earlier.add(DriveKeyVersion(
          key.keyId,
          await unwrapDriveKey(
            encryptedKey: key.encryptedKey,
            iv: key.keyEncryptionIv,
            wrapKey: profileKey,
            driveId: _earlierKeyBinding(driveId, key.keyId),
          ),
        ));
      } catch (_) {
        readable = false;
      }
    }
    return _StoredKeys(
      row: row,
      current: current,
      earlier: earlier,
      readable: readable,
      hasRing: row?.currentKeyId != null || rows.isNotEmpty,
    );
  }

  /// The id a row carries for [ring]'s current key: null for the original.
  static String? _idOnRow(DriveKeyRing ring) =>
      ring.current.id == originalDriveKeyId ? null : ring.current.id;

  Future<List<DriveKeysCompanion>> _wrapEarlierKeys(
    DriveID driveId,
    DriveKeyRing ring,
    SecretKey profileKey,
  ) async {
    final rows = <DriveKeysCompanion>[];
    for (final key in ring.earlier) {
      final box = await wrapDriveKey(
          key.bytes, profileKey, _earlierKeyBinding(driveId, key.id));
      rows.add(DriveKeysCompanion.insert(
        driveId: driveId,
        keyId: key.id,
        encryptedKey: box.concatenation(nonce: false),
        keyEncryptionIv: Uint8List.fromList(box.nonce),
      ));
    }
    return rows;
  }

  /// The key [row] stores, or null when [profileKey] doesn't open it.
  Future<List<int>?> _tryUnwrapStoredKey(
      Drive row, SecretKey profileKey) async {
    try {
      return await unwrapDriveKey(
        encryptedKey: row.encryptedKey!,
        iv: row.keyEncryptionIv!,
        wrapKey: profileKey,
        driveId: row.id,
      );
    } catch (_) {
      // Not this device key's, or not a wrapped key at all.
      return null;
    }
  }

  /// Every key this device holds for [driveId], or null when it holds none.
  ///
  /// The current key is the one [getDriveKey] gives (pass [profileKey]), or
  /// the one in memory for a drive opened without a profile.
  ///
  /// Throws [SecretBoxAuthenticationError] when a stored key doesn't open,
  /// and [DriveKeyRecordException] when the stored keys contradict each
  /// other: a ring is whole or it is not a ring.
  Future<DriveKeyRing?> getDriveKeyRing(
    DriveID driveId, {
    SecretKey? profileKey,
  }) async =>
      _keyRingOf(driveId, await _keysAtOneMoment(driveId), profileKey);

  /// [driveId]'s privacy and key ring, read at one moment with its row, or
  /// null when the drive isn't attached. A detach is one transaction, so it
  /// can't land between the two: a ring here is never a key left in memory
  /// after one, which has lost its ring and would write untagged.
  Future<({String privacy, DriveKeyRing? ring})?> attachedDriveKeyRing(
    DriveID driveId, {
    SecretKey? profileKey,
  }) async {
    final keys = await _keysAtOneMoment(driveId);
    final row = keys.row;
    if (row == null) return null;
    return (
      privacy: row.privacy,
      ring: await _keyRingOf(driveId, keys, profileKey),
    );
  }

  /// [driveId]'s row, the keys stored beside it and what memory holds for
  /// it, read in one transaction. [detachDrive] and [deleteDriveRow] delete
  /// the row in one and drop the ring after it commits, so a read finds the
  /// row with its ring, or no row.
  Future<_DriveKeysAtOneMoment> _keysAtOneMoment(DriveID driveId) async {
    await _vaultsReady;
    return transaction(() async => (
          row: await driveById(driveId: driveId).getSingleOrNull(),
          stored: await (select(attachedDatabase.driveKeys)
                ..where((k) => k.driveId.equals(driveId))
                ..orderBy([(k) => OrderingTerm(expression: k.keyId)]))
              .get(),
          inMemory: await _driveKeyVault.get(driveId),
          ringInMemory: _ringsInMemory[driveId],
        ));
  }

  Future<DriveKeyRing?> _keyRingOf(
    DriveID driveId,
    _DriveKeysAtOneMoment keys,
    SecretKey? profileKey,
  ) async {
    final (:row, :stored, :inMemory, :ringInMemory) = keys;
    if (row == null || row.encryptedKey == null || profileKey == null) {
      // As [getDriveKey]: a signed-in profile's private row with no key has
      // its key in memory only when kept for this session.
      if (row != null &&
          profileKey != null &&
          row.privacy == DrivePrivacyTag.private &&
          !_sessionHeldDriveIds.contains(driveId)) {
        return null;
      }
      if (inMemory == null) return null;
      final bytes = await inMemory.key.extractBytes();
      return ringInMemory != null && ringInMemory.holdsAsCurrent(bytes)
          ? ringInMemory
          : DriveKeyRing.original(bytes);
    }

    final currentBytes = await unwrapDriveKey(
      encryptedKey: row.encryptedKey!,
      iv: row.keyEncryptionIv!,
      wrapKey: profileKey,
      driveId: driveId,
    );
    return DriveKeyRing.stored(
      current:
          DriveKeyVersion(row.currentKeyId ?? originalDriveKeyId, currentBytes),
      earlier: [
        for (final key in stored)
          DriveKeyVersion(
            key.keyId,
            await unwrapDriveKey(
              encryptedKey: key.encryptedKey,
              iv: key.keyEncryptionIv,
              wrapKey: profileKey,
              driveId: _earlierKeyBinding(driveId, key.keyId),
            ),
          ),
      ],
    );
  }

  /// Deletes [driveId]'s earlier keys from disk, with its stored key.
  Future<void> _deleteStoredEarlierKeys(DriveID driveId) =>
      (delete(attachedDatabase.driveKeys)
            ..where((k) => k.driveId.equals(driveId)))
          .go();

  /// Encrypts onto their rows the drive keys that only memory holds.
  ///
  /// A private drive opened without a profile stores its key in the memory
  /// vault alone, because there is no profile key to encrypt it with. Once the
  /// user signs in there is, and the sync reads a signed-in user's keys from
  /// the row and nowhere else ([getDriveKey] deliberately never falls back to
  /// the vault: a private row with no key is how the sync knows it has nothing
  /// to open an artifact with). So this runs before the profile is announced
  /// as logged in, and the drive the visitor just opened keeps working.
  ///
  /// Returns the ids of the drives whose rows were written.
  Future<List<DriveID>> persistInMemoryDriveKeys(SecretKey profileKey) async {
    final written = <DriveID>[];

    try {
      await _vaultsReady;

      final forgotten = await forgottenDriveIds();
      final drives = (await allDrives().get()).where(
        (drive) =>
            drive.isPrivate &&
            drive.encryptedKey == null &&
            !_sessionHeldDriveIds.contains(drive.id) &&
            !forgotten.contains(drive.id),
      );

      for (final drive in drives) {
        final driveKey = await _driveKeyVault.get(drive.id);

        if (driveKey == null) {
          continue;
        }

        final stored = await transaction(() async {
          // As the row is now: forgotten, detached or given a key by
          // another writer since the list above was read, nothing is
          // stored.
          if ((await forgottenDriveIds()).contains(drive.id)) return false;
          final row = await driveById(driveId: drive.id).getSingleOrNull();
          if (row == null || row.encryptedKey != null) return false;

          final write = await _decideKeyWrite(
              DrivesCompanion(id: Value(drive.id)), profileKey, driveKey);
          if (!_storesKey(write.drive)) return false;
          final rows = await (update(this.drives)
                ..where((d) => d.id.equals(drive.id) & d.encryptedKey.isNull()))
              .write(write.drive);
          if (rows == 0) return false;
          await _applyRingWrite(drive.id, write);
          return true;
        });
        if (!stored) continue;

        written.add(drive.id);
      }
    } catch (e) {
      throw _handleError('Error persisting in-memory drive keys', e);
    }

    return written;
  }

  Future<Uint8List?> getPreviewDataFromMemory(TxID dataTxId) async =>
      _previewCache.get(dataTxId);

  /// Which signed-in session the memory belongs to. [clearSessionMemory]
  /// moves it on.
  int _previewSession = 0;

  /// The session a preview fetch starts in, to hand back to
  /// [putPreviewDataInMemory] when its bytes arrive.
  int get previewSession => _previewSession;

  /// Keeps [bytes] for [dataTxId], unless the session they were fetched in
  /// has since ended: a download that finishes after logout must not put the
  /// previous session's bytes back into memory that logout just cleared.
  Future<void> putPreviewDataInMemory({
    required TxID dataTxId,
    required Uint8List bytes,
    required int session,
  }) async {
    if (session != _previewSession) {
      return;
    }

    _previewCache.put(dataTxId, bytes);
  }

  /// Forgets everything this DAO holds in memory for the signed-in session:
  /// drive keys, and the bytes of recently previewed files.
  ///
  /// Logout deletes every table, and used to leave both of these behind until
  /// the tab closed - including the keys to shared private drives opened from
  /// a `driveKey` link, which are kept here rather than in the database.
  Future<void> clearSessionMemory() async {
    _previewSession++;
    _previewCache.clear();

    _sessionHeldDriveIds.clear();
    _ringsInMemory.clear();
    _keyChangesInMemory.clear();
    _keyChangesMoving.clear();
    try {
      await _vaultsReady;
      await _driveKeyVault.clear();
    } catch (e) {
      throw _handleError('Error clearing drive keys from memory', e);
    }
  }

  /// Private drives whose key is kept for this session only, in the memory
  /// vault: "Remember on this device" was off when they were unlocked, or
  /// "Forget on this device" was used. Their row holds no key, and no write
  /// may store one ([_keyWrite]); [getDriveKey] reads
  /// their key from memory. The `forgotten_drives` table carries the choice
  /// to the next session, which starts with them locked.
  final Set<DriveID> _sessionHeldDriveIds = {};

  bool isSessionHeld(DriveID driveId) => _sessionHeldDriveIds.contains(driveId);

  /// The drives this device must not keep a key for. See [forgetDriveKey].
  Future<Set<DriveID>> forgottenDriveIds() async =>
      (await select(attachedDatabase.forgottenDrives).get())
          .map((row) => row.driveId)
          .toSet();

  /// Keeps [driveKey] for this session only: in memory, its row (if any)
  /// emptied of any stored key, and the drive marked so the next session
  /// starts with it locked.
  ///
  /// A change in progress saved on disk that [profileKey] reads moves to
  /// memory with the key; one it can't read is left, as [keyChanges] leaves
  /// it.
  Future<void> keepDriveKeyForSession({
    required DriveID driveId,
    required DriveKey driveKey,
    SecretKey? profileKey,
  }) {
    // Marked before anything is awaited: a key write already under way
    // looks at this last, just before it writes, and then stores nothing.
    _sessionHeldDriveIds.add(driveId);
    // The session it was called in: an account switched while it waits
    // gets none of it.
    final session = DriveKeyArgon2id.generation;
    return _whereKeyChangesStay(() => _keepDriveKeyForSession(
        driveId: driveId,
        driveKey: driveKey,
        profileKey: profileKey,
        session: session));
  }

  /// Runs in [keepDriveKeyForSession] once it holds the key changes where
  /// they are, before it moves any. For tests only.
  @visibleForTesting
  Future<void> Function()? keepForSessionStartedForTesting;

  Future<void> _keepDriveKeyForSession({
    required DriveID driveId,
    required DriveKey driveKey,
    required int session,
    SecretKey? profileKey,
  }) async {
    await keepForSessionStartedForTesting?.call();
    // Signed out or switched while it waited: not the account it was for.
    if (session != DriveKeyArgon2id.generation) return;
    await putDriveKeyInMemory(driveID: driveId, driveKey: driveKey);
    try {
      await transaction(() => _keepForSession(driveId, profileKey: profileKey));
    } catch (_) {
      _keyChangesMoving.remove(driveId);
      rethrow;
    }
    // Once committed: if the row stays, the change stays where it was. An
    // account switched or signed out meanwhile gets none of it.
    _publishMoved(driveId, session);
  }

  /// Changes read by [_keepForSession] and not yet in memory: a step that
  /// lands between the commit and [_publishMoved] is kept on this copy.
  final Map<DriveID, DriveKeyChangeInProgress> _keyChangesMoving = {};

  void _publishMoved(DriveID driveId, int session) {
    final moved = _keyChangesMoving.remove(driveId);
    if (moved != null && session == DriveKeyArgon2id.generation) {
      _keyChangesInMemory[driveId] = moved;
    }
  }

  /// [keepDriveKeyForSession]'s writes, in the caller's transaction. Returns
  /// the change in progress whose row it deleted, for the caller to keep in
  /// memory once that transaction commits.
  Future<DriveKeyChangeInProgress?> _keepForSession(
    DriveID driveId, {
    SecretKey? profileKey,
  }) async {
    {
      await _deleteStoredEarlierKeys(driveId);
      DriveKeyChangeInProgress? moved;
      if (profileKey != null) {
        moved = await keyChange(driveId, profileKey: profileKey);
        if (moved != null) {
          // Staged before the row goes: a step landing in between finds it.
          _keyChangesMoving[driveId] = moved;
          await _deleteStoredKeyChange(driveId);
        }
      }
      await into(attachedDatabase.forgottenDrives).insert(
        ForgottenDrivesCompanion.insert(driveId: driveId),
        mode: InsertMode.insertOrIgnore,
      );
      await (update(drives)..where((d) => d.id.equals(driveId))).write(
        const DrivesCompanion(
          encryptedKey: Value(null),
          keyEncryptionIv: Value(null),
          currentKeyId: Value(null),
        ),
      );
      return moved;
    }
  }

  /// Lets [driveId]'s key be stored on this device again: the next write
  /// that carries it stores it, wrapped by the device key.
  Future<void> allowRememberingDriveKey(DriveID driveId) async {
    _sessionHeldDriveIds.remove(driveId);
    await (delete(attachedDatabase.forgottenDrives)
          ..where((f) => f.driveId.equals(driveId)))
        .go();
  }

  /// "Forget on this device": the stored key of [driveId] is deleted. The
  /// drive stays open for this session, from memory, and the next session
  /// starts with it locked. Returns false when nothing was stored.
  Future<bool> forgetDriveKey(DriveID driveId, SecretKey profileKey) {
    // The session it was called in: an account switched while it waits
    // gets none of it.
    final session = DriveKeyArgon2id.generation;
    return _whereKeyChangesStay(
        () => _forgetDriveKey(driveId, profileKey, session));
  }

  Future<bool> _forgetDriveKey(
      DriveID driveId, SecretKey profileKey, int session) async {
    // Signed out or switched while it waited: not the account it was for.
    if (session != DriveKeyArgon2id.generation) return false;
    // One transaction: the key and the ring that move to memory are the
    // ones whose stored copy is deleted.
    final forgot = await transaction(() async {
      final stored = await _storedKeys(driveId, profileKey);
      final row = stored.row;
      final current = stored.current;
      if (row == null || current == null) return false;

      // The whole ring moves to memory before its stored copy goes. A
      // ring that can't be read is forgotten all the same, and the
      // current key is still kept for the session.
      try {
        if (!stored.readable) {
          throw const DriveKeyRecordException('an earlier key is unreadable');
        }
        _ringsInMemory[driveId] = DriveKeyRing.stored(
          current:
              DriveKeyVersion(row.currentKeyId ?? originalDriveKeyId, current),
          earlier: stored.earlier,
        );
      } catch (e) {
        logger.w('Could not read a drive\'s earlier keys; forgetting them: $e');
        // The current key alone, under its own id: writes with it name it,
        // never the original, and an edit that needs an earlier key is
        // refused.
        _ringsInMemory[driveId] = DriveKeyRing.stored(
          current:
              DriveKeyVersion(row.currentKeyId ?? originalDriveKeyId, current),
          earlier: const [],
        );
      }
      // As [keepDriveKeyForSession]; a change in progress moves to
      // memory with the keys, once this transaction commits.
      _sessionHeldDriveIds.add(driveId);
      await putDriveKeyInMemory(
        driveID: driveId,
        driveKey: DriveKey(SecretKey(current), row.driveKeyGenerated ?? true),
      );
      await _keepForSession(driveId, profileKey: profileKey);
      return true;
    }).catchError((Object e) {
      _keyChangesMoving.remove(driveId);
      throw e;
    });
    // As in [keepDriveKeyForSession]: not into another account's session.
    _publishMoved(driveId, session);
    return forgot;
  }

  /// [forgetDriveKey] without the device key, for a tab that is not signed
  /// in: the stored key is deleted unread and the drive marked.
  Future<void> forgetStoredDriveKeyUnread(DriveID driveId) async {
    await transaction(() async {
      await into(attachedDatabase.forgottenDrives).insert(
        ForgottenDrivesCompanion.insert(driveId: driveId),
        mode: InsertMode.insertOrIgnore,
      );
      await (update(drives)..where((d) => d.id.equals(driveId))).write(
        const DrivesCompanion(
          encryptedKey: Value(null),
          keyEncryptionIv: Value(null),
          currentKeyId: Value(null),
        ),
      );
      await _deleteStoredEarlierKeys(driveId);
      await _deleteStoredKeyChange(driveId);
    });
    // Once committed, as in [detachDrive].
    _keyChangesInMemory.remove(driveId);
    _keyChangesMoving.remove(driveId);
  }

  /// "Forget all on this device": [forgetDriveKey] for every drive of
  /// [ownerAddress] whose key is stored here. Returns how many.
  ///
  /// The signed-in wallet's own drives only, as the per-drive button: a
  /// drive someone else shared would not come back as a locked drive, only
  /// through its link again.
  Future<int> forgetAllDriveKeys(
    SecretKey profileKey, {
    required String ownerAddress,
  }) async {
    final stored = await (select(drives)
          ..where((d) =>
              d.encryptedKey.isNotNull() & d.ownerAddress.equals(ownerAddress)))
        .get();
    var forgotten = 0;
    for (final drive in stored) {
      try {
        if (await forgetDriveKey(drive.id, profileKey)) forgotten++;
      } catch (e) {
        // A key the device key doesn't open is useless: drop it anyway.
        logger.w('Could not read a stored drive key; deleting it: $e');
        await forgetStoredDriveKeyUnread(drive.id);
        forgotten++;
      }
    }
    return forgotten;
  }

  /// At the start of a session: the drives a previous session kept for
  /// itself only have a row and no key. They are detached, rows and
  /// contents, so they show as locked until unlocked again. A drive whose key
  /// this session already holds (opened before signing in) is left alone.
  ///
  /// So is any other private drive with a row and no key, such as a shared
  /// drive whose key an older version dropped: nothing can read it, and a
  /// sync would only skip it. The signed-in wallet's own come back as locked;
  /// a shared one, through its link.
  ///
  /// Returns the ids detached.
  Future<List<DriveID>> detachForgottenDrives() async {
    final detached = <DriveID>[];
    final forgotten = await forgottenDriveIds();
    final keyless = (await (select(drives)
              ..where((d) =>
                  d.privacy.equals(DrivePrivacyTag.private) &
                  d.encryptedKey.isNull()))
            .get())
        .map((d) => d.id);
    for (final driveId in {...forgotten, ...keyless}) {
      final row = await driveById(driveId: driveId).getSingleOrNull();
      if (row == null || row.encryptedKey != null) continue;
      if (await getDriveKeyFromMemory(driveId) != null) {
        // Opened before signing in. Kept for the session only if this device
        // was told to forget it; otherwise its key is stored on sign-in
        // ([persistInMemoryDriveKeys]).
        if (forgotten.contains(driveId)) _sessionHeldDriveIds.add(driveId);
        continue;
      }
      await detachDrive(driveId);
      detached.add(driveId);
    }
    return detached;
  }

  /// Drops the drive keys stored on this device under a device key nothing
  /// can make any more (a profile from before 3.0 that a browser wallet now
  /// signs in to without its password).
  ///
  /// Every such drive goes, rows and contents:
  /// - [ownerAddress]'s own drives show as locked, and their password opens
  ///   them again.
  /// - A drive someone else owns, opened here by its share link, is opened
  ///   again by that link, and synced from the start.
  ///
  /// A row kept without its key would be read by every sync as a drive it
  /// can't decrypt, and its watermark would move on past items a later
  /// attach by link would then never read.
  ///
  /// Returns how many of each.
  Future<({int own, int shared})> discardStoredDriveKeys({
    required String ownerAddress,
  }) async {
    final stored =
        await (select(drives)..where((d) => d.encryptedKey.isNotNull())).get();
    var own = 0;
    var shared = 0;
    // Each detach deletes its own drive's earlier keys with its row.
    for (final drive in stored) {
      await detachDrive(drive.id);
      if (drive.ownerAddress == ownerAddress) {
        own++;
      } else {
        shared++;
      }
    }
    // And any left beside no row at all: nothing can open them any more.
    await customStatement(
        'DELETE FROM drive_keys WHERE driveId NOT IN (SELECT id FROM drives)');
    return (own: own, shared: shared);
  }

  /// How many of [ownerAddress]'s drive keys this device remembers, for
  /// "Forget all on this device".
  Stream<int> watchRememberedDriveKeyCount({required String ownerAddress}) {
    final count = drives.id.count();
    return (selectOnly(drives)
          ..addColumns([count])
          ..where(drives.encryptedKey.isNotNull() &
              drives.ownerAddress.equals(ownerAddress)))
        .map((row) => row.read(count) ?? 0)
        .watchSingle()
        .distinct();
  }

  Future<List<DriveID>> rememberedDriveIds(
          {required String ownerAddress}) async =>
      (await (select(drives)
                ..where((d) =>
                    d.encryptedKey.isNotNull() &
                    d.ownerAddress.equals(ownerAddress)))
              .get())
          .map((d) => d.id)
          .toList();

  /// Whether [driveId]'s key is stored on this device, as the details panel
  /// shows it.
  Stream<bool> watchDriveKeyRemembered(DriveID driveId) =>
      driveById(driveId: driveId)
          .watchSingleOrNull()
          .map((drive) => drive?.encryptedKey != null)
          .distinct();

  /// Bulk-loads ALL latest file revisions for a drive into a map keyed by fileId.
  Future<Map<String, FileRevision>> getAllLatestFileRevisionsMap(
      String driveId) async {
    final revisions =
        await allLatestFileRevisionsByDriveId(driveId: driveId).get();
    return {for (final rev in revisions) rev.fileId: rev};
  }

  /// Bulk-loads ALL oldest file revisions for a drive into a map keyed by fileId.
  Future<Map<String, FileRevision>> getAllOldestFileRevisionsMap(
      String driveId) async {
    final revisions =
        await allOldestFileRevisionsByDriveId(driveId: driveId).get();
    return {for (final rev in revisions) rev.fileId: rev};
  }

  /// Bulk-loads ALL latest folder revisions for a drive into a map keyed by folderId.
  Future<Map<String, FolderRevision>> getAllLatestFolderRevisionsMap(
      String driveId) async {
    final revisions =
        await allLatestFolderRevisionsByDriveId(driveId: driveId).get();
    return {for (final rev in revisions) rev.folderId: rev};
  }

  /// Bulk-loads ALL oldest folder revisions for a drive into a map keyed by folderId.
  Future<Map<String, FolderRevision>> getAllOldestFolderRevisionsMap(
      String driveId) async {
    final revisions =
        await allOldestFolderRevisionsByDriveId(driveId: driveId).get();
    return {for (final rev in revisions) rev.folderId: rev};
  }

  Future<void> insertNewDriveRevisions(
    List<DriveRevisionsCompanion> revisions,
  ) async {
    try {
      await db.batch((b) async {
        b.insertAllOnConflictUpdate(db.driveRevisions, revisions);
      });
    } catch (e) {
      throw _handleError('Error inserting new drive revisions', e);
    }
  }

  Future<void> insertNewFileRevisions(
    List<FileRevisionsCompanion> revisions,
  ) async {
    try {
      await db.batch((b) async {
        b.insertAllOnConflictUpdate(db.fileRevisions, revisions);
      });
    } catch (e) {
      throw _handleError('Error inserting new file revisions', e);
    }
  }

  Future<void> insertNewFolderRevisions(
    List<FolderRevisionsCompanion> revisions,
  ) async {
    try {
      await db.batch((b) async {
        b.insertAllOnConflictUpdate(db.folderRevisions, revisions);
      });
    } catch (e) {
      throw _handleError('Error inserting new folder revisions', e);
    }
  }

  Future<void> insertNewNetworkTransactions(
    List<NetworkTransactionsCompanion> transactions,
  ) async {
    try {
      await db.batch((b) async {
        b.insertAllOnConflictUpdate(db.networkTransactions, transactions);
      });
    } catch (e) {
      throw _handleError('Error inserting new network transactions', e);
    }
  }

  Future<void> updateFolderEntries(
    List<FolderEntriesCompanion> entries,
  ) async {
    try {
      await db.batch((b) async {
        b.insertAllOnConflictUpdate(db.folderEntries, entries);
      });
    } catch (e) {
      throw _handleError('Error updating folder entries', e);
    }
  }

  Future<void> updateFileEntries(
    List<FileEntriesCompanion> entries,
  ) async {
    try {
      await db.batch((b) async {
        b.insertAllOnConflictUpdate(db.fileEntries, entries);
      });
    } catch (e) {
      throw _handleError('Error updating file entries', e);
    }
  }

  Future<void> updateDrive(
    DrivesCompanion drive,
  ) async {
    try {
      await (db.update(drives)..whereSamePrimaryKey(drive)).write(drive);
    } catch (e) {
      throw _handleError('Error updating drive', e);
    }
  }

  Future<void> runTransaction(
    Future<void> Function() transaction,
  ) async {
    await db.transaction(transaction);
  }

  DriveDAOException _handleError(String description, Object error) {
    logger.i(description);
    return DriveDAOException(message: description, error: error);
  }

  /// Creates a drive with its accompanying root folder.
  ///
  /// A private drive's key is `argon2id-v1` (ArFS 0.16) with [argon2id], and
  /// the HKDF key every ArDrive app made before it otherwise. If Argon2id
  /// can't run this throws [DrivePasswordHashException]: it never falls back
  /// to the older key.
  Future<CreateDriveResult> createDrive({
    required String name,
    required String ownerAddress,
    required String privacy,
    required Wallet wallet,
    required String password,
    required String? signatureType,
    required SecretKey profileKey,
    bool argon2id = false,
  }) async {
    // TODO: A DAO object should not be responsible for generating UUIDs.
    final driveId = _uuid.v4();
    final rootFolderId = _uuid.v4();

    var insertDriveOp = DrivesCompanion.insert(
      id: driveId,
      name: name,
      ownerAddress: ownerAddress,
      rootFolderId: rootFolderId,
      privacy: privacy,
      signatureType: Value.absentIfNull(signatureType),
    );

    // TODO: A DAO object should not be responsible for deriving keys.
    DriveKey? driveKey;
    switch (privacy) {
      case DrivePrivacyTag.private:
        if (argon2id) {
          // The hash first: it can fail without the wallet having been asked.
          final stretched = await _argon2id.stretch(password, ownerAddress);
          final signature = await _crypto.walletSignatureForDrive(
              wallet, driveId, DriveSignatureType.v2);
          driveKey = await _argon2id.driveKey(
            stretched: stretched,
            walletSignature: signature,
            driveId: driveId,
          );
          insertDriveOp = insertDriveOp.copyWith(
            customGQLTags: Value(jsonEncode(driveKeyArgon2idTags)),
          );
        } else {
          driveKey = await _crypto.deriveDriveKey(
              wallet, driveId, password, DriveSignatureType.v2, null);
        }
        break;
      case DrivePrivacyTag.public:
        // Nothing to do
        break;
    }

    final key = driveKey;
    await transaction(() async {
      // A transaction holds the database from its first statement, not
      // from its start: this one claims it before the key is wrapped.
      await customSelect('SELECT 1').get();
      // A new drive: nothing is stored beside its row yet. Wrapped here,
      // with the database held, so a sign-in password change rewraps either
      // before it or after it, never between.
      final row = key == null
          ? insertDriveOp
          : await _withLoneKey(insertDriveOp, profileKey, key);
      await createDriveAfterWrapForTesting?.call();
      await into(drives).insert(row);
      await into(folderEntries).insert(
        FolderEntriesCompanion.insert(
          id: rootFolderId,
          driveId: driveId,
          name: name,
          isHidden: const Value(false),
          // TODO: path is not used in the app, so it's not necessary to set it
          path: '',
        ),
      );
    });

    return CreateDriveResult(
      driveId,
      rootFolderId,
      driveKey?.key,
    );
  }

  Future<bool> doesEntityWithNameExist({
    required String name,
    required DriveID driveId,
    required FolderID parentFolderId,
  }) async {
    final foldersWithName = await foldersInFolderWithName(
      driveId: driveId,
      parentFolderId: parentFolderId,
      name: name,
    ).get();

    final filesWithName = await filesInFolderWithName(
      driveId: driveId,
      parentFolderId: parentFolderId,
      name: name,
    ).get();

    return foldersWithName.isNotEmpty || filesWithName.isNotEmpty;
  }

  /// A stand-in row for a drive's root folder.
  ///
  /// A drive row whose `rootFolderId` has no matching folder row cannot be
  /// opened at all: [watchFolderContents] drops the missing folder with a
  /// `.where` and its combined stream then never emits, stranding the explorer
  /// on a spinner that nothing retries. That happens whenever the root
  /// folder's own metadata transaction fails to resolve during sync while the
  /// drive entity itself resolves fine - and `rootFolderId` is known from the
  /// drive entity either way, so the row can always be written.
  ///
  /// Two deliberate choices:
  ///
  /// * **Insert with [InsertMode.insertOrIgnore].** This must never overwrite a
  ///   real root folder that already synced, and it is re-run on every sync, so
  ///   it also heals drives already in this state rather than only preventing
  ///   new ones.
  /// * **Not marked `isGhost`.** `FolderRevisionCompanionExtensions
  ///   .toEntryCompanion` omits `isGhost`, so the upsert that lands the real
  ///   metadata leaves absent columns untouched and the flag would stick
  ///   forever. `parentFolderId` is left null for the same care: [createGhosts]
  ///   points a ghost at `drive.rootFolderId`, which for the root itself would
  ///   be a self-reference - which is why that method excludes root folders and
  ///   why this is a placeholder rather than a ghost.
  FolderEntriesCompanion _rootFolderPlaceholder({
    required DriveID driveId,
    required FolderID rootFolderId,
    required String name,
  }) =>
      FolderEntriesCompanion.insert(
        id: rootFolderId,
        driveId: driveId,
        name: name,
        isHidden: const Value(false),
        // TODO: path is not used in the app, so it's not necessary to set it
        path: '',
      );

  /// Adds or updates the user's drives with the provided drive entities.
  ///
  /// Each entity is a drive's newest revision, so its time is when the drive
  /// last changed, not when it was made. [creationTimes], keyed by drive id,
  /// says when it was made. A drive missing from it keeps the creation date
  /// it already has, and a new one takes its newest revision's time.
  Future<void> updateUserDrives(
    Map<DriveEntity, DriveKey?> driveEntities,
    SecretKey? profileKey, {
    Map<String, DateTime> creationTimes = const {},
  }) async {
    // Every row in one transaction, which decides for each drive what key
    // and what ring it stores from the row as it is then.
    final prepared = <(DriveEntity, DrivesCompanion, DriveKey?, DateTime?)>[];
    for (final entry in driveEntities.entries) {
      final entity = entry.key;
      final createdAt = creationTimes[entity.id];

      final driveCompanion = DrivesCompanion.insert(
        id: entity.id!,
        name: entity.name!,
        ownerAddress: entity.ownerAddress,
        rootFolderId: entity.rootFolderId!,
        privacy: entity.privacy!,
        dateCreated: Value(createdAt ?? entity.createdAt),
        lastUpdated: Value(entity.createdAt),
        isHidden: Value(entity.isHidden ?? false),
        signatureType: Value.absentIfNull(entity.signatureType?.value),
        customGQLTags: _customGqlTagsOf(entity),
      );
      prepared.add((entity, driveCompanion, entry.value, createdAt));
    }

    await db.transaction(() async {
      for (final (entity, plain, driveKey, createdAt) in prepared) {
        var driveCompanion = plain;
        if (entity.privacy == DrivePrivacyTag.private) {
          final write = await _decideKeyWrite(plain, profileKey!, driveKey!);
          driveCompanion = write.drive;
          // With the row: the keys kept beside it.
          await _applyRingWrite(entity.id!, write);
          if (_storesKey(driveCompanion)) {
            await (delete(attachedDatabase.forgottenDrives)
                  ..where((f) => f.driveId.equals(entity.id!)))
                .go();
          }
        }

        // `copyWith(dateCreated: null)` kept the value rather than
        // dropping it, so every pass wrote the newest revision's time over
        // the creation date. Absent leaves the stored one alone; a known
        // creation time replaces it, which also repairs a drive that pass
        // got wrong.
        final onConflict = createdAt == null
            ? driveCompanion.copyWith(dateCreated: const Value.absent())
            : driveCompanion;

        await into(drives).insert(
          driveCompanion,
          onConflict: DoUpdate((dynamic _) => onConflict),
        );

        await into(folderEntries).insert(
          _rootFolderPlaceholder(
            driveId: entity.id!,
            rootFolderId: entity.rootFolderId!,
            name: entity.name!,
          ),
          mode: InsertMode.insertOrIgnore,
        );
      }
    });
  }

  /// The drive's own tags, `Drive-Key-Derivation` among them, so the next
  /// revision this app writes (a rename, hiding it) carries them on. Absent
  /// when the entity has none, so a row's tags are never wiped.
  Value<String?> _customGqlTagsOf(DriveEntity entity) {
    final tags = entity.customGqlTags;
    return tags == null || tags.isEmpty
        ? const Value.absent()
        : Value(entity.customGqlTagsAsString);
  }

  Future<void> writeDriveEntity({
    required String name,
    required DriveEntity entity,
    DriveKey? driveKey,
    SecretKey? profileKey,
  }) async {
    var companion = DrivesCompanion.insert(
      id: entity.id!,
      name: name,
      ownerAddress: entity.ownerAddress,
      rootFolderId: entity.rootFolderId!,
      privacy: entity.privacy!,
      dateCreated: Value(entity.createdAt),
      lastUpdated: Value(entity.createdAt),
      signatureType: Value.absentIfNull(entity.signatureType?.value),
      customGQLTags: _customGqlTagsOf(entity),
    );

    _KeyWrite? keyWrite;
    if (entity.privacy == DrivePrivacyTag.private) {
      if (profileKey == null) {
        await putDriveKeyInMemory(
          driveID: entity.id!,
          driveKey: driveKey!,
        );
      }
    }

    // One transaction so the drive and its root folder land together. Written
    // separately, a stream observer could catch the gap between them and see
    // exactly the drive-without-a-root-folder state this placeholder exists to
    // rule out. `updateUserDrives` gets this for free from `db.batch`.
    await db.transaction(() async {
      // Absent, not null: `copyWith(dateCreated: null)` keeps the value, and
      // [entity] is the drive's newest revision, so a re-attach wrote the
      // rename's date over the creation date.
      // Decided here, from the row as this transaction sees it.
      if (entity.privacy == DrivePrivacyTag.private && profileKey != null) {
        keyWrite = await _decideKeyWrite(companion, profileKey, driveKey!);
        companion = keyWrite!.drive;
      }
      await into(drives).insert(
        companion,
        onConflict: DoUpdate(
          (_) => companion.copyWith(dateCreated: const Value.absent()),
        ),
      );
      // With the row: the keys kept beside it.
      if (keyWrite != null) await _applyRingWrite(entity.id!, keyWrite!);

      // A key stored on this device is remembered, whatever was chosen
      // before: attaching a forgotten drive by its key, say.
      if (_storesKey(companion)) {
        await (delete(attachedDatabase.forgottenDrives)
              ..where((f) => f.driveId.equals(entity.id!)))
            .go();
      }

      await into(folderEntries).insert(
        _rootFolderPlaceholder(
          driveId: entity.id!,
          rootFolderId: entity.rootFolderId!,
          name: name,
        ),
        mode: InsertMode.insertOrIgnore,
      );
    });
  }

  /// Seeds the drive a publication (`PublicationMode`) imports into: its row
  /// and its root folder placeholder, in one transaction as
  /// [writeDriveEntity] writes them.
  ///
  /// The importer refuses to import into a drive this client has no row for,
  /// and a publication has never synced. `lastUpdated` is the epoch so that
  /// the drive metadata in the snapshot, whatever its date, always wins.
  Future<void> writePublicationDrive({
    required DriveID driveId,
    required FolderID rootFolderId,
    required String ownerAddress,
    required String privacy,
    required String name,
  }) =>
      db.transaction(() async {
        await into(drives).insert(
          DrivesCompanion.insert(
            id: driveId,
            name: name,
            ownerAddress: ownerAddress,
            rootFolderId: rootFolderId,
            privacy: privacy,
            lastUpdated: Value(DateTime.fromMillisecondsSinceEpoch(0)),
          ),
          mode: InsertMode.insertOrReplace,
        );
        await into(folderEntries).insert(
          _rootFolderPlaceholder(
            driveId: driveId,
            rootFolderId: rootFolderId,
            name: name,
          ),
          mode: InsertMode.insertOrIgnore,
        );
      });

  /// Whether [companion] writes a key to the row, rather than none.
  static bool _storesKey(DrivesCompanion companion) =>
      companion.encryptedKey.present && companion.encryptedKey.value != null;

  /// Runs inside a key write's transaction, once it has decided and wrapped
  /// its keys and before it writes them, so a test can start a "Forget on
  /// this device" exactly there.
  @visibleForTesting
  Future<void> Function()? afterKeysWrappedForTesting;

  /// Runs in [createDrive] between wrapping the new drive's key and
  /// inserting its row.
  @visibleForTesting
  Future<void> Function()? createDriveAfterWrapForTesting;

  /// [drive] with [driveKey] alone, as a new drive stores it.
  Future<DrivesCompanion> _withLoneKey(
    DrivesCompanion drive,
    SecretKey profileKey,
    DriveKey driveKey,
  ) async {
    final box = await wrapDriveKey(
        await driveKey.key.extractBytes(), profileKey, drive.id.value);
    return drive.copyWith(
      encryptedKey: Value(box.concatenation(nonce: false)),
      driveKeyGenerated: Value(driveKey.generated),
      keyEncryptionIv: Value(Uint8List.fromList(box.nonce)),
      currentKeyId: const Value(null),
    );
  }

  /// What writing [driveKey] to [drive]'s row stores: the row's key columns
  /// and the keys beside the row. Called inside the transaction that writes
  /// the row, and decided from the row and the keys beside it as that
  /// transaction sees them, so no other writer can come between the
  /// decision and the write.
  ///
  /// - Kept for this session only ("Remember on this device" off, or
  ///   forgotten): memory, and nothing on disk.
  /// - An earlier key of the ring this device holds, in memory or stored:
  ///   nothing changes. A writer that is behind (a sync pass begun before a
  ///   password change, a gateway that hasn't caught up) never takes a
  ///   drive back to an earlier key.
  /// - A stored key or ring that [profileKey] can't open: nothing changes.
  /// - The session's ring, when [driveKey] is its current key and it drops
  ///   nothing that is stored: the whole ring.
  /// - The key the row already stores: its id and the keys beside it stay.
  /// - Any other key: that key alone, as the original, with nothing of an
  ///   old ring beside it.
  Future<_KeyWrite> _decideKeyWrite(
    DrivesCompanion drive,
    SecretKey profileKey,
    DriveKey driveKey,
  ) async {
    final driveId = drive.id.value;
    final keyBytes = await driveKey.key.extractBytes();
    final untouched = _KeyWrite(drive);
    final memoryOnly = _KeyWrite(
      drive.copyWith(
        encryptedKey: const Value(null),
        driveKeyGenerated: Value(driveKey.generated),
        keyEncryptionIv: const Value(null),
        currentKeyId: const Value(null),
      ),
      replacesEarlierKeys: true,
    );

    final memoryRing = _ringsInMemory[driveId];
    final behindMemory = memoryRing != null &&
        memoryRing.holds(keyBytes) &&
        !memoryRing.holdsAsCurrent(keyBytes);

    if (_sessionHeldDriveIds.contains(driveId)) {
      if (!behindMemory) {
        await putDriveKeyInMemory(driveID: driveId, driveKey: driveKey);
      }
      return memoryOnly;
    }
    if (behindMemory) return untouched;

    final stored = await _storedKeys(driveId, profileKey);
    final current = stored.current;
    if (stored.row?.encryptedKey != null) {
      if (current == null || !stored.readable) {
        // Unless it is a lone key nothing opens and a lone key is being
        // written: that one is replaced, as it always was. A ring is never
        // stored over a key the given device key can't open.
        final writesRing =
            memoryRing != null && memoryRing.holdsAsCurrent(keyBytes);
        if (current != null || stored.hasRing || writesRing) return untouched;
      } else if (stored.earlier.any((k) => _sameBytes(k.bytes, keyBytes))) {
        return untouched;
      }
    }
    final sameAsStored = current != null && _sameBytes(current, keyBytes);

    final withKey = await _withLoneKey(drive, profileKey, driveKey);
    final ring = memoryRing != null && memoryRing.holdsAsCurrent(keyBytes)
        ? memoryRing
        : null;

    final _KeyWrite write;
    if (ring != null &&
        // For the key already stored, a ring that knows less than what is
        // stored beside it is behind.
        !(sameAsStored && !stored.earlier.every((k) => ring.holds(k.bytes)))) {
      write = _KeyWrite(
        withKey.copyWith(currentKeyId: Value(_idOnRow(ring))),
        replacesEarlierKeys: true,
        earlierKeys: await _wrapEarlierKeys(driveId, ring, profileKey),
      );
    } else if (sameAsStored) {
      write = _KeyWrite(withKey.copyWith(currentKeyId: const Value.absent()));
    } else {
      write = _KeyWrite(withKey, replacesEarlierKeys: true);
    }

    await afterKeysWrappedForTesting?.call();
    // Last, with no await before the statements that follow: a "Forget on
    // this device" begun while the keys above were being wrapped wins.
    return _sessionHeldDriveIds.contains(driveId) ? memoryOnly : write;
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// Inside the transaction that writes the row [write] was made for.
  Future<void> _applyRingWrite(DriveID driveId, _KeyWrite write) async {
    if (!write.replacesEarlierKeys) return;
    await _deleteStoredEarlierKeys(driveId);
    for (final key in write.earlierKeys) {
      await into(attachedDatabase.driveKeys).insert(key);
    }
  }

  /// Returns the encryption key for the specified drive.
  ///
  /// `null` if the drive is public and unencrypted.
  Future<DriveKey?> getDriveKey(String driveId, SecretKey profileKey) async {
    final drive = await driveById(driveId: driveId).getSingle();

    if (drive.encryptedKey == null) {
      // A key kept for this session only is in memory. Any other private
      // row with no key has nothing to open it with.
      if (_sessionHeldDriveIds.contains(driveId)) {
        return getDriveKeyFromMemory(driveId);
      }
      return null;
    }

    final driveKeyData = await unwrapDriveKey(
      encryptedKey: drive.encryptedKey!,
      iv: drive.keyEncryptionIv!,
      wrapKey: profileKey,
      driveId: driveId,
    );

    return DriveKey(SecretKey(driveKeyData), drive.driveKeyGenerated!);
  }

  /// The key this device stored for [driveId], or null when it has no row
  /// for the drive or the row holds no key.
  ///
  /// [getDriveKey] throws for a drive with no row; drive discovery asks about
  /// drives that may not have one yet.
  Future<DriveKey?> getStoredDriveKey(
    String driveId,
    SecretKey profileKey,
  ) async {
    final drive = await driveById(driveId: driveId).getSingleOrNull();

    if (drive == null || drive.encryptedKey == null) {
      return null;
    }

    return getDriveKey(driveId, profileKey);
  }

  /// [fileId]'s newest stored revision made before [before]: what a revision
  /// a held transaction gave up late follows.
  Future<FileRevisionsCompanion?> fileRevisionBefore({
    required String driveId,
    required String fileId,
    required DateTime before,
  }) async {
    final row = await (select(fileRevisions)
          ..where((r) =>
              r.driveId.equals(driveId) &
              r.fileId.equals(fileId) &
              r.dateCreated.isSmallerThanValue(before))
          ..orderBy([(r) => OrderingTerm.desc(r.dateCreated)])
          ..limit(1))
        .getSingleOrNull();
    return row?.toCompanion(true);
  }

  /// [folderId]'s newest stored revision made before [before]. See
  /// [fileRevisionBefore].
  Future<FolderRevisionsCompanion?> folderRevisionBefore({
    required String driveId,
    required String folderId,
    required DateTime before,
  }) async {
    final row = await (select(folderRevisions)
          ..where((r) =>
              r.driveId.equals(driveId) &
              r.folderId.equals(folderId) &
              r.dateCreated.isSmallerThanValue(before))
          ..orderBy([(r) => OrderingTerm.desc(r.dateCreated)])
          ..limit(1))
        .getSingleOrNull();
    return row?.toCompanion(true);
  }

  /// The drive's newest stored revision made before [before]. See
  /// [fileRevisionBefore].
  Future<DriveRevisionsCompanion?> driveRevisionBefore({
    required String driveId,
    required DateTime before,
  }) async {
    final row = await (select(driveRevisions)
          ..where((r) =>
              r.driveId.equals(driveId) &
              r.dateCreated.isSmallerThanValue(before))
          ..orderBy([(r) => OrderingTerm.desc(r.dateCreated)])
          ..limit(1))
        .getSingleOrNull();
    return row?.toCompanion(true);
  }

  /// Which of [driveId]'s keys [fileId] is under, as sync recorded it: the
  /// key of its metadata and the key of its data (docs/ArweaveFS.md, "Drive
  /// key versions"). Of the file as it is now or, with [dataTxId], of its
  /// newest revision with that data. Null when this device has no such row.
  Future<FileKeyIds?> fileKeyIds({
    required String driveId,
    required String fileId,
    String? dataTxId,
  }) async {
    if (dataTxId == null) {
      final row = await (select(fileEntries)
            ..where((f) => f.driveId.equals(driveId) & f.id.equals(fileId)))
          .getSingleOrNull();
      return row == null
          ? null
          : (driveKeyId: row.driveKeyId, dataDriveKeyId: row.dataDriveKeyId);
    }
    final row = await (select(fileRevisions)
          ..where((r) =>
              r.driveId.equals(driveId) &
              r.fileId.equals(fileId) &
              r.dataTxId.equals(dataTxId))
          ..orderBy([(r) => OrderingTerm.desc(r.dateCreated)])
          ..limit(1))
        .getSingleOrNull();
    return row == null
        ? null
        : (driveKeyId: row.driveKeyId, dataDriveKeyId: row.dataDriveKeyId);
  }

  /// The key ids of the revision whose metadata is [metadataTxId], or null
  /// when this device has no such revision.
  Future<FileKeyIds?> revisionKeyIds({
    required String driveId,
    required String fileId,
    required String metadataTxId,
  }) async {
    final row = await (select(fileRevisions)
          ..where((r) =>
              r.driveId.equals(driveId) &
              r.fileId.equals(fileId) &
              r.metadataTxId.equals(metadataTxId))
          ..limit(1))
        .getSingleOrNull();
    return row == null
        ? null
        : (driveKeyId: row.driveKeyId, dataDriveKeyId: row.dataDriveKeyId);
  }

  /// Returns the encryption key for the specified file.
  ///
  /// `null` if the file is public and unencrypted.
  Future<SecretKey> getFileKey(
    String fileId,
    SecretKey driveKey,
  ) async {
    return _crypto.deriveFileKey(driveKey, fileId);
  }

  Future<void> writeToDrive(Insertable<Drive> drive) =>
      (update(drives)..whereSamePrimaryKey(drive)).write(drive);

  Stream<FolderWithContents> watchFolderContents(
    String driveId, {
    String? folderId,
    DriveOrder orderBy = DriveOrder.name,
    OrderingMode orderingMode = OrderingMode.asc,
  }) {
    if (folderId == null) {
      return driveById(driveId: driveId).watchSingleOrNull().switchMap((drive) {
        if (drive == null) {
          throw DriveNotFoundException(driveId);
        }

        return folderById(folderId: drive.rootFolderId)
            .watchSingleOrNull()
            .switchMap((folder) {
          if (folder == null) {
            throw FolderNotFoundInDriveException(driveId, drive.rootFolderId);
          }
          return watchFolderContents(
            driveId,
            folderId: folder.id,
            orderBy: orderBy,
            orderingMode: orderingMode,
          );
        });
      });
    }

    final folderStream = folderById(folderId: folderId).watchSingleOrNull();

    final subfolderQuery = foldersInFolder(
      driveId: driveId,
      parentFolderId: folderId,
      order: (folderEntries) {
        return enumToFolderOrderByClause(
          folderEntries,
          orderBy,
          orderingMode,
        );
      },
    );

    final filesQuery = filesInFolderWithLicenseAndRevisionTransactions(
      driveId: driveId,
      parentFolderId: folderId,
      order: (fileEntries, _, __, ___) {
        return enumToFileOrderByClause(
          fileEntries,
          orderBy,
          orderingMode,
        );
      },
    );

    return Rx.combineLatest3(
        folderStream.where((folder) => folder != null).map((folder) => folder!),
        subfolderQuery.watch(),
        filesQuery.watch(), (
      FolderEntry folder,
      List<FolderEntry> subfolders,
      List<FileWithLicenseAndLatestRevisionTransactions> files,
    ) {
      /// Implementing natural sort this way because to do it in SQLite
      /// it requires triggers, regex spliiting names and creating index fields
      /// and ordering by that index plus interfacing that with moor
      if (orderBy == DriveOrder.name) {
        subfolders
            .sort((a, b) => compareAlphabeticallyAndNatural(a.name, b.name));
        files.sort((a, b) => compareAlphabeticallyAndNatural(a.name, b.name));
        if (orderingMode == OrderingMode.desc) {
          subfolders = subfolders.reversed.toList();
          files = files.reversed.toList();
        }
      }

      return FolderWithContents(
        folder: folder,
        subfolders: subfolders,
        files: files,
      );
    });
  }

  Future<List<SearchResult>> search({
    required String query,
    required SearchQueryType type,
    int limit = 50,
    int offset = 0,
  }) async {
    // Run queries in parallel for better performance. The results are put
    // together in a fixed order afterwards: appended as each query finished,
    // their order changed from one search to the next.
    final drivesSearch =
        type == SearchQueryType.all || type == SearchQueryType.drives
            ? searchDrives(query: query, limit: limit, offset: offset).get()
            : Future.value(<Drive>[]);
    final foldersSearch =
        type == SearchQueryType.all || type == SearchQueryType.folders
            ? searchFolders(query: query, limit: limit, offset: offset).get()
            : Future.value(<FolderSearchResult>[]);
    final filesSearch =
        type == SearchQueryType.all || type == SearchQueryType.files
            ? searchFiles(query: query, limit: limit, offset: offset).get()
            : Future.value(<FileSearchResult>[]);

    final drives = await drivesSearch;
    final folders = await foldersSearch;
    final files = await filesSearch;

    return [
      ...drives.map((drive) => SearchResult<Drive>(
            result: drive,
            drive: drive,
          )),
      ...folders.map((folder) => SearchResult<FolderEntry>(
            result: FolderEntry(
              id: folder.id,
              driveId: folder.driveId,
              name: folder.name,
              parentFolderId: folder.parentFolderId,
              path: '',
              dateCreated: DateTime.now(),
              lastUpdated: DateTime.now(),
              isGhost: false,
              isHidden: folder.isHidden,
            ),
            parentFolder: _searchResultParent(
              driveId: folder.driveId,
              parentFolderId: folder.parentFolderId,
              parentFolderName: folder.parentFolderName,
              driveRootFolderId: folder.driveRootFolderId,
            ),
            drive: Drive(
              id: folder.driveId,
              name: folder.driveName,
              privacy: folder.drivePrivacy,
              rootFolderId: folder.driveRootFolderId,
              ownerAddress: '', // Not needed for search results
              lastUpdated: DateTime.now(),
              dateCreated: DateTime.now(),
              isHidden: folder.driveIsHidden,
            ),
          )),
      ...files.map((file) => SearchResult<FileEntry>(
            result: FileEntry(
              id: file.id,
              driveId: file.driveId,
              name: file.name,
              parentFolderId: file.parentFolderId,
              path: '',
              dateCreated: DateTime.now(),
              lastUpdated: DateTime.now(),
              isHidden: file.isHidden,
              size: file.size,
              lastModifiedDate: file.lastModifiedDate,
              dataTxId: file.dataTxId,
              dataContentType: file.dataContentType,
            ),
            parentFolder: _searchResultParent(
              driveId: file.driveId,
              parentFolderId: file.parentFolderId,
              parentFolderName: file.parentFolderName,
              driveRootFolderId: file.driveRootFolderId,
            ),
            drive: Drive(
              id: file.driveId,
              name: file.driveName,
              privacy: file.drivePrivacy,
              rootFolderId: file.driveRootFolderId,
              ownerAddress: '', // Not needed for search results
              isHidden: file.driveIsHidden,
              lastUpdated: DateTime.now(),
              dateCreated: DateTime.now(),
            ),
          )),
    ];
  }

  /// The folder a search result sits in, or null when that is the drive's
  /// root, which a result names by its drive instead.
  ///
  /// The root used to be told apart by comparing the folder id with the drive
  /// id, which never match, so an item at the top of a drive was listed as in
  /// a folder named after the drive (the root folder's own name). Null too
  /// when the parent folder is not on this device: the join finds no name, and
  /// it was read with `!`, which threw and failed the whole search.
  FolderEntry? _searchResultParent({
    required String driveId,
    required String? parentFolderId,
    required String? parentFolderName,
    required String driveRootFolderId,
  }) {
    if (parentFolderId == null ||
        parentFolderId == driveRootFolderId ||
        parentFolderName == null) {
      return null;
    }

    return FolderEntry(
      id: parentFolderId,
      name: parentFolderName,
      driveId: driveId,
      path: '', // Path is not used as noted in the code
      dateCreated: DateTime.now(),
      lastUpdated: DateTime.now(),
      isGhost: false,
      isHidden: false,
    );
  }

  /// Create a new folder entry.
  /// Returns the id of the created folder.
  Future<FolderID> createFolder({
    required DriveID driveId,
    FolderID? parentFolderId,
    FolderID? folderId,
    required String folderName,
    // The key it is written under: see [DriveWriteKey.keyId].
    String? driveKeyId,
  }) async {
    final id = folderId ?? _uuid.v4();
    final folderEntriesCompanion = FolderEntriesCompanion.insert(
      id: id,
      driveId: driveId,
      parentFolderId: Value(parentFolderId),
      name: folderName,
      isHidden: const Value(false),
      driveKeyId: Value(driveKeyId),
      // TODO: path is not used in the app, so it's not necessary to set it
      path: '',
    );
    await into(folderEntries).insert(folderEntriesCompanion);

    return id;
  }

  UpdateStatement<FolderEntries, FolderEntry> updateFolderById(
          String driveId, String folderId) =>
      update(folderEntries)
        ..where((f) => f.driveId.equals(driveId) & f.id.equals(folderId));

  Future<void> writeToFolder(Insertable<FolderEntry> folder) =>
      (update(folderEntries)..whereSamePrimaryKey(folder)).write(folder);

  /// The deployments in [ownerAddress]'s own public drives, one row per file
  /// at its latest revision, hidden ones left out: what the Web pages list
  /// shows beside publications. Private drives are never on the web.
  Stream<List<FileEntry>> watchDeploymentsOfOwner(String ownerAddress) {
    final query = select(fileEntries).join([
      innerJoin(drives, drives.id.equalsExp(fileEntries.driveId)),
    ])
      ..where(fileEntries.dataContentType.equals(ContentTypeTag.manifest) &
          fileEntries.isHidden.equals(false) &
          drives.ownerAddress.equals(ownerAddress) &
          drives.privacy.equals(DrivePrivacyTag.public));
    return query.map((row) => row.readTable(fileEntries)).watch();
  }

  /// Constructs a tree of folders and files that are children of the specified folder.
  /// The folder tree under [rootFolderId], with every file in it.
  ///
  /// Two queries for the whole drive, grouped by parent here, rather than two
  /// per folder: on the web the database runs in a worker and every query is
  /// a round trip (docs/WEB_DATABASE.md). Both read in the order the
  /// per-folder queries did, a scan of the table, so each folder's children
  /// come out in the same order as before.
  Future<FolderNode> getFolderTree(String driveId, String rootFolderId) async {
    final rootFolder = await folderById(folderId: rootFolderId).getSingle();

    final subfoldersByParent = <String, List<FolderEntry>>{};
    for (final folder in await (select(folderEntries)
          ..where((f) => f.driveId.equals(driveId)))
        .get()) {
      final parent = folder.parentFolderId;
      if (parent == null) continue;
      (subfoldersByParent[parent] ??= []).add(folder);
    }
    final filesByParent = <String, List<FileEntry>>{};
    for (final file in await (select(fileEntries)
          ..where((f) => f.driveId.equals(driveId)))
        .get()) {
      (filesByParent[file.parentFolderId] ??= []).add(file);
    }

    // A folder already on the path is not entered again: a cycle in the
    // rows, which no sync or import writes, would otherwise recurse for ever.
    FolderNode build(FolderEntry folder, Set<String> path) {
      final onPath = {...path, folder.id};
      return FolderNode(
        folder: folder,
        subfolders: [
          for (final child in subfoldersByParent[folder.id] ?? <FolderEntry>[])
            if (!onPath.contains(child.id)) build(child, onPath),
        ],
        files: {
          for (final file in filesByParent[folder.id] ?? <FileEntry>[])
            file.id: file,
        },
      );
    }

    return build(rootFolder, const {});
  }

  UpdateStatement<FileEntries, FileEntry> updateFileById(
          String driveId, String fileId) =>
      update(fileEntries)
        ..where((f) => f.driveId.equals(driveId) & f.id.equals(fileId));

  Future<void> writeToFile(Insertable<FileEntry> file) =>
      (update(fileEntries)..whereSamePrimaryKey(file)).write(file);

  /// Writes the file's row.
  ///
  /// The custom JSON metadata column is left as it is when the entity has
  /// none, so an entity built from the row's own fields cannot wipe it. A
  /// caller that has just written a new metadata revision built from scratch
  /// (an upload) passes [replaceCustomMetadata]: the row then holds exactly
  /// what that revision carries, and none when it carries none. Otherwise a
  /// replacement upload would keep the custom keys of the version it replaces
  /// (`dataContentEncoding: gzip` on bytes that are no longer gzip).
  Future<void> writeFileEntity(
    FileEntity entity, {
    bool replaceCustomMetadata = false,
  }) {
    final companion = FileEntriesCompanion.insert(
      id: entity.id!,
      driveId: entity.driveId!,
      parentFolderId: entity.parentFolderId!,
      name: entity.name!,
      dataTxId: entity.dataTxId!,
      size: entity.size!,
      lastModifiedDate: entity.lastModifiedDate ?? DateTime.now(),
      // The time of the revision written with it, as a sync records it. Left
      // to the column's default, it was set on insert and never again, so a
      // new version uploaded here kept the first version's date until the
      // next sync.
      lastUpdated: Value(entity.createdAt),
      dataContentType: Value(entity.dataContentType),
      pinnedDataOwnerAddress: Value(entity.pinnedDataOwnerAddress),
      isHidden: Value(entity.isHidden ?? false),
      // TODO: path is not used in the app, so it's not necessary to set it
      path: '',
      thumbnail: entity.thumbnail != null
          ? Value(jsonEncode(entity.thumbnail!.toJson()))
          : const Value(null),
      assignedNames: Value(_encodeAssignedNames(entity.assignedNames)),
      fallbackTxId: Value(entity.fallbackTxId),
      // The keys this revision was written under (see DriveWriteKeys): a new
      // version's contents are under the newest key, whatever the last one's
      // were.
      driveKeyId: Value(entity.driveKeyId),
      dataDriveKeyId: Value(entity.dataDriveKeyId),
      customJsonMetadata: (entity.customJsonMetadata?.isNotEmpty ?? false)
          ? Value(entity.customJsonMetadataAsString)
          : replaceCustomMetadata
              ? const Value(null)
              : const Value.absent(),
    );

    return into(fileEntries).insert(
      companion,
      onConflict: DoUpdate((_) => companion.copyWith(dateCreated: null)),
    );
  }

  String? _encodeAssignedNames(List<String>? assignedNames) {
    if (assignedNames == null || assignedNames.isEmpty) {
      return null;
    }
    final namesMap = {'assignedNames': assignedNames};
    return jsonEncode(namesMap);
  }

  Future<void> writeToTransaction(Insertable<NetworkTransaction> transaction) =>
      into(networkTransactions).insertOnConflictUpdate(transaction);

  Future<void> insertDriveRevision(DriveRevisionsCompanion revision) async {
    await db.transaction(() async {
      await writeTransaction(revision.getTransactionCompanion());
      await into(driveRevisions).insert(revision);
    });
  }

  Future<void> insertFolderRevision(FolderRevisionsCompanion revision) async {
    await db.transaction(() async {
      await writeTransaction(revision.getTransactionCompanion());
      await into(folderRevisions).insert(revision);
    });
  }

  /// Records new [folders] and [files] that have just been written to the
  /// network, with their first revisions, in one transaction: a pinned tree
  /// (docs/ArweaveFS.md, "Pinned trees"), one bundle at a time.
  ///
  /// A folder's row keeps its custom metadata, which [createFolder] drops: a
  /// copy's provenance is in it.
  Future<void> writeNewEntities({
    required List<FolderEntity> folders,
    required List<FileEntity> files,
  }) =>
      db.transaction(() async {
        for (final folder in folders) {
          final revision = folder.toRevisionCompanion(
            performedAction: RevisionAction.create,
          );
          await into(folderEntries).insertOnConflictUpdate(
            revision.toEntryCompanion(),
          );
          await insertFolderRevision(revision);
        }
        for (final file in files) {
          await writeFileEntity(file, replaceCustomMetadata: true);
          // As sync records them: driveHasLicensedFiles reads the licence
          // off the entry, and every row names the bundle it came in.
          await (update(fileEntries)..where((f) => f.id.equals(file.id!)))
              .write(FileEntriesCompanion(
            licenseTxId: Value(file.licenseTxId),
            bundledIn: Value(file.bundledIn),
          ));
          await insertFileRevision(
            file.toRevisionCompanion(performedAction: RevisionAction.create),
          );
        }
      });

  /// Inserts the specified file revision and its associated metadata and data transactions.
  Future<void> insertFileRevision(FileRevisionsCompanion revision) async {
    await db.transaction(() async {
      await Future.wait(revision
          .getTransactionCompanions()
          .map((tx) => writeTransaction(tx)));
      await into(fileRevisions).insert(revision);
    });
  }

  Future<void> insertLicense(
    LicensesCompanion license,
  ) async {
    await db.transaction(() async {
      await Future.wait(
          license.getTransactionCompanions().map((tx) => writeTransaction(tx)));
      await into(licenses).insert(license);
    });
  }

  Future<void> writeTransaction(Insertable<NetworkTransaction> transaction) =>
      into(networkTransactions).insertOnConflictUpdate(transaction);

  Future<void> deleteDrivesAndItsChildren() async {
    await db.transaction(() async {
      await delete(drives).go();
      await delete(fileEntries).go();
      await delete(folderEntries).go();
      await delete(fileRevisions).go();
      await delete(folderRevisions).go();
      await delete(driveRevisions).go();
      await delete(networkTransactions).go();
    });
  }

  Future<int> numberOfFiles() {
    return (select(fileEntries).table.count()).getSingle();
  }

  Future<int> numberOfFolders() {
    return (select(folderEntries).table.count()).getSingle();
  }

  /// Whether this drive has anything in it on this device: a file, or a
  /// folder other than its root.
  ///
  /// Asked of the drive, not of a folder, so the answer is the same from the
  /// list of drives as from inside an empty subfolder of a full drive.
  Future<bool> driveHasEntries({
    required String driveId,
    required String rootFolderId,
  }) async {
    final file = await (selectOnly(fileEntries)
          ..addColumns([fileEntries.id])
          ..where(fileEntries.driveId.equals(driveId))
          ..limit(1))
        .getSingleOrNull();
    if (file != null) {
      return true;
    }

    final folder = await (selectOnly(folderEntries)
          ..addColumns([folderEntries.id])
          ..where(folderEntries.driveId.equals(driveId) &
              folderEntries.id.equals(rootFolderId).not())
          ..limit(1))
        .getSingleOrNull();
    return folder != null;
  }

  /// Whether any file in this drive carries a license, as of its latest
  /// revision. The explorer shows its License column by default only then.
  Future<bool> driveHasLicensedFiles(String driveId) async {
    final file = await (selectOnly(fileEntries)
          ..addColumns([fileEntries.id])
          ..where(fileEntries.driveId.equals(driveId) &
              fileEntries.licenseTxId.isNotNull())
          ..limit(1))
        .getSingleOrNull();
    return file != null;
  }

  Future<bool> userHasHiddenItems() {
    return hasHiddenItems().getSingle();
  }

  /// How much of each drive is actually on this device, in one pass.
  ///
  /// Grouped rather than asked per drive: the drives list wants both numbers
  /// for every drive at once, and a wallet with thirty drives should cost one
  /// query rather than sixty. A drive with no local file rows is simply absent
  /// from the map - there is no row to group - which the caller reads as zero.
  ///
  /// Both numbers describe the local database and nothing else. A drive that
  /// has never been walked has no rows, so its size reads as zero bytes rather
  /// than as the truth, which is that we do not know. That is why
  /// [DriveContentSummary.totalSize] is only ever published for a drive whose
  /// history has actually been walked - see `DriveListItem.size`.
  Future<Map<String, DriveContentSummary>> driveContentSummaries() async {
    final fileCount = fileEntries.id.count();
    // A pin points at data that is already stored, like a shortcut on a
    // desktop: it is one of the drive's files and takes up none of its size.
    final totalSize = fileEntries.size.sum(
      filter: fileEntries.pinnedDataOwnerAddress.isNull(),
    );

    final query = selectOnly(fileEntries)
      ..addColumns([fileEntries.driveId, fileCount, totalSize])
      ..groupBy([fileEntries.driveId]);

    final rows = await query.get();

    return {
      for (final row in rows)
        row.read(fileEntries.driveId)!: DriveContentSummary(
          fileCount: row.read(fileCount) ?? 0,
          totalSize: row.read(totalSize) ?? 0,
        ),
    };
  }

  /// The drives this device has read, by the drive page's own test
  /// (`DriveDetailCubit._hasRootFolderMetadata`) and search's
  /// (`searchCoverageDrives`): a sync has walked it, or its root folder has a
  /// revision, which a sync writes and so does creating the drive here.
  ///
  /// Reading the drive list stores only a placeholder for a drive's root and
  /// no block height, so a drive nothing has read has neither. The drives list
  /// asks this rather than a recorded sync time, so its rows, search and the
  /// explorer agree on whether a drive is synced.
  Future<Set<String>> driveIdsSyncedHere() async {
    final rows = await customSelect(
      _driveIdsSyncedHereSql,
      readsFrom: {drives, folderRevisions},
    ).get();

    return {for (final row in rows) row.read<String>('id')};
  }

  /// [driveIdsSyncedHere] as it changes, for figures that wait on every
  /// drive having been synced here.
  Stream<Set<String>> watchDriveIdsSyncedHere() => customSelect(
        _driveIdsSyncedHereSql,
        readsFrom: {drives, folderRevisions},
      ).watch().map((rows) => {for (final row in rows) row.read<String>('id')});

  static const _driveIdsSyncedHereSql = '''
      SELECT d.id AS id FROM drives d
      WHERE COALESCE(d.lastBlockHeight, 0) > 0
        OR EXISTS (
          SELECT 1 FROM folder_revisions r
          WHERE r.driveId = d.id AND r.folderId = d.rootFolderId
        )
      ''';

  /// What [driveIds] hold permanently, by the year it was uploaded, oldest
  /// first.
  ///
  /// Stricter than [driveContentSummaries], which counts every file row,
  /// because this is a figure somebody may hold us to:
  ///
  /// - **Every version.** Read from the revisions, not the files: a file's
  ///   earlier versions are stored, and were paid for, as much as its
  ///   newest.
  /// - **Each piece of data once.** A file copied to a second folder, or
  ///   renamed, is another revision over the same data transaction, stored
  ///   once and paid for once.
  /// - **Only data that landed.** An upload still pending, or one that
  ///   failed, is not preserved. Data with no transaction row at all was
  ///   synced from the network, so it is there.
  /// - **Not pinned files.** A pin points at somebody else's data, which
  ///   they paid to store.
  ///
  /// A piece of data is dated by the first revision that carried it: when
  /// it was uploaded, not when its file was first made.
  Future<Map<int, PermanentData>> permanentDataByYear(
    Iterable<String> driveIds,
  ) async {
    final ids = driveIds.toList();

    if (ids.isEmpty) {
      return {};
    }

    final rows = await customSelect(
      '''
      SELECT CAST(strftime('%Y', created, 'unixepoch') AS INTEGER) AS year,
             SUM(size) AS bytes,
             COUNT(*) AS items
      FROM (
        SELECT r.dataTxId, MIN(r.dateCreated) AS created, MAX(r.size) AS size
        FROM file_revisions r
        WHERE ${_permanentRevisions(ids)}
        GROUP BY r.dataTxId
      )
      GROUP BY year
      ORDER BY year
      ''',
      variables: [for (final id in ids) Variable.withString(id)],
      readsFrom: {fileRevisions, networkTransactions},
    ).get();

    return {
      for (final row in rows)
        if (row.read<int?>('year') != null)
          row.read<int>('year'): PermanentData(
            bytes: row.read<int?>('bytes') ?? 0,
            items: row.read<int>('items'),
          ),
    };
  }

  /// How many files in [driveIds] have at least one version stored for
  /// good, counted as [permanentDataByYear] counts their data. A copy is a
  /// file of its own here, though its data is counted once there.
  Future<int> permanentFileCount(Iterable<String> driveIds) async {
    final ids = driveIds.toList();

    if (ids.isEmpty) {
      return 0;
    }

    final row = await customSelect(
      '''
      SELECT COUNT(DISTINCT r.fileId) AS files
      FROM file_revisions r
      WHERE ${_permanentRevisions(ids)}
      ''',
      variables: [for (final id in ids) Variable.withString(id)],
      readsFrom: {fileRevisions, networkTransactions},
    ).getSingle();

    return row.read<int>('files');
  }

  /// Changes whenever [permanentDataByYear] or [permanentFileCount] could:
  /// when a revision is written, or an upload starts, lands or fails. For
  /// deciding whether figures already counted still hold, at a fraction of a
  /// millisecond against a scan of every revision.
  ///
  /// Revisions are only ever added, so the newest row's id moves with every
  /// one written. An upload that lands leaves the pending count; one that
  /// fails moves to the failed count.
  Future<String> permanentDataVersion() =>
      _permanentDataVersionQuery().getSingle();

  /// [permanentDataVersion] as it changes, for figures that stay on screen
  /// while a sync or an upload is still settling what they count.
  Stream<String> watchPermanentDataVersion() =>
      _permanentDataVersionQuery().watchSingle();

  /// [dataTxId]'s status, and when its data was first stored here: the
  /// earliest file revision that carries it. Null for either while unknown.
  ///
  /// Not the transaction row's own date: sync writes that row again for every
  /// revision, so after a rename or a move it held the rename's date.
  Stream<({String? status, DateTime? firstStored})> watchDataPermanence(
    String dataTxId,
  ) =>
      customSelect(
        '''
      SELECT (SELECT status FROM network_transactions WHERE id = ?1) AS status,
             (SELECT MIN(dateCreated) FROM file_revisions
               WHERE dataTxId = ?1) AS firstStored
      ''',
        variables: [Variable.withString(dataTxId)],
        readsFrom: {fileRevisions, networkTransactions},
      ).watchSingle().map((row) => (
            status: row.read<String?>('status'),
            firstStored: row.read<DateTime?>('firstStored'),
          ));

  Selectable<String> _permanentDataVersionQuery() => customSelect(
        '''
      SELECT (SELECT MAX(rowid) FROM file_revisions) AS revisions,
             (SELECT COUNT(*) FROM network_transactions
               WHERE status = '${TransactionStatus.pending}') AS pending,
             (SELECT COUNT(*) FROM network_transactions
               WHERE status = '${TransactionStatus.failed}') AS failed
      ''',
        readsFrom: {fileRevisions, networkTransactions},
      ).map(
          (row) => '${row.read<int?>('revisions')}:${row.read<int>('pending')}'
              ':${row.read<int>('failed')}');

  /// Whether any file in [driveIds] has data still waiting to land: what
  /// [permanentFileCount] leaves out until it does. Sync writes every file it
  /// finds with its data pending, until the gateway confirms it, so right
  /// after a first sync this can hold for every file.
  Future<bool> hasPendingData(Iterable<String> driveIds) async {
    final ids = driveIds.toList();

    if (ids.isEmpty) {
      return false;
    }

    final row = await customSelect(
      '''
      SELECT EXISTS (
        SELECT 1 FROM file_revisions r
        JOIN network_transactions t ON t.id = r.dataTxId
        WHERE r.driveId IN (${List.filled(ids.length, '?').join(', ')})
          AND r.pinnedDataOwnerAddress IS NULL
          AND t.status = '${TransactionStatus.pending}'
      ) AS pending
      ''',
      variables: [for (final id in ids) Variable.withString(id)],
      readsFrom: {fileRevisions, networkTransactions},
    ).getSingle();

    return row.read<bool>('pending');
  }

  /// The revisions of [ids] whose data is stored for good: not a pin, and
  /// not an upload still pending or one that failed. Binds one variable per
  /// drive id.
  String _permanentRevisions(List<String> ids) => '''
        r.driveId IN (${List.filled(ids.length, '?').join(', ')})
        AND r.pinnedDataOwnerAddress IS NULL
        AND NOT EXISTS (
          SELECT 1 FROM network_transactions t
          WHERE t.id = r.dataTxId
            AND t.status IN ('${TransactionStatus.pending}',
                             '${TransactionStatus.failed}')
        )''';

  /// Which of [txIds] [driveIds] are made of, as sync recorded them: the
  /// metadata and data of every file revision, the metadata of every folder
  /// and drive revision, and the bundles any of them travelled in.
  ///
  /// What makes a wallet's transaction ArDrive storage, for the AR it paid
  /// directly - the same drives the permanence panel sizes, known the way
  /// sync knows them rather than guessed from an App-Name tag.
  ///
  /// Asked about the transactions in hand, never for the whole set: a drive
  /// of 100,000 files is made of 400,000 of them, which took a second and a
  /// half to read out natively and more on the web, where every row crosses
  /// to the page from the database worker. Asked in batches of
  /// [_txLookupBatch], to stay well inside SQLite's limit on variables.
  Future<Set<String>> arDriveTransactionsAmong(
    Iterable<String> driveIds,
    Iterable<String> txIds,
  ) async {
    final drives = driveIds.toList();
    final candidates = txIds.toSet().toList();

    if (drives.isEmpty || candidates.isEmpty) {
      return {};
    }

    final drivePlaceholders = List.filled(drives.length, '?').join(', ');
    final found = <String>{};

    for (var i = 0; i < candidates.length; i += _txLookupBatch) {
      final batch = candidates.sublist(
          i, math.min(i + _txLookupBatch, candidates.length));
      final txPlaceholders = List.filled(batch.length, '?').join(', ');
      // The transaction first: dataTxId has an index, and for the rest
      // SQLite checks each row against the batch in one pass.
      String among(String column, String table) => '''
        SELECT $column AS tx FROM $table
        WHERE $column IN ($txPlaceholders) AND driveId IN ($drivePlaceholders)''';

      final rows = await customSelect(
        [
          among('dataTxId', 'file_revisions'),
          among('metadataTxId', 'file_revisions'),
          among('bundledIn', 'file_revisions'),
          among('metadataTxId', 'folder_revisions'),
          among('metadataTxId', 'drive_revisions'),
          among('bundledIn', 'drive_revisions'),
        ].join('\nUNION '),
        variables: [
          for (var branch = 0; branch < 6; branch++) ...[
            for (final tx in batch) Variable.withString(tx),
            for (final drive in drives) Variable.withString(drive),
          ],
        ],
        readsFrom: {fileRevisions, folderRevisions, driveRevisions},
      ).get();

      found.addAll(rows.map((row) => row.read<String>('tx')));
    }

    return found;
  }

  static const _txLookupBatch = 300;

  /// Undoes names damaged by reading drive snapshots as Latin-1, in every
  /// table that keeps one: drives, folders and files, and their revisions.
  /// Returns how many it repaired.
  ///
  /// Snapshots were read a byte at a time until the fix beside this, so a
  /// drive synced from one stored every name with an em dash, an accent or
  /// any other character past ASCII in damaged form - "A â B" for "A — B".
  /// Changes only what [repairMisdecodedUtf8] recognises as that damage, so a
  /// name that was never damaged is left as it is; and the views watching
  /// these tables update as the names change.
  Future<int> repairMisdecodedNames() => transaction(() async {
        // Read everything first and write it in one batch: on the web every
        // statement is a round trip to the database worker
        // (docs/WEB_DATABASE.md), and this runs before a sync shows any
        // progress, so a drive of thousands of non-ASCII names must not cost
        // thousands of awaited updates. The views watching these tables hear
        // about it once per table rather than once per row.
        final repairs = <({TableInfo table, int rowId, String name})>[];

        for (final table in <TableInfo>[
          db.drives,
          db.driveRevisions,
          db.folderEntries,
          db.folderRevisions,
          db.fileEntries,
          db.fileRevisions,
        ]) {
          // Only names with something past printable ASCII can be damaged.
          final rows = await customSelect(
            'SELECT rowid AS r, name FROM ${table.actualTableName} '
            "WHERE name GLOB '*[^ -~]*'",
            readsFrom: {table},
          ).get();

          for (final row in rows) {
            final stored = row.read<String>('name');
            final fixed = repairMisdecodedUtf8(stored);

            if (fixed != stored) {
              repairs
                  .add((table: table, rowId: row.read<int>('r'), name: fixed));
            }
          }
        }

        if (repairs.isNotEmpty) {
          await batch((b) {
            for (final repair in repairs) {
              b.customStatement(
                'UPDATE ${repair.table.actualTableName} '
                'SET name = ? WHERE rowid = ?',
                [repair.name, repair.rowId],
                [TableUpdate.onTable(repair.table, kind: UpdateKind.update)],
              );
            }
          });
        }

        return repairs.length;
      });

  /// Whether any transaction is still waiting to be resolved as confirmed or
  /// failed.
  ///
  /// Asks only whether one exists - `LIMIT 1` against the status index - rather
  /// than reading every pending row the way [pendingTransactions] does. The
  /// caller only needs the yes/no, and a wallet mid-upload can have thousands.
  Future<bool> hasPendingTransactions() async {
    final query = selectOnly(networkTransactions)
      ..addColumns([networkTransactions.id])
      ..where(networkTransactions.status.equals(TransactionStatus.pending))
      ..limit(1);

    return (await query.get()).isNotEmpty;
  }
}

/// What the local database holds for one drive.
///
/// Deliberately not "what the drive contains": both numbers count synced rows,
/// so they are a description of this device, not of Arweave.
class DriveContentSummary extends Equatable {
  const DriveContentSummary({
    required this.fileCount,
    required this.totalSize,
  });

  static const empty = DriveContentSummary(fileCount: 0, totalSize: 0);

  /// File entries stored locally for this drive.
  ///
  /// Files only, and named for it. It was `itemCount`, described as "folders
  /// are not items here" - while the sync counts a folder as an item and says
  /// so on the same page, so a drive of three folders and two files read
  /// "Found 5 items", "5 items changed" and "2 items" at once. An item is
  /// whatever a sync writes, a file or a folder; this is not that number and
  /// no longer borrows its word.
  final int fileCount;

  /// The sum of those files' sizes, in bytes, pins aside.
  final int totalSize;

  @override
  List<Object?> get props => [fileCount, totalSize];
}

class FolderNotFoundInDriveException implements Exception {
  final String driveId;
  final String folderId;

  FolderNotFoundInDriveException(this.driveId, this.folderId);

  @override
  String toString() {
    return 'Folder with id $folderId not found in drive with id $driveId';
  }
}

class DriveNotFoundException implements Exception {
  final String driveId;

  DriveNotFoundException(this.driveId);

  @override
  String toString() {
    return 'Drive with id $driveId not found';
  }
}

/// Data stored permanently in one year: see [DriveDao.permanentDataByYear].
class PermanentData extends Equatable {
  const PermanentData({required this.bytes, required this.items});

  final int bytes;

  /// Pieces of data, each counted once however many files or versions
  /// point at it.
  final int items;

  @override
  List<Object> get props => [bytes, items];
}

/// A drive row's key columns, and what must be written beside the row in
/// the same transaction: see [DriveDao._decideKeyWrite].
class _KeyWrite {
  const _KeyWrite(
    this.drive, {
    this.replacesEarlierKeys = false,
    this.earlierKeys = const [],
  });

  final DrivesCompanion drive;

  /// Whether the `drive_keys` rows of the drive are replaced by
  /// [earlierKeys]. False leaves them as they are.
  final bool replacesEarlierKeys;
  final List<DriveKeysCompanion> earlierKeys;
}

/// See [DriveDao._storedKeys].
class _StoredKeys {
  const _StoredKeys({
    required this.row,
    required this.current,
    required this.earlier,
    required this.readable,
    required this.hasRing,
  });

  final Drive? row;

  /// The key on the row, or null when it has none or the device key given
  /// doesn't open it.
  final List<int>? current;

  /// The keys beside the row that the device key opened.
  final List<DriveKeyVersion> earlier;

  /// Whether the device key opened everything that is stored.
  final bool readable;

  /// Whether more than a lone original key is stored.
  final bool hasRing;
}

typedef _DriveKeysAtOneMoment = ({
  Drive? row,
  List<StoredDriveKey> stored,
  DriveKey? inMemory,
  DriveKeyRing? ringInMemory,
});

/// A map that calls [onChange] after every write.
class _NotifyingMap<K, V> extends MapBase<K, V> {
  _NotifyingMap(this.onChange);

  final void Function() onChange;
  final _inner = <K, V>{};

  @override
  V? operator [](Object? key) => _inner[key];

  @override
  void operator []=(K key, V value) {
    _inner[key] = value;
    onChange();
  }

  @override
  void clear() {
    if (_inner.isEmpty) return;
    _inner.clear();
    onChange();
  }

  @override
  Iterable<K> get keys => _inner.keys;

  @override
  V? remove(Object? key) {
    if (!_inner.containsKey(key)) return null;
    final removed = _inner.remove(key);
    onChange();
    return removed;
  }
}
