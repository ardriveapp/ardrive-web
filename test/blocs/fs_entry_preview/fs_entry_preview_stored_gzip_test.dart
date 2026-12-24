import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' show GZipDecoder;
import 'package:ardrive/blocs/fs_entry_preview/fs_entry_preview_cubit.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/services/config/selected_gateway.dart';
import 'package:ardrive/services/services.dart';
import 'package:arweave/utils.dart' show decodeBase64ToBytes;
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';
import 'fs_entry_preview_cubit_test.dart'
    show
        MockDataGatewayFallback,
        MockDrive,
        MockSelectable,
        driveId,
        fileId,
        dataTxId,
        gatewayUrl;

/// A private file stored gzipped, through the preview, with the real
/// decryptors and bytes the real uploader wrote
/// (`test/publication/fixtures/uploader`).
///
/// Preview does not use the downloader's decryptor, and the two ciphers take
/// different paths in it, so GCM and CTR are each run on their own.
void main() {
  late MockDriveDao driveDao;
  late MockConfigService configService;
  late MockArweaveService arweave;
  late MockProfileCubit profileCubit;
  late MockDataGatewayFallback gateway;

  final fixtures = jsonDecode(
    File('test/publication/fixtures/uploader/uploader-bytes.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  final fileKey = SecretKey(decodeBase64ToBytes(fixtures['key'] as String));
  Map<String, dynamic> fixture(String name) => (fixtures['cases'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((c) => c['name'] == name);
  Uint8List bytes(String b64u) => Uint8List.fromList(decodeBase64ToBytes(b64u));

  final gcmGzip = fixture('gcm, stored gzipped');
  final gcmDecoded = utf8.decode(
    GZipDecoder().decodeBytes(bytes(gcmGzip['stored'] as String)),
  );
  final ctr = fixture('ctr, 5000 bytes');
  final gcmPlain = fixture('gcm, 5000 bytes');

  setUpAll(() {
    registerFallbackValue(MockArweave());
    registerFallbackValue(MockTransactionCommonMixin());
    registerFallbackValue(SecretKey([]));
    registerFallbackValue(Uint8List(0));
  });

  setUp(() {
    driveDao = MockDriveDao();
    configService = MockConfigService();
    arweave = MockArweaveService();
    profileCubit = MockProfileCubit();
    gateway = MockDataGatewayFallback();
    FsEntryPreviewCubit.imagePreviewNotifier.value = null;

    when(() => configService.config).thenReturn(
      AppConfig(
        allowedDataItemSizeForTurbo: 1,
        stripePublishableKey: 'stripePublishableKey',
        arweaveGatewayForDataRequest: const SelectedGateway(
          label: 'Gateway',
          url: gatewayUrl,
        ),
      ),
    );
    when(() => arweave.client).thenReturn(MockArweave());
    when(() => arweave.gatewayFallback).thenReturn(gateway);
    when(() => driveDao.getPreviewDataFromMemory(any()))
        .thenAnswer((_) async => null);
    when(
      () => driveDao.putPreviewDataInMemory(
        dataTxId: any(named: 'dataTxId'),
        bytes: any(named: 'bytes'),
        session: any(named: 'session'),
      ),
    ).thenAnswer((_) async {});
    when(() => driveDao.previewSession).thenReturn(0);
  });

  FileDataTableItem item({
    required String name,
    required String contentType,
    required int size,
    String? encoding,
  }) =>
      FileDataTableItem(
        driveId: driveId,
        lastUpdated: DateTime(2024),
        name: name,
        size: size,
        dateCreated: DateTime(2024),
        contentType: contentType,
        index: 0,
        isOwner: false,
        fileId: fileId,
        parentFolderId: 'parent',
        dataTxId: dataTxId,
        lastModifiedDate: DateTime(2024),
        metadataTx: null,
        dataTx: null,
        pinnedDataOwnerAddress: null,
        dataContentEncoding: encoding,
      );

  /// A shared-file preview of [file], whose gateway holds [fixtureCase]'s
  /// ciphertext, decrypted by the real crypto with the cipher the link named.
  Future<FsEntryPreviewCubit> preview(
    FileDataTableItem file,
    Map<String, dynamic> fixtureCase, {
    bool storedEncodingKnown = true,
    void Function()? onRefused,
  }) async {
    when(() => gateway.fetchData(any(), any(),
        onProgress: any(named: 'onProgress'),
        cancelWhen: any(named: 'cancelWhen'))).thenAnswer(
      (_) async => http.Response.bytes(
        bytes(fixtureCase['ciphertext'] as String),
        200,
      ),
    );

    final cubit = FsEntryPreviewCubit(
      driveId: driveId,
      maybeSelectedItem: file,
      driveDao: driveDao,
      fileKeys: FileKeys(driveDao: driveDao),
      configService: configService,
      arweave: arweave,
      profileCubit: profileCubit,
      crypto: ArDriveCrypto(),
      fileKey: fileKey,
      isSharedFile: true,
      cipher: fixtureCase['cipher'] as String,
      cipherIv: fixtureCase['iv'] as String,
      storedEncodingKnown: storedEncodingKnown,
      onRefusedWithoutMetadata: onRefused,
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    addTearDown(cubit.close);

    return cubit;
  }

  group('GCM', () {
    test('a text file stored gzipped previews as the text', () async {
      final cubit = await preview(
        item(
          name: 'index.txt',
          contentType: 'text/plain',
          size: gcmGzip['size'] as int,
          encoding: 'gzip',
        ),
        gcmGzip,
      );

      expect(cubit.state, isA<FsEntryPreviewText>());
      expect((cubit.state as FsEntryPreviewText).content, gcmDecoded);
    });

    test(
        'the image path decodes too (SVG is not a previewed type here, so a PNG stands in)',
        () async {
      final cubit = await preview(
        item(
          name: 'logo.png',
          contentType: 'image/png',
          size: gcmGzip['size'] as int,
          encoding: 'gzip',
        ),
        gcmGzip,
      );

      expect(cubit.state, isNot(isA<FsEntryPreviewFailed>()));
      final shown = FsEntryPreviewCubit.imagePreviewNotifier.value;
      expect(shown, isNotNull);
      expect(utf8.decode(shown!.dataBytes!), gcmDecoded);
    });

    test('a file that is not marked is left exactly as it decrypts', () async {
      final cubit = await preview(
        item(name: 'a.txt', contentType: 'text/plain', size: 5000),
        gcmPlain,
      );

      expect(
        (cubit.state as FsEntryPreviewText).content,
        utf8.decode(
          List.generate(5000, (i) => (i * 7 + (i >> 8)) & 255),
          allowMalformed: true,
        ),
      );
    });

    test('a recorded size that is not the decoded length is refused', () async {
      final cubit = await preview(
        item(
          name: 'index.txt',
          contentType: 'text/plain',
          size: (gcmGzip['size'] as int) - 1,
          encoding: 'gzip',
        ),
        gcmGzip,
      );

      expect(cubit.state, isA<FsEntryPreviewFailed>());
    });

    test('with no metadata yet, gzip is refused and the page is told',
        () async {
      var refused = 0;
      final cubit = await preview(
        item(name: 'index.txt', contentType: 'text/plain', size: 0),
        gcmGzip,
        storedEncodingKnown: false,
        onRefused: () => refused++,
      );

      expect(cubit.state, isA<FsEntryPreviewFailed>());
      expect(refused, 1);
    });

    test('with no metadata yet, a file that is not gzip still previews',
        () async {
      final cubit = await preview(
        item(name: 'a.txt', contentType: 'text/plain', size: 0),
        gcmPlain,
        storedEncodingKnown: false,
      );

      expect(cubit.state, isA<FsEntryPreviewText>());
    });
  });

  group('a declared size over the cap', () {
    test('is refused before anything inflates', () async {
      // `size` is what the metadata claims, and a hostile one claims enough to
      // inflate in the tab. Past the cap the file is refused outright, on the
      // image path (which has no smaller size gate of its own).
      final cubit = await preview(
        item(
          name: 'photo.png',
          contentType: 'image/png',
          size: 9 * 1024 * 1024,
          encoding: 'gzip',
        ),
        gcmGzip,
      );

      // The share page's image path says "not available" for any image it
      // cannot show; what matters is that nothing was shown.
      expect(cubit.state, isNot(isA<FsEntryPreviewImage>()));
      expect(FsEntryPreviewCubit.imagePreviewNotifier.value, isNull);
    });
  });

  group('the drive explorer image path', () {
    late StreamController<FileEntry> rows;

    setUp(() => rows = StreamController<FileEntry>());
    tearDown(() => rows.close());

    FileEntry row({String? customJson}) => createMockFileEntry(
          id: fileId,
          driveId: driveId,
          name: 'photo.png',
          dataTxId: dataTxId,
          dataContentType: 'image/png',
          size: gcmGzip['size'] as int,
        ).copyWith(customJsonMetadata: Value(customJson));

    /// A cubit on a drive of [privacy] whose file row is [rows].
    Future<FsEntryPreviewCubit> explorer({
      required String privacy,
      String? cipher,
      String? cipherIv,
      String? customJson,
      bool throwDrive = false,
    }) async {
      final drive = MockDrive();
      final driveSelectable = MockSelectable<Drive>();
      final fileSelectable = MockSelectable<FileEntry>();
      when(() => drive.privacy).thenReturn(privacy);
      when(() => driveDao.driveById(driveId: driveId))
          .thenReturn(driveSelectable);
      when(() => driveSelectable.getSingleOrNull())
          .thenAnswer((_) async => drive);
      // The listener reads the drive first and the image load second; it is
      // the second read that fails.
      var reads = 0;
      when(() => driveSelectable.getSingle()).thenAnswer((_) async {
        if (throwDrive && ++reads == 2) throw Exception('database');
        return drive;
      });
      when(() => driveDao.fileById(fileId: fileId)).thenReturn(fileSelectable);
      when(() => fileSelectable.watchSingle()).thenAnswer((_) => rows.stream);

      final cubit = FsEntryPreviewCubit(
        driveId: driveId,
        maybeSelectedItem: item(
          name: 'photo.png',
          contentType: 'image/png',
          size: gcmGzip['size'] as int,
        ),
        driveDao: driveDao,
        fileKeys: FileKeys(driveDao: driveDao),
        configService: configService,
        arweave: arweave,
        profileCubit: profileCubit,
        crypto: ArDriveCrypto(),
        fileKey: fileKey,
        cipher: cipher,
        cipherIv: cipherIv,
      );
      addTearDown(cubit.close);
      rows.add(row(customJson: customJson));
      await Future<void>.delayed(const Duration(milliseconds: 400));

      return cubit;
    }

    void gatewayAnswers(Map<String, dynamic> c) {
      when(() => gateway.fetchData(any(), any(),
          onProgress: any(named: 'onProgress'),
          cancelWhen: any(named: 'cancelWhen'))).thenAnswer(
        (_) async => http.Response.bytes(bytes(c['ciphertext'] as String), 200),
      );
    }

    const gzipJson = '{"dataContentEncoding":"gzip"}';

    test('a private compressed file shows decoded', () async {
      gatewayAnswers(gcmGzip);
      await explorer(
        privacy: DrivePrivacyTag.private,
        cipher: gcmGzip['cipher'] as String,
        cipherIv: gcmGzip['iv'] as String,
        customJson: gzipJson,
      );

      final shown = FsEntryPreviewCubit.imagePreviewNotifier.value;
      expect(shown, isNotNull);
      expect(utf8.decode(shown!.dataBytes!), gcmDecoded);
    });

    test('a cipher lookup that fails says so, and can be asked again',
        () async {
      gatewayAnswers(gcmGzip);
      when(() => arweave.getTransactionDetails(any()))
          .thenAnswer((_) async => null);

      final cubit = await explorer(
        privacy: DrivePrivacyTag.private,
        customJson: gzipJson,
      );

      expect(cubit.state, isA<FsEntryPreviewFailed>());
      expect((cubit.state as FsEntryPreviewFailed).canRetry, isTrue);
      expect(FsEntryPreviewCubit.imagePreviewNotifier.value, isNull);
    });

    test('bytes that do not arrive say so, and can be asked again', () async {
      when(() => gateway.fetchData(any(), any(),
          onProgress: any(named: 'onProgress'),
          cancelWhen: any(named: 'cancelWhen'))).thenThrow(Exception('down'));

      final cubit = await explorer(
        privacy: DrivePrivacyTag.private,
        cipher: gcmGzip['cipher'] as String,
        cipherIv: gcmGzip['iv'] as String,
        customJson: gzipJson,
      );

      expect(cubit.state, isA<FsEntryPreviewFailed>());
      expect((cubit.state as FsEntryPreviewFailed).canRetry, isTrue);
    });

    test('a decode that fails is refused for good, not shown', () async {
      gatewayAnswers(ctr);

      final cubit = await explorer(
        privacy: DrivePrivacyTag.private,
        cipher: ctr['cipher'] as String,
        cipherIv: ctr['iv'] as String,
        customJson: gzipJson,
      );

      expect(cubit.state, isA<FsEntryPreviewFailed>());
      expect((cubit.state as FsEntryPreviewFailed).canRetry, isFalse);
      expect(FsEntryPreviewCubit.imagePreviewNotifier.value, isNull);
    });

    test('a drive that cannot be read never falls back to the gateway URL',
        () async {
      gatewayAnswers(gcmGzip);

      final cubit = await explorer(
        privacy: DrivePrivacyTag.private,
        throwDrive: true,
        customJson: gzipJson,
      );

      expect(cubit.state, isA<FsEntryPreviewFailed>());
      expect(FsEntryPreviewCubit.imagePreviewNotifier.value?.dataBytes, isNull);
    });

    test('a public file keeps its gateway URL when its bytes do not come',
        () async {
      when(() => gateway.fetchData(any(), any(),
          onProgress: any(named: 'onProgress'),
          cancelWhen: any(named: 'cancelWhen'))).thenThrow(Exception('down'));

      final cubit = await explorer(privacy: DrivePrivacyTag.public);

      expect(cubit.state, isA<FsEntryPreviewImage>());
      expect(
        (cubit.state as FsEntryPreviewImage).previewUrl,
        '$gatewayUrl/$dataTxId',
      );
    });
  });

  group('CTR', () {
    final ramp = utf8.decode(
      List.generate(5000, (i) => (i * 7 + (i >> 8)) & 255),
      allowMalformed: true,
    );

    test('is unchanged: the plaintext, as it was before the field', () async {
      final cubit = await preview(
        item(name: 'a.txt', contentType: 'text/plain', size: 5000),
        ctr,
      );

      expect((cubit.state as FsEntryPreviewText).content, ramp);
    });

    test('marked gzip but not gzip is refused, never shown raw', () async {
      final cubit = await preview(
        item(
          name: 'a.txt',
          contentType: 'text/plain',
          size: 5000,
          encoding: 'gzip',
        ),
        ctr,
      );

      expect(cubit.state, isA<FsEntryPreviewFailed>());
    });
  });
}
