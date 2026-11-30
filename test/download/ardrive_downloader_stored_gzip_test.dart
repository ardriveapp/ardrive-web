import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:ardrive/core/crypto/stored_encoding.dart';
import 'package:ardrive/download/ardrive_downloader.dart';
import 'package:ardrive_crypto/ardrive_crypto.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:arweave/utils.dart';
import 'package:cryptography/cryptography.dart' hide Cipher;
import 'package:flutter_test/flutter_test.dart';

import '../test_utils/mocks.dart';
import 'download_test_harness.dart';

/// A private file stored gzipped (docs/ArweaveFS.md, "File"): the data is
/// gzipped and then encrypted, and the file's `dataContentEncoding` says so.
/// `size` stays the decoded length, which is *not* the ciphertext length.
///
/// What the downloader owes such a file: authenticate first, decode second,
/// never stream it (so never resume it), and never save the stored bytes.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const txId = 'stored-gzip-tx-id';
  const fileName = 'app.js';
  final lastModified = DateTime.utc(2026, 11, 30);

  // Compressible, so the stored length is well under the decoded one.
  final plaintext = Uint8List.fromList(
    List<int>.generate(60 * 1024, (i) => 'let a = 1;\n'.codeUnitAt(i % 11)),
  );
  final gzipped = Uint8List.fromList(GZipEncoder().encode(plaintext)!);

  late SecretKey fileKey;
  late String gcmIv;
  late Uint8List gcmStored; // AES-GCM(gzip(plaintext)) ++ tag
  late String ctrIv;
  late Uint8List ctrStored; // AES-CTR(gzip(plaintext))

  Future<(Uint8List, String)> gcmEncrypt(Uint8List data) async {
    final aesGcm = AesGcm.with256bits();
    final nonce = aesGcm.newNonce();
    final box = await aesGcm.encrypt(data, secretKey: fileKey, nonce: nonce);

    return (
      Uint8List.fromList([...box.cipherText, ...box.mac.bytes]),
      encodeBytesToBase64(Uint8List.fromList(nonce)),
    );
  }

  setUpAll(() async {
    fileKey = await AesGcm.with256bits().newSecretKey();

    final gcm = await gcmEncrypt(gzipped);
    gcmStored = gcm.$1;
    gcmIv = gcm.$2;

    final nonce = Uint8List.fromList(List<int>.generate(12, (i) => i + 1));
    final box = await AesCtr.with256bits(macAlgorithm: MacAlgorithm.empty)
        .encrypt(gzipped, secretKey: fileKey, nonce: nonce);
    ctrStored = Uint8List.fromList(box.cipherText);
    ctrIv = encodeBytesToBase64(nonce);
  });

  var streamDecryptorCalls = 0;

  setUp(() => streamDecryptorCalls = 0);

  ({
    ArDriveDownloader downloader,
    RecordingArDriveIO io,
    FakeDownloadSource source,
  }) build(Uint8List body, {int? failAfterBytesOnFirstOpen}) {
    final io = RecordingArDriveIO();
    final source = FakeDownloadSource(
      body,
      failAfterBytesOnFirstOpen: failAfterBytesOnFirstOpen,
    );

    return (
      downloader: ArDriveDownloader(
        ioFileAdapter: IOFileAdapter(),
        ardriveIo: io,
        arweave: plainTagsFor(MockArweaveService()),
        source: source,
        // Counts every use of the streamed decryptor, then behaves like the
        // stand-in the resume tests use.
        decryptStream: (cipher, iv, stream, key, size,
            {startOffsetBytes = 0, gcmTooLargeToBuffer = false}) {
          streamDecryptorCalls++;
          return positionalXorDecryptor(cipher, iv, stream, key, size,
              startOffsetBytes: startOffsetBytes);
        },
        verifierFactory: (id) async =>
            StreamedDataItemVerifier.unavailable('not under test'),
      ),
      io: io,
      source: source,
    );
  }

  Future<List<Object>> download(
    ArDriveDownloader downloader, {
    required String cipher,
    required String iv,
    String? encoding = storedEncodingGzip,
    int? fileSize,
  }) async {
    final progress = await downloader.downloadFile(
      txId: txId,
      fileSize: fileSize ?? plaintext.length,
      fileName: fileName,
      lastModifiedDate: lastModified,
      contentType: 'text/javascript',
      isManifest: false,
      fileKey: fileKey,
      cipher: cipher,
      cipherIvString: iv,
      dataContentEncoding: encoding,
    );

    return drainProgress(progress);
  }

  test(
      'the stored bytes are shorter than size + 16, so that is not what the '
      'downloader may assume', () {
    expect(gcmStored.length, lessThan(plaintext.length));
  });

  group('AES-GCM, stored gzipped', () {
    test('is authenticated, then decoded: the saved file is the original',
        () async {
      final harness = build(gcmStored);

      final errors = await download(harness.downloader,
          cipher: Cipher.aes256gcm, iv: gcmIv);

      expect(errors, isEmpty);
      expect(harness.io.savedBytes, plaintext);

      final verdict = await harness.downloader.integrity;
      expect(verdict.verdict, DataItemIntegrityVerdict.verified);
      expect(streamDecryptorCalls, 0);
    });

    test('a tampered file fails its tag, not the decoder, and saves nothing',
        () async {
      final tampered = Uint8List.fromList(gcmStored)..[20] ^= 0x01;
      final harness = build(tampered);

      final errors = await download(harness.downloader,
          cipher: Cipher.aes256gcm, iv: gcmIv);

      expect(errors.whereType<DownloadIntegrityException>(), isNotEmpty);
      expect(errors.whereType<StoredEncodingException>(), isEmpty);
      expect(harness.io.savedBytes, isEmpty);
    });

    test(
        'data that is not gzip, under a gzip declaration, is refused and '
        'never saved as it stands', () async {
      final notGzip = await gcmEncrypt(plaintext);
      final harness = build(notGzip.$1);

      final errors = await download(harness.downloader,
          cipher: Cipher.aes256gcm, iv: notGzip.$2);

      expect(errors.whereType<StoredEncodingException>(), isNotEmpty);
      expect(harness.io.savedBytes, isEmpty);
    });

    test('a decoded length that is not the recorded size is refused', () async {
      final harness = build(gcmStored);

      final errors = await download(
        harness.downloader,
        cipher: Cipher.aes256gcm,
        iv: gcmIv,
        fileSize: plaintext.length - 1,
      );

      expect(errors.whereType<StoredEncodingException>(), isNotEmpty);
      expect(harness.io.savedBytes, isEmpty);
    });

    test(
        'a file with no declaration is saved as it decrypts, even when it '
        'happens to be gzip', () async {
      final harness = build(gcmStored);

      final errors = await download(
        harness.downloader,
        cipher: Cipher.aes256gcm,
        iv: gcmIv,
        encoding: null,
        fileSize: gzipped.length,
      );

      expect(errors, isEmpty);
      expect(harness.io.savedBytes, gzipped);
    });

    test('downloadToMemory decodes too', () async {
      final harness = build(gcmStored);

      final bytes = await harness.downloader.downloadToMemory(
        txId: txId,
        fileSize: plaintext.length,
        fileName: fileName,
        lastModifiedDate: lastModified,
        contentType: 'text/javascript',
        isManifest: false,
        fileKey: fileKey,
        cipher: Cipher.aes256gcm,
        cipherIvString: gcmIv,
        dataContentEncoding: storedEncodingGzip,
      );

      expect(bytes, plaintext);
    });
  });

  group('a file stored gzipped never takes the streamed branch', () {
    test('AES-CTR is buffered and decoded, not streamed', () async {
      final harness = build(ctrStored);

      final errors = await download(harness.downloader,
          cipher: Cipher.aes256ctr, iv: ctrIv);

      expect(errors, isEmpty);
      expect(harness.io.savedBytes, plaintext);
      expect(streamDecryptorCalls, 0);
      expect(harness.source.requestedOffsets, [0]);

      // CTR has no tag: nothing was verified, and the verdict says so.
      expect((await harness.downloader.integrity).verdict,
          DataItemIntegrityVerdict.notVerified);
    });

    test('downloadToMemory buffers an AES-CTR file stored gzipped too',
        () async {
      final harness = build(ctrStored);

      final bytes = await harness.downloader.downloadToMemory(
        txId: txId,
        fileSize: plaintext.length,
        fileName: fileName,
        lastModifiedDate: lastModified,
        contentType: 'text/javascript',
        isManifest: false,
        fileKey: fileKey,
        cipher: Cipher.aes256ctr,
        cipherIvString: ctrIv,
        dataContentEncoding: storedEncodingGzip,
      );

      expect(bytes, plaintext);
      expect(streamDecryptorCalls, 0);
    });

    test('a dropped connection is a failed download, never a resume', () async {
      final harness = build(gcmStored, failAfterBytesOnFirstOpen: 100);

      final errors = await download(harness.downloader,
          cipher: Cipher.aes256gcm, iv: gcmIv);

      expect(errors, isNotEmpty);
      expect(harness.source.requestedOffsets, [0],
          reason: 'a resume would open the source again at an offset');
      expect(harness.io.savedBytes, isEmpty);
    });

    test(
        'a size over the cap is refused before anything is fetched, by '
        'downloadFile and downloadToMemory', () async {
      final harness = build(gcmStored);
      final tooBig = maxStoredGzipBytes + 1;

      await expectLater(
        download(
          harness.downloader,
          cipher: Cipher.aes256gcm,
          iv: gcmIv,
          fileSize: tooBig,
        ),
        throwsA(isA<StoredEncodingException>()),
      );
      await expectLater(
        harness.downloader.downloadToMemory(
          txId: txId,
          fileSize: tooBig,
          fileName: fileName,
          lastModifiedDate: lastModified,
          contentType: 'text/javascript',
          isManifest: false,
          fileKey: fileKey,
          cipher: Cipher.aes256ctr,
          cipherIvString: ctrIv,
          dataContentEncoding: storedEncodingGzip,
        ),
        throwsA(isA<StoredEncodingException>()),
      );

      expect(harness.source.requestedOffsets, isEmpty,
          reason: 'nothing may be fetched for it');
      expect(harness.io.savedBytes, isEmpty);
    });

    test(
        'a body larger than the cap plus slack is refused as it arrives, '
        'though the recorded size is small', () async {
      // The ciphertext of a stored-gzip file is bounded by the cap, not by the
      // 100 MiB buffer limit and not by `size`.
      final oversized = Uint8List(maxStoredGzipBytes + 4096);
      final harness = build(oversized);

      final errors = await download(
        harness.downloader,
        cipher: Cipher.aes256gcm,
        iv: gcmIv,
        fileSize: 1000,
      );

      expect(errors.whereType<DownloadTooLargeToAuthenticateException>(),
          isNotEmpty);
      expect(harness.io.savedBytes, isEmpty);
    });

    test(
        'progress follows the response Content-Length, not size + 16, '
        'which is far longer than a gzipped body', () async {
      // About half compressible, so the body spans many 256 byte chunks and
      // is about half the decoded size: size + 16 would put the bar at ~50%
      // by the last chunk, the real length at 95%.
      final plain = Uint8List.fromList(
        pseudoRandomBytes(20000, seed: 9).map((b) => b & 15).toList(),
      );
      final stored = await gcmEncrypt(
        Uint8List.fromList(GZipEncoder().encode(plain)!),
      );
      final io = RecordingArDriveIO();
      final source = FakeDownloadSource(
        stored.$1,
        contentLength: stored.$1.length,
      );
      final downloader = ArDriveDownloader(
        ioFileAdapter: IOFileAdapter(),
        ardriveIo: io,
        arweave: plainTagsFor(MockArweaveService()),
        source: source,
      );

      final progress = await downloader.downloadFile(
        txId: txId,
        fileSize: plain.length,
        fileName: fileName,
        lastModifiedDate: lastModified,
        contentType: 'text/javascript',
        isManifest: false,
        fileKey: fileKey,
        cipher: Cipher.aes256gcm,
        cipherIvString: stored.$2,
        dataContentEncoding: storedEncodingGzip,
      );
      final values = <double>[];
      await progress.forEach(values.add);

      expect(stored.$1.length, lessThan(plain.length ~/ 1.5));
      expect(values.any((v) => v > 80 && v < 95), isTrue, reason: '$values');
    });

    test(
        'a ciphertext far shorter than the recorded size is not taken for a '
        'short read', () async {
      // `size` is the decoded length: a big, very compressible file.
      final big = Uint8List(2 * 1024 * 1024);
      final bigGzip = Uint8List.fromList(GZipEncoder().encode(big)!);
      final stored = await gcmEncrypt(bigGzip);
      final harness = build(stored.$1);

      final errors = await download(
        harness.downloader,
        cipher: Cipher.aes256gcm,
        iv: stored.$2,
        fileSize: big.length,
      );

      expect(errors, isEmpty);
      expect(harness.io.savedBytes.length, big.length);
      expect(stored.$1.length, lessThan(big.length));
    });
  });

  group('everything else is unchanged', () {
    test('a public file is never decoded by the app, whatever the field says',
        () async {
      final harness = build(gzipped);

      final progress = await harness.downloader.downloadFile(
        txId: txId,
        fileSize: gzipped.length,
        fileName: fileName,
        lastModifiedDate: lastModified,
        contentType: 'text/javascript',
        isManifest: false,
        dataContentEncoding: storedEncodingGzip,
      );

      expect(await drainProgress(progress), isEmpty);
      expect(harness.io.savedBytes, gzipped);
    });

    test('an AES-CTR file with no declaration still streams', () async {
      final ciphertext = pseudoRandomBytes(5003, seed: 11);
      final harness = build(ciphertext);

      final errors = await download(
        harness.downloader,
        cipher: Cipher.aes256ctr,
        iv: encodeBytesToBase64(Uint8List(12)),
        encoding: null,
        fileSize: ciphertext.length,
      );

      expect(errors, isEmpty);
      expect(streamDecryptorCalls, greaterThan(0));
      expect(harness.io.savedBytes, positionalXorPlaintext(ciphertext));
    });

    test('an unknown declaration is ignored: the file is saved as it decrypts',
        () async {
      final stored = await gcmEncrypt(plaintext);
      final harness = build(stored.$1);

      final errors = await download(
        harness.downloader,
        cipher: Cipher.aes256gcm,
        iv: stored.$2,
        encoding: 'br',
      );

      expect(errors, isEmpty);
      expect(harness.io.savedBytes, plaintext);
    });
  });
}
