import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:ardrive/blocs/file_download/file_download_cubit.dart';
import 'package:ardrive/core/arfs/entities/arfs_entities.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/core/crypto/stored_encoding.dart';
import 'package:ardrive/download/multiple_download_bloc.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/mocks.dart';
import '../test_utils/drive_key_stubs.dart';

/// A zip of a private drive's files holds the files, not what is stored: one
/// file stored gzipped and one plain file go in as their own bytes.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final compressedPlain = Uint8List.fromList(
    List<int>.generate(4000, (i) => 'abc;\n'.codeUnitAt(i % 5)),
  );
  final compressedStored =
      Uint8List.fromList(GZipEncoder().encode(compressedPlain)!);
  // Not gzip, and not a file the user has a reason to decode.
  final plainFile = Uint8List.fromList(List<int>.generate(900, (i) => i & 255));

  late MockDriveDao driveDao;
  late MockArweaveService arweave;
  late MockArDriveCrypto crypto;
  late MockDownloadService downloadService;
  late MockARFSRepository arfsRepository;

  MultipleDownloadBloc build() => MultipleDownloadBloc(
        downloadService: downloadService,
        arfsRepository: arfsRepository,
        arweave: arweave,
        crypto: crypto,
        driveDao: driveDao,
        fileKeys: FileKeys(driveDao: driveDao),
        cipherKey: SecretKey([]),
      );

  setUpAll(() {
    registerFallbackValue(SecretKey([]));
    registerFallbackValue(MockTransactionCommonMixin());
    registerFallbackValue(Uint8List(0));
  });

  setUp(() {
    AppPlatform.setMockPlatform(platform: SystemPlatform.Android);

    driveDao = MockDriveDao();
    arweave = MockArweaveService();
    crypto = MockArDriveCrypto();
    downloadService = MockDownloadService();
    arfsRepository = MockARFSRepository();

    when(() => arfsRepository.getDriveById(any())).thenAnswer(
      (_) async => createMockDrive(drivePrivacy: DrivePrivacy.private),
    );
    stubDriveKeys(driveDao,
        driveKey: DriveKey(SecretKey(List.filled(32, 0)), true),
        anyProfile: true);
    when(() => driveDao.getFileKey(any(), any()))
        .thenAnswer((_) async => SecretKey([]));
    when(() => arweave.getTransactionDetails(any()))
        .thenAnswer((_) async => MockTransactionCommonMixin());

    // The wire: what each transaction stores. The "decrypted" bytes are what
    // the mocked crypto hands back for it.
    when(() => downloadService.download('stored-tx', any()))
        .thenAnswer((_) async => Uint8List.fromList([1]));
    when(() => downloadService.download('plain-tx', any()))
        .thenAnswer((_) async => Uint8List.fromList([2]));
    when(() => crypto.decryptDataFromTransaction(any(), any(), any()))
        .thenAnswer((invocation) async {
      final wire = invocation.positionalArguments[1] as Uint8List;
      return wire.first == 1 ? compressedStored : plainFile;
    });
  });

  test(
    'one compressed and one plain private file both land in the zip as '
    'themselves',
    () async {
      final bloc = build();
      final done = bloc.stream
          .firstWhere((s) => s is MultipleDownloadFinishedWithSuccess);

      bloc.add(StartDownload([
        createMockFileDataTableItem(
          fileId: 'a',
          name: 'app.js',
          dataTxId: 'stored-tx',
          size: compressedPlain.length,
          dataContentEncoding: storedEncodingGzip,
        ),
        createMockFileDataTableItem(
          fileId: 'b',
          name: 'photo.png',
          dataTxId: 'plain-tx',
          size: plainFile.length,
        ),
      ]));

      final result = await done as MultipleDownloadFinishedWithSuccess;
      final archive = ZipDecoder().decodeBytes(result.bytes);

      expect(archive.files.map((f) => f.name), ['app.js', 'photo.png']);
      expect(archive.findFile('app.js')!.content as List<int>, compressedPlain);
      expect(archive.findFile('photo.png')!.content as List<int>, plainFile);

      await bloc.close();
    },
  );

  test(
    'a file marked gzip whose data is not gzip stops the zip, and its stored '
    'bytes are not zipped',
    () async {
      final bloc = build();
      final states = <MultipleDownloadState>[];
      final sub = bloc.stream.listen(states.add);

      // Declared gzip, but the data is the plain file.
      bloc.add(StartDownload([
        createMockFileDataTableItem(
          fileId: 'b',
          name: 'photo.png',
          dataTxId: 'plain-tx',
          size: plainFile.length,
          dataContentEncoding: storedEncodingGzip,
        ),
      ]));

      await bloc.stream.firstWhere((s) => s is MultipleDownloadFailure);

      expect(states.whereType<MultipleDownloadFinishedWithSuccess>(), isEmpty);
      expect(
        states.whereType<MultipleDownloadFailure>().single.reason,
        FileDownloadFailureReason.fileCannotBeOpened,
      );

      await sub.cancel();
      await bloc.close();
    },
  );

  test('a private file declared gzipped past the cap is not fetched', () async {
    final bloc = build();
    final states = <MultipleDownloadState>[];
    final sub = bloc.stream.listen(states.add);

    bloc.add(StartDownload([
      createMockFileDataTableItem(
        fileId: 'a',
        name: 'huge.js',
        dataTxId: 'stored-tx',
        size: maxStoredGzipBytes + 1,
        dataContentEncoding: storedEncodingGzip,
      ),
    ]));

    await bloc.stream.firstWhere((s) => s is MultipleDownloadFailure);

    expect(
      states.whereType<MultipleDownloadFailure>().single.reason,
      FileDownloadFailureReason.fileCannotBeOpened,
    );
    verifyNever(() => downloadService.download(any(), any()));

    await sub.cancel();
    await bloc.close();
  });
}
