import 'package:flutter/foundation.dart' show visibleForTesting;
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/core/crypto/drive_key_change_state.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/entities/entities.dart' hide Cipher;
import 'package:ardrive/locked_drives/domain/drive_key_records.dart';
import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/services/arweave/graphql/graphql.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_crypto/ardrive_crypto.dart' show Cipher;
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:package_info_plus/package_info_plus.dart';

/// What a password change came to on one drive.
enum DriveKeyChangeResult {
  /// Changed: the record was read back and the drive written under the new
  /// key, which every later write uses.
  done,

  /// The record was posted and isn't readable yet, as with a direct to
  /// network upload that takes minutes to be mined. The drive stays on its
  /// old key; the change continues on a later visit or sync.
  waiting,

  /// The current password doesn't open this drive. Left alone.
  otherPassword,

  /// The new password makes a key this drive already had. Refused.
  reusedPassword,

  /// The drive has items or records this device can't open. Refused until
  /// they are resolved.
  readOnly,

  /// The drive, its records, the slow hashing or the wallet weren't
  /// available. Nothing was written; try again.
  unavailable,

  /// Posting the record failed. Nothing was written under the new key; the
  /// change is saved and tries again.
  notPosted,

  /// A change to another password, saved earlier on this device, is still
  /// finishing on this drive. This one wasn't started.
  inProgress,

  /// The password was changed elsewhere after this device saved its change,
  /// so its change was given up before it made two current keys. Nothing
  /// was written under its key.
  superseded,

  /// Another tab owns this device's database: only that one changes a
  /// password, since a change saved here would not last.
  otherTab,
}

/// Posts what a password change writes.
abstract class DriveKeyChangePoster {
  /// Posts [change]'s record, its sealed bytes as they are. Returns the
  /// transaction id.
  Future<String> postRecord(
    DriveKeyChangeInProgress change,
    Wallet wallet, {
    Map<String, String> headers = const {},
  });

  /// Posts the drive's own [entity], encrypted with [key]. Returns the
  /// transaction id.
  Future<String> postDrive(
    DriveEntity entity,
    SecretKey key,
    Wallet wallet, {
    Map<String, String> headers = const {},
  });
}

/// The tags of a `drive-key` record (docs/ArweaveFS.md, "Drive key
/// versions"). The same on every post of one change: its time is when the
/// change was saved.
void addDriveKeyRecordTags(
  TransactionBase tx,
  DriveKeyChangeInProgress change, {
  required String appVersion,
}) {
  tx
    ..addArFsTag()
    ..addTag(EntityTag.entityType, EntityTypeTag.driveKey)
    ..addTag(EntityTag.driveId, change.driveId)
    ..addTag(driveKeyIdTag, change.key.id)
    ..addTag(driveKeyDerivationTag, driveKeyArgon2idV1)
    ..addTag(EntityTag.signatureType, '2')
    ..addTag(EntityTag.cipher, Cipher.aes256gcm)
    ..addTag(EntityTag.cipherIv, utils.encodeBytesToBase64(change.record.iv))
    ..addTag(EntityTag.contentType, ContentType.octetStream)
    ..addApplicationTags(version: appVersion, unixTime: change.createdAt);
}

/// Posts with Turbo or direct to network, as every other write does.
class ArweaveDriveKeyChangePoster implements DriveKeyChangePoster {
  ArweaveDriveKeyChangePoster({
    required ArweaveService arweave,
    required TurboUploadService turbo,
  })  : _arweave = arweave,
        _turbo = turbo;

  final ArweaveService _arweave;
  final TurboUploadService _turbo;

  @override
  Future<String> postRecord(
    DriveKeyChangeInProgress change,
    Wallet wallet, {
    Map<String, String> headers = const {},
  }) async {
    // Read-only is checked before a change starts; checked again here,
    // after the last wait before signing.
    final version = (await PackageInfo.fromPlatform()).version;
    if (_turbo.useTurboUpload) {
      final item = DataItem.withBlobData(data: change.record.data);
      addDriveKeyRecordTags(item, change, appVersion: version);
      item.setOwner(await wallet.getOwner());
      _arweave.refuseReadOnlyDrive(change.driveId);
      await item.sign(ArweaveSigner(wallet));
      await _turbo.postDataItem(
          dataItem: item, wallet: wallet, headers: headers);
      return item.id;
    }
    final unsigned = Transaction.withBlobData(data: change.record.data);
    addDriveKeyRecordTags(unsigned, change, appVersion: version);
    final tx = await _arweave.client.transactions.prepare(unsigned, wallet);
    _arweave.refuseReadOnlyDrive(change.driveId);
    await tx.sign(ArweaveSigner(wallet));
    await _arweave.postTx(tx);
    return tx.id;
  }

  @override
  Future<String> postDrive(
    DriveEntity entity,
    SecretKey key,
    Wallet wallet, {
    Map<String, String> headers = const {},
  }) async {
    if (_turbo.useTurboUpload) {
      final item =
          await _arweave.prepareEntityDataItem(entity, wallet, key: key);
      await _turbo.postDataItem(
          dataItem: item, wallet: wallet, headers: headers);
      return item.id;
    }
    final tx = await _arweave.prepareEntityTx(entity, wallet, key);
    await _arweave.postTx(tx);
    return tx.id;
  }
}

/// Change drive password (docs/ArweaveFS.md, "Drive key versions"; the
/// design's "Changing the password").
///
/// For each drive: check the current password opens it and the new one
/// makes none of its keys, make the new key and seal the record. Then
/// **save every drive's change on this device, together**, before anything is
/// sent: a tab closed from there on leaves each drive's change to go on
/// without the passwords, and one closed before it leaves nothing changed.
/// Then, drive by drive, post the record, **read it back and open it**, and
/// only then write the drive's entry under the new key. Until the read
/// back succeeds nothing is written under the new key, so a record that
/// never arrives strands nothing. A saved change continues from its step on
/// the next visit ([resume]).
class DrivePasswordChange {
  DrivePasswordChange({
    required DriveDao driveDao,
    required DriveUnlocker unlocker,
    required DriveKeyRecordReader records,
    required ArweaveService arweave,
    required DriveKeyChangePoster poster,
    DriveKeyArgon2id? argon2id,
    bool Function(String driveId)? isReadOnly,
    bool Function()? ownsDatabase,
    List<Duration> readBackWaits = defaultReadBackWaits,
    Duration repostAfter = const Duration(hours: 1),
    Future<void> Function(Duration)? sleep,
    DateTime Function()? now,
  })  : _driveDao = driveDao,
        _unlocker = unlocker,
        _records = records,
        _arweave = arweave,
        _poster = poster,
        _argon2id = argon2id ?? DriveKeyArgon2id(),
        _isReadOnly = isReadOnly,
        _ownsDatabase = ownsDatabase ?? (() => Database.ownsDatabase),
        _readBackWaits = readBackWaits,
        _repostAfter = repostAfter,
        _sleep = sleep ?? Future<void>.delayed,
        _now = now ?? DateTime.now;

  final DriveDao _driveDao;
  final DriveUnlocker _unlocker;
  final DriveKeyRecordReader _records;
  final ArweaveService _arweave;
  final DriveKeyChangePoster _poster;
  final DriveKeyArgon2id _argon2id;
  final bool Function(String driveId)? _isReadOnly;
  final bool Function() _ownsDatabase;
  final List<Duration> _readBackWaits;
  final Duration _repostAfter;
  final Future<void> Function(Duration) _sleep;
  final DateTime Function() _now;

  /// How long the record is looked for after posting: about 40 seconds,
  /// enough for Turbo. A direct upload is found on a later visit.
  static const defaultReadBackWaits = [
    Duration(seconds: 2),
    Duration(seconds: 3),
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 20),
  ];

  // One change at a time per drive in this tab.
  final _running = <String, Future<DriveKeyChangeResult>>{};

  /// Changes the password of each of [driveIds] from [currentPassword] to
  /// [newPassword]. A drive with a change to [newPassword] already saved
  /// continues that one; with a change to another password, it is left to
  /// finish ([DriveKeyChangeResult.inProgress]).
  ///
  /// [onSaved] is called once every change is saved and before anything is
  /// sent, with the results already known (the drives nothing is sent for)
  /// and the drives whose changes are saved. Its failure stops nothing.
  ///
  /// [newPassword] must already pass the strong-password rules.
  Future<Map<String, DriveKeyChangeResult>> change({
    required Wallet wallet,
    required SecretKey? profileKey,
    required String currentPassword,
    required String newPassword,
    required List<String> driveIds,
    Map<String, String> headers = const {},
    Future<void> Function(
      Map<String, DriveKeyChangeResult> settled,
      Set<String> saved,
    )? onSaved,
  }) async {
    if (!_ownsDatabase()) {
      return {for (final id in driveIds) id: DriveKeyChangeResult.otherTab};
    }
    // The session asked in: a sign-out from here on ends this work.
    final session = DriveKeyArgon2id.generation;
    final owner = await wallet.getAddress();
    // The newest records first: a change never starts from a stale ring.
    _records.refresh();
    final settled = <String, DriveKeyChangeResult>{};
    final prepared = <String, DriveKeyChangeInProgress>{};
    // The new key's id of each change to send.
    final toSend = <String, String>{};
    for (final driveId in driveIds) {
      var ready = false;
      final result = await _ownTurn(driveId, () async {
        final one = await _prepareOne(
          driveId: driveId,
          wallet: wallet,
          owner: owner,
          profileKey: profileKey,
          currentPassword: currentPassword,
          newPassword: newPassword,
          session: session,
        );
        final change = one.change;
        if (change == null) return one.settled!;
        ready = true;
        if (one.alreadySaved) {
          toSend[driveId] = change.key.id;
        } else {
          prepared[driveId] = change;
        }
        return DriveKeyChangeResult.waiting;
      });
      if (!ready) settled[driveId] = result;
    }

    // Before anything is sent; never once signed out, for the next account.
    var saved = const <String>{};
    for (final driveId in [...prepared.keys, ...toSend.keys]) {
      // A sync may send one first: with the payer the person reviewed.
      _reviewedPayer[driveId] = (session: session, headers: headers);
    }
    try {
      saved = await _driveDao.saveKeyChanges([...prepared.values],
          profileKey: profileKey,
          onlyIf: () => session == DriveKeyArgon2id.generation);
    } catch (e, stackTrace) {
      logger.e('Could not save the password changes', e, stackTrace);
    }
    for (final change in prepared.values) {
      if (saved.contains(change.driveId)) {
        toSend[change.driveId] = change.key.id;
      } else {
        settled[change.driveId] = DriveKeyChangeResult.unavailable;
      }
    }

    if (toSend.isNotEmpty) {
      try {
        await onSaved?.call({...settled}, {...toSend.keys});
      } catch (e) {
        logger.w('After the password changes were saved: ${e.runtimeType}');
      }
    }

    return {
      for (final driveId in driveIds)
        driveId: settled[driveId] ??
            await _ownTurn(
              driveId,
              () => _sendOne(
                driveId: driveId,
                keyId: toSend[driveId]!,
                wallet: wallet,
                owner: owner,
                profileKey: profileKey,
                headers: headers,
                session: session,
              ),
            ),
    };
  }

  /// Sends the change of [driveId] to the key [keyId], saved before.
  Future<DriveKeyChangeResult> _sendOne({
    required String driveId,
    required String keyId,
    required Wallet wallet,
    required String owner,
    required SecretKey? profileKey,
    required Map<String, String> headers,
    required int session,
  }) async {
    final change = await _driveDao.keyChange(driveId, profileKey: profileKey);
    if (change == null || change.key.id != keyId) {
      // A sync went on with it since: done only if its key is the drive's.
      return _gone(driveId, keyId, profileKey);
    }
    return _continue(change, wallet, owner, profileKey,
        headers: headers, askedFor: true, reviewed: true, session: session);
  }

  /// What a change to the key [keyId] that is no longer saved came to: done
  /// only if its key is the drive's now (finished by another call), not when
  /// detached or given up.
  Future<DriveKeyChangeResult> _gone(
    String driveId,
    String keyId,
    SecretKey? profileKey,
  ) async {
    final ring =
        await _driveDao.getDriveKeyRing(driveId, profileKey: profileKey);
    return ring?.current.id == keyId
        ? DriveKeyChangeResult.done
        : DriveKeyChangeResult.unavailable;
  }

  /// Whether [password] opens each of [driveIds]: drives this device holds
  /// no key for, which a change can't write. True: it is their password,
  /// and they must be unlocked before it changes. False: they use another.
  /// Null when it couldn't be told.
  Future<Map<String, bool?>> opensLocked({
    required Wallet wallet,
    required String password,
    required Iterable<String> driveIds,
  }) async {
    final owner = await wallet.getAddress();
    // The newest records: another device may have changed a drive to this
    // password since the listing was read.
    _records.refresh();
    final opens = <String, bool?>{};
    for (final driveId in driveIds) {
      try {
        opens[driveId] = await _opens(wallet, owner, driveId, password);
      } catch (e) {
        logger.w('Could not try the password on $driveId: $e');
        opens[driveId] = null;
      }
    }
    return opens;
  }

  /// [opensLocked] for one drive. Its own function so that loop needs no
  /// `continue` inside its `try`: see test/dart2js_try_exit_guard_test.dart.
  Future<bool?> _opens(
    Wallet wallet,
    String owner,
    String driveId,
    String password,
  ) async {
    final latest = await _arweave.getLatestDriveTx(driveId, owner);
    if (latest == null) return null;
    final data = await _arweave.getEntityDataBytes(latest.id);
    final tried = await _unlocker.tryPassword(
      wallet: wallet,
      driveTx: latest,
      data: data,
      password: password,
    );
    return switch (tried.failure) {
      null => true,
      DriveUnlockFailure.wrongPassword ||
      DriveUnlockFailure.passwordChanged ||
      DriveUnlockFailure.notTried =>
        false,
      _ => null,
    };
  }

  /// Whether a change of [driveIds] to [newPassword] may start: false when
  /// one of them has a change to another password saved, which must finish
  /// first, or every drive would not end on one password. Null when a saved
  /// change couldn't be checked.
  Future<bool?> savedChangesAllow({
    required Wallet wallet,
    required SecretKey? profileKey,
    required String newPassword,
    required List<String> driveIds,
  }) async {
    final owner = await wallet.getAddress();
    for (final driveId in driveIds) {
      final saved = await _driveDao.keyChange(driveId, profileKey: profileKey);
      if (saved == null) continue;
      final same = await _makesKeyOf(saved, newPassword, wallet, owner);
      if (same != true) return same;
    }
    return true;
  }

  /// Continues every change saved on this device: at sign-in and before
  /// each sync, so a record that arrived is acted on before the sync finds
  /// it. Without [mayAskWallet] (a sync nobody started), a browser wallet is
  /// never asked to sign: such a change only checks for its record.
  ///
  /// [askedFor]: the person asked (Finish), so a record whose post failed
  /// is posted again now, as Try again would, rather than after the hour.
  /// Never one known posted.
  Future<Map<String, DriveKeyChangeResult>> resume({
    required Wallet wallet,
    required SecretKey? profileKey,
    bool mayAskWallet = true,
    bool askedFor = false,
  }) async {
    if (!_ownsDatabase()) return const {};
    // Before anything is awaited: a sign-out during the read ends it.
    final session = DriveKeyArgon2id.generation;
    final changes = await _driveDao.keyChanges(profileKey: profileKey);
    if (changes.isEmpty) return const {};
    final owner = await wallet.getAddress();
    _records.refresh();
    return {
      for (final listed in changes)
        // Already being worked on (the person's own change, say): a sync
        // never waits on it, and looks again on a later pass.
        listed.driveId: _running.containsKey(listed.driveId)
            ? DriveKeyChangeResult.waiting
            : await _once(listed.driveId, () async {
                await debugInResumeSlot?.call(listed.driveId);
                // Read again in the drive's slot: another call may have finished
                // or given up this change since the list was read.
                final change = await _driveDao.keyChange(listed.driveId,
                    profileKey: profileKey);
                if (change == null) {
                  return _gone(listed.driveId, listed.key.id, profileKey);
                }
                // A sync waits on this: what is on Arweave now is checked, and
                // a record not there yet is looked for on a later pass.
                return _continue(change, wallet, owner, profileKey,
                    mayAskWallet: mayAskWallet,
                    askedFor: askedFor,
                    readBackWaits: const [],
                    session: session);
              }),
    };
  }

  /// Each drive's change and who the person chose to pay for it (the
  /// `x-paid-by` headers of the cost they reviewed), with the session it
  /// was chosen in: a resume in that session posts with the same headers.
  /// Memory only: after a reload a resume posts with the signer's own
  /// credits, and Try again in the change dialog reviews the cost again.
  final _reviewedPayer =
      <String, ({int session, Map<String, String> headers})>{};

  /// Called in [resume], in a drive's slot before its change is read again.
  @visibleForTesting
  Future<void> Function(String driveId)? debugInResumeSlot;

  /// [run] in [driveId]'s slot once any other change of it has finished:
  /// a change asked for never takes the result of another one.
  Future<DriveKeyChangeResult> _ownTurn(
    String driveId,
    Future<DriveKeyChangeResult> Function() run,
  ) async {
    for (var other = _running[driveId];
        other != null;
        other = _running[driveId]) {
      await other;
    }
    return _once(driveId, run);
  }

  Future<DriveKeyChangeResult> _once(
    String driveId,
    Future<DriveKeyChangeResult> Function() run,
  ) {
    final running = _running[driveId];
    if (running != null) return running;
    final started = () async {
      try {
        return await run();
      } catch (e, stackTrace) {
        // One drive's failure never hides the others' results.
        logger.e('Changing the password of $driveId failed', e, stackTrace);
        return DriveKeyChangeResult.unavailable;
      }
    }();
    _running[driveId] = started;
    return started.whenComplete(() => _running.remove(driveId));
  }

  /// Checks [driveId] and makes its change, without saving or sending it:
  /// the change to send, or what the drive came to when there is none.
  Future<_Prepared> _prepareOne({
    required String driveId,
    required Wallet wallet,
    required String owner,
    required SecretKey? profileKey,
    required String currentPassword,
    required String newPassword,
    required int session,
  }) async {
    final saved = await _driveDao.keyChange(driveId, profileKey: profileKey);
    if (saved != null) {
      return switch (await _makesKeyOf(saved, newPassword, wallet, owner)) {
        true => _Prepared.saved(saved),
        false => const _Prepared.settled(DriveKeyChangeResult.inProgress),
        null => const _Prepared.settled(DriveKeyChangeResult.unavailable),
      };
    }
    if (_isReadOnly?.call(driveId) ?? false) {
      return const _Prepared.settled(DriveKeyChangeResult.readOnly);
    }

    final TransactionCommonMixin driveTx;
    final Uint8List data;
    try {
      final latest = await _arweave.getLatestDriveTx(driveId, owner);
      if (latest == null) {
        return const _Prepared.settled(DriveKeyChangeResult.unavailable);
      }
      driveTx = latest;
      data = await _arweave.getEntityDataBytes(driveTx.id);
    } catch (e) {
      logger.w('Could not read $driveId to change its password: $e');
      return const _Prepared.settled(DriveKeyChangeResult.unavailable);
    }

    // The current password, proven on this drive's newest records.
    final current = await _unlocker.tryPassword(
      wallet: wallet,
      driveTx: driveTx,
      data: data,
      password: currentPassword,
    );
    switch (current.failure) {
      case null:
        break;
      case DriveUnlockFailure.wrongPassword:
      case DriveUnlockFailure.passwordChanged:
        // Already changed to the new one, as by a sync finishing a change
        // before Try again: nothing left to do.
        final already = await _unlocker.tryPassword(
          wallet: wallet,
          driveTx: driveTx,
          data: data,
          password: newPassword,
        );
        if (already.failure != null) {
          return const _Prepared.settled(DriveKeyChangeResult.otherPassword);
        }
        // Done only if the new password makes the current key: with keys
        // held here, a password the drive had before opens it too.
        final ring = already.ring;
        if (ring == null) {
          return const _Prepared.settled(DriveKeyChangeResult.otherPassword);
        }
        return _Prepared.settled(switch (await _makesKey(
            driveId, ring.current, newPassword, wallet, owner)) {
          true =>
            await _adopt(driveId, driveTx, already, owner, profileKey, session)
                ? DriveKeyChangeResult.done
                : DriveKeyChangeResult.unavailable,
          false => DriveKeyChangeResult.otherPassword,
          null => DriveKeyChangeResult.unavailable,
        });
      case DriveUnlockFailure.notTried:
        return const _Prepared.settled(DriveKeyChangeResult.otherPassword);
      case DriveUnlockFailure.unavailable:
      case DriveUnlockFailure.walletDeclined:
      case DriveUnlockFailure.walletFailed:
        return const _Prepared.settled(DriveKeyChangeResult.unavailable);
    }
    // A record the current password doesn't open: the ring isn't whole.
    if (current.unopenedRecords.isNotEmpty) {
      // Keys nothing here uses yet: another device's change, under way (an
      // older one is an orphan, left out when read). Not a dead end: once
      // it finishes, or within the hour, a change goes ahead.
      final inUse = await _driveDao.keyIdsInUse(driveId);
      return _Prepared.settled(
          current.unopenedRecords.values.any(inUse.contains)
              ? DriveKeyChangeResult.readOnly
              : DriveKeyChangeResult.superseded);
    }

    // The new password must make no key the drive had: one that opens it
    // now, or opens what it was, is a password it had.
    final reused = await _unlocker.tryPassword(
      wallet: wallet,
      driveTx: driveTx,
      data: data,
      password: newPassword,
    );
    switch (reused.failure) {
      case DriveUnlockFailure.wrongPassword:
        break;
      case null:
        // Opened: by being the drive's password now (done already, as when
        // a change finished in another tab), or, with keys held on this
        // device, by opening one of its earlier records (a password it had).
        final ring = reused.ring;
        // A drive never changed has one key: the current password's, so the
        // new one is the same password.
        final isCurrent = ring != null &&
            ring.keys.length > 1 &&
            await _makesKey(
                    driveId, ring.current, newPassword, wallet, owner) ==
                true;
        if (!isCurrent) {
          return const _Prepared.settled(DriveKeyChangeResult.reusedPassword);
        }
        return _Prepared.settled(
            await _adopt(driveId, driveTx, reused, owner, profileKey, session)
                ? DriveKeyChangeResult.done
                : DriveKeyChangeResult.unavailable);
      case DriveUnlockFailure.passwordChanged:
        return const _Prepared.settled(DriveKeyChangeResult.reusedPassword);
      case DriveUnlockFailure.notTried:
      case DriveUnlockFailure.unavailable:
      case DriveUnlockFailure.walletDeclined:
      case DriveUnlockFailure.walletFailed:
        return const _Prepared.settled(DriveKeyChangeResult.unavailable);
    }

    final ring = current.ring ??
        DriveKeyRing.original(await current.key!.key.extractBytes());
    final original = ring.byId(originalDriveKeyId);
    if (original == null) {
      return const _Prepared.settled(DriveKeyChangeResult.readOnly);
    }
    // Opened, the ring may hold keys this device already had: the password
    // itself must make the current one, not only an earlier one.
    if (ring.current.id != originalDriveKeyId) {
      switch (await _makesKey(
          driveId, ring.current, currentPassword, wallet, owner)) {
        case true:
          break;
        case false:
          return const _Prepared.settled(DriveKeyChangeResult.otherPassword);
        case null:
          return const _Prepared.settled(DriveKeyChangeResult.unavailable);
      }
    }

    final signed =
        await _unlocker.v2SignatureFor(wallet: wallet, driveId: driveId);
    final signature = signed.signature;
    if (signature == null) {
      return const _Prepared.settled(DriveKeyChangeResult.unavailable);
    }

    final Uint8List stretched;
    try {
      stretched = await _argon2id.stretch(newPassword, owner);
    } on DrivePasswordHashException catch (e) {
      logger.w('Could not hash the new password for $driveId: $e');
      return const _Prepared.settled(DriveKeyChangeResult.unavailable);
    }

    final key = await DriveKeyVersions.key(
      stretched: stretched,
      walletSignature: signature,
      driveId: driveId,
      keyId: DriveKeyVersions.newKeyId(),
    );
    final record = await DriveKeyVersions.seal(
      driveId: driveId,
      key: key,
      // Every key the drive had, the original first.
      earlier: [
        original,
        for (final k in ring.keys)
          if (k.id != originalDriveKeyId) k,
      ],
    );

    return _Prepared.made(DriveKeyChangeInProgress(
      driveId: driveId,
      key: key,
      record: record,
      step: DriveKeyChangeStep.saved,
      createdAt: _now(),
    ));
  }

  Future<DriveKeyChangeResult> _continue(
    DriveKeyChangeInProgress saved,
    Wallet wallet,
    String owner,
    SecretKey? profileKey, {
    bool mayAskWallet = true,
    Map<String, String> headers = const {},
    bool askedFor = false,
    bool reviewed = false,
    List<Duration>? readBackWaits,
    int? session,
  }) async {
    var change = saved;
    final driveId = change.driveId;
    // A sign-out from here on ends this change's work: it never posts or
    // writes with the keys of the account signed out.
    final startedIn = session ?? DriveKeyArgon2id.generation;
    // Who pays, as the person reviewed it: kept for this change's later
    // posts in this session (a sync resuming it), and used by them.
    if (reviewed) {
      _reviewedPayer[driveId] = (session: startedIn, headers: headers);
    } else if (_reviewedPayer[driveId] case final payer?
        when payer.session == startedIn) {
      headers = payer.headers;
    }
    void stillSignedIn() {
      if (startedIn != DriveKeyArgon2id.generation) {
        throw const _SignedOut();
      }
    }

    if (_isReadOnly?.call(driveId) ?? false) {
      return DriveKeyChangeResult.readOnly;
    }
    // What the record carries, from the saved bytes: no network needed.
    final sealedFor = await _openSaved(change);
    if (sealedFor == null) {
      // A saved record its own key doesn't open: damaged on this device.
      logger.e('The saved password change of $driveId does not open');
      await _driveDao.deleteKeyChange(driveId);
      return DriveKeyChangeResult.unavailable;
    }
    // A browser wallet asks before it signs: a sync nobody started never
    // makes it ask. Such a change goes on when the person acts.
    final maySign = mayAskWallet || wallet is! ArConnectWallet;

    if (change.step != DriveKeyChangeStep.confirmed) {
      final ({OpenedDriveKeyRecord? opened, bool movedOn}) look;
      try {
        // Posted before a reload, or a post whose answer was lost.
        look = await _look(change, owner, sealedFor);
      } on DriveKeyRecordsUnreadException catch (e) {
        logger.w('Could not look for the new record of $driveId: $e');
        return DriveKeyChangeResult.unavailable;
      }

      if (look.opened == null) {
        // Changed elsewhere since this was saved: posting it now would
        // fork the drive's keys. Given up; nothing was written under it.
        if (look.movedOn) return _giveUp(driveId);

        // Tried within the hour: a post whose answer was lost may still be
        // on its way. Only the person asking again posts it sooner, and
        // never once it is known posted.
        final postedAt = change.postedAt;
        final recent =
            postedAt != null && _now().difference(postedAt) < _repostAfter;
        if (recent && (change.step == DriveKeyChangeStep.posted || !askedFor)) {
          return DriveKeyChangeResult.waiting;
        }
        if (!maySign) return DriveKeyChangeResult.waiting;

        // Detached, or replaced, since it was saved: never sent.
        if (!await _isPending(driveId, change.key.id)) {
          return DriveKeyChangeResult.unavailable;
        }
        // Kept before sending: if the answer is lost, the attempt is known.
        final attempted = _now();
        if (!await _driveDao.setKeyChangeStep(driveId, change.step,
            postedAt: attempted)) {
          return DriveKeyChangeResult.unavailable;
        }
        change = change.copyWith(postedAt: attempted);

        final String txId;
        try {
          stillSignedIn();
          txId = await _poster.postRecord(change, wallet, headers: headers);
        } on _SignedOut {
          return DriveKeyChangeResult.unavailable;
        } on DriveReadOnlyException {
          return DriveKeyChangeResult.readOnly;
        } catch (e) {
          logger.w('Could not post the new record of $driveId: $e');
          return DriveKeyChangeResult.notPosted;
        }
        final postedNow = _now();
        // Gone meanwhile (detached, signed out): nothing left to finish.
        if (!await _driveDao.setKeyChangeStep(
            driveId, DriveKeyChangeStep.posted,
            recordTxId: txId, postedAt: postedNow)) {
          return DriveKeyChangeResult.unavailable;
        }
        change = change.copyWith(
          step: DriveKeyChangeStep.posted,
          recordTxId: txId,
          postedAt: postedNow,
        );

        OpenedDriveKeyRecord? opened;
        for (final wait in readBackWaits ?? _readBackWaits) {
          await _sleep(wait);
          try {
            opened = (await _look(change, owner, sealedFor)).opened;
          } on DriveKeyRecordsUnreadException catch (e) {
            logger.w('Could not read back the new record of $driveId: $e');
          }
          if (opened != null) break;
        }
        if (opened == null) return DriveKeyChangeResult.waiting;
      }

      await _driveDao.setKeyChangeStep(driveId, DriveKeyChangeStep.confirmed);
      change = change.copyWith(step: DriveKeyChangeStep.confirmed);
    }

    if (!maySign) return DriveKeyChangeResult.waiting;

    // Read back. Before the new key becomes current, the records are
    // looked at once more: a change made elsewhere since, whose record
    // doesn't know this key, would make two current keys.
    try {
      if ((await _look(change, owner, sealedFor)).movedOn) {
        return _giveUp(driveId);
      }
      await _switchTo(
        driveId,
        DriveKeyRing.stored(current: change.key, earlier: sealedFor.earlier),
        wallet: wallet,
        owner: owner,
        profileKey: profileKey,
        headers: headers,
        stillSignedIn: stillSignedIn,
      );
    } on _SignedOut {
      return DriveKeyChangeResult.unavailable;
    } on _ChangeGone {
      // Detached, forgotten or finished elsewhere meanwhile: nothing to do.
      return DriveKeyChangeResult.unavailable;
    } on _ChangedElsewhere {
      return _giveUp(driveId);
    } catch (e) {
      // The record is on Arweave: the next visit writes the entry.
      logger.w('Could not write $driveId under its new key: $e');
      return DriveKeyChangeResult.waiting;
    }
    await _driveDao.deleteKeyChange(driveId);
    return DriveKeyChangeResult.done;
  }

  Future<DriveKeyChangeResult> _giveUp(String driveId) async {
    logger.w('The password of $driveId was changed elsewhere; this '
        'device\'s change is given up');
    await _driveDao.deleteKeyChange(driveId);
    return DriveKeyChangeResult.superseded;
  }

  /// [change]'s record as it is on Arweave, opened, or null when it isn't
  /// there yet (only one with the saved bytes counts); and whether the
  /// drive has a record of a key [sealedFor] doesn't list, other than this
  /// change's own: a change made elsewhere since this one was saved.
  Future<({OpenedDriveKeyRecord? opened, bool movedOn})> _look(
    DriveKeyChangeInProgress change,
    String owner,
    OpenedDriveKeyRecord sealedFor,
  ) async {
    _records.refresh();
    final posted = await _records.recordsOf(owner, change.driveId);
    final known = {for (final k in sealedFor.earlier) k.id, change.key.id};
    // Two devices that change one password at once, from the same keys:
    // the greater Drive-Key-Id wins, as docs/ArweaveFS.md picks the current
    // key, the same on both, so one of them finishes. Only once this
    // change's record is posted, and only against a key not yet in use:
    // one another device has switched to is a change made elsewhere.
    // Posted: answered, or listed though its answer was lost.
    final isPosted = change.recordTxId != null ||
        posted.any((r) =>
            r.sealed.keyId == change.key.id &&
            _same(r.sealed.iv, change.record.iv) &&
            _same(r.sealed.data, change.record.data));
    final inUse = isPosted
        ? await _driveDao.keyIdsInUse(change.driveId)
        : const <String>{};
    bool beaten(PostedDriveKeyRecord r) =>
        isPosted &&
        !inUse.contains(r.sealed.keyId) &&
        r.sealed.keyId.compareTo(change.key.id) < 0;
    final movedOn =
        posted.any((r) => !known.contains(r.sealed.keyId) && !beaten(r));
    for (final record in posted) {
      if (record.sealed.keyId != change.key.id ||
          !_same(record.sealed.iv, change.record.iv) ||
          !_same(record.sealed.data, change.record.data)) {
        continue;
      }
      try {
        return (
          opened: await DriveKeyVersions.open(
            driveId: change.driveId,
            key: change.key,
            iv: record.sealed.iv,
            data: record.sealed.data,
          ),
          movedOn: movedOn,
        );
      } on DriveKeyRecordException {
        continue;
      }
    }
    return (opened: null, movedOn: movedOn);
  }

  Future<OpenedDriveKeyRecord?> _openSaved(
      DriveKeyChangeInProgress change) async {
    try {
      return await DriveKeyVersions.open(
        driveId: change.driveId,
        key: change.key,
        iv: change.record.iv,
        data: change.record.data,
      );
    } on DriveKeyRecordException {
      return null;
    }
  }

  /// Whether [password] makes [change]'s new key: the change it would
  /// start is the one already saved.
  Future<bool?> _makesKeyOf(
    DriveKeyChangeInProgress change,
    String password,
    Wallet wallet,
    String owner,
  ) =>
      _makesKey(change.driveId, change.key, password, wallet, owner);

  /// Whether [password] makes [version], a key of [driveId] from a change;
  /// null when that couldn't be worked out.
  Future<bool?> _makesKey(
    String driveId,
    DriveKeyVersion version,
    String password,
    Wallet wallet,
    String owner,
  ) async {
    final signature =
        (await _unlocker.v2SignatureFor(wallet: wallet, driveId: driveId))
            .signature;
    if (signature == null) return null;
    final Uint8List stretched;
    try {
      stretched = await _argon2id.stretch(password, owner);
    } on DrivePasswordHashException {
      return null;
    }
    final key = await DriveKeyVersions.key(
      stretched: stretched,
      walletSignature: signature,
      driveId: driveId,
      keyId: version.id,
    );
    return _same(key.bytes, version.bytes);
  }

  /// The new key becomes the drive's current key, on this device and on
  /// Arweave: its entry is written under it, so an app that doesn't know key
  /// versions shows the drive as locked.
  ///
  /// The entry written is the drive's newest one on Arweave, read with the
  /// ring, so a rename made elsewhere is carried over, never undone.
  Future<void> _switchTo(
    String driveId,
    DriveKeyRing ring, {
    required Wallet wallet,
    required String owner,
    required SecretKey? profileKey,
    required Map<String, String> headers,
    required void Function() stillSignedIn,
  }) async {
    final latest = await _arweave.getLatestDriveTx(driveId, owner);
    if (latest == null) throw StateError('the drive was not found');
    // Written under a key this change doesn't know: another device switched
    // first. This change gives up rather than fork the drive.
    final latestKeyId = latest.getTag(driveKeyIdTag) ?? originalDriveKeyId;
    if (ring.byId(latestKeyId.toLowerCase()) == null) {
      throw const _ChangedElsewhere();
    }
    final data = await _arweave.getEntityDataBytes(latest.id);
    DriveEntity? newest;
    DriveKeyVersion? openedWith;
    for (final k in ring.inTrialOrder(latest.getTag(driveKeyIdTag))) {
      newest = await _unlocker.openWithKey(
          latest, data, DriveKey(SecretKey(k.bytes), true));
      if (newest != null) {
        openedWith = k;
        break;
      }
    }
    if (newest == null) throw StateError('no key on the ring opens the drive');

    final key = DriveKey(SecretKey(ring.current.bytes), true);
    final DriveEntity entity;
    if (openedWith?.id == ring.current.id) {
      // Already written under the new key (a post whose local writes
      // failed): that entry is the one kept, not posted again.
      entity = newest;
    } else {
      entity = _entryUnder(driveId, newest, ring);
      if (!await _isPending(driveId, ring.current.id)) {
        throw const _ChangeGone();
      }
      stillSignedIn();
      entity.txId =
          await _poster.postDrive(entity, key.key, wallet, headers: headers);
      entity.ownerAddress = owner;
    }

    // Only once the entry is posted does the new key become the one writes
    // use. One transaction, checked inside it: a detach or sign-out's wipe
    // lands wholly before (nothing is written) or after.
    // Memory doesn't roll back with the transaction: what it held is put
    // back if the writes fail, so a retry finds the new keys new again
    // (and reads the history with them).
    ({DriveKey? key, DriveKeyRing? ring})? held;
    final bool wrote;
    try {
      wrote = await _driveDao.transaction(() async {
        if (!await _isPending(driveId, ring.current.id)) return false;
        stillSignedIn();
        // Read here, in the transaction: a Forget can't move the key
        // between this read and the writes below.
        held = await _driveDao.driveKeyMemory(driveId);
        // In memory first: the row write below stores the whole ring with the
        // key, or nothing on disk for a drive kept for this session.
        await _driveDao.putDriveKeyInMemory(driveID: driveId, driveKey: key);
        await _driveDao.putDriveKeyRing(driveId: driveId, ring: ring);
        await _driveDao.writeDriveEntity(
          name: entity.name!,
          entity: entity,
          driveKey: key,
          profileKey: profileKey,
        );
        await _driveDao.insertDriveRevision(entity.toRevisionCompanion(
          performedAction: RevisionAction.rename,
        ));
        await debugInSwitch?.call(driveId);
        // The device must now write with the new key; if it kept the old one
        // (an earlier key it couldn't read), nothing here is kept.
        final now =
            await _driveDao.getDriveKeyRing(driveId, profileKey: profileKey);
        if (now == null || !_same(now.current.bytes, ring.current.bytes)) {
          throw StateError('the new key did not become current on this device');
        }
        return true;
      });
    } catch (_) {
      bool signedIn() {
        try {
          stillSignedIn();
          return true;
        } on _SignedOut {
          return false;
        }
      }

      // Signed out meanwhile: nothing of this account goes back, and what
      // the writes put in memory after the clear goes too.
      final before = held;
      if (before == null) {
        // Failed before anything went into memory.
      } else if (signedIn()) {
        await _driveDao.restoreDriveKeyMemory(driveId, before,
            onlyIf: signedIn);
      } else {
        await _driveDao.dropDriveKeyFromMemory(driveId);
      }
      rethrow;
    }
    if (!wrote) throw const _ChangeGone();
    try {
      stillSignedIn();
    } on _SignedOut {
      // Signed out as the keys went into memory: none of them stays.
      await _driveDao.dropDriveKeyFromMemory(driveId);
      rethrow;
    }
  }

  /// The drive already uses the new password (another device or a sync
  /// changed it): what that password [opened] becomes the key this device
  /// writes with, as an Unlock makes it, so "done" means every later write
  /// uses the new key. Nothing is posted. False if it couldn't be written,
  /// or the drive or the session went meanwhile.
  ///
  /// Also false while [driveTx], the drive's newest entry, is under an
  /// earlier key: that change isn't finished (the other device has yet to
  /// post its entry), so this one isn't done either. Try again settles it
  /// once that entry is posted, or once the record is an orphan.
  Future<bool> _adopt(
    String driveId,
    TransactionCommonMixin driveTx,
    DriveKeyAttempt opened,
    String owner,
    SecretKey? profileKey,
    int session,
  ) async {
    final current = opened.ring?.current.id;
    final entryKeyId =
        (driveTx.getTag(driveKeyIdTag) ?? originalDriveKeyId).toLowerCase();
    if (current == null || entryKeyId != current) {
      logger.i('$driveId: the change to this password is not finished');
      return false;
    }
    final key = opened.key!;
    final entity = opened.entity!..ownerAddress = owner;
    bool signedIn() => session == DriveKeyArgon2id.generation;
    ({DriveKey? key, DriveKeyRing? ring})? held;
    try {
      final wrote = await _driveDao.transaction(() async {
        if (!signedIn() ||
            await _driveDao.driveById(driveId: driveId).getSingleOrNull() ==
                null) {
          return false;
        }
        held = await _driveDao.driveKeyMemory(driveId);
        await _driveDao.putDriveKeyInMemory(driveID: driveId, driveKey: key);
        final ring = opened.ring;
        if (ring != null) {
          await _driveDao.putDriveKeyRing(driveId: driveId, ring: ring);
        }
        await _driveDao.writeDriveEntity(
          name: entity.name!,
          entity: entity,
          driveKey: key,
          profileKey: profileKey,
        );
        final now =
            await _driveDao.getDriveKeyRing(driveId, profileKey: profileKey);
        final keyBytes = await key.key.extractBytes();
        if (now == null || !_same(now.current.bytes, keyBytes)) {
          throw StateError('the new key did not become current on this device');
        }
        return true;
      });
      if (wrote && !signedIn()) {
        await _driveDao.dropDriveKeyFromMemory(driveId);
        return false;
      }
      return wrote;
    } catch (e) {
      logger.w('Could not take up the new key of $driveId: $e');
      final before = held;
      if (before == null) {
        // Failed before anything went into memory.
      } else if (signedIn()) {
        await _driveDao.restoreDriveKeyMemory(driveId, before,
            onlyIf: signedIn);
      } else {
        await _driveDao.dropDriveKeyFromMemory(driveId);
      }
      return false;
    }
  }

  /// Called in [_switchTo]'s transaction, after its writes.
  @visibleForTesting
  Future<void> Function(String driveId)? debugInSwitch;

  /// Whether [driveId] is still attached, with this change, to [keyId],
  /// still saved.
  Future<bool> _isPending(String driveId, String keyId) async =>
      await _driveDao.keyChangeKeyId(driveId) == keyId &&
      await _driveDao.driveById(driveId: driveId).getSingleOrNull() != null;

  /// The drive's entry as [newest] has it, written under [ring]'s current
  /// key.
  DriveEntity _entryUnder(
      String driveId, DriveEntity newest, DriveKeyRing ring) {
    return DriveEntity(
      id: driveId,
      name: newest.name,
      rootFolderId: newest.rootFolderId,
      privacy: DrivePrivacyTag.private,
      authMode: DriveAuthModeTag.password,
      isHidden: newest.isHidden,
      signatureType: newest.signatureType,
    )
      ..customJsonMetadata = newest.customJsonMetadata
      ..customGqlTags = newest.customGqlTags
      ..driveKeyId = ring.current.id
      ..createdAt = _now();
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// What preparing one drive's change came to: [change] to send, or
/// [settled] when there is nothing to send.
class _Prepared {
  const _Prepared.settled(DriveKeyChangeResult this.settled)
      : change = null,
        alreadySaved = false;

  /// A new change, not saved yet.
  const _Prepared.made(DriveKeyChangeInProgress this.change)
      : settled = null,
        alreadySaved = false;

  /// The same change, saved earlier on this device.
  const _Prepared.saved(DriveKeyChangeInProgress this.change)
      : settled = null,
        alreadySaved = true;

  final DriveKeyChangeResult? settled;
  final DriveKeyChangeInProgress? change;
  final bool alreadySaved;
}

/// The account signed out while a change was working.
class _SignedOut implements Exception {
  const _SignedOut();
}

/// The change's drive was detached, or the change finished or was dropped,
/// while it was working.
class _ChangeGone implements Exception {
  const _ChangeGone();
}

/// The drive was switched to a key this change doesn't know.
class _ChangedElsewhere implements Exception {
  const _ChangedElsewhere();
}
