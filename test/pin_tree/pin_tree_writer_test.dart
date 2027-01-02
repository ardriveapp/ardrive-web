import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/services/arconnect/arconnect_wallet.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../test_utils/drive_key_stubs.dart';
import '../test_utils/utils.dart';
import 'pin_tree_fixtures.dart';

const _public = PinTreeDestination(
  driveId: 'my-drive',
  parentFolderId: 'my-root',
  isPrivate: false,
);

/// A source of [files] files in one folder.
PinTreeSource _source(int files) => PinTreeSource.collect(
      driveId: sourceDriveId,
      ownerAddress: sourceOwner,
      rootFolderId: sourceRoot,
      rootName: 'Photos',
      allFolders: [
        sourceFolder(sourceRoot, null),
        sourceFolder('a', sourceRoot)
      ],
      allFiles: [
        for (var i = 0; i < files; i++)
          sourceFile('f$i', i.isEven ? 'a' : sourceRoot),
      ],
    );

String _tag(DataItem item, String name) => decodeBase64ToString(
    item.tags.firstWhere((t) => decodeBase64ToString(t.name) == name).value);

bool _hasTag(DataItem item, String name) =>
    item.tags.any((t) => decodeBase64ToString(t.name) == name);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PackageInfo.setMockInitialValues(
    appName: 'ArDrive',
    packageName: 'ardrive',
    version: '3.0.0',
    buildNumber: '1',
    buildSignature: '',
  );
  registerFallbackValue(DataItem());
  registerFallbackValue(getTestWallet());
  registerFallbackValue(_FakeBundle());
  registerFallbackValue(Transaction());
  registerFallbackValue(Uint8List(0));
  registerFallbackValue(<DataItem>[]);

  late MockArweaveService arweave;
  late MockTurboUploadService turbo;
  final wallet = getTestWallet();

  setUp(() {
    arweave = MockArweaveService();
    turbo = MockTurboUploadService();
    when(() => arweave.refuseReadOnlyDrive(any())).thenReturn(null);
    when(() => turbo.useTurboUpload).thenReturn(true);
    when(() => turbo.maxFreeItemSizeBytes).thenReturn(100000);
  });

  group('packPinTreeBundles', () {
    test('keeps order and stays under the limit', () {
      final sizes = List.filled(200, 1800);
      final groups = packPinTreeBundles(sizes, 100000);

      expect([for (final g in groups) ...g], List.generate(200, (i) => i));
      for (final g in groups) {
        expect(pinTreeBundleSize([for (final i in g) sizes[i]]),
            lessThanOrEqualTo(100000));
      }
      // About 52 pins of 1.8 KB a bundle, as measured.
      expect(groups.first.length, inInclusiveRange(50, 53));
    });

    test('an item bigger than a bundle still gets one of its own', () {
      expect(packPinTreeBundles([10, 200000, 10], 100000), [
        [0],
        [1],
        [2],
      ]);
    });

    test('nothing to pack is no bundle', () {
      expect(packPinTreeBundles(const [], 100000), isEmpty);
    });
  });

  group('prepare', () {
    test('a public pin carries the pin tags, a folder does not', () async {
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());
      final plan =
          planPinTree(source: _source(2), destination: _public, rootName: 'P');

      final prepared = await writer.prepare(
        plan: plan,
        destination: _public,
        wallet: wallet,
        profileKey: null,
      );
      final items = prepared.items;

      expect(items, hasLength(plan.entityCount));
      final folderItem = items.first;
      expect(_tag(folderItem, EntityTag.entityType), EntityTypeTag.folder);
      expect(_hasTag(folderItem, EntityTag.arFsPin), isFalse);

      final pinItem = items.last;
      final pin = plan.files.last;
      expect(_tag(pinItem, EntityTag.arFsPin), 'true');
      expect(_tag(pinItem, EntityTag.pinnedDataTx), pin.dataTxId);
      final json = jsonDecode(utf8.decode(pinItem.data));
      expect(json['pinnedDataOwner'], sourceOwner);
      expect(json[pinnedFromEntityIdKey], isNotNull);
      verify(() => arweave.refuseReadOnlyDrive('my-drive')).called(1);
    });

    test('a private destination encrypts every item and names no data',
        () async {
      final dao = MockDriveDao();
      final profileKey = SecretKey(List.filled(32, 1));
      stubDriveKeys(
        dao,
        driveId: 'my-drive',
        driveKey: DriveKey(SecretKey(List.filled(32, 7)), false),
        profileKey: profileKey,
      );
      const destination = PinTreeDestination(
        driveId: 'my-drive',
        parentFolderId: 'my-root',
        isPrivate: true,
      );
      final writer =
          PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: dao);
      final plan = planPinTree(
          source: _source(2), destination: destination, rootName: 'P');

      final prepared = await writer.prepare(
        plan: plan,
        destination: destination,
        wallet: wallet,
        profileKey: profileKey,
      );

      for (final item in prepared.items) {
        expect(_tag(item, EntityTag.cipher), isNotEmpty);
        expect(_hasTag(item, EntityTag.arFsPin), isFalse);
        expect(_hasTag(item, EntityTag.pinnedDataTx), isFalse);
        expect(utf8.decode(item.data, allowMalformed: true),
            isNot(contains(plan.files.first.dataTxId!)));
      }
      // No dataKey: a pin's data is public, never under a key.
      for (final file in plan.files) {
        expect(file.dataKey, isNull);
      }
    });

    test('straight to the network packs into bigger bundles', () async {
      when(() => turbo.useTurboUpload).thenReturn(false);
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());
      final plan = planPinTree(
          source: _source(120), destination: _public, rootName: 'P');

      final prepared = await writer.prepare(
        plan: plan,
        destination: _public,
        wallet: wallet,
        profileKey: null,
      );

      expect(prepared.bundles, hasLength(1));
    });
  });

  group('sign', () {
    test('signs every item, and a real bundle of them fits a free item',
        () async {
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());
      final plan = planPinTree(
          source: _source(120), destination: _public, rootName: 'P');
      final prepared = await writer.prepare(
        plan: plan,
        destination: _public,
        wallet: wallet,
        profileKey: null,
      );
      final progress = <int>[];

      await writer.sign(prepared, wallet,
          onSigned: (signed, total) => progress.add(signed));

      expect(prepared.isSigned, isTrue);
      expect(progress.last, plan.entityCount);
      expect(prepared.bundles.length, greaterThan(1));
      for (var b = 0; b < prepared.bundles.length; b++) {
        final bundle = prepared.bundles[b];
        for (final item in bundle.items) {
          expect(await item.verify(), isTrue);
        }
        final outer = DataItem.withBlobData(
          data: (await DataBundle.fromDataItems(items: bundle.items)).blob,
        )
          ..addTag('App-Name', 'ArDrive-App')
          ..addTag('App-Platform', 'Web')
          ..addTag('App-Version', '3.0.0')
          ..addTag('Unix-Time', '1734500000')
          ..addTag('Bundle-Format', 'binary')
          ..addTag('Bundle-Version', '2.0.0')
          ..setOwner(await wallet.getOwner());
        await outer.sign(ArweaveSigner(wallet));
        final size = (await outer.asBinary()).length;
        expect(size, lessThanOrEqualTo(100000));
        expect(size, lessThanOrEqualTo(prepared.bundleSizes[b]));
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('stops between items when canceled, and goes on after', () async {
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());
      final plan =
          planPinTree(source: _source(30), destination: _public, rootName: 'P');
      final prepared = await writer.prepare(
        plan: plan,
        destination: _public,
        wallet: wallet,
        profileKey: null,
      );
      var canceled = false;

      await writer.sign(prepared, wallet,
          isCanceled: () => canceled,
          onSigned: (signed, _) => canceled = signed >= 10);

      expect(prepared.isSigned, isFalse);
      expect(prepared.signed.length, lessThan(plan.entityCount));

      await writer.sign(prepared, wallet);
      expect(prepared.isSigned, isTrue);
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('sign with Wander', () {
    late _MockWander wander;
    setUp(() async {
      wander = _MockWander();
      final owner = await wallet.getOwner();
      when(() => wander.getOwner()).thenAnswer((_) async => owner);
      when(() => wander.canBatchSign).thenReturn(true);
    });

    Future<PreparedPinTree> preparedTree(int files) async {
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());
      return writer.prepare(
        plan: planPinTree(
            source: _source(files), destination: _public, rootName: 'P'),
        destination: _public,
        wallet: wander,
        profileKey: null,
      );
    }

    test('one approval a batch, each under what Wander takes', () async {
      final batches = <int>[];
      when(() => wander.batchSignDataItems(any())).thenAnswer((call) async {
        final items = call.positionalArguments.first as List<DataItem>;
        batches.add(items.length);
        // What Wander does: the same signature the key makes over each item.
        return [
          for (final item in items)
            await item
                .sign(ArweaveSigner(wallet))
                .then((_) => decodeBase64ToBytes(item.signature)),
        ];
      });
      final prepared = await preparedTree(120);
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());

      await writer.sign(prepared, wander);

      expect(prepared.isSigned, isTrue);
      expect(batches.length, greaterThan(1));
      expect(batches.fold<int>(0, (a, b) => a + b), prepared.items.length);
      for (final item in prepared.items) {
        expect(await item.verify(), isTrue);
      }
      verifyNever(() => wander.sign(any(), any()));
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('refuses a signature over anything but the item', () async {
      when(() => wander.batchSignDataItems(any())).thenAnswer((call) async => [
            for (final _ in call.positionalArguments.first as List<DataItem>)
              Uint8List(512),
          ]);
      final prepared = await preparedTree(2);
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());

      await expectLater(writer.sign(prepared, wander), throwsStateError);
      expect(prepared.signed, isEmpty);
    });

    test('a Wander without batches signs one item at a time', () async {
      when(() => wander.canBatchSign).thenReturn(false);
      when(() => wander.sign(any(), any()))
          .thenAnswer((call) => wallet.sign(call.positionalArguments.first));
      final prepared = await preparedTree(3);
      final writer = PinTreeWriter(
          arweave: arweave, turbo: turbo, driveDao: MockDriveDao());

      await writer.sign(prepared, wander);

      expect(prepared.isSigned, isTrue);
      verify(() => wander.sign(any(), any())).called(prepared.items.length);
    });
  });

  group('post', () {
    late Database db;
    setUp(() async {
      db = getTestDb();
      await db.into(db.drives).insert(DrivesCompanion.insert(
            id: 'my-drive',
            rootFolderId: 'my-root',
            ownerAddress: 'me',
            name: 'Mine',
            privacy: DrivePrivacyTag.public,
          ));
    });
    tearDown(() => db.close());

    Future<PreparedPinTree> signedTree(PinTreeWriter writer) async {
      final plan =
          planPinTree(source: _source(4), destination: _public, rootName: 'P');
      final prepared = await writer.prepare(
        plan: plan,
        destination: _public,
        wallet: wallet,
        profileKey: null,
      );
      await writer.sign(prepared, wallet);
      return prepared;
    }

    test('posts to Turbo with the cost headers and records the entities',
        () async {
      final bundleItem = DataItem.withBlobData(data: Uint8List(1))
        ..setOwner(await wallet.getOwner());
      await bundleItem.sign(ArweaveSigner(wallet));
      when(() => arweave.prepareBundledDataItem(any(), any()))
          .thenAnswer((_) async => bundleItem);
      when(() => turbo.postDataItem(
            dataItem: any(named: 'dataItem'),
            wallet: any(named: 'wallet'),
            headers: any(named: 'headers'),
          )).thenAnswer((_) async {});
      final writer =
          PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: db.driveDao);
      final prepared = await signedTree(writer);
      final bundle = prepared.bundles.single;

      await writer.post(
        bundle,
        wallet: wallet,
        destinationDriveId: 'my-drive',
        headers: const {'x-paid-by': 'friend'},
      );

      verify(() => turbo.postDataItem(
            dataItem: bundleItem,
            wallet: wallet,
            headers: const {'x-paid-by': 'friend'},
          )).called(1);

      final plan = prepared.plan;
      final root =
          await db.driveDao.folderById(folderId: plan.root.id!).getSingle();
      expect(root.name, 'P');
      expect(root.parentFolderId, 'my-root');
      expect(jsonDecode(root.customJsonMetadata!)[pinnedFromEntityIdKey],
          sourceRoot);
      final files = await (db.select(db.fileEntries)
            ..where((f) => f.driveId.equals('my-drive')))
          .get();
      expect(files, hasLength(4));
      for (final file in files) {
        expect(file.pinnedDataOwnerAddress, sourceOwner);
        expect(jsonDecode(file.customJsonMetadata!)[pinnedFromDriveIdKey],
            sourceDriveId);
      }
      final plannedFile = plan.files.first;
      expect(plannedFile.txId, bundle.items[plan.folders.length].id);
      final revisions = await db.select(db.fileRevisions).get();
      expect(revisions, hasLength(4));
      // Matched to the outer item by arDriveTransactionsAmong.
      expect(revisions.map((r) => r.bundledIn).toSet(), {bundleItem.id});
      expect(files.map((f) => f.bundledIn).toSet(), {bundleItem.id});
      expect(await db.select(db.folderRevisions).get(), hasLength(2));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('cancel before the outer item goes out posts nothing', () async {
      final bundleItem = DataItem.withBlobData(data: Uint8List(1))
        ..setOwner(await wallet.getOwner());
      await bundleItem.sign(ArweaveSigner(wallet));
      when(() => arweave.prepareBundledDataItem(any(), any()))
          .thenAnswer((_) async => bundleItem);
      final writer =
          PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: db.driveDao);
      final prepared = await signedTree(writer);

      await expectLater(
        writer.post(prepared.bundles.single,
            wallet: wallet,
            destinationDriveId: 'my-drive',
            isCanceled: () => true),
        throwsA(isA<PinTreePostCanceled>()),
      );
      verifyNever(() => turbo.postDataItem(
            dataItem: any(named: 'dataItem'),
            wallet: any(named: 'wallet'),
            headers: any(named: 'headers'),
          ));
      expect(await db.select(db.fileEntries).get(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a check that fails once the outer item is signed posts nothing',
        () async {
      final bundleItem = DataItem.withBlobData(data: Uint8List(1))
        ..setOwner(await wallet.getOwner());
      await bundleItem.sign(ArweaveSigner(wallet));
      when(() => arweave.prepareBundledDataItem(any(), any()))
          .thenAnswer((_) async => bundleItem);
      final writer =
          PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: db.driveDao);
      final prepared = await signedTree(writer);

      await expectLater(
        writer.post(prepared.bundles.single,
            wallet: wallet,
            destinationDriveId: 'my-drive',
            beforeSubmit: () async => throw const DriveWriteKeyException(
                'changed',
                passwordChanged: true)),
        throwsA(isA<DriveWriteKeyException>()),
      );
      verifyNever(() => turbo.postDataItem(
            dataItem: any(named: 'dataItem'),
            wallet: any(named: 'wallet'),
            headers: any(named: 'headers'),
          ));
      expect(await db.select(db.fileEntries).get(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('straight to the network posts one transaction', () async {
      when(() => turbo.useTurboUpload).thenReturn(false);
      final tx = Transaction.withBlobData(data: Uint8List(1))
        ..setOwner(await wallet.getOwner())
        ..setLastTx('YW5jaG9y')
        ..setReward(BigInt.one);
      await tx.sign(ArweaveSigner(wallet));
      when(() => arweave.prepareDataBundleTx(any(), any()))
          .thenAnswer((_) async => tx);
      when(() => arweave.postTx(any())).thenAnswer((_) async {});
      final writer =
          PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: db.driveDao);
      final prepared = await signedTree(writer);

      await writer.post(prepared.bundles.single,
          wallet: wallet, destinationDriveId: 'my-drive');

      verify(() => arweave.postTx(tx)).called(1);
      verifyNever(() => turbo.postDataItem(
            dataItem: any(named: 'dataItem'),
            wallet: any(named: 'wallet'),
            headers: any(named: 'headers'),
          ));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('records nothing when the post fails', () async {
      when(() => arweave.prepareBundledDataItem(any(), any()))
          .thenAnswer((_) async => DataItem());
      when(() => turbo.postDataItem(
            dataItem: any(named: 'dataItem'),
            wallet: any(named: 'wallet'),
            headers: any(named: 'headers'),
          )).thenThrow(Exception('gateway down'));
      final writer =
          PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: db.driveDao);
      final prepared = await signedTree(writer);

      await expectLater(
        writer.post(prepared.bundles.single,
            wallet: wallet, destinationDriveId: 'my-drive'),
        throwsException,
      );
      expect(await db.select(db.fileEntries).get(), isEmpty);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  test('a bundle of signed pins is priced by its signed size', () {
    expect(pinTreeBundleSize([1000, 1000]),
        bundleItemOverheadBytes + bundleSize([1000, 1000]));
  });
}

class _FakeBundle extends Fake implements DataBundle {}

class _MockWander extends Mock implements ArConnectWallet {}
