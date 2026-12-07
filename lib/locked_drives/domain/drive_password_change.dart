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
    // right before signing.
    _arweave.refuseReadOnlyDrive(change.driveId);
    final version = (await PackageInfo.fromPlatform()).version;
    if (_turbo.useTurboUpload) {
      final item = DataItem.withBlobData(data: change.record.data);
      addDriveKeyRecordTags(item, change, appVersion: version);
      item.setOwner(await wallet.getOwner());
      await item.sign(ArweaveSigner(wallet));
      await _turbo.postDataItem(
          dataItem: item, wallet: wallet, headers: headers);
      return item.id;
    }
    final unsigned = Transaction.withBlobData(data: change.record.data);
    addDriveKeyRecordTags(unsigned, change, appVersion: version);
    final tx = await _arweave.client.transactions.prepare(unsigned, wallet);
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
/// makes none of its keys, make the new key and seal the record, **save the
/// change on this device**, post the record, **read it back and open it**,
/// and only then write the drive's entry under the new key. Until the read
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
  /// [newPassword] must already pass the strong-password rules.
  Future<Map<String, DriveKeyChangeResult>> change({
    required Wallet wallet,
    required SecretKey? profileKey,
    required String currentPassword,
    required String newPassword,
    required List<String> driveIds,
    Map<String, String> headers = const {},
  }) async {
    if (!_ownsDatabase()) {
      return {for (final id in driveIds) id: DriveKeyChangeResult.otherTab};
    }
    final owner = await wallet.getAddress();
    // The newest records first: a change never starts from a stale ring.
    _records.refresh();
    return {
      for (final driveId in driveIds)
        driveId: await _once(
          driveId,
          () => _changeOne(
            driveId: driveId,
            wallet: wallet,
            owner: owner,
            profileKey: profileKey,
            currentPassword: currentPassword,
            newPassword: newPassword,
            headers: headers,
          ),
        ),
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
  Future<Map<String, DriveKeyChangeResult>> resume({
    required Wallet wallet,
    required SecretKey? profileKey,
    bool mayAskWallet = true,
  }) async {
    if (!_ownsDatabase()) return const {};
    final changes = await _driveDao.keyChanges(profileKey: profileKey);
    if (changes.isEmpty) return const {};
    final owner = await wallet.getAddress();
    _records.refresh();
    return {
      for (final change in changes)
        change.driveId: await _once(
          change.driveId,
          () => _continue(change, wallet, owner, profileKey,
              mayAskWallet: mayAskWallet),
        ),
    };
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

  Future<DriveKeyChangeResult> _changeOne({
    required String driveId,
    required Wallet wallet,
    required String owner,
    required SecretKey? profileKey,
    required String currentPassword,
    required String newPassword,
    required Map<String, String> headers,
  }) async {
    final saved = await _driveDao.keyChange(driveId, profileKey: profileKey);
    if (saved != null) {
      return switch (await _makesKeyOf(saved, newPassword, wallet, owner)) {
        true =>
          await _continue(saved, wallet, owner, profileKey, headers: headers),
        false => DriveKeyChangeResult.inProgress,
        null => DriveKeyChangeResult.unavailable,
      };
    }
    if (_isReadOnly?.call(driveId) ?? false) {
      return DriveKeyChangeResult.readOnly;
    }

    final TransactionCommonMixin driveTx;
    final Uint8List data;
    try {
      final latest = await _arweave.getLatestDriveTx(driveId, owner);
      if (latest == null) return DriveKeyChangeResult.unavailable;
      driveTx = latest;
      data = await _arweave.getEntityDataBytes(driveTx.id);
    } catch (e) {
      logger.w('Could not read $driveId to change its password: $e');
      return DriveKeyChangeResult.unavailable;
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
        return already.failure == null
            ? DriveKeyChangeResult.done
            : DriveKeyChangeResult.otherPassword;
      case DriveUnlockFailure.notTried:
        return DriveKeyChangeResult.otherPassword;
      case DriveUnlockFailure.unavailable:
      case DriveUnlockFailure.walletDeclined:
      case DriveUnlockFailure.walletFailed:
        return DriveKeyChangeResult.unavailable;
    }
    // A record the current password doesn't open: the ring isn't whole.
    if (current.unopenedRecords.isNotEmpty) {
      return DriveKeyChangeResult.readOnly;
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
        return isCurrent
            ? DriveKeyChangeResult.done
            : DriveKeyChangeResult.reusedPassword;
      case DriveUnlockFailure.passwordChanged:
        return DriveKeyChangeResult.reusedPassword;
      case DriveUnlockFailure.notTried:
      case DriveUnlockFailure.unavailable:
      case DriveUnlockFailure.walletDeclined:
      case DriveUnlockFailure.walletFailed:
        return DriveKeyChangeResult.unavailable;
    }

    final ring = current.ring ??
        DriveKeyRing.original(await current.key!.key.extractBytes());
    final original = ring.byId(originalDriveKeyId);
    if (original == null) return DriveKeyChangeResult.readOnly;

    final signed =
        await _unlocker.v2SignatureFor(wallet: wallet, driveId: driveId);
    final signature = signed.signature;
    if (signature == null) return DriveKeyChangeResult.unavailable;

    final Uint8List stretched;
    try {
      stretched = await _argon2id.stretch(newPassword, owner);
    } on DrivePasswordHashException catch (e) {
      logger.w('Could not hash the new password for $driveId: $e');
      return DriveKeyChangeResult.unavailable;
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

    final change = DriveKeyChangeInProgress(
      driveId: driveId,
      key: key,
      record: record,
      step: DriveKeyChangeStep.saved,
      createdAt: _now(),
    );
    // Before anything is sent.
    await _driveDao.saveKeyChange(change, profileKey: profileKey);
    return _continue(change, wallet, owner, profileKey, headers: headers);
  }

  Future<DriveKeyChangeResult> _continue(
    DriveKeyChangeInProgress saved,
    Wallet wallet,
    String owner,
    SecretKey? profileKey, {
    bool mayAskWallet = true,
    Map<String, String> headers = const {},
  }) async {
    var change = saved;
    final driveId = change.driveId;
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

        final postedAt = change.postedAt;
        if (change.step == DriveKeyChangeStep.posted &&
            postedAt != null &&
            _now().difference(postedAt) < _repostAfter) {
          return DriveKeyChangeResult.waiting;
        }
        if (!maySign) return DriveKeyChangeResult.waiting;

        final String txId;
        try {
          txId = await _poster.postRecord(change, wallet, headers: headers);
        } on DriveReadOnlyException {
          return DriveKeyChangeResult.readOnly;
        } catch (e) {
          logger.w('Could not post the new record of $driveId: $e');
          return DriveKeyChangeResult.notPosted;
        }
        final postedNow = _now();
        await _driveDao.setKeyChangeStep(driveId, DriveKeyChangeStep.posted,
            recordTxId: txId, postedAt: postedNow);
        change = change.copyWith(
          step: DriveKeyChangeStep.posted,
          recordTxId: txId,
          postedAt: postedNow,
        );

        OpenedDriveKeyRecord? opened;
        for (final wait in _readBackWaits) {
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
      );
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
    final movedOn = posted.any((r) => !known.contains(r.sealed.keyId));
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
  }) async {
    final latest = await _arweave.getLatestDriveTx(driveId, owner);
    if (latest == null) throw StateError('the drive was not found');
    final data = await _arweave.getEntityDataBytes(latest.id);
    DriveEntity? newest;
    for (final k in ring.inTrialOrder(latest.getTag(driveKeyIdTag))) {
      newest = await _unlocker.openWithKey(
          latest, data, DriveKey(SecretKey(k.bytes), true));
      if (newest != null) break;
    }
    if (newest == null) throw StateError('no key on the ring opens the drive');

    final key = DriveKey(SecretKey(ring.current.bytes), true);
    // In memory first: the row write below stores the whole ring with the
    // key, or nothing on disk for a drive kept for this session.
    await _driveDao.putDriveKeyInMemory(driveID: driveId, driveKey: key);
    await _driveDao.putDriveKeyRing(driveId: driveId, ring: ring);

    final entity = DriveEntity(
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
    entity.txId =
        await _poster.postDrive(entity, key.key, wallet, headers: headers);
    entity.ownerAddress = owner;

    await _driveDao.writeDriveEntity(
      name: entity.name!,
      entity: entity,
      driveKey: key,
      profileKey: profileKey,
    );
    await _driveDao.insertDriveRevision(entity.toRevisionCompanion(
      performedAction: RevisionAction.rename,
    ));
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
