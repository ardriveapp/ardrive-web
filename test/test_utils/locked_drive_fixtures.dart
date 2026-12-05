import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:ardrive/utils/key_value_store.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_argon2id.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:ardrive/entities/drive_signature.dart';
import 'package:ardrive/entities/drive_signature_type.dart';
import 'package:ardrive/services/arconnect/arconnect.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter_test/flutter_test.dart';

/// A drive transaction as the gateway lists it, built in memory.
class FakeDriveTx with TransactionCommonMixin {
  FakeDriveTx({
    required String id,
    required String ownerAddress,
    required Map<String, String> tags,
  }) {
    this.id = id;
    owner = TransactionCommonMixin$Owner()..address = ownerAddress;
    this.tags = [
      for (final entry in tags.entries)
        TransactionCommonMixin$Tag()
          ..name = entry.key
          ..value = entry.value,
    ];
  }
}

/// A private drive as it is on chain: its newest metadata transaction and
/// that metadata, encrypted with the key [password] derives for [wallet].
class PrivateDriveFixture {
  PrivateDriveFixture({
    required this.driveId,
    required this.tx,
    required this.data,
    required this.key,
    this.record,
  });

  final String driveId;
  final TransactionCommonMixin tx;
  final Uint8List data;

  /// The key that opens it.
  final DriveKey key;

  /// For a v1 drive made with a stored signature: the drive-signature record.
  final DriveSignatureEntity? record;
}

int _txCounter = 0;

/// Makes a private drive whose key is derived from [passwordInfo] - the bytes
/// the HKDF takes - so a test can make the drives core-js makes for a
/// non-ASCII password, as well as web's.
///
/// [withRecord] makes a v1 drive whose v1 signature is stored on chain
/// encrypted under its v2 key, as the migration writes.
Future<PrivateDriveFixture> makePrivateDrive({
  required Wallet wallet,
  required String driveId,
  required List<int> passwordInfo,
  DriveSignatureType signatureType = DriveSignatureType.v2,
  bool withRecord = false,
  String name = 'Drive',
  String rootFolderId = '11111111-1111-4111-8111-111111111111',
  int unixTime = 1790000000,
}) async {
  final crypto = ArDriveCrypto();

  DriveKey key;
  DriveSignatureEntity? record;

  if (withRecord) {
    final v1Signature = await crypto.walletSignatureForDrive(
        wallet, driveId, DriveSignatureType.v1);
    final v2Signature = await crypto.walletSignatureForDrive(
        wallet, driveId, DriveSignatureType.v2);
    final v2Key = await crypto.driveKeyFromSignature(v2Signature, passwordInfo,
        generated: false);
    final box = await crypto.encrypt(v1Signature, v2Key.key);

    record = DriveSignatureEntity(
      driveId: driveId,
      signatureFormat: '1',
      cipher: 'AES256-GCM',
      cipherIv: utils.encodeBytesToBase64(box.nonce),
      data: Uint8List.fromList(box.concatenation(nonce: false)),
    );
    key = await crypto.driveKeyFromSignature(v1Signature, passwordInfo,
        generated: false);
  } else {
    final signature =
        await crypto.walletSignatureForDrive(wallet, driveId, signatureType);
    key = await crypto.driveKeyFromSignature(signature, passwordInfo,
        generated: true);
  }

  final box = await crypto.encrypt(
    Uint8List.fromList(
        utf8.encode(json.encode({'name': name, 'rootFolderId': rootFolderId}))),
    key.key,
  );

  final tx = FakeDriveTx(
    id: 'drive-tx-${_txCounter++}',
    ownerAddress: await wallet.getAddress(),
    tags: {
      EntityTag.arFs: '0.15',
      EntityTag.entityType: EntityTypeTag.drive,
      EntityTag.driveId: driveId,
      EntityTag.drivePrivacy: DrivePrivacyTag.private,
      EntityTag.driveAuthMode: DriveAuthModeTag.password,
      if (signatureType != DriveSignatureType.v1 || !withRecord)
        EntityTag.signatureType: signatureType.value,
      EntityTag.cipher: 'AES256-GCM',
      EntityTag.cipherIv: utils.encodeBytesToBase64(box.nonce),
      EntityTag.unixTime: '$unixTime',
    },
  );

  return PrivateDriveFixture(
    driveId: driveId,
    tx: tx,
    data: Uint8List.fromList(box.concatenation(nonce: false)),
    key: key,
    record: record,
  );
}

/// A private drive with the ArFS 0.16 `argon2id-v1` key, made by [kdf] (pass
/// the one the unlocker under test uses: tests swap in a fast Argon2id).
/// [derivationTag] is the `Drive-Key-Derivation` tag; null leaves it off, as
/// a tool that dropped it on a rename would.
Future<PrivateDriveFixture> makeArgon2idPrivateDrive({
  required Wallet wallet,
  required String driveId,
  required String password,
  required DriveKeyArgon2id kdf,
  String? derivationTag = driveKeyArgon2idV1,
  String name = 'Drive',
  String rootFolderId = '11111111-1111-4111-8111-111111111111',
  int unixTime = 1790000000,
}) async {
  final crypto = ArDriveCrypto();
  final owner = await wallet.getAddress();
  final signature = await crypto.walletSignatureForDrive(
      wallet, driveId, DriveSignatureType.v2);
  final key = await kdf.driveKey(
    stretched: await kdf.stretch(password, owner),
    walletSignature: signature,
    driveId: driveId,
  );

  final box = await crypto.encrypt(
    Uint8List.fromList(
        utf8.encode(json.encode({'name': name, 'rootFolderId': rootFolderId}))),
    key.key,
  );

  final tx = FakeDriveTx(
    id: 'drive-tx-${_txCounter++}',
    ownerAddress: owner,
    tags: {
      EntityTag.arFs: '0.15',
      EntityTag.entityType: EntityTypeTag.drive,
      EntityTag.driveId: driveId,
      EntityTag.drivePrivacy: DrivePrivacyTag.private,
      EntityTag.driveAuthMode: DriveAuthModeTag.password,
      EntityTag.signatureType: DriveSignatureType.v2.value,
      if (derivationTag != null) driveKeyDerivationTag: derivationTag,
      EntityTag.cipher: 'AES256-GCM',
      EntityTag.cipherIv: utils.encodeBytesToBase64(box.nonce),
      EntityTag.unixTime: '$unixTime',
    },
  );

  return PrivateDriveFixture(
    driveId: driveId,
    tx: tx,
    data: Uint8List.fromList(box.concatenation(nonce: false)),
    key: key,
  );
}

/// A fast stand-in for Argon2id that counts its calls: SHA-256 of the
/// password and salt. Not Argon2id, so its keys match no vector; for tests
/// of how often and when the hash runs.
class CountingArgon2id implements Argon2idKdf {
  int calls = 0;

  /// Throws as an Argon2id that couldn't load.
  bool fail = false;

  @override
  Future<Uint8List> derive({
    required List<int> password,
    required List<int> salt,
    required Argon2Settings settings,
  }) async {
    calls++;
    await Future<void>.delayed(Duration.zero);
    if (fail) throw StateError('Argon2id did not load');
    final hash = await Sha256().hash([...password, ...salt]);
    return Uint8List.fromList(hash.bytes);
  }
}

/// [makePrivateDrive] with a password, encoded as web encodes it.
Future<PrivateDriveFixture> makeWebPrivateDrive({
  required Wallet wallet,
  required String driveId,
  required String password,
  DriveSignatureType signatureType = DriveSignatureType.v2,
  bool withRecord = false,
  String name = 'Drive',
  int unixTime = 1790000000,
}) =>
    makePrivateDrive(
      wallet: wallet,
      driveId: driveId,
      passwordInfo: utf8.encode(password),
      signatureType: signatureType,
      withRecord: withRecord,
      name: name,
      unixTime: unixTime,
    );

/// Counts a wallet's signatures, and can make it refuse them the way a
/// cancelled Wander prompt does. Use [wallet].
class SignatureCounter {
  SignatureCounter(Map<String, dynamic> jwk) {
    wallet = Wallet.fromJwk(jwk, onSign: (_, __) {
      signatures++;
      if (refuse) {
        throw Exception('User cancelled the signature');
      }
    });
  }

  late final Wallet wallet;

  int signatures = 0;
  bool refuse = false;
}

/// Wander, as far as signing goes: every signature is a prompt, counted, and
/// it can be made to cancel them, fail them, or answer v2 differently each
/// time. Signs with [inner], so its keys are the JWK wallet's. Use [wallet].
class FakeWander extends Fake implements ArConnectService {
  FakeWander(this.inner);

  final Wallet inner;

  late final ArConnectWallet wallet = ArConnectWallet(this);

  int prompts = 0;

  /// Throws what Wander throws when its prompt is cancelled.
  bool cancel = false;

  /// Throws as a wallet that can't sign at all.
  bool fail = false;

  /// Throws what ArDrive's own "Wander didn't answer" prompt ends in when
  /// the person picks Cancel.
  bool gaveUp = false;

  /// Throws what a reconnect onto another wallet ends in.
  bool otherWallet = false;

  /// Throws what Wander throws once ArDrive has lost its permissions.
  bool missingPermission = false;

  /// The saved account's wallet, which asks through [ArConnectPrompt].
  Future<ArConnectWallet> savedWallet() async =>
      ArConnectWallet(this, publicKey: await inner.getOwner());

  @override
  bool isExtensionPresent() => true;

  /// Answers every v2 (data item) signature with fresh random bytes.
  bool varyV2 = false;

  /// Has `batchSignDataItem`, as Wander 1.41 does. Off by default, which is
  /// an older Wander: every drive is then asked for on its own.
  bool batch = false;

  /// How many batch approvals were asked for. Each also counts in [prompts].
  int batches = 0;

  /// How many items the last batch held.
  int lastBatchSize = 0;

  /// Cancels the batch prompt only.
  bool cancelBatch = false;

  /// Refuses the batch after it is approved, as Wander does for a hardware
  /// wallet.
  bool refuseBatch = false;

  /// Answers the batch with random bytes, as a Wander that ignored
  /// `saltLength: 0` would.
  bool varyBatch = false;

  /// Signs the batch's first item right and answers the rest with random
  /// bytes: a Wander that a single spot check would pass.
  bool partialBatch = false;

  /// Returns the batch's signatures in reverse order.
  bool reverseBatch = false;

  /// Never answers the batch: a Wander that is locked, or a popup closed.
  bool hangBatch = false;

  void _prompt() {
    prompts++;
    if (cancel) throw Exception('User cancelled the auth');
    if (fail) throw Exception('Wallet is locked');
    if (otherWallet) throw const ArConnectWalletMismatchException();
    if (missingPermission) {
      throw Exception(
          'Missing permission(s) for "signDataItem": SIGN_TRANSACTION');
    }
    if (gaveUp) {
      throw const ArConnectUnavailableException(
          ArConnectUnavailableReason.noAnswer);
    }
  }

  Uint8List _random() {
    final random = Random.secure();
    return Uint8List.fromList(List.generate(512, (_) => random.nextInt(256)));
  }

  @override
  bool isBatchSignSupported() => batch;

  @override
  Future<List<Uint8List>> batchSignDataItems(List<DataItem> dataItems) async {
    if (!batch) throw UnimplementedError('this Wander has no batch signing');
    batches++;
    lastBatchSize = dataItems.length;
    if (hangBatch) return Completer<List<Uint8List>>().future;
    prompts++;
    if (cancel || cancelBatch) {
      throw Exception('User cancelled the AuthRequest');
    }
    if (missingPermission) {
      throw Exception(
          'Missing permission(s) for "batchSignDataItem": SIGN_TRANSACTION');
    }
    if (refuseBatch) {
      throw Exception(
          'Only local wallets are currently supported for batch signing');
    }
    final signatures = [
      for (var i = 0; i < dataItems.length; i++)
        if (varyBatch || (partialBatch && i > 0))
          _random()
        else
          await () async {
            await dataItems[i].sign(ArweaveSigner(inner));
            return utils.decodeBase64ToBytes(dataItems[i].signature);
          }(),
    ];
    return reverseBatch ? signatures.reversed.toList() : signatures;
  }

  @override
  Future<String> getWalletAddress() => inner.getAddress();

  @override
  Future<String> getPublicKey() => inner.getOwner();

  @override
  Future<Uint8List> getSignature(Uint8List message) async {
    _prompt();
    return inner.sign(message);
  }

  @override
  Future<Uint8List> signDataItem(DataItem dataItem) async {
    _prompt();
    if (varyV2) return _random();
    await dataItem.sign(ArweaveSigner(inner));
    return utils.decodeBase64ToBytes(dataItem.signature);
  }
}

/// A [KeyValueStore] in memory: this device's preferences, for one test.
class MemoryKeyValueStore implements KeyValueStore {
  final values = <String, Object>{};

  @override
  Future<bool> putString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  String? getString(String key) => values[key] as String?;

  @override
  Future<bool> putBool(String key, bool value) async {
    values[key] = value;
    return true;
  }

  @override
  bool? getBool(String key) => values[key] as bool?;

  @override
  Future<bool> remove(String key) async => values.remove(key) != null;

  @override
  Set<String> getKeys() => values.keys.toSet();
}
