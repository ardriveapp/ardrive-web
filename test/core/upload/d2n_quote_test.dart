import 'dart:math';

import 'package:ardrive/blocs/upload/limits.dart';
import 'package:ardrive/blocs/upload/models/upload_plan.dart';
import 'package:ardrive/blocs/upload/upload_handles/file_data_item_upload_handle.dart';
import 'package:ardrive/blocs/upload/upload_handles/folder_data_item_upload_handle.dart';
import 'package:ardrive/core/upload/cost_calculator.dart';
import 'package:ardrive/core/upload/uploader.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart'
    show d2nThumbnailAllowanceBytes, groupFilesIntoD2nBundles;
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pst/pst.dart';
import 'package:test/test.dart';

import '../../test_utils/mocks.dart';

class MockPstService extends Mock implements PstService {}

class MockArCostToUsd extends Mock implements ConvertArToUSD {}

class MockFileHandle extends Mock implements FileDataItemUploadHandle {}

class MockFolderHandle extends Mock implements FolderDataItemUploadHandle {}

MockFileHandle _file(int size, {String contentType = 'text/plain'}) {
  final handle = MockFileHandle();
  when(() => handle.size).thenReturn(size);
  when(() => handle.estimateDataItemSizes())
      .thenAnswer((_) async => size + 900);
  when(() => handle.entity).thenReturn(FileEntity(
    size: size,
    dataContentType: contentType,
  ));
  return handle;
}

MockFolderHandle _folder() {
  final handle = MockFolderHandle();
  when(() => handle.size).thenReturn(300);
  return handle;
}

Future<UploadPlan> _planForWallet({
  List<FileDataItemUploadHandle> files = const [],
  List<FolderDataItemUploadHandle> folders = const [],
}) =>
    UploadPlan.create(
      fileV2UploadHandles: {},
      fileDataItemUploadHandles: {
        for (final (i, f) in files.indexed) 'file-$i': f,
      },
      folderDataItemUploadHandles: {
        for (final (i, f) in folders.indexed) 'folder-$i': f,
      },
      turboUploadService: MockTurboUploadService(),
      maxDataItemCount: maxFilesPerBundle,
      useTurbo: false,
    );

void main() {
  setUpAll(() {
    registerFallbackValue(BigInt.zero);
    registerFallbackValue(0.0);
  });

  group('the quote for an upload paid from the wallet', () {
    test('has the bundles the uploader sends, whatever order the files are in',
        () async {
      final random = Random(18);
      final sizes = [
        for (var i = 0; i < 300; i++) random.nextInt(const MiB(12).size),
        const MiB(100).size,
        const MiB(150).size,
      ];
      final sent = groupFilesIntoD2nBundles(sizes, (s) => s);

      for (var i = 0; i < 3; i++) {
        final shuffled = [...sizes]..shuffle(random);
        final plan = await _planForWallet(files: [
          for (final size in shuffled) _file(size),
        ]);

        expect(
          plan.bundleUploadHandles.map(
              (b) => [for (final f in b.fileDataItemUploadHandles) f.size]),
          sent,
        );
      }
    });

    test('puts ten small files in one transaction', () async {
      final plan = await _planForWallet(files: [
        for (var i = 0; i < 10; i++) _file(150 * 1024),
      ]);

      expect(await d2nTransactionSizes(plan), hasLength(1));
    });

    test('puts every new folder in one transaction, as the uploader does',
        () async {
      final plan = await _planForWallet(
        folders: [for (var i = 0; i < maxFilesPerBundle + 10; i++) _folder()],
        files: [_file(1000)],
      );

      expect(
        plan.bundleUploadHandles
            .map((b) => b.folderDataItemUploadHandles.length),
        [maxFilesPerBundle + 10, 0],
      );
    });

    test("allows for an image's thumbnails in its bundle", () async {
      final plan = await _planForWallet(files: [
        _file(5000, contentType: 'image/jpeg'),
        _file(4000),
      ]);
      final bundle = plan.bundleUploadHandles.single;

      expect(await d2nTransactionSizes(plan), [
        await bundle.computeBundleSize() + d2nThumbnailAllowanceBytes + 2 * 64,
      ]);
    });
  });

  group('UploadCostEstimateCalculatorForAR.calculateCostOfTransactions', () {
    late MockArweaveService arweave;
    late MockPstService pst;
    late MockArCostToUsd usd;
    late UploadCostEstimateCalculatorForAR calculator;

    setUp(() {
      arweave = MockArweaveService();
      pst = MockPstService();
      usd = MockArCostToUsd();
      calculator = UploadCostEstimateCalculatorForAR(
        arweaveService: arweave,
        pstService: pst,
        arCostToUsd: usd,
      );

      when(() => arweave.getPrice(byteSize: any(named: 'byteSize')))
          .thenAnswer((invocation) async {
        final size = invocation.namedArguments[#byteSize] as int;
        return BigInt.from(size ~/ 10);
      });
      // A tenth of the price, but never less than 5: a minimum on every
      // transaction, as the community tip has.
      when(() => pst.getPSTFee(any())).thenAnswer((invocation) async {
        final cost = invocation.positionalArguments[0] as BigInt;
        return Winston(BigInt.from(max(cost.toInt() ~/ 10, 5)));
      });
      when(() => usd.convertForUSD(any())).thenAnswer((_) async => 1.5);
    });

    test('prices each transaction on its own, with its own tip', () async {
      final cost =
          await calculator.calculateCostOfTransactions([1000, 2000, 1000]);

      // 100 + 10, 200 + 20, 100 + 10
      expect(cost.totalCost, BigInt.from(440));
      expect(cost.pstFee, BigInt.from(40));
      expect(cost.totalSize, 4000);
      expect(cost.usdUploadCost, 1.5);
    });

    test('costs more than the same bytes in one transaction', () async {
      final many =
          await calculator.calculateCostOfTransactions(List.filled(10, 200));
      final one = await calculator.calculateCost(totalSize: 2000);

      // Each of the ten pays the minimum tip.
      expect(many.totalCost, BigInt.from(10 * (20 + 5)));
      expect(many.totalCost, greaterThan(one.totalCost));
    });

    test('asks the price of each size once', () async {
      await calculator.calculateCostOfTransactions(List.filled(20, 1000));

      verify(() => arweave.getPrice(byteSize: 1000)).called(1);
      verify(() => usd.convertForUSD(any())).called(1);
    });

    test('fails when any price cannot be read, rather than leave it out',
        () async {
      when(() => arweave.getPrice(byteSize: 2000))
          .thenAnswer((_) async => throw Exception('gateway down'));

      await expectLater(
        calculator.calculateCostOfTransactions([1000, 2000, 1000]),
        throwsException,
      );
    });
  });
}
