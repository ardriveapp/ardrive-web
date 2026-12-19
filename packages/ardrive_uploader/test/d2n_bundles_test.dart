@TestOn('vm')
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_uploader/src/cost_calculator.dart';
import 'package:ardrive_uploader/src/data_bundler.dart';
import 'package:ardrive_uploader/src/streamed_upload.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart' hide Cipher;
import 'package:fpdart/fpdart.dart' show TaskEither;
import 'package:mocktail/mocktail.dart';
import 'package:pst/pst.dart';
import 'package:test/test.dart';

class MockAppInfoServices extends Mock implements AppInfoServices {}

class MockDataBundler extends Mock implements DataBundler<TransactionResult> {}

class MockDataBundlerFactory extends Mock implements DataBundlerFactory {}

class MockStreamedUploadFactory extends Mock implements StreamedUploadFactory {}

class MockStreamedUpload extends Mock implements StreamedUpload {}

class MockUploadController extends Mock implements UploadController {}

class MockDataItemResult extends Mock implements DataItemResult {}

class MockWallet extends Mock implements Wallet {}

class FakeUploadTask extends Fake implements UploadTask {}

class MockCostCalculator extends Mock
    implements UploadCostEstimateCalculatorForAR {}

class MockPstService extends Mock implements PstService {}

class MockArweave extends Mock implements Arweave {}

class MockMetadataGenerator extends Mock
    implements ARFSUploadMetadataGenerator {}

class FakeUploadItem extends Fake implements UploadItem {}

/// A transaction whose chunks can really be streamed. Its signature is never
/// checked: nothing in these tests reaches a network.
Future<TransactionResult> _transaction(String id) async {
  final data = Uint8List.fromList(List.generate(1024, (i) => i % 256));
  final prepared =
      (await prepareChunksTaskEither(() => Stream.value(data)).run())
          .getOrElse((error) => throw error);
  return TransactionResult(
    id: id,
    anchor: 'dGVzdC1hbmNob3I',
    owner: 'b3duZXI',
    tags: [],
    target: '',
    quantity: BigInt.zero,
    dataRoot: prepared.dataRoot,
    dataSize: data.length,
    reward: BigInt.one,
    signature: 'c2lnbmF0dXJl',
    chunkStreamGenerator: () => getChunks(
        Stream.value(data), prepared.chunks, prepared.dataRoot, data.length),
    chunks: prepared.chunks,
  );
}

int _mib(int n) => MiB(n).size;

void main() {
  group('groupFilesIntoD2nBundles', () {
    List<List<int>> group(List<int> sizes) =>
        groupFilesIntoD2nBundles(sizes, (size) => size);

    test('puts small files in one bundle', () {
      expect(group(List.filled(10, 150 * 1024)), hasLength(1));
    });

    test('sends a file of the cipher limit or more alone', () {
      final big = d2nBundleFileBytes;
      expect(group([1000, big, 2000, big + 1]), [
        [big + 1],
        [big],
        [2000, 1000],
      ]);
    });

    test('a file of the limit shares with nothing, not even an empty file', () {
      final big = d2nBundleFileBytes;
      expect(group([0, big]), [
        [big],
        [0],
      ]);
    });

    test('starts a new bundle before passing the byte limit', () {
      expect(group([_mib(40), _mib(40), _mib(40), _mib(1)]), [
        [_mib(40), _mib(40)],
        [_mib(40), _mib(1)],
      ]);
    });

    test('fills a bundle to exactly the byte limit', () {
      final half = d2nBundleFileBytes ~/ 2;
      expect(group([half, half]), [
        [half, half],
      ]);
    });

    test('starts a new bundle before passing the file limit', () {
      final bundles = group(List.filled(d2nMaxFilesPerBundle * 2 + 3, 10));
      expect(bundles.map((b) => b.length),
          [d2nMaxFilesPerBundle, d2nMaxFilesPerBundle, 3]);
    });

    test('a file limit leaves room for every file to have two thumbnails', () {
      expect(d2nMaxFilesPerBundle * d2nMaxDataItemsPerFile,
          lessThanOrEqualTo(d2nMaxBundleDataItems));
    });

    test('gives the same bundles whatever order the files come in', () {
      final random = Random(18);
      final sizes = [
        for (var i = 0; i < 400; i++) random.nextInt(_mib(30)),
        d2nBundleFileBytes,
        d2nBundleFileBytes + 5,
      ];
      final expected = group(sizes);
      for (var i = 0; i < 5; i++) {
        expect(group([...sizes]..shuffle(random)), expected);
      }
    });

    test('keeps every file exactly once', () {
      final random = Random(3);
      final files = [
        for (var i = 0; i < 300; i++) (i, random.nextInt(_mib(9)))
      ];
      final bundles = groupFilesIntoD2nBundles(files, (f) => f.$2);
      final seen = [for (final b in bundles) ...b.map((f) => f.$1)]..sort();
      expect(seen, [for (var i = 0; i < 300; i++) i]);
    });

    test('makes no bundle of nothing', () {
      expect(group([]), isEmpty);
    });
  });

  group('d2nThumbnailAllowance', () {
    test('allows for thumbnails only on images that get them', () {
      expect(d2nThumbnailAllowance('image/jpeg'), d2nThumbnailAllowanceBytes);
      expect(d2nThumbnailAllowance('image/svg+xml'), 0);
      expect(d2nThumbnailAllowance('text/plain'), 0);
      expect(d2nThumbnailAllowance(null), 0);
    });
  });

  group('fileBundleItems', () {
    DataItemResult item(String id) {
      final result = MockDataItemResult();
      when(() => result.id).thenReturn(id);
      return result;
    }

    Future<PreparedThumbnail> thumbnail(String id) async => PreparedThumbnail(
          file: await IOFile.fromData(Uint8List(0),
              name: 't', lastModifiedDate: DateTime(2026)),
          dataItem: item(id),
          metadata: ThumbnailUploadMetadata(
            height: 1,
            width: 1,
            size: 0,
            name: 'small',
            relatesTo: 'data',
            contentType: 'image/jpeg',
            originalFileId: 'file',
          ),
        );

    test('is the metadata, the data and every thumbnail of a file', () async {
      final small = await thumbnail('small');
      final large = await thumbnail('large');
      final file = UploadFilePreparation(
        dataItemFiles: const [],
        metadataSignedDataItemResult: item('metadata'),
        dataSignedDataItemResult: item('data'),
        thumbnails: [small, large],
      );

      expect(fileBundleItems(file).map((i) => i.id),
          ['metadata', 'data', 'small', 'large']);
    });

    test('refuses a file without its metadata or its data', () {
      expect(
        () => fileBundleItems(UploadFilePreparation(
          dataItemFiles: const [],
          dataSignedDataItemResult: item('data'),
        )),
        throwsStateError,
      );
      expect(
        () => fileBundleItems(UploadFilePreparation(
          dataItemFiles: const [],
          metadataSignedDataItemResult: item('metadata'),
        )),
        throwsStateError,
      );
    });
  });

  group('UploadFileBundleStrategy', () {
    late MockDataBundler bundler;
    late MockStreamedUploadFactory streamedUploadFactory;
    late MockStreamedUpload streamedUpload;
    late MockUploadController controller;
    late List<FileBundleUploadTask> updates;
    late List<String> prepared;

    setUpAll(() {
      registerFallbackValue(FakeUploadTask());
      registerFallbackValue(FakeUploadItem());
      registerFallbackValue(MockWallet());
      registerFallbackValue(<UploadFilePreparation>[]);
    });

    Future<UploadFilePreparation> prepare({
      required IOFile file,
      required ARFSFileUploadMetadata metadata,
      required Wallet wallet,
      driveKey,
      bool addThumbnail = true,
    }) async {
      prepared.add(file.name);
      return UploadFilePreparation(dataItemFiles: const []);
    }

    UploadFileBundleStrategy strategy({
      PrepareFileForBundle? prepareFile,
    }) =>
        UploadFileBundleStrategy(
          dataBundler: bundler,
          streamedUploadFactory: streamedUploadFactory,
          prepareFile: prepareFile ?? prepare,
        );

    Future<FileBundleUploadTask> task(List<String> names,
        {UploadItem? uploadItem}) async {
      return FileBundleUploadTask(
        files: [
          for (final name in names)
            (
              await IOFile.fromData(Uint8List(1),
                  name: name, lastModifiedDate: DateTime(2026)),
              _metadata(name),
            ),
        ],
        uploadThumbnails: false,
        uploadItem: uploadItem,
      );
    }

    Future<TransactionResult> Function() whenBundled() =>
        () => bundler.createDataBundleForFiles(
              files: any(named: 'files'),
              wallet: any(named: 'wallet'),
              customBundleTags: any(named: 'customBundleTags'),
            );

    setUp(() {
      bundler = MockDataBundler();
      streamedUploadFactory = MockStreamedUploadFactory();
      streamedUpload = MockStreamedUpload();
      controller = MockUploadController();
      updates = [];
      prepared = [];

      when(() => streamedUploadFactory.fromUploadType(any()))
          .thenAnswer((_) async => streamedUpload);
      when(() => controller.updateProgress(task: any(named: 'task')))
          .thenAnswer((invocation) {
        updates.add(invocation.namedArguments[#task] as FileBundleUploadTask);
      });
      when(() => streamedUpload.send(any(), any(), any()))
          .thenAnswer((_) async => StreamedUploadResult(success: true));
    });

    Future<void> upload(
      UploadFileBundleStrategy strategy,
      FileBundleUploadTask task, {
      bool Function()? verifyCancel,
    }) =>
        strategy.upload(
          task: task,
          wallet: MockWallet(),
          controller: controller,
          verifyCancel: verifyCancel ?? () => false,
        );

    test('prepares every file and sends them in one transaction', () async {
      final transaction = await _transaction('bundle-tx');
      when(whenBundled()).thenAnswer((_) async => transaction);

      await upload(strategy(), await task(['a', 'b', 'c']));

      expect(prepared, ['a', 'b', 'c']);
      final files = verify(() => bundler.createDataBundleForFiles(
            files: captureAny(named: 'files'),
            wallet: any(named: 'wallet'),
            customBundleTags: any(named: 'customBundleTags'),
          )).captured.single as List<UploadFilePreparation>;
      expect(files, hasLength(3));

      final sent = verify(() => streamedUpload.send(captureAny(), any(), any()))
          .captured
          .single as TransactionUploadItem;
      expect(sent.data.id, 'bundle-tx');
      expect(updates.last.status, UploadStatus.complete);
    });

    test('keeps the transaction on the task before anything is sent', () async {
      final transaction = await _transaction('bundle-tx');
      when(whenBundled()).thenAnswer((_) async => transaction);
      when(() => streamedUpload.send(any(), any(), any()))
          .thenAnswer((_) async {
        expect(
          updates
              .map((t) => t.uploadItem)
              .whereType<TransactionUploadItem>()
              .map((i) => i.data.id),
          contains('bundle-tx'),
        );
        return StreamedUploadResult(success: true);
      });

      await upload(strategy(), await task(['a']));
    });

    test('a retry sends the same transaction, and prepares and signs nothing',
        () async {
      final previous = await _transaction('previous-tx');

      await upload(
        strategy(),
        await task(['a', 'b'],
            uploadItem: TransactionUploadItem(size: 1024, data: previous)),
      );

      expect(prepared, isEmpty);
      verifyNever(whenBundled());
      final sent = verify(() => streamedUpload.send(captureAny(), any(), any()))
          .captured
          .single as TransactionUploadItem;
      expect(sent.data.id, 'previous-tx');
    });

    test('a failed send is reported, never replaced by a new transaction',
        () async {
      final previous = await _transaction('previous-tx');
      when(() => streamedUpload.send(any(), any(), any())).thenAnswer(
        (_) async => StreamedUploadResult(
          success: false,
          error: TransactionHeaderNotPostedException(),
        ),
      );

      await expectLater(
        upload(
          strategy(),
          await task(['a'],
              uploadItem: TransactionUploadItem(size: 1024, data: previous)),
        ),
        throwsA(isA<BundleUploadException>()),
      );
      verifyNever(whenBundled());
      expect(updates.where((t) => t.status == UploadStatus.complete), isEmpty);
    });

    test('a cancel while preparing bundles and sends nothing', () async {
      var canceled = false;
      final cancelAfterFirst = UploadFileBundleStrategy(
        dataBundler: bundler,
        streamedUploadFactory: streamedUploadFactory,
        prepareFile: ({
          required file,
          required metadata,
          required wallet,
          driveKey,
          bool addThumbnail = true,
        }) async {
          canceled = true;
          return prepare(file: file, metadata: metadata, wallet: wallet);
        },
      );

      await expectLater(
        upload(cancelAfterFirst, await task(['a', 'b', 'c']),
            verifyCancel: () => canceled),
        throwsA(isA<UploadCanceledException>()),
      );
      expect(prepared, ['a']);
      verifyNever(whenBundled());
      verifyNever(() => streamedUpload.send(any(), any(), any()));
    });

    test('counts each file as it is signed, before bundling', () async {
      final transaction = await _transaction('bundle-tx');
      when(whenBundled()).thenAnswer((_) async {
        // All signed by the time the bundle is made.
        expect(updates.last.preparedFiles, 3);
        expect(updates.last.status, UploadStatus.creatingBundle);
        return transaction;
      });

      await upload(strategy(), await task(['a', 'b', 'c']));

      final whilePreparing = updates
          .where((t) => t.status == UploadStatus.creatingMetadata)
          .map((t) => t.preparedFiles);
      expect(whilePreparing, [0, 1, 2, 3]);
    });

    test('a cancel while preparing counts nothing after it', () async {
      var canceled = false;
      final cancelAfterFirst = UploadFileBundleStrategy(
        dataBundler: bundler,
        streamedUploadFactory: streamedUploadFactory,
        prepareFile: ({
          required file,
          required metadata,
          required wallet,
          driveKey,
          bool addThumbnail = true,
        }) async {
          canceled = true;
          return prepare(file: file, metadata: metadata, wallet: wallet);
        },
      );

      await expectLater(
        upload(cancelAfterFirst, await task(['a', 'b']),
            verifyCancel: () => canceled),
        throwsA(isA<UploadCanceledException>()),
      );
      expect(updates.map((t) => t.preparedFiles), [0]);
    });

    test('prepares one bundle at a time', () async {
      var preparing = 0;
      var mostAtOnce = 0;
      final transaction = await _transaction('bundle-tx');
      when(whenBundled()).thenAnswer((_) async => transaction);

      final oneAtATime = strategy(
        prepareFile: ({
          required file,
          required metadata,
          required wallet,
          driveKey,
          bool addThumbnail = true,
        }) async {
          preparing++;
          mostAtOnce = max(mostAtOnce, preparing);
          await Future.delayed(const Duration(milliseconds: 5));
          preparing--;
          return UploadFilePreparation(dataItemFiles: const []);
        },
      );

      await Future.wait([
        upload(oneAtATime, await task(['a', 'b'])),
        upload(oneAtATime, await task(['c', 'd'])),
        upload(oneAtATime, await task(['e'])),
      ]);

      expect(mostAtOnce, 1);
    });

    test('a bundle that fails to prepare does not hold up the next', () async {
      final transaction = await _transaction('bundle-tx');
      when(whenBundled()).thenAnswer((_) async => transaction);

      final failsOnA = strategy(
        prepareFile: ({
          required file,
          required metadata,
          required wallet,
          driveKey,
          bool addThumbnail = true,
        }) async {
          if (file.name == 'a') throw Exception('unreadable');
          return UploadFilePreparation(dataItemFiles: const []);
        },
      );

      final first = upload(failsOnA, await task(['a']));
      final second = upload(failsOnA, await task(['b']));

      await expectLater(first, throwsException);
      await second;
      verify(() => streamedUpload.send(any(), any(), any())).called(1);
    });
  });

  /// A reader finds each item of a bundle by adding up the sizes its header
  /// gives, so every item must be exactly as long as it says.
  group('the size every item declares', () {
    late Wallet wallet;

    setUpAll(() async {
      wallet = await Wallet.generate();
    });

    Future<int> streamed(DataItemResult item) async {
      var size = 0;
      await for (final chunk in item.streamGenerator()) {
        size += chunk.length;
      }
      return size;
    }

    Future<DataItemResult> thumbnail({SecretKey? key}) async {
      final image = Uint8List.fromList(List.generate(5000, (i) => i % 251));
      return createDataItemForThumbnail(
        file: await IOFile.fromData(
          image,
          name: 'thumbnail',
          lastModifiedDate: DateTime(2026),
          contentType: 'image/jpeg',
        ),
        metadata: ThumbnailUploadMetadata(
          size: image.length,
          relatesTo: 'data-tx-id',
          height: 100,
          width: 100,
          name: 'thumbnail',
          contentType: 'image/jpeg',
          originalFileId: 'file-id',
        ),
        wallet: wallet,
        encryptionKey: key,
        fileId: 'file-id',
      );
    }

    test('is what an encrypted thumbnail streams, its cipher tag included',
        () async {
      final item = await thumbnail(key: SecretKey(List.filled(32, 7)));

      expect(await streamed(item), item.dataItemSize);
    });

    test('is what a thumbnail streams when it is not encrypted', () async {
      final item = await thumbnail();

      expect(await streamed(item), item.dataItemSize);
    });

    DataItemResult item(String id, {required int declares, required int has}) =>
        DataItemResult(
          id: id,
          dataItemSize: declares,
          dataSize: declares,
          streamGenerator: () => Stream.fromIterable([
            Uint8List(has ~/ 2),
            Uint8List(has - has ~/ 2),
          ]),
        );

    test('an item as long as it says passes', () async {
      await verifyDataItemSizes([
        item('a', declares: 40, has: 40),
        item('b', declares: 7, has: 7),
      ]);
    });

    test('an item longer than it says is refused', () {
      expect(
        verifyDataItemSizes([
          item('a', declares: 40, has: 40),
          item('b', declares: 40, has: 56),
        ]),
        throwsA(isA<StateError>()),
      );
    });

    test('an item shorter than it says is refused', () {
      expect(
        verifyDataItemSizes([item('a', declares: 40, has: 24)]),
        throwsA(isA<StateError>()),
      );
    });

    test('the bundle is priced at the length it streams', () async {
      final costCalculator = MockCostCalculator();
      final priced = <int>[];
      when(() =>
              costCalculator.calculateCost(totalSize: any(named: 'totalSize')))
          .thenAnswer((invocation) {
        priced.add(invocation.namedArguments[#totalSize] as int);
        // Stops here: what is priced is what this test is about.
        throw StateError('priced');
      });
      final bundler = DataTransactionBundler(
        MockMetadataGenerator(),
        costCalculator,
        MockPstService(),
        MockArweave(),
      );
      final items = [
        item('Ox6ANnxTuOtTD6tnA4jfWrpf4nj5-zh6gAqrmLXRvT8',
            declares: 1612, has: 1612),
        item('qrKdhpoxS31UPIUh1tmb8b8v8huDc-ppl8i4meL7ROE',
            declares: 166272, has: 166272),
        item('wf4EAPATZTRT1hgWHuX1CgDeCnM9dlUlqEXuvbu7wlY',
            declares: 0, has: 0),
      ];

      await expectLater(
        bundler.createDataBundleTransaction(
          wallet: wallet,
          dataItemFiles: const [],
          tags: const [],
          signedDataItemResults: items,
        ),
        throwsA(isA<StateError>()),
      );

      final bundle =
          (await createDataBundleTaskEither(TaskEither.of(items)).run())
              .getOrElse((e) => throw e);
      var streamed = 0;
      await for (final chunk in bundle.stream()) {
        streamed += chunk.length;
      }
      expect(priced, [streamed]);
      expect(streamed, 32 + 3 * 64 + 1612 + 166272);
    });

    test('no bundle is priced, signed or sent with such an item', () async {
      final costCalculator = MockCostCalculator();
      final bundler = DataTransactionBundler(
        MockMetadataGenerator(),
        costCalculator,
        MockPstService(),
        MockArweave(),
      );

      await expectLater(
        bundler.createDataBundleTransaction(
          wallet: wallet,
          dataItemFiles: const [],
          tags: const [],
          signedDataItemResults: [
            item('a', declares: 40, has: 40),
            item('b', declares: 40, has: 56),
          ],
        ),
        throwsA(isA<StateError>()),
      );
      verifyZeroInteractions(costCalculator);
    });
  });

  group('ArDriveUploader paid from the wallet', () {
    late Wallet wallet;
    late ARFSUploadMetadataGenerator generator;
    late MockDataBundler bundler;
    late MockDataBundlerFactory bundlerFactory;
    late MockStreamedUploadFactory streamedUploadFactory;
    late MockStreamedUpload streamedUpload;
    late List<List<UploadFilePreparation>> bundles;

    setUpAll(() async {
      registerFallbackValue(FakeUploadTask());
      registerFallbackValue(FakeUploadItem());
      registerFallbackValue(MockWallet());
      registerFallbackValue(UploadType.d2n);
      wallet = await Wallet.generate();
      final appInfoServices = MockAppInfoServices();
      when(() => appInfoServices.appInfo).thenReturn(AppInfo(
        version: '3.0.0',
        platform: 'FlutterTest',
        arfsVersion: '0.15',
        appName: 'ardrive',
      ));
      when(() => appInfoServices.loadAppInfo()).thenAnswer((_) async {});
      generator = ARFSUploadMetadataGenerator(
        tagsGenerator: ARFSTagsGenerator(appInfoServices: appInfoServices),
      );
    });

    setUp(() {
      bundler = MockDataBundler();
      bundlerFactory = MockDataBundlerFactory();
      streamedUploadFactory = MockStreamedUploadFactory();
      streamedUpload = MockStreamedUpload();
      bundles = [];

      when(() => bundlerFactory.createDataBundler(any())).thenReturn(bundler);
      var count = 0;
      when(() => bundler.createDataBundleForFiles(
            files: any(named: 'files'),
            wallet: any(named: 'wallet'),
            customBundleTags: any(named: 'customBundleTags'),
          )).thenAnswer((invocation) async {
        bundles.add(List.of(
            invocation.namedArguments[#files] as List<UploadFilePreparation>));
        return _transaction('bundle-${count++}');
      });
      when(() => streamedUploadFactory.fromUploadType(any()))
          .thenAnswer((_) async => streamedUpload);
      when(() => streamedUpload.send(any(), any(), any()))
          .thenAnswer((invocation) async {
        (invocation.positionalArguments[2] as Function(double))(1);
        return StreamedUploadResult(success: true);
      });
    });

    test(
        'sends the files whole, in the bundles the price was given for, '
        'and saves each file once', () async {
      final uploader = ArDriveUploader.fromParts(
        dataBundlerFactory: bundlerFactory,
        metadataGenerator: generator,
        streamedUploadFactory: streamedUploadFactory,
      );

      // More files than one bundle holds, of a few sizes.
      final random = Random(1);
      final count = d2nMaxFilesPerBundle + 5;
      final files = [
        for (var i = 0; i < count; i++)
          await IOFile.fromData(
            Uint8List.fromList(
                List.generate(100 + random.nextInt(400), (j) => j % 256)),
            name: 'file-$i.txt',
            lastModifiedDate: DateTime(2026, 12, 18),
          ),
      ];
      final sizes = [for (final f in files) await f.length];

      final controller = await uploader.uploadFiles(
        files: [
          for (final file in files)
            (
              ARFSUploadMetadataArgs(
                isPrivate: false,
                type: UploadType.d2n,
                driveId: 'drive-id',
                parentFolderId: 'folder-id',
              ),
              file,
            ),
        ],
        wallet: wallet,
        type: UploadType.d2n,
      );

      final saved = <ARFSFileUploadMetadata>[];
      final done = Completer<void>();
      controller.onCompleteTask((task) =>
          saved.addAll(task.content!.whereType<ARFSFileUploadMetadata>()));
      controller.onProgressChange((_) {});
      controller.onDone((_) => done.complete());
      controller.onError((tasks) => done.completeError(tasks));
      await done.future.timeout(const Duration(minutes: 2));

      // The bundles are the ones the price was given for.
      final expected = groupFilesIntoD2nBundles(sizes, (s) => s);
      expect(bundles.map((b) => b.length), expected.map((b) => b.length));
      verify(() => streamedUpload.send(any(), any(), any()))
          .called(expected.length);

      // Each file is in exactly one bundle, with its metadata and its data,
      // and its metadata names the data it went with.
      final metadataIds = <String>[];
      for (final bundle in bundles) {
        for (final file in bundle) {
          final items = fileBundleItems(file);
          metadataIds.add(items[0].id);
          expect(items[1].id, isNotEmpty);
        }
      }
      expect(metadataIds.toSet(), hasLength(count));

      expect(saved.map((m) => m.name).toSet(),
          {for (var i = 0; i < count; i++) 'file-$i.txt'});
      expect(saved, hasLength(count));
      for (final metadata in saved) {
        expect(metadataIds, contains(metadata.metadataTxId));
        final bundle = bundles.firstWhere((b) => b.any((f) =>
            f.metadataSignedDataItemResult!.id == metadata.metadataTxId));
        final file = bundle.firstWhere(
            (f) => f.metadataSignedDataItemResult!.id == metadata.metadataTxId);
        expect(file.dataSignedDataItemResult!.id, metadata.dataTxId);
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  });
}

ARFSFileUploadMetadata _metadata(String name) => ARFSFileUploadMetadata(
      name: name,
      size: 1,
      lastModifiedDate: DateTime(2026),
      dataContentType: 'text/plain',
      driveId: 'drive-id',
      parentFolderId: 'folder-id',
      isPrivate: false,
      id: 'id-$name',
      licenseDefinitionTxId: null,
      licenseAdditionalTags: null,
      assignedName: null,
      paidBy: const [],
    );
