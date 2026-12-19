/// Writes a [PinTreePlan]: each entity a data item, signed by the user,
/// packed into bundles, posted to Turbo or straight to the network the way
/// uploads go, and recorded in the drive one bundle at a time.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';

/// How many items a local wallet signs at once. Measured in a release web
/// build: 29 ms an item one at a time, 17 ms eight at a time, and no better
/// at sixteen (D20).
const pinTreeSigningWidth = 8;

/// How many items are made at once.
const prepareBatch = 64;

/// The most item bytes in one Wander batch approval. Wander refuses a batch
/// over 200 KB; this leaves room for how it counts.
const wanderBatchBytes = 150000;

/// The most bytes of one bundle posted straight to the network: a few
/// thousand pins a transaction.
const directBundleBytes = 4 * 1024 * 1024;

/// What a bundle's own data item adds around the items it carries: owner,
/// signature and tags. Generous, so a bundle never passes the limit.
const bundleItemOverheadBytes = 2048;

/// The entities and data items of one bundle, in the plan's order.
class PinTreeBundle {
  PinTreeBundle(this.entities, this.items);

  final List<Entity> entities;
  final List<DataItem> items;
}

/// The plan as data items, not signed yet, and the bundles they go in.
class PreparedPinTree {
  PreparedPinTree({
    required this.plan,
    required this.bundles,
    required this.bundleSizes,
    required this.itemSizesPerBundle,
  });

  final PinTreePlan plan;
  final List<PinTreeBundle> bundles;

  /// What each bundle weighs once signed: what Turbo prices.
  final List<int> bundleSizes;

  /// The signed size of each item, bundle by bundle: what a transaction
  /// direct to the network holds.
  final List<List<int>> itemSizesPerBundle;

  List<DataItem> get items => [for (final b in bundles) ...b.items];

  /// The items signed so far: signing again after a failure or a pause goes
  /// on from here. (A data item can't say whether it's signed: reading its
  /// signature before throws.)
  final Set<DataItem> signed = Set.identity();

  bool get isSigned => signed.length == items.length;
}

/// Groups items of [itemSizes] into bundles of at most [maxBundleBytes],
/// in order: each group is a run of indexes. An item too big for a bundle of
/// its own still gets one.
List<List<int>> packPinTreeBundles(List<int> itemSizes, int maxBundleBytes) {
  final groups = <List<int>>[];
  var current = <int>[];
  var currentBytes = 0;
  int sizeWith(int count, int bytes) =>
      bundleItemOverheadBytes + bundleSize(const []) + 64 * count + bytes;
  for (var i = 0; i < itemSizes.length; i++) {
    final size = itemSizes[i];
    if (current.isNotEmpty &&
        sizeWith(current.length + 1, currentBytes + size) > maxBundleBytes) {
      groups.add(current);
      current = <int>[];
      currentBytes = 0;
    }
    current.add(i);
    currentBytes += size;
  }
  if (current.isNotEmpty) groups.add(current);
  return groups;
}

/// The size of a bundle of items of [itemSizes] once its own data item
/// is signed.
int pinTreeBundleSize(List<int> itemSizes) =>
    bundleItemOverheadBytes + bundleSize(itemSizes);

class PinTreeWriter {
  PinTreeWriter({
    required ArweaveService arweave,
    required TurboUploadService turbo,
    required DriveDao driveDao,
  })  : _arweave = arweave,
        _turbo = turbo,
        _driveDao = driveDao;

  final ArweaveService _arweave;
  final TurboUploadService _turbo;
  final DriveDao _driveDao;

  bool get usesTurbo => _turbo.useTurboUpload;

  /// Makes a data item of every entity in [plan], encrypted under the
  /// destination's newest key when it is private, and packs them into
  /// bundles. Nothing is signed: what it costs can be shown first.
  ///
  /// Throws [DriveWriteKeyException] when the destination's key can't be
  /// written with, and `DriveReadOnlyException` when it's read-only.
  Future<PreparedPinTree> prepare({
    required PinTreePlan plan,
    required PinTreeDestination destination,
    required Wallet wallet,
    required SecretKey? profileKey,
  }) async {
    _arweave.refuseReadOnlyDrive(destination.driveId);
    // Not inside a database transaction: see DriveWriteKeys.forDrive.
    final writeKey = destination.isPrivate
        ? await DriveWriteKeys(driveDao: _driveDao)
            .forDrive(destination.driveId, profileKey: profileKey)
        : null;
    final owner = await wallet.getOwner();

    Future<DataItem> itemOf(Entity entity) async {
      final SecretKey? key = switch (entity) {
        FileEntity() => await writeKey?.forNewFile(entity),
        _ => writeKey?.forDriveOrFolder(entity),
      };
      final item = await entity.asDataItem(key)
        ..setOwner(owner);
      // Only a public pin says what it pins: in a private drive the tags
      // would tell anyone which data the drive holds.
      if (entity is FileEntity && key == null) {
        item
          ..addTag(EntityTag.arFsPin, 'true')
          ..addTag(EntityTag.pinnedDataTx, entity.dataTxId!);
      }
      return item;
    }

    // [prepareBatch] at a time: on the web each key derivation and
    // encryption is a WebCrypto call, and awaited one after another each
    // costs a frame.
    final entities = plan.entities;
    final items = <DataItem>[];
    for (var i = 0; i < entities.length; i += prepareBatch) {
      items.addAll(await Future.wait(
        entities.skip(i).take(prepareBatch).map(itemOf),
      ));
    }

    final sizes = [for (final item in items) signedDataItemSize(item)];
    final maxBytes =
        usesTurbo ? _turbo.maxFreeItemSizeBytes : directBundleBytes;
    final groups = packPinTreeBundles(sizes, maxBytes);
    return PreparedPinTree(
      plan: plan,
      bundles: [
        for (final group in groups)
          PinTreeBundle(
            [for (final i in group) entities[i]],
            [for (final i in group) items[i]],
          ),
      ],
      bundleSizes: [
        for (final group in groups)
          pinTreeBundleSize([for (final i in group) sizes[i]]),
      ],
      itemSizesPerBundle: [
        for (final group in groups) [for (final i in group) sizes[i]],
      ],
    );
  }

  /// Signs every item of [prepared] with [wallet], calling [onSigned] with
  /// how many are done.
  ///
  /// A local wallet (a keyfile, or one made from an Ethereum or Solana
  /// sign-in) signs [pinTreeSigningWidth] at a time. Wander signs in batches,
  /// one approval each, when it can; otherwise one at a time, as every other
  /// Wander write does. [isCanceled] is checked between items or batches.
  Future<void> sign(
    PreparedPinTree prepared,
    Wallet wallet, {
    void Function(int signed, int total)? onSigned,
    bool Function()? isCanceled,
  }) async {
    final items =
        prepared.items.where((i) => !prepared.signed.contains(i)).toList();
    final total = prepared.items.length;
    var signed = total - items.length;
    void report(int count) => onSigned?.call(signed += count, total);

    if (wallet is ArConnectWallet) {
      if (wallet.canBatchSign) {
        await _signInWanderBatches(
            items, wallet, prepared.signed, report, isCanceled);
      } else {
        for (final item in items) {
          if (isCanceled?.call() ?? false) return;
          await item.sign(ArweaveSigner(wallet));
          prepared.signed.add(item);
          report(1);
        }
      }
      return;
    }

    var next = 0;
    Future<void> worker() async {
      while (next < items.length) {
        if (isCanceled?.call() ?? false) return;
        final item = items[next++];
        await item.sign(ArweaveSigner(wallet));
        prepared.signed.add(item);
        report(1);
      }
    }

    await Future.wait([
      for (var i = 0; i < min(pinTreeSigningWidth, items.length); i++) worker(),
    ]);
  }

  Future<void> _signInWanderBatches(
    List<DataItem> items,
    ArConnectWallet wallet,
    Set<DataItem> signed,
    void Function(int count) report,
    bool Function()? isCanceled,
  ) async {
    final owner = await wallet.getOwner();
    var start = 0;
    while (start < items.length) {
      if (isCanceled?.call() ?? false) return;
      var end = start;
      var bytes = 0;
      while (end < items.length &&
          (end == start ||
              bytes + signedDataItemSize(items[end]) <= wanderBatchBytes)) {
        bytes += signedDataItemSize(items[end]);
        end++;
      }
      final batch = items.sublist(start, end);
      final signatures = await wallet.batchSignDataItems(batch);
      if (signatures.length != batch.length) {
        throw StateError('Wander returned ${signatures.length} signatures for '
            '${batch.length} items');
      }
      for (var i = 0; i < batch.length; i++) {
        final given = _GivenSignature(signatures[i]);
        await batch[i].sign(given);
        // A signature over anything else would make an item no gateway
        // accepts: refused here, before anything is posted.
        final valid = await SignatureConfig.arweave
            .verify(given.signedMessage!, signatures[i], owner);
        if (!valid) {
          throw StateError('Wander signed something other than the item');
        }
        signed.add(batch[i]);
      }
      report(batch.length);
      start = end;
    }
  }

  /// Posts [bundle], signed, and records its entities in the drive. A
  /// bundle is posted whole or not at all, so a failure between bundles
  /// leaves every recorded entity on the network.
  ///
  /// [headers] are the cost's (`x-paid-by`) for Turbo. [beforeSubmit] runs
  /// once the outer item is signed, just before the bundle goes out: signing
  /// can wait on Wander's approval, and a check made before it (a drive's
  /// key) may no longer hold. [isCanceled] is asked last of all; true throws
  /// [PinTreePostCanceled].
  ///
  /// Once the network has the bundle, a failure to record it throws
  /// [PinTreeNotRecorded]: it's written, and must not be posted again.
  Future<void> post(
    PinTreeBundle bundle, {
    required Wallet wallet,
    required String destinationDriveId,
    Map<String, String> headers = const {},
    Future<void> Function()? beforeSubmit,
    bool Function()? isCanceled,
  }) async {
    // The last word on read-only, however long signing took.
    _arweave.refuseReadOnlyDrive(destinationDriveId);
    final dataBundle = await DataBundle.fromDataItems(items: bundle.items);
    final String outerId;
    if (usesTurbo) {
      final item = await _arweave.prepareBundledDataItem(dataBundle, wallet);
      await beforeSubmit?.call();
      _arweave.refuseReadOnlyDrive(destinationDriveId);
      if (isCanceled?.call() ?? false) throw const PinTreePostCanceled();
      await _turbo.postDataItem(
        dataItem: item,
        wallet: wallet,
        headers: headers,
      );
      outerId = item.id;
    } else {
      final tx = await _arweave.prepareDataBundleTx(dataBundle, wallet);
      await beforeSubmit?.call();
      _arweave.refuseReadOnlyDrive(destinationDriveId);
      if (isCanceled?.call() ?? false) throw const PinTreePostCanceled();
      await _arweave.postTx(tx);
      outerId = tx.id;
    }

    for (var i = 0; i < bundle.entities.length; i++) {
      bundle.entities[i]
        ..txId = bundle.items[i].id
        ..bundledIn = outerId;
    }
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      lastError = await _record(bundle);
      if (lastError == null) return;
    }
    throw PinTreeNotRecorded(lastError!);
  }

  /// Null when recorded. Its own function, so the loop above leaves no
  /// `try` with a `continue` (dart2js).
  Future<Object?> _record(PinTreeBundle bundle) async {
    try {
      await _driveDao.writeNewEntities(
        folders: bundle.entities.whereType<FolderEntity>().toList(),
        files: bundle.entities.whereType<FileEntity>().toList(),
      );
      return null;
    } catch (e) {
      return e;
    }
  }
}

/// The bundle was not posted: the user canceled while it was being signed.
class PinTreePostCanceled implements Exception {
  const PinTreePostCanceled();
}

/// The bundle is on the network, but this device couldn't record it. The
/// next sync of the drive does.
class PinTreeNotRecorded implements Exception {
  const PinTreeNotRecorded(this.cause);
  final Object cause;
  @override
  String toString() => 'PinTreeNotRecorded($cause)';
}

/// A signature already made, by Wander's batch, applied to an item.
class _GivenSignature implements Signer {
  _GivenSignature(this._signature);

  final Uint8List _signature;
  Uint8List? signedMessage;

  @override
  SignatureConfig get signatureConfig => SignatureConfig.arweave;

  @override
  Future<Uint8List> sign(Uint8List message, [String? context]) async {
    signedMessage = message;
    return _signature;
  }
}
