import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:collection/collection.dart' show IterableExtension;

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/entities/drive_signature.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/entities/entities.dart' hide Cipher;
import 'package:ardrive/locked_drives/domain/drive_password_info.dart';
import 'package:ardrive/locked_drives/domain/drive_password_order.dart';
import 'package:ardrive/locked_drives/domain/drive_unlock_session.dart';
import 'package:ardrive/locked_drives/domain/locked_drive.dart';
import 'package:ardrive/locked_drives/domain/user_drive_discovery.dart'
    show PrivateDriveVerdict;
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/locked_drives/domain/drive_key_records.dart';
import 'package:ardrive_crypto/ardrive_crypto.dart' show Cipher;
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart' hide Cipher;

/// Why a password, or a key, didn't open a drive.
enum DriveUnlockFailure {
  /// AES-GCM authentication failed: the key is wrong, so the password is.
  /// The only failure the app may call "Wrong password".
  wrongPassword,

  /// The wallet's prompt was cancelled: the user said no.
  walletDeclined,

  /// The wallet couldn't sign for another reason (it is locked, disconnected,
  /// or errored).
  walletFailed,

  /// Anything else: the drive's metadata or its signature record couldn't be
  /// read, or what decrypted couldn't be read as a drive.
  unavailable,

  /// Not tried: this device was told not to keep the drive's key ("Remember
  /// on this device" off, or "Forget on this device"), so it is not opened
  /// on its own. It stays locked until the person unlocks it.
  notTried,

  /// The drive's password was changed (it has `drive-key` records) and this
  /// password opens none of them, but it is the password the drive had
  /// before. [DriveKeyAttempt.originalKey] opens what was written then.
  passwordChanged,
}

/// One attempt to open a drive: the key and the drive it opened, or why not.
class DriveKeyAttempt {
  const DriveKeyAttempt.opened({
    required DriveKey this.key,
    required DriveEntity this.entity,
    this.passwordInfo,
    this.ring,
    this.unopenedRecords = const {},
  })  : failure = null,
        originalKey = null,
        originalEntity = null;

  const DriveKeyAttempt.failed(DriveUnlockFailure this.failure)
      : key = null,
        entity = null,
        passwordInfo = null,
        ring = null,
        unopenedRecords = const {},
        originalKey = null,
        originalEntity = null;

  /// [DriveUnlockFailure.passwordChanged]: not opened, and what the old
  /// password still opens.
  const DriveKeyAttempt.passwordChanged({
    required DriveKey this.originalKey,
    required DriveEntity this.originalEntity,
  })  : failure = DriveUnlockFailure.passwordChanged,
        key = null,
        entity = null,
        passwordInfo = null,
        ring = null,
        unopenedRecords = const {};

  /// Every key of the drive, when its password was ever changed: [key] is
  /// its current one. Null for a drive with no `drive-key` record.
  final DriveKeyRing? ring;

  /// Records of the drive this password didn't open. The drive is read-only
  /// while there are any. Transaction id to the key ID it names.
  final Map<String, String> unopenedRecords;

  List<String> get unopenedRecordTxIds => unopenedRecords.keys.toList();

  /// With [DriveUnlockFailure.passwordChanged]: the drive's original key and
  /// the drive as it was created, which that key opens.
  final DriveKey? originalKey;
  final DriveEntity? originalEntity;

  final DriveKey? key;

  /// The drive's newest metadata, decrypted with [key].
  final DriveEntity? entity;

  /// The password bytes that made [key], when a password did. Null when a key
  /// the device already held opened the drive.
  final List<int>? passwordInfo;

  final DriveUnlockFailure? failure;

  bool get opened => key != null;
}

/// The outcome of the unlock dialog: the drives it opened, or why the one
/// asked for stayed locked.
class DriveUnlockResult {
  const DriveUnlockResult.opened(this.openedDriveIds) : failure = null;

  const DriveUnlockResult.failed(DriveUnlockFailure this.failure)
      : openedDriveIds = const [];

  /// The drive asked for first, then any others the same password opened.
  final List<String> openedDriveIds;
  final DriveUnlockFailure? failure;

  bool get opened => openedDriveIds.isNotEmpty;
}

/// Thrown by [DriveUnlocker.openWithKey] when a drive's metadata
/// authenticated but can't be read as a drive: not a password problem.
class DriveUnreadableException implements Exception {
  const DriveUnreadableException(this.driveId);

  final String? driveId;

  @override
  String toString() => 'DriveUnreadableException($driveId)';
}

/// Whether [error], thrown by a wallet asked to sign, means the user said no.
///
/// Wallets report a cancelled prompt as an error with no shared type. Wander
/// throws "User cancelled the AuthRequest" when its popup is cancelled and
/// "User rejected the signature request" when a signature is refused
/// (`src/utils/auth/auth.constants.ts`, `signature.background.ts`); other
/// wallets say "User rejected the request" or "canceled". Only those words
/// count: a real failure such as "message port closed" or an aborted request
/// is reported as a wallet that couldn't sign, so the user is told.
bool isWalletCancellation(Object error) =>
    RegExp(r'cancel|reject', caseSensitive: false).hasMatch(error.toString());

/// How many new wallet prompts one pass over several drives may cost.
///
/// For a wallet that asks the user for every signature (Wander): a drive
/// whose signature is already held costs nothing; each one that isn't takes
/// one from here, and once it is spent the remaining drives are left locked
/// rather than prompted for. One per sign-in, discovery pass or unlock.
class WalletPromptBudget {
  WalletPromptBudget(this.remaining);

  /// How many prompts a pass may cost a prompting wallet.
  static const perPass = 3;

  int remaining;

  bool take() {
    if (remaining <= 0) return false;
    remaining--;
    return true;
  }
}

/// What became of asking the wallet to sign several drives in one approval.
/// See [DriveUnlocker.signInOneApproval].
enum DriveSignatureBatch {
  /// Nobody was asked: the wallet can't batch-sign, there were fewer than
  /// two drives to sign for, or the pass had no prompt left. Go on drive by
  /// drive.
  notAsked,

  /// Every drive's v2 signature is held now, each checked to be the one its
  /// drive key comes from.
  signed,

  /// The person said no, or chose not to wait for Wander. One cancel for
  /// every drive in it: each is marked declined and stays locked, and is not
  /// asked for again one by one.
  declined,

  /// Wander was asked, but the batch can't be used: it refused (a hardware
  /// wallet), failed, or some of its signatures weren't the ones drive keys
  /// come from. Any that were are kept. Go on drive by drive.
  unusable,
}

/// A private drive's newest metadata transaction and that metadata.
typedef DriveMetadata = ({TransactionCommonMixin tx, Uint8List data});

/// Whether [error], thrown while asking Wander, means the person said no:
/// they cancelled its prompt, or chose not to wait when it didn't answer.
bool _personDeclined(Object error) =>
    error is ArConnectUnavailableException || isWalletCancellation(error);

/// How many times the unlock dialog's metadata read is tried.
const unlockMaxRetries = 3;

/// Reads a drive key this device keeps for [driveId], or null.
typedef StoredDriveKeyReader = Future<DriveKey?> Function(String driveId);

/// Every key this device stored for a drive, its current one and the
/// earlier ones beside it ([DriveDao.getDriveKeyRing] with the device key).
typedef StoredDriveKeyRingReader = Future<DriveKeyRing?> Function(
    String driveId);

/// Opens private drives: finds a key, proves it on the drive's metadata, and
/// keeps it.
///
/// One rule everywhere: a key is kept - in memory, on the device, or used to
/// write anything - only once it has decrypted the drive's metadata. Deriving
/// a key proves nothing, because every password derives one.
class DriveUnlocker {
  DriveUnlocker({
    required ArDriveCrypto crypto,
    required ArweaveService arweave,
    required DriveDao driveDao,
    required DriveUnlockSession session,
    DriveKeyArgon2id? argon2id,
    DriveKeyRecordReader? keyRecords,
  })  : _crypto = crypto,
        _keyRecords = keyRecords,
        _arweave = arweave,
        _driveDao = driveDao,
        _session = session,
        _argon2id = argon2id ?? DriveKeyArgon2id();

  final ArDriveCrypto _crypto;
  final DriveKeyArgon2id _argon2id;

  /// Null where no drive can have had its password changed (tests of the
  /// keys before ArFS 0.17).
  final DriveKeyRecordReader? _keyRecords;
  final ArweaveService _arweave;
  final DriveDao _driveDao;
  final DriveUnlockSession _session;

  DriveUnlockSession get session => _session;

  /// Lists the account's `drive-key` records afresh the next time a drive
  /// needs them: at the start of a sync, and when the user acts.
  void refreshKeyRecords() {
    _keyRecords?.refresh();
    _foundStray.clear();
  }

  /// Sign-out: forgets the session and the account's key-record listing.
  void clear() {
    session.clear();
    _keyRecords?.clear();
    _foundStray.clear();
    _listedForWriteAt = null;
    _listingForWriteFailed.clear();
    _signOuts++;
  }

  /// Counts sign-outs: a write check begun before one changes nothing after.
  int _signOuts = 0;

  /// The most drives one approval signs for. Wander caps a batch at 200 KB
  /// of item data, about 9,000 drives; any past this go drive by drive.
  static const maxDrivesPerBatch = 2000;

  /// Gets the v2 wallet signatures of [driveIds] that the session doesn't
  /// hold yet in one Wander approval (`batchSignDataItem`), so a password
  /// can then be tried on all of those drives without asking again.
  ///
  /// Only for a Wander that can, with at least two drives to sign for; a
  /// batch takes one prompt from [promptBudget]. It is the only prompt.
  ///
  /// Every signature that comes back is checked on its own
  /// ([ArDriveCrypto.isDriveSignature]): RSA-PSS with no salt, over the item
  /// asked for, against the wallet's public key. With no salt there is one
  /// valid signature per item, so one that passes is the one every ArDrive
  /// app derives that drive's key from. Only those are kept, for the session
  /// like any other. If any fails (a Wander build that ignores `saltLength`,
  /// items out of order, a hardware wallet), the batch is not tried again
  /// this session and the drives whose signature failed go one by one.
  ///
  /// With [quiet] (a pass nobody asked for drive by drive: discovery), the
  /// batch stays quiet after the person cancelled "Wander needs your
  /// permission again"; see [ArConnectPrompt.quietAfterCancel]. A batch that
  /// carries a drive the person asked for, or the sign-in check, is not.
  Future<DriveSignatureBatch> signInOneApproval({
    required Wallet wallet,
    required List<String> driveIds,
    WalletPromptBudget? promptBudget,
    bool quiet = false,
  }) async {
    if (wallet is! ArConnectWallet || !wallet.canBatchSign) {
      return DriveSignatureBatch.notAsked;
    }

    final owner = await wallet.getAddress();

    if (_session.batchSigningUnusable(owner)) {
      return DriveSignatureBatch.notAsked;
    }

    final needed = {
      for (final driveId in driveIds)
        if (_session.signature(owner, driveId, DriveSignatureType.v2) == null)
          driveId,
    }.take(maxDrivesPerBatch).toList();

    // One drive costs one prompt either way.
    if (needed.length < 2) {
      return DriveSignatureBatch.notAsked;
    }

    if (promptBudget != null && !promptBudget.take()) {
      return DriveSignatureBatch.notAsked;
    }

    final List<Uint8List> signatures;
    try {
      Future<List<Uint8List>> sign() =>
          _crypto.batchWalletSignaturesForDrives(wallet, needed);
      signatures =
          quiet ? await ArConnectPrompt.quietAfterCancel(sign) : await sign();
    } catch (e) {
      if (_personDeclined(e)) {
        logger.i('The batch of drive signatures was declined: $e');
        for (final driveId in needed) {
          _session.markWalletDeclined(owner, driveId);
        }
        return DriveSignatureBatch.declined;
      }

      logger.w('Could not sign the drives in one approval: $e');
      _session.markBatchSigningUnusable(owner);
      return DriveSignatureBatch.unusable;
    }

    final publicKey = await wallet.getOwner();
    var allValid = true;

    for (var i = 0; i < needed.length; i++) {
      if (await _crypto.isDriveSignature(
          owner: publicKey, driveId: needed[i], signature: signatures[i])) {
        _session.rememberSignature(
            owner, needed[i], DriveSignatureType.v2, signatures[i]);
      } else {
        allValid = false;
      }
    }

    if (!allValid) {
      logger.w('Wander signed some drives in its batch with a signature no '
          'drive key comes from: those are asked for one by one');
      _session.markBatchSigningUnusable(owner);
      return DriveSignatureBatch.unusable;
    }

    return DriveSignatureBatch.signed;
  }

  /// Whether [driveId]'s key comes from its v2 signature: a v2 drive, or a
  /// v1 drive with a stored drive-signature record (encrypted under its v2
  /// key). Only those belong in a batch: a v1 drive without a record needs
  /// its own v1 signature, which a batch can't give.
  ///
  /// The record lookup is the one [tryPassword] makes for a v1 drive anyway,
  /// and is cached for the session, so asking here first adds no request.
  /// A lookup that fails leaves the drive out; its own attempt reports it.
  Future<bool> opensWithV2Signature({
    required Wallet wallet,
    required String driveId,
    required DriveSignatureType signatureType,
    bool forSync = false,
  }) async {
    if (signatureType != DriveSignatureType.v1) return true;

    try {
      final record = forSync
          ? await _arweave.getDriveSignatureForDriveOnSync(wallet, driveId)
          : await _arweave.getDriveSignatureForDrive(wallet, driveId);
      return record != null;
    } catch (e) {
      logger.w('Could not read the drive signature for $driveId: $e');
      return false;
    }
  }

  /// Drive discovery's one approval, before it tries a password on
  /// [drives] one by one: [signInOneApproval] for the drives that would
  /// otherwise ask the wallet. Those are the ones with no key in memory or
  /// stored on this device ([storedKey]), no signature held, no prompt
  /// cancelled this session, and not forgotten on this device: a forgotten
  /// drive is opened only by the person, never signed for on its behalf.
  Future<DriveSignatureBatch> signForDiscovery({
    required Wallet wallet,
    required List<DriveMetadata> drives,
    StoredDriveKeyReader? storedKey,
    WalletPromptBudget? promptBudget,
  }) async {
    if (wallet is! ArConnectWallet || !wallet.canBatchSign) {
      return DriveSignatureBatch.notAsked;
    }

    final owner = await wallet.getAddress();
    final forgotten = await _driveDao.forgottenDriveIds();
    final pending = <DriveMetadata>[];

    for (final drive in drives) {
      final driveId = drive.tx.getTag(EntityTag.driveId);
      if (driveId == null ||
          !gcmLabelled(drive.tx) ||
          forgotten.contains(driveId) ||
          _session.holdsSignatureFor(owner, driveId) ||
          _session.walletDeclined(owner, driveId) ||
          await _driveDao.getDriveKeyFromMemory(driveId) != null) {
        continue;
      }

      if (storedKey != null) {
        // Decided inside the `try`, skipped outside it: a `continue` in the
        // `try` breaks the web build (test/dart2js_try_exit_guard_test.dart).
        var stored = false;
        try {
          stored = await storedKey(driveId) != null;
        } catch (_) {
          // Unreadable: resolving the drive says so.
        }
        if (stored) continue;
      }

      if (!await opensWithV2Signature(
        wallet: wallet,
        driveId: driveId,
        signatureType: _signatureTypeOf(drive.tx),
        forSync: true,
      )) {
        continue;
      }

      pending.add(drive);
    }

    final createdAt = _arweave.cachedUserDriveCreationTimes(owner);
    pending.sort((a, b) => compareForPasswordTries(
          a.tx,
          b.tx,
          (tx) => createdAt[tx.getTag(EntityTag.driveId)] ?? _commitTime(tx),
        ));

    return signInOneApproval(
      wallet: wallet,
      driveIds: [
        for (final drive in pending) drive.tx.getTag(EntityTag.driveId)!,
      ],
      promptBudget: promptBudget,
      quiet: true,
    );
  }

  static DriveSignatureType _signatureTypeOf(TransactionCommonMixin tx) =>
      DriveSignatureType.fromString(tx.getTag(EntityTag.signatureType) ?? '1');

  static DateTime _commitTime(TransactionCommonMixin tx) {
    try {
      return tx.getCommitTime();
    } catch (_) {
      return DateTime.fromMillisecondsSinceEpoch(0);
    }
  }

  /// Whether [driveTx] is labelled as drive metadata is written: AES256-GCM
  /// with an IV. Nothing else can prove a password ([openWithKey]), so a
  /// drive that isn't is never put in a batch signature: the wallet is not
  /// asked to approve a signature it might not need.
  static bool gcmLabelled(TransactionCommonMixin driveTx) =>
      driveTx.getTag(EntityTag.cipher) == Cipher.aes256gcm &&
      driveTx.getTag(EntityTag.cipherIv) != null;

  /// Decrypts the drive metadata [data] of [driveTx] with [key].
  ///
  /// Null when the key is wrong: AES-GCM authentication failed. Throws
  /// [DriveUnreadableException] for anything else, so a corrupt or unexpected
  /// entity is never reported as a wrong password.
  Future<DriveEntity?> openWithKey(
    TransactionCommonMixin driveTx,
    Uint8List data,
    DriveKey key,
  ) async {
    final driveId = driveTx.getTag(EntityTag.driveId);
    final cipher = driveTx.getTag(EntityTag.cipher);
    final cipherIv = driveTx.getTag(EntityTag.cipherIv);

    // Drive metadata is AES256-GCM, always. A drive labelled anything else
    // proves nothing about the password (CTR has no tag), so it is
    // unreadable rather than a wrong password.
    if (cipher != Cipher.aes256gcm || cipherIv == null) {
      throw DriveUnreadableException(driveId);
    }
    try {
      await _crypto.decrypt(data, key.key, utils.decodeBase64ToBytes(cipherIv));
    } on SecretBoxAuthenticationError {
      return null;
    } catch (_) {
      throw DriveUnreadableException(driveId);
    }

    try {
      return await DriveEntity.fromTransaction(driveTx, _crypto, data, key.key);
    } on EntityTransactionParseException {
      throw DriveUnreadableException(driveId);
    }
  }

  /// Tries [password] on the drive whose newest metadata is [driveTx] and
  /// [data].
  ///
  /// 1. The signature type comes from the drive's tags; none means v1. A v1
  ///    drive uses its stored drive-signature record when it has one.
  /// 2. The key is derived exactly as [ArDriveCrypto.deriveDriveKey] derives
  ///    it, from a wallet signature kept for the session, so the wallet is
  ///    asked at most once per drive.
  /// 3. It is proven by decrypting the metadata. A password with non-ASCII
  ///    characters is also tried in core-js's double encoding - see
  ///    [drivePasswordInfos].
  ///
  /// When [mayAskWallet] is false and the user cancelled this drive's wallet
  /// prompt earlier in the session, the wallet is not asked again.
  ///
  /// Keeps nothing except the signature and, on success, the password bytes
  /// for the v1 migration (both in [DriveUnlockSession]).
  Future<DriveKeyAttempt> tryPassword({
    required Wallet wallet,
    required TransactionCommonMixin driveTx,
    required Uint8List data,
    required String password,
    bool forSync = false,
    bool mayAskWallet = true,
    WalletPromptBudget? promptBudget,
    DriveKeyRing? storedRing,
  }) async {
    // No password, as for someone who signed in with a browser wallet and
    // hasn't given one this session: nothing to try, and the wallet is not
    // asked for a signature that could open nothing. No drive is made with
    // an empty password.
    if (password.isEmpty) {
      return const DriveKeyAttempt.failed(DriveUnlockFailure.wrongPassword);
    }

    // Before any await: a sign-out while the wallet signs must not leave
    // this password's hash cached for the next account.
    final generation = DriveKeyArgon2id.generation;
    final driveId = driveTx.getTag(EntityTag.driveId)!;
    final owner = await wallet.getAddress();

    // Records decide which key is current, so they are read first. Not
    // read is not "none": the drive is not opened on a guess.
    final List<PostedDriveKeyRecord> records;
    try {
      records = await _recordsOf(owner, driveId);
    } on DriveKeyRecordsUnreadException catch (e) {
      logger.w('Could not read the key records of $driveId: $e');
      return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
    }

    if (records.isEmpty) {
      // A drive labelled anything but AES256-GCM can't prove a password
      // (see [openWithKey]): said before the wallet is asked to sign or
      // Argon2id runs for nothing. A changed drive is not refused here: its
      // ring may still open an earlier entry of the history.
      if (!gcmLabelled(driveTx)) {
        return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
      }
      return _tryOriginalKey(
        wallet: wallet,
        owner: owner,
        driveTx: driveTx,
        data: data,
        password: password,
        generation: generation,
        forSync: forSync,
        mayAskWallet: mayAskWallet,
        promptBudget: promptBudget,
      );
    }

    return _tryRecords(
      wallet: wallet,
      owner: owner,
      driveTx: driveTx,
      data: data,
      password: password,
      records: records,
      generation: generation,
      forSync: forSync,
      mayAskWallet: mayAskWallet,
      promptBudget: promptBudget,
      storedRing: storedRing,
    );
  }

  /// The ring this session reads [driveId] with, if any: an Unlock with the
  /// other password after two changes at once adds to it rather than
  /// replacing it. Null when none is held or it can't be read.
  Future<DriveKeyRing?> _heldRing(String driveId) async {
    try {
      return await _driveDao.getDriveKeyRing(driveId);
    } catch (e) {
      logger.w('Could not read the held keys of $driveId: $e');
      return null;
    }
  }

  /// [driveId]'s `drive-key` records. A drive this device knows was changed
  /// must have some: a gateway that lists none is behind or hiding them, and
  /// the drive must not go back to its original key. Known as stored key
  /// versions, or as a key this session saw named that it didn't hold
  /// (stale), which discovery can learn before any version is stored.
  Future<List<PostedDriveKeyRecord>> _recordsOf(
      String owner, String driveId) async {
    final reader = _keyRecords;
    if (reader == null) return const [];
    final records = await reader.recordsOf(owner, driveId);
    if (records.isEmpty) {
      if (await _driveDao.hasKeyVersions(driveId)) {
        throw const DriveKeyRecordsUnreadException(
            'a changed drive with no records listed');
      }
      if (_session.keyIsStale(driveId)) {
        // Stale on records named under a key id the ring lacked. If reading
        // showed every one of those to be junk (too big on chain), junk is
        // no change: the drive was never changed. Junk elsewhere in a
        // listing that no longer names them proves nothing about them.
        if (!reader.areJunk(_session.staleEvidence(driveId))) {
          throw const DriveKeyRecordsUnreadException(
              'a changed drive with no records listed');
        }
        _session.setKeyStale(driveId, false);
      }
    }
    return records;
  }

  /// A drive whose password was changed: [password] is tried on every one
  /// of its [records] (docs/ArweaveFS.md, "Drive key versions").
  Future<DriveKeyAttempt> _tryRecords({
    required Wallet wallet,
    required String owner,
    required TransactionCommonMixin driveTx,
    required Uint8List data,
    required String password,
    required List<PostedDriveKeyRecord> records,
    required int generation,
    required bool forSync,
    required bool mayAskWallet,
    WalletPromptBudget? promptBudget,
    DriveKeyRing? storedRing,
  }) async {
    final driveId = driveTx.getTag(EntityTag.driveId)!;

    final signed = await _signatureFor(
      wallet: wallet,
      owner: owner,
      driveId: driveId,
      type: DriveSignatureType.v2,
      mayAskWallet: mayAskWallet,
      promptBudget: promptBudget,
    );
    final signature = signed.signature;
    if (signature == null) return DriveKeyAttempt.failed(signed.failure!);

    final Uint8List stretched;
    try {
      stretched =
          await _argon2id.stretch(password, owner, generation: generation);
    } on DrivePasswordHashException catch (e) {
      logger.w('Could not hash the password for $driveId: $e');
      return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
    }

    final outcome = await openDriveKeyRecords(
      driveId: driveId,
      records: records,
      stretched: stretched,
      signature: signature,
      // After a restart the keys this device keeps are not in memory yet:
      // the ones a discovery pass read from storage count as held too.
      held: await _heldRing(driveId) ?? storedRing,
    );

    // A record this password didn't open may have come back cut short: the
    // next Unlock reads it again. Not for a sync, which would fetch junk
    // every pass.
    if (!forSync) {
      _keyRecords?.forgetBodies(switch (outcome) {
        DriveKeyRecordsOpened(:final failedTxIds) => failedTxIds,
        _ => [for (final r in records) r.txId],
      });
    }

    switch (outcome) {
      case DriveKeyRecordsContradict(:final reason):
        logger.w('The key records of $driveId contradict each other: $reason');
        return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);

      case DriveKeyRecordsOpened(:final ring, :final unopened):
        final DriveEntity? entity;
        try {
          entity = await _openWithRing(driveTx, data, ring, owner);
        } catch (e) {
          logger.w('Could not read $driveId with its keys: $e');
          return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
        }
        if (entity == null) {
          return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
        }
        return DriveKeyAttempt.opened(
          key: DriveKey(ring.current.key, true),
          entity: entity,
          passwordInfo: utf8.encode(password),
          ring: ring,
          unopenedRecords: unopened,
        );

      case DriveKeyRecordsNotOpened():
        // Is it the password the drive had before? Its first entry is under
        // the original key whatever was written since.
        final DriveMetadata? first;
        try {
          first = await _readEarliest(driveId, owner);
        } catch (e) {
          logger.w('Could not read the first entry of $driveId: $e');
          return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
        }
        if (first == null) {
          return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
        }
        final before = await _tryOriginalKey(
          wallet: wallet,
          owner: owner,
          driveTx: first.tx,
          data: first.data,
          password: password,
          generation: generation,
          forSync: forSync,
          mayAskWallet: mayAskWallet,
          promptBudget: promptBudget,
          // Only a check: the drive is not opened with it, so the session
          // keeps no proof of this password.
          rememberProof: false,
        );
        if (!before.opened) return before;
        // Known changed from here on, whether or not a key is ever kept: a
        // later listing that shows no record must not let this password
        // back in.
        await _driveDao.markKeyVersions(driveId);
        return DriveKeyAttempt.passwordChanged(
            originalKey: before.key!, originalEntity: before.entity!);
    }
  }

  /// The drive's entry, opened with whichever of [ring]'s keys opens it. An
  /// older app may have written the newest one under an earlier key, and
  /// someone with a stolen keyfile may have posted one no key opens: then
  /// the newest entry that any key does open. Null when none does.
  Future<DriveEntity?> _openWithRing(
    TransactionCommonMixin driveTx,
    Uint8List data,
    DriveKeyRing ring,
    String owner,
  ) async {
    for (final key in ring.inTrialOrder(driveTx.getTag(driveKeyIdTag))) {
      final entity = await _openOrNull(driveTx, data, DriveKey(key.key, true));
      if (entity != null) return entity;
    }

    // One read of the history, every key tried on each entry, so "newest"
    // is the history's own order (block, pending last, then time), not a
    // time the writer chose.
    final driveId = driveTx.getTag(EntityTag.driveId)!;
    final keys = ring.inTrialOrder(null);
    final revisions = await _arweave.getDriveEntityRevisions(
      driveId,
      ownerAddress: owner,
      driveKey: keys.first.key,
      moreDriveKeys: [for (final k in keys.skip(1)) k.key],
    );
    if (revisions == null) {
      throw StateError('the history of $driveId could not be read');
    }
    return revisions.isEmpty ? null : revisions.last;
  }

  Future<DriveMetadata?> _readEarliest(String driveId, String owner) async {
    final tx = await _arweave.getEarliestDriveTx(
      driveId,
      owner,
      maxRetries: unlockMaxRetries,
    );
    if (tx == null) return null;
    return (tx: tx, data: await _arweave.getEntityDataBytes(tx.id));
  }

  /// The wallet's signature for [driveId], from the session or the wallet.
  /// The wallet's v2 signature for [driveId], which a drive's newer keys
  /// are made from: the session's, or asked for now.
  Future<({Uint8List? signature, DriveUnlockFailure? failure})> v2SignatureFor({
    required Wallet wallet,
    required String driveId,
  }) async =>
      _signatureFor(
        wallet: wallet,
        owner: await wallet.getAddress(),
        driveId: driveId,
        type: DriveSignatureType.v2,
        mayAskWallet: true,
      );

  Future<({Uint8List? signature, DriveUnlockFailure? failure})> _signatureFor({
    required Wallet wallet,
    required String owner,
    required String driveId,
    required DriveSignatureType type,
    required bool mayAskWallet,
    WalletPromptBudget? promptBudget,
  }) async {
    final held = _session.signature(owner, driveId, type);
    if (held != null) return (signature: held, failure: null);

    if (!mayAskWallet && _session.walletDeclined(owner, driveId)) {
      return (signature: null, failure: DriveUnlockFailure.walletDeclined);
    }

    // Out of prompts for this pass: left locked, and not asked by later
    // background passes either - only when the user acts (Unlock, or a
    // sync they start). Otherwise every pass would ask three more.
    if (promptBudget != null && !promptBudget.take()) {
      _session.markWalletDeclined(owner, driveId);
      return (signature: null, failure: DriveUnlockFailure.walletDeclined);
    }

    final Uint8List signature;
    try {
      // A pass over several drives stays quiet after the person cancelled
      // "Wander needs your permission again"; see
      // [ArConnectPrompt.quietAfterCancel].
      signature = promptBudget != null
          ? await ArConnectPrompt.quietAfterCancel(
              () => _crypto.walletSignatureForDrive(wallet, driveId, type))
          : await _crypto.walletSignatureForDrive(wallet, driveId, type);
    } catch (e) {
      logger.w('The wallet did not sign for $driveId: $e');
      // Either way a background pass does not ask again this session.
      _session.markWalletDeclined(owner, driveId);
      // Cancel on ArDrive's own "Wander didn't answer" prompt: the person
      // gave up on Wander for now, so the rest of this pass asks it nothing
      // either, rather than a Cancel per drive.
      // A Wander reconnected on another wallet ends the pass the same way:
      // nothing more may be signed with it.
      final gaveUp = e is ArConnectUnavailableException ||
          e is ArConnectWalletMismatchException;
      if (gaveUp) promptBudget?.remaining = 0;
      return (
        signature: null,
        failure: gaveUp || isWalletCancellation(e)
            ? DriveUnlockFailure.walletDeclined
            : DriveUnlockFailure.walletFailed,
      );
    }

    _session.rememberSignature(owner, driveId, type, signature);
    return (signature: signature, failure: null);
  }

  /// [password] on a drive with no `drive-key` record, or on an entry
  /// written before its first one: the key the drive was made with.
  Future<DriveKeyAttempt> _tryOriginalKey({
    required Wallet wallet,
    required String owner,
    required TransactionCommonMixin driveTx,
    required Uint8List data,
    required String password,
    required int generation,
    required bool forSync,
    required bool mayAskWallet,
    WalletPromptBudget? promptBudget,
    bool rememberProof = true,
  }) async {
    final driveId = driveTx.getTag(EntityTag.driveId)!;
    final signatureType = DriveSignatureType.fromString(
        driveTx.getTag(EntityTag.signatureType) ?? '1');

    DriveSignatureEntity? record;

    if (signatureType == DriveSignatureType.v1) {
      try {
        record = forSync
            ? await _arweave.getDriveSignatureForDriveOnSync(wallet, driveId)
            : await _arweave.getDriveSignatureForDrive(wallet, driveId);
      } catch (e) {
        logger.w('Could not read the drive signature for $driveId: $e');
        return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
      }
    }

    // A stored v1 signature is encrypted under the drive's v2 key, so the
    // wallet signs the v2 message for it.
    final signingType = record != null ? DriveSignatureType.v2 : signatureType;

    final signed = await _signatureFor(
      wallet: wallet,
      owner: owner,
      driveId: driveId,
      type: signingType,
      mayAskWallet: mayAskWallet,
      promptBudget: promptBudget,
    );
    final signature = signed.signature;
    if (signature == null) return DriveKeyAttempt.failed(signed.failure!);

    for (final info in drivePasswordInfos(password)) {
      final DriveKey key;

      if (record != null) {
        final driveKeyV2 = await _crypto.driveKeyFromSignature(signature, info,
            generated: false);

        final Uint8List v1Signature;
        try {
          v1Signature =
              await _crypto.decryptStoredDriveSignature(record, driveKeyV2.key);
        } on SecretBoxAuthenticationError {
          continue;
        } catch (e) {
          logger.w('Could not read the drive signature for $driveId: $e');
          return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
        }

        key = await _crypto.driveKeyFromSignature(v1Signature, info,
            generated: false);
      } else {
        key = await _crypto.driveKeyFromSignature(signature, info,
            generated: true);
      }

      final DriveEntity? entity;
      try {
        entity = await openWithKey(driveTx, data, key);
      } on DriveUnreadableException {
        return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
      }

      if (entity != null) {
        if (rememberProof) _session.rememberProvenPasswordInfo(driveId, info);
        return DriveKeyAttempt.opened(
            key: key, entity: entity, passwordInfo: info);
      }
    }

    if (record != null || signatureType != DriveSignatureType.v2) {
      return const DriveKeyAttempt.failed(DriveUnlockFailure.wrongPassword);
    }

    return _tryArgon2id(
      driveTx: driveTx,
      data: data,
      password: password,
      owner: owner,
      signature: signature,
      generation: generation,
    );
  }

  /// The ArFS 0.16 key, `argon2id-v1`, tried once the HKDF key failed.
  ///
  /// The `Drive-Key-Derivation` tag is only a hint: a tool that doesn't know
  /// it may drop it on a rename, so every v2 drive is tried. That costs one
  /// Argon2id hash per password in a session, not one per drive
  /// ([DriveKeyArgon2id.stretch] keeps it). When Argon2id can't run the
  /// password is unchecked, not wrong, on any drive: a tool that dropped the
  /// tag on a rename would otherwise get a right password refused. A drive
  /// naming a derivation this app doesn't know is never called a wrong
  /// password either.
  Future<DriveKeyAttempt> _tryArgon2id({
    required TransactionCommonMixin driveTx,
    required Uint8List data,
    required String password,
    required String owner,
    required Uint8List signature,
    required int generation,
  }) async {
    final driveId = driveTx.getTag(EntityTag.driveId)!;
    final derivation = driveTx.getTag(driveKeyDerivationTag);
    final unknownDerivation =
        derivation != null && derivation != driveKeyArgon2idV1;
    final notOpened = unknownDerivation
        ? DriveUnlockFailure.unavailable
        : DriveUnlockFailure.wrongPassword;

    final Uint8List stretched;
    try {
      stretched =
          await _argon2id.stretch(password, owner, generation: generation);
    } on DrivePasswordHashException catch (e) {
      logger.w('Could not hash the password for $driveId: $e');
      return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
    }

    final key = await _argon2id.driveKey(
      stretched: stretched,
      walletSignature: signature,
      driveId: driveId,
    );

    final DriveEntity? entity;
    try {
      entity = await openWithKey(driveTx, data, key);
    } on DriveUnreadableException {
      return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
    }

    if (entity == null) {
      if (unknownDerivation) {
        logger.w('$driveId uses the drive key "$derivation", which this '
            'version of ArDrive does not know');
      }
      return DriveKeyAttempt.failed(notOpened);
    }

    // Not kept for the v1 migration: an argon2id-v1 drive is never v1.
    return DriveKeyAttempt.opened(
        key: key, entity: entity, passwordInfo: utf8.encode(password));
  }

  /// Drive discovery's answer for one private drive.
  ///
  /// The keys the session already holds come first: the one in memory, then
  /// the one this device stored for the drive ([storedKey]). Only if neither
  /// opens it is [password] - the sign-in password - tried, which may ask the
  /// wallet. A drive whose prompt was cancelled this session is not asked
  /// again unless [mayAskWallet]. A [forgotten] drive gets only its key in
  /// memory: see [DriveUnlockFailure.notTried].
  ///
  /// A key that opens the drive goes into memory. One that doesn't is never
  /// kept: a wrong key in memory would be found first on every later pass.
  Future<DriveKeyAttempt> resolveForDiscovery({
    required Wallet wallet,
    required TransactionCommonMixin driveTx,
    required Uint8List data,
    required String password,
    StoredDriveKeyReader? storedKey,
    StoredDriveKeyRingReader? storedRing,
    bool mayAskWallet = true,
    WalletPromptBudget? promptBudget,
    bool forgotten = false,
  }) async {
    final driveId = driveTx.getTag(EntityTag.driveId)!;
    // An Unlock that lands while this pass waits on the network wins: its
    // key is the one kept.
    final generation = _session.unlockGeneration;
    final wasStale = _session.keyIsStale(driveId);

    // The ids of the drive's posted key records, when it has any. A key
    // this device holds is the drive's current key only while every one of
    // them is on the ring it holds: a record it has never seen is a
    // password change made elsewhere, and the password is asked for again.
    final postedKeyIds = await _postedKeyIds(wallet, driveId);
    // A record the last unlock saw and didn't open (another password's, or
    // junk) is known: the drive is already read-only for it, and it must not
    // lock the drive on every pass.
    final known = (await _driveDao.unopenedKeyRecords(driveId)).keys.toSet();
    final ignored = postedKeyIds == null
        ? await _driveDao.ignoredKeyIds(driveId)
        : await _ignoredStillStray(
            await wallet.getAddress(), driveId, postedKeyIds.values);
    // This device's own password change, on its way: its record is not a
    // change made elsewhere, and the drive keeps its key until the change
    // reads it back (DrivePasswordChange).
    final ownChange = await _driveDao.keyChangeKeyId(driveId);
    // Set when a key this device holds is found no longer current, with
    // the records that showed it.
    var stale = false;
    final staleBecause = <String>{};
    // [heldOpen]: the key is the one this session already reads the drive
    // with (in memory), not one remembered from an earlier session.
    Future<bool> isCurrent(DriveKeyRing? ring, {required bool heldOpen}) async {
      if (postedKeyIds == null) {
        // Unlisted. A drive this session already reads stays open, unless
        // its key was found no longer current; a remembered key opens
        // nothing on no evidence, since the password may have changed
        // elsewhere. Neither is stale: the pass skips the drive.
        return heldOpen && !_session.keyIsStale(driveId);
      }
      if (postedKeyIds.isEmpty &&
          (_session.keyIsStale(driveId) ||
              await _driveDao.hasKeyVersions(driveId))) {
        // A drive known changed lists no record: an index behind, not a
        // drive whose password went back.
        return false;
      }
      final unknown = _recordsNotHeld(
        postedKeyIds,
        ring,
        known: known,
        ignored: ignored,
        ownChange: ownChange,
      );
      if (unknown.isNotEmpty) {
        stale = true;
        staleBecause.addAll(unknown);
      }
      return unknown.isEmpty;
    }

    // What this pass found, written under the drive's lock unless an Unlock
    // overtook it: then nothing is written and the pass starts again from
    // the key that Unlock put in memory.
    Future<DriveKeyAttempt> settle(
      DriveKeyAttempt attempt, {
      Future<void> Function()? writes,
    }) async {
      var result = attempt;
      final kept = await _lockedFor(driveId, () async {
        if (_session.unlockedSince(driveId, generation)) return false;
        // A write found the password changed while this pass ran
        // ([keyIsCurrentForWrite]): what it saw is newer than this pass.
        if (attempt.opened && !wasStale && _session.keyIsStale(driveId)) {
          return false;
        }
        // Known changed, from records this listing lacks: an index behind
        // the one that showed the change. The old key stays out of use
        // until the new password is entered.
        if (attempt.opened &&
            _session.keyIsStale(driveId) &&
            !(postedKeyIds?.keys.toSet() ?? const <String>{})
                .containsAll(_session.staleEvidence(driveId))) {
          result = const DriveKeyAttempt.failed(DriveUnlockFailure.notTried);
          _session.markSeenLocked(driveId);
          return true;
        }
        await writes?.call();
        if (attempt.opened) {
          _session.setKeyStale(driveId, false);
        } else if (stale) {
          // The listing named a key the ring lacks: the password was
          // changed elsewhere. Nothing may write with the old key, and the
          // drive is listed as locked so the new password can be entered,
          // also when the new record couldn't be read this pass.
          await _driveDao.dropDriveKeyFromMemory(driveId);
          _session.setKeyStale(driveId, true, evidence: staleBecause);
          if (PrivateDriveVerdict.of(attempt) != PrivateDriveVerdict.locked) {
            result = const DriveKeyAttempt.failed(DriveUnlockFailure.notTried);
          }
        }
        // Seen locked now, after every Unlock so far: published even if the
        // pass as a whole began before one of them.
        if (PrivateDriveVerdict.of(result) == PrivateDriveVerdict.locked) {
          _session.markSeenLocked(driveId);
        }
        return true;
      });
      if (!kept) {
        return resolveForDiscovery(
          wallet: wallet,
          driveTx: driveTx,
          data: data,
          password: password,
          storedKey: storedKey,
          storedRing: storedRing,
          mayAskWallet: false,
          promptBudget: promptBudget,
          forgotten: forgotten,
        );
      }
      return result;
    }

    final inMemory = await _driveDao.getDriveKeyFromMemory(driveId);

    if (inMemory != null) {
      final ring = await _driveDao.getDriveKeyRing(driveId);
      final entity = await isCurrent(ring, heldOpen: true)
          ? await _openHeld(driveTx, data, inMemory, ring)
          : null;

      if (entity != null) {
        return settle(DriveKeyAttempt.opened(key: inMemory, entity: entity));
      }
    }

    // Unlocked this session with "Remember on this device" off, or
    // forgotten: only the person opens it, so neither a stored key (there is
    // none) nor the sign-in password is tried.
    if (forgotten) {
      return settle(const DriveKeyAttempt.failed(DriveUnlockFailure.notTried));
    }

    // The keys this device keeps, when read below: the password tried after
    // them may open a record they don't, and must not drop them.
    DriveKeyRing? ringFromStorage;

    if (storedKey != null) {
      DriveKey? stored;

      try {
        stored = await storedKey(driveId);
      } catch (e) {
        logger.w('Could not read the stored key for $driveId: $e');
      }

      if (stored != null) {
        DriveKeyRing? ring;
        try {
          ring = await storedRing?.call(driveId);
        } catch (e) {
          logger.w('Could not read the stored keys of $driveId: $e');
        }
        ringFromStorage = ring;
        final entity = await isCurrent(ring, heldOpen: false)
            ? await _openHeld(driveTx, data, stored, ring)
            : null;

        if (entity != null) {
          return settle(
            DriveKeyAttempt.opened(key: stored, entity: entity),
            writes: () async {
              await _driveDao.putDriveKeyInMemory(
                  driveID: driveId, driveKey: stored!);
              if (ring != null && ring.hasVersions) {
                await _driveDao.putDriveKeyRing(driveId: driveId, ring: ring);
              }
            },
          );
        }
      }
    }

    final attempt = await tryPassword(
      wallet: wallet,
      driveTx: driveTx,
      data: data,
      password: password,
      forSync: true,
      mayAskWallet: mayAskWallet,
      promptBudget: promptBudget,
      storedRing: ringFromStorage,
    );

    return settle(
      attempt,
      writes: !attempt.opened
          ? null
          : () async {
              await _driveDao.putDriveKeyInMemory(
                  driveID: driveId, driveKey: attempt.key!);
              // In memory before the sync writes the row, which then stores
              // the whole ring with the key.
              final ring = attempt.ring;
              if (ring != null) {
                await _driveDao.putDriveKeyRing(driveId: driveId, ring: ring);
              }
              await _driveDao.setUnopenedKeyRecords(
                  driveId, attempt.unopenedRecords);
            },
    );
  }

  final _driveLocks = <String, Future<void>>{};

  /// Called as an Unlock starts waiting for a drive's lock, before it
  /// writes anything. For tests only.
  @visibleForTesting
  void Function(String driveId)? debugWaitingForDriveLock;

  /// Runs [action] once every earlier one for [driveId] has finished: an
  /// Unlock and a discovery pass never interleave their writes to one
  /// drive's key, ring and records.
  Future<T> _lockedFor<T>(String driveId, Future<T> Function() action) {
    final before = _driveLocks[driveId] ?? Future<void>.value();
    final result = before.then((_) => action());
    final done = result.then<void>((_) {}, onError: (_) {});
    _driveLocks[driveId] = done;
    done.then((_) {
      if (identical(_driveLocks[driveId], done)) _driveLocks.remove(driveId);
    });
    return result;
  }

  /// The posted records that name a key this device can't account for: a
  /// password change made elsewhere.
  ///
  /// [known] were seen by the last unlock and not opened (another
  /// password's, or junk), [ignored] the user dismissed, and [ownChange] is
  /// this device's own change on its way.
  static List<String> _recordsNotHeld(
    Map<String, String> postedKeyIds,
    DriveKeyRing? ring, {
    required Set<String> known,
    required Set<String> ignored,
    required String? ownChange,
  }) =>
      [
        for (final r in postedKeyIds.entries)
          if (!known.contains(r.key) &&
              !ignored.contains(r.value) &&
              r.value != ownChange &&
              ring?.byId(r.value) == null)
            r.key,
      ];

  final _changedElsewhere = StreamController<String>.broadcast();

  /// A drive a write was refused on because its password was changed on
  /// another device ([keyIsCurrentForWrite]). The new password is asked for.
  Stream<String> get changedElsewhere => _changedElsewhere.stream;

  final _lockedByWrite = StreamController<String>.broadcast();

  /// The first of those for a drive, when its key is dropped: a sync then
  /// shows it locked. Later refusals need no sync of their own.
  Stream<String> get lockedByWrite => _lockedByWrite.stream;

  /// How long one listing of the records answers for: a write of many items
  /// asks once for each.
  static const writeCheckLasts = Duration(seconds: 15);

  /// A write never waits longer than this for the listing.
  static const writeCheckTimeout = Duration(seconds: 10);

  DateTime? _listedForWriteAt;

  /// When each drive's last listing for a write failed: the writes within
  /// [writeCheckLasts] of it go ahead at once rather than each wait for a
  /// gateway that isn't answering.
  final _listingForWriteFailed = <String, DateTime>{};

  /// Whether the key this device writes [driveId] with is still its newest,
  /// asked just before a write. A password changed on another device is
  /// otherwise only seen by the next sync, and until then anyone with the
  /// old key could read what is written here.
  ///
  /// When it isn't, the drive is locked as a sync locks it: its key leaves
  /// memory and [changedElsewhere] says so. When the records can't be read
  /// the answer is yes, as for a drive already open in a sync: a gateway
  /// that is down must not stop anyone writing to their own drive.
  Future<bool> keyIsCurrentForWrite(
    String driveId, {
    required SecretKey? profileKey,
    Duration timeout = writeCheckTimeout,
    @visibleForTesting DateTime? now,
  }) async {
    // Before anything is awaited: a sign-out from here on is seen.
    final signOuts = _signOuts;
    final reader = _keyRecords;
    final row = await _driveDao.driveById(driveId: driveId).getSingleOrNull();
    if (signOuts != _signOuts) return false;
    if (reader == null ||
        row == null ||
        row.privacy == DrivePrivacyTag.public) {
      return true;
    }
    if (_session.keyIsStale(driveId)) {
      // Its key may still be stored on the row, and is still an old one.
      _changedElsewhere.add(driveId);
      return false;
    }

    now ??= DateTime.now();
    // A failure answers for its own drive's window only.
    final failedAt = _listingForWriteFailed[driveId];
    if (failedAt != null && now.difference(failedAt) <= writeCheckLasts) {
      return true;
    }
    final listedAt = _listedForWriteAt;
    if (listedAt == null || now.difference(listedAt) > writeCheckLasts) {
      _listedForWriteAt = now;
      reader.refresh();
    }
    final listing = Stopwatch()..start();
    final Map<String, String> posted;
    try {
      posted =
          await reader.keyIdsOf(row.ownerAddress, driveId).timeout(timeout);
    } catch (e) {
      logger.w('Could not check the key of $driveId before a write: $e');
      // Signed out meanwhile: nothing of the new session is touched.
      if (signOuts != _signOuts) return false;
      // The drive's own backoff; the listing's age is left as it was.
      _listingForWriteFailed[driveId] = now;
      // Another write or a sync may have found it changed meanwhile.
      if (!_session.keyIsStale(driveId)) return true;
      _changedElsewhere.add(driveId);
      return false;
    }

    // Outside the lock: it may ask the network.
    // One budget for both: a write never waits longer than [timeout].
    final left = timeout - listing.elapsed;
    final stray = await _ignoredStillStray(
        row.ownerAddress, driveId, posted.values,
        timeout: left.isNegative ? Duration.zero : left,
        now: now,
        signOuts: signOuts);
    if (signOuts != _signOuts) return false;

    final isCurrent = await _lockedFor<bool?>(driveId, () async {
      if (signOuts != _signOuts) return null;
      // The ring as it is now: an Unlock may have landed meanwhile, with or
      // without the key these records name. A key ignored only since the
      // check above wasn't checked, so it counts.
      final unknown = _recordsNotHeld(
        posted,
        await _driveDao.getDriveKeyRing(driveId, profileKey: profileKey),
        known: (await _driveDao.unopenedKeyRecords(driveId)).keys.toSet(),
        ignored: (await _driveDao.ignoredKeyIds(driveId)).intersection(stray),
        ownChange: await _driveDao.keyChangeKeyId(driveId),
      );
      // Signed out during those reads.
      if (signOuts != _signOuts) return null;
      // This listing may be older than one another check or a sync found
      // the change in while this one waited.
      if (unknown.isEmpty) return !_session.keyIsStale(driveId);
      logger.i('The password of $driveId was changed on another device');
      await _driveDao.dropDriveKeyFromMemory(driveId);
      if (signOuts != _signOuts) return null;
      _session.setKeyStale(driveId, true, evidence: unknown);
      return false;
    });
    if (isCurrent == null) return false;
    if (!isCurrent) {
      _lockedByWrite.add(driveId);
      _changedElsewhere.add(driveId);
    }
    return isCurrent;
  }

  /// When [_ignoredStillStray] last found [driveId]'s ignored keys named by
  /// no drive entry, or couldn't ask, and which keys.
  final _foundStray = <String, ({DateTime at, Set<String> keyIds})>{};

  /// The key ids ignored on [driveId] (Ignore these) that are still stray.
  ///
  /// Ignore these is for a password change that never finished, or junk.
  /// One of [postedKeyIds] that a drive entry names on chain is a finished
  /// change: it stops being ignored, from now on, so the new password is
  /// asked for and nothing is written under the old key. When the chain
  /// can't answer, within [timeout], the keys stay ignored.
  Future<Set<String>> _ignoredStillStray(
    String owner,
    String driveId,
    Iterable<String> postedKeyIds, {
    Duration timeout = writeCheckTimeout,
    DateTime? now,
    int? signOuts,
  }) async {
    // The caller's count, taken before its first await, or now.
    final asOf = signOuts ?? _signOuts;
    final ignored = await _driveDao.ignoredKeyIds(driveId);
    final reader = _keyRecords;
    final listed = ignored.intersection(postedKeyIds.toSet());
    if (reader == null || listed.isEmpty) return ignored;
    now ??= DateTime.now();
    // Found still stray a moment ago: a write of many items asks once.
    final last = _foundStray[driveId];
    if (last != null &&
        now.difference(last.at) <= writeCheckLasts &&
        last.keyIds.containsAll(listed)) {
      return ignored;
    }
    final Set<String> named;
    try {
      named = await reader
          .keyIdsNamedOnChain(owner, driveId, listed)
          .timeout(timeout);
    } catch (e) {
      if (asOf != _signOuts) return ignored;
      logger.w('Could not check the ignored keys of $driveId: $e');
      // Not asked again for a while: each item of a large write would
      // otherwise wait on a chain that isn't answering.
      _foundStray[driveId] = (at: now, keyIds: listed);
      return ignored;
    }
    // Signed out meanwhile: the next session's state is left alone.
    if (asOf != _signOuts) return ignored;
    final finished = named.intersection(listed);
    if (finished.isEmpty) {
      _foundStray[driveId] = (at: now, keyIds: listed);
      return ignored;
    }
    _foundStray.remove(driveId);
    logger.i('An ignored password change of $driveId was finished');
    await _driveDao.stopIgnoringKeyIds(driveId, finished);
    return ignored.difference(finished);
  }

  /// Whether Ignore these may be offered for [driveId]: not when a key its
  /// unopened records name is a finished password change (a drive entry
  /// names it). Then only the new password helps. Yes when that can't be
  /// told: a later check before a write still finds it.
  ///
  /// [keyIds] are the ones asked about; by default, every key id the drive's
  /// unopened records and held items name now ([DriveDao.unreadKeyIds]).
  Future<bool> mayIgnore(String driveId, {Set<String>? keyIds}) async {
    final reader = _keyRecords;
    if (reader == null) return true;
    try {
      final row = await _driveDao.driveById(driveId: driveId).getSingleOrNull();
      keyIds ??= await _driveDao.unreadKeyIds(driveId);
      if (row == null || keyIds.isEmpty) return true;
      final named = await reader
          .keyIdsNamedOnChain(row.ownerAddress, driveId, keyIds)
          .timeout(writeCheckTimeout);
      return named.intersection(keyIds).isEmpty;
    } catch (e) {
      logger.w('Could not check whether $driveId may be ignored: $e');
      return true;
    }
  }

  /// The key ids of [driveId]'s posted records, by transaction id. Empty
  /// when it has none; null when they couldn't be listed.
  Future<Map<String, String>?> _postedKeyIds(
      Wallet wallet, String driveId) async {
    final reader = _keyRecords;
    if (reader == null) return const {};
    try {
      // From the listing: a record whose body couldn't be read still names
      // a key this device may lack.
      return await reader.keyIdsOf(await wallet.getAddress(), driveId);
    } on DriveKeyRecordsUnreadException catch (e) {
      logger.w('Could not list the key records of $driveId: $e');
      return null;
    }
  }

  /// The drive's entry opened with a key this device holds: [key], or one
  /// of the earlier keys on its [ring] (an older app may have written the
  /// newest entry under one).
  Future<DriveEntity?> _openHeld(
    TransactionCommonMixin driveTx,
    Uint8List data,
    DriveKey key,
    DriveKeyRing? ring,
  ) async {
    final entity = await _openOrNull(driveTx, data, key);
    if (entity != null || ring == null) return entity;
    for (final earlier in ring.earlier) {
      final opened =
          await _openOrNull(driveTx, data, DriveKey(earlier.key, true));
      if (opened != null) return opened;
    }
    return null;
  }

  Future<DriveEntity?> _openOrNull(
    TransactionCommonMixin driveTx,
    Uint8List data,
    DriveKey key,
  ) async {
    try {
      return await openWithKey(driveTx, data, key);
    } on DriveUnreadableException {
      return null;
    }
  }

  /// Unlocks [driveId] with [password], and with [tryOthers] every other
  /// locked drive the same password opens.
  ///
  /// The drive's newest metadata is read fresh, so a drive renamed since the
  /// list was read opens under its current name. Each drive that opens is kept
  /// in memory and, with [remember], under [profileKey] on its drive row (see
  /// [_keep]), and leaves the locked list.
  ///
  /// The result is about [driveId]: if it stays locked nothing else is tried.
  /// The other drives are tried quietly. Their wallet is asked only if their
  /// signature isn't already held and their prompt wasn't cancelled.
  Future<DriveUnlockResult> unlock({
    required Wallet wallet,
    required SecretKey? profileKey,
    required String driveId,
    required String password,
    bool tryOthers = true,
    bool remember = true,
  }) async {
    final owner = await wallet.getAddress();

    // Somebody is asking: a change made on another device a moment ago
    // must be seen.
    refreshKeyRecords();

    // The user asked for this drive, which is what lets its wallet prompt
    // come back after being cancelled.
    _session.forgetWalletDeclined(ownerAddress: owner, driveId: driveId);

    // Forgotten drives are left out of "Try on my other locked drives": the
    // person unlocks a forgotten drive by itself, or it stays locked. Trying
    // the password on it here would sign for it and remember it again.
    final forgotten =
        tryOthers ? await _driveDao.forgottenDriveIds() : const <String>{};
    final others = [
      if (tryOthers)
        for (final drive in _session.currentLockedDrives)
          if (drive.ownerAddress == owner &&
              drive.driveId != driveId &&
              !forgotten.contains(drive.driveId))
            drive.driveId,
    ];

    // A Wander that can signs for this drive and every other locked one in
    // one approval, so trying the password on the others asks nothing more.
    // The user asked for all of them, so a prompt cancelled earlier doesn't
    // keep one out. Cancelling this one leaves them all locked.
    DriveMetadata? metadata;
    if (others.isNotEmpty &&
        wallet is ArConnectWallet &&
        wallet.canBatchSign &&
        !_session.batchSigningUnusable(owner)) {
      try {
        metadata = await _readLatest(driveId, owner);
      } catch (e) {
        logger.w('Could not read the metadata of $driveId: $e');
        return const DriveUnlockResult.failed(DriveUnlockFailure.unavailable);
      }

      if (metadata == null) {
        return const DriveUnlockResult.failed(DriveUnlockFailure.unavailable);
      }

      final lockedTypes = {
        for (final drive in _session.currentLockedDrives)
          drive.driveId: drive.signatureType,
      };
      final batch = await signInOneApproval(
        wallet: wallet,
        driveIds: [
          for (final (id, type) in [
            if (gcmLabelled(metadata.tx))
              (driveId, _signatureTypeOf(metadata.tx)),
            for (final other in others)
              (other, lockedTypes[other] ?? DriveSignatureType.v1),
          ])
            if (await opensWithV2Signature(
                wallet: wallet, driveId: id, signatureType: type))
              id,
        ],
      );

      if (batch == DriveSignatureBatch.declined) {
        return const DriveUnlockResult.failed(
            DriveUnlockFailure.walletDeclined);
      }
    }

    final first = await _unlockOne(
      wallet: wallet,
      ownerAddress: owner,
      profileKey: profileKey,
      driveId: driveId,
      password: password,
      mayAskWallet: true,
      remember: remember,
      metadata: metadata,
    );

    if (!first.opened) {
      return DriveUnlockResult.failed(first.failure!);
    }

    final opened = [driveId];

    if (others.isNotEmpty) {
      // The drive asked for may prompt; the others share a small budget, so
      // one password tried on many drives can't become a prompt per drive.
      // After a batch their signatures are held, and they cost nothing.
      final budget = wallet is ArConnectWallet
          ? WalletPromptBudget(WalletPromptBudget.perPass)
          : null;

      for (final other in others) {
        final attempt = await _unlockOne(
          wallet: wallet,
          ownerAddress: owner,
          profileKey: profileKey,
          driveId: other,
          password: password,
          mayAskWallet: false,
          promptBudget: budget,
          remember: remember,
        );

        if (attempt.opened) {
          opened.add(other);
        }
      }
    }

    return DriveUnlockResult.opened(opened);
  }

  /// Whether [password] opens one of [ownerAddress]'s existing private
  /// drives: the check before a new private drive is made with a password
  /// the sign-in didn't prove. Null when it opens one, or why not.
  ///
  /// Locked drives first, oldest first: one that opens stays unlocked, kept
  /// as [unlock] keeps it. A wallet that prompts is asked at most
  /// [WalletPromptBudget.perPass] times. With no locked drive, the first of
  /// [knownPrivateDriveIds] is read and decrypted, and nothing is kept.
  Future<DriveUnlockFailure?> verifyDrivePassword({
    required Wallet wallet,
    required SecretKey? profileKey,
    required String password,
    List<String> knownPrivateDriveIds = const [],
  }) async {
    final owner = await wallet.getAddress();
    final budget = wallet is ArConnectWallet
        ? WalletPromptBudget(WalletPromptBudget.perPass)
        : null;
    // Oldest by creation first, as at sign-in: the drive most likely made
    // with the account's password.
    final createdAt = _arweave.cachedUserDriveCreationTimes(owner);
    DateTime created(LockedDrive drive) =>
        createdAt[drive.driveId] ?? drive.lastUpdated;
    // A drive this device was told not to keep a key for is not tried:
    // opening it here would store its key and undo "Forget on this device".
    final forgotten = await _driveDao.forgottenDriveIds();
    final locked = [
      for (final drive in _session.currentLockedDrives)
        if (drive.ownerAddress == owner && !forgotten.contains(drive.driveId))
          drive,
    ]..sort((a, b) => created(a).compareTo(created(b)));

    var unavailable = false;

    for (final drive in locked) {
      // Out of prompts: only drives whose signature is already held are
      // still tried.
      if (budget != null &&
          budget.remaining == 0 &&
          !_session.holdsSignatureFor(owner, drive.driveId)) {
        continue;
      }

      final attempt = await _unlockOne(
        wallet: wallet,
        ownerAddress: owner,
        profileKey: profileKey,
        driveId: drive.driveId,
        password: password,
        mayAskWallet: true,
        promptBudget: budget,
        remember: true,
      );

      switch (attempt.failure) {
        case null:
          return null;
        case DriveUnlockFailure.wrongPassword:
        case DriveUnlockFailure.notTried:
        // The password this drive had before: not its password now.
        case DriveUnlockFailure.passwordChanged:
          continue;
        case DriveUnlockFailure.unavailable:
          unavailable = true;
          continue;
        case DriveUnlockFailure.walletDeclined:
        case DriveUnlockFailure.walletFailed:
          return attempt.failure;
      }
    }

    // Nothing to unlock with it: it is checked on one drive, and nothing is
    // kept. An open drive first; otherwise a drive this device was told to
    // forget, so it stays forgotten ([tryPassword] keeps no key).
    final forgottenLocked = [
      for (final drive in _session.currentLockedDrives)
        if (drive.ownerAddress == owner && forgotten.contains(drive.driveId))
          drive,
    ]..sort((a, b) => created(a).compareTo(created(b)));
    final checkOn = knownPrivateDriveIds.isNotEmpty
        ? knownPrivateDriveIds.first
        : forgottenLocked.firstOrNull?.driveId;

    if (locked.isEmpty && checkOn != null) {
      final driveId = checkOn;
      try {
        final driveTx = await _arweave.getLatestDriveTx(driveId, owner,
            maxRetries: unlockMaxRetries);
        if (driveTx == null) {
          return DriveUnlockFailure.unavailable;
        }
        final data = await _arweave.getEntityDataBytes(driveTx.id);
        final attempt = await tryPassword(
          wallet: wallet,
          driveTx: driveTx,
          data: data,
          password: password,
          promptBudget: budget,
        );
        return attempt.failure;
      } catch (e) {
        logger.w('Could not read $driveId to check a drive password: $e');
        return DriveUnlockFailure.unavailable;
      }
    }

    // Nothing to check it on yet (the drive list hasn't loaded): not a
    // verdict on the password.
    if (locked.isEmpty) return DriveUnlockFailure.unavailable;

    return unavailable
        ? DriveUnlockFailure.unavailable
        : DriveUnlockFailure.wrongPassword;
  }

  Future<DriveKeyAttempt> _unlockOne({
    required Wallet wallet,
    required String ownerAddress,
    required SecretKey? profileKey,
    required String driveId,
    required String password,
    required bool mayAskWallet,
    required bool remember,
    WalletPromptBudget? promptBudget,
    DriveMetadata? metadata,
  }) async {
    var drive = metadata;

    if (drive == null) {
      try {
        drive = await _readLatest(driveId, ownerAddress);
      } catch (e) {
        logger.w('Could not read the metadata of $driveId: $e');
      }

      if (drive == null) {
        return const DriveKeyAttempt.failed(DriveUnlockFailure.unavailable);
      }
    }

    final attempt = await tryPassword(
      wallet: wallet,
      driveTx: drive.tx,
      data: drive.data,
      password: password,
      mayAskWallet: mayAskWallet,
      promptBudget: promptBudget,
    );

    if (attempt.opened) {
      await _keep(attempt, profileKey, remember: remember);
    }

    return attempt;
  }

  /// [driveId]'s newest metadata, or null if it has none. Throws if it
  /// can't be read.
  Future<DriveMetadata?> _readLatest(
      String driveId, String ownerAddress) async {
    // A few quick tries, not the eight a sync makes: somebody is watching
    // the dialog, and "Couldn't reach the network" after a minute and a
    // half of backoff is a dialog that looks frozen.
    final driveTx = await _arweave.getLatestDriveTx(
      driveId,
      ownerAddress,
      maxRetries: unlockMaxRetries,
    );

    if (driveTx == null) return null;

    return (tx: driveTx, data: await _arweave.getEntityDataBytes(driveTx.id));
  }

  /// Keeps a proven key: in the memory vault and, with [remember] ("Remember
  /// on this device"), wrapped by the device key ([profileKey]) on the
  /// drive's row. Without it the key is kept for this session only and the
  /// next session starts with the drive locked.
  Future<void> _keep(
    DriveKeyAttempt attempt,
    SecretKey? profileKey, {
    required bool remember,
  }) async {
    final entity = attempt.entity!;
    final driveId = entity.id!;
    // Under the drive's lock: a discovery pass already under way writes
    // before this or not at all (see resolveForDiscovery's settle).
    debugWaitingForDriveLock?.call(driveId);
    await _lockedFor(
        driveId,
        () => _keepLocked(attempt, profileKey,
            remember: remember, entity: entity, driveId: driveId));
  }

  Future<void> _keepLocked(
    DriveKeyAttempt attempt,
    SecretKey? profileKey, {
    required bool remember,
    required DriveEntity entity,
    required String driveId,
  }) async {
    await _driveDao.putDriveKeyInMemory(
        driveID: driveId, driveKey: attempt.key!);

    if (remember) {
      await _driveDao.allowRememberingDriveKey(driveId);
    } else {
      await _driveDao.keepDriveKeyForSession(
          driveId: driveId, driveKey: attempt.key!, profileKey: profileKey);
    }

    // In memory first: the row write below then stores the whole ring with
    // the key, in one transaction, or nothing for a session-only drive.
    final ring = attempt.ring;
    if (ring != null) {
      await _driveDao.putDriveKeyRing(driveId: driveId, ring: ring);
    }
    await _driveDao.setUnopenedKeyRecords(driveId, attempt.unopenedRecords);

    await _driveDao.writeDriveEntity(
      name: entity.name!,
      entity: entity,
      driveKey: attempt.key,
      profileKey: profileKey,
    );

    _session.markUnlocked(driveId);
  }
}
