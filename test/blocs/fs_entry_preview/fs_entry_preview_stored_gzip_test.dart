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
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';
import 'fs_entry_preview_cubit_test.dart'
    show MockDataGatewayFallback, driveId, fileId, dataTxId, gatewayUrl;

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
