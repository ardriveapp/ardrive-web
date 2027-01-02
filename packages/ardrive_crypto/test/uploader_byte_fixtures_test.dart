import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive_crypto/ardrive_crypto.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart' hide Cipher;
import 'package:cryptography/dart.dart';
import 'package:flutter_test/flutter_test.dart';

/// Bytes written the way the uploader writes a private file, for the loader
/// of a private app (`web/private-app`) to be tested against. The loader is
/// JavaScript; this is the one place the real ArFS layout can be produced, so
/// the bytes are produced here and committed:
///
///   test/publication/fixtures/uploader/uploader-bytes.json
///
/// Why they exist: the loader's first draft assumed a 16-byte IV and a 128-bit
/// counter, because its test data came from Node's `aes-256-ctr`. An ArFS
/// `Cipher-IV` is **12 bytes**, and the counter block is
/// `iv(12) || big-endian 32-bit block number`. For AES256-GCM the data is the
/// same stream with the block number starting at 2 (blocks 0 and 1 belong to
/// the tag), followed by the 16-byte tag. Nothing about this can be checked
/// against Node.
///
/// What is real here: AES-GCM goes through `cipherBufferImpl`, which is what
/// `handleEncryption` in `ardrive_uploader` calls, and CTR through the
/// production [AesStream] pipeline (`aesStreamTransformer`, the counter from
/// `AesCtrStream.counterBlockForOffset`, 256 KiB chunks with the block counter
/// advanced per chunk). Only the AES block call underneath CTR is pure Dart
/// instead of WebCrypto, so this runs where the native library cannot load;
/// a last test checks the two agree where it can.
///
/// The test checks the committed file against a fresh encryption of the same
/// inputs. To rewrite the file (the gzip bytes come from the local zlib, so
/// they are written once, not regenerated on every run):
///
///   WRITE_UPLOADER_FIXTURES=1 flutter test test/uploader_byte_fixtures_test.dart
void main() {
  final fixtureFile = File(
    '../../test/publication/fixtures/uploader/uploader-bytes.json',
  );

  final key = Uint8List.fromList(
    List<int>.generate(32, (i) => (i * 11 + 5) & 0xff),
  );

  /// The cases a writer makes. [rule]: plaintext is the ramp of [size] bytes
  /// (not stored in the file, to keep it small); otherwise [text] is stored.
  final specs = <_Spec>[
    _Spec(
      name: 'gcm, 5000 bytes',
      cipher: Cipher.aes256gcm,
      ivSeed: 1,
      size: 5000,
    ),
    _Spec(
      name: 'gcm, 15 bytes (under one block)',
      cipher: Cipher.aes256gcm,
      ivSeed: 2,
      size: 15,
    ),
    _Spec(
      name: 'gcm, empty',
      cipher: Cipher.aes256gcm,
      ivSeed: 3,
      size: 0,
    ),
    _Spec(
      name: 'gcm, stored gzipped',
      cipher: Cipher.aes256gcm,
      ivSeed: 4,
      text: '<!doctype html><title>app</title>${'<p>private app </p>' * 300}',
      gzip: true,
    ),
    _Spec(
      name: 'ctr, 5000 bytes',
      cipher: Cipher.aes256ctr,
      ivSeed: 5,
      size: 5000,
    ),
    _Spec(
      name: 'ctr, past one 256 KiB chunk',
      cipher: Cipher.aes256ctr,
      ivSeed: 6,
      size: AesStream.streamChunkSizeBytes + 1000,
    ),
  ];

  group('uploader byte fixtures', () {
    test('write them when asked', () async {
      if (Platform.environment['WRITE_UPLOADER_FIXTURES'] != '1') {
        markTestSkipped('set WRITE_UPLOADER_FIXTURES=1 to rewrite');
        return;
      }
      final cases = <Map<String, Object?>>[];
      for (final spec in specs) {
        final stored = spec.stored();
        cases.add({
          'name': spec.name,
          'cipher': spec.cipher,
          'iv': utils.encodeBytesToBase64(spec.iv),
          'size': spec.plaintext().length,
          if (spec.gzip) 'encoding': 'gzip',
          if (spec.gzip)
            'stored': utils.encodeBytesToBase64(stored)
          else if (spec.text == null)
            'plaintextRule': 'ramp'
          else
            'plaintext': utils.encodeBytesToBase64(spec.plaintext()),
          'ciphertext': utils.encodeBytesToBase64(
            await _encrypt(spec.cipher, key, spec.iv, stored),
          ),
        });
      }
      // The constants the browser test reads come from the same case, in the
      // same run, so the two cannot drift.
      final ctrCase = cases.firstWhere((c) => c['name'] == 'ctr, 5000 bytes');
      File(
        '../../test/publication/fixtures/uploader/uploader_ctr_case.dart',
      ).writeAsStringSync(
        '''// The 'ctr, 5000 bytes' case of uploader-bytes.json as constants, for the
// browser test, which can't read files. Written by
// packages/ardrive_crypto/test/uploader_byte_fixtures_test.dart's writer with
// the JSON; a test there checks it is current. Don't edit.

const uploaderFixtureKey = '${utils.encodeBytesToBase64(key)}';
const uploaderCtrCaseIv = '${ctrCase['iv']}';
const uploaderCtrCaseSize = ${ctrCase['size']};
const uploaderCtrCaseCiphertext =
    '${ctrCase['ciphertext']}';
''',
      );
      fixtureFile.parent.createSync(recursive: true);
      fixtureFile.writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert({
              'about': 'Private file bytes as the ArDrive uploader writes '
                  'them, for the private app loader. Written by '
                  'packages/ardrive_crypto/test/uploader_byte_fixtures_test.dart. '
                  'Bytes are base64url without padding. '
                  '"key" is the file key. For GCM, "ciphertext" is the '
                  'encrypted data followed by the 16-byte tag, and the '
                  'counter block of data block n is iv || be32(2 + n). For '
                  'CTR it is iv || be32(n). The Cipher-IV is 12 bytes. '
                  '"size" is the length of the file as the app receives it '
                  '(the decoded length when "encoding" is gzip, in which '
                  'case "stored" is what was encrypted). "plaintextRule" '
                  'ramp: byte i is (i * 7 + (i >> 8)) & 255.',
              'key': utils.encodeBytesToBase64(key),
              'cases': cases,
            })}\n',
      );
    });

    test('the committed file is what the uploader pipeline writes', () async {
      final file = jsonDecode(fixtureFile.readAsStringSync());
      expect(file['key'], utils.encodeBytesToBase64(key));
      final cases = file['cases'] as List;
      expect(cases.map((c) => c['name']), specs.map((s) => s.name));

      for (final (i, spec) in specs.indexed) {
        final c = cases[i] as Map<String, dynamic>;
        final reason = spec.name;

        expect(c['cipher'], spec.cipher, reason: reason);
        expect(c['iv'], utils.encodeBytesToBase64(spec.iv), reason: reason);
        expect(utils.decodeBase64ToBytes(c['iv']).length, 12, reason: reason);

        // The inputs, as committed.
        final Uint8List stored;
        final Uint8List plaintext;
        if (spec.gzip) {
          stored = utils.decodeBase64ToBytes(c['stored']);
          plaintext = Uint8List.fromList(gzip.decode(stored));
          expect(c['encoding'], 'gzip', reason: reason);
          expect(stored.length, lessThan(plaintext.length), reason: reason);
          expect(stored[0], 0x1f, reason: reason);
          expect(stored[1], 0x8b, reason: reason);
          expect(plaintext, utf8.encode(spec.text!), reason: reason);
        } else {
          plaintext = spec.plaintext();
          stored = plaintext;
          if (spec.text == null) {
            expect(c['plaintextRule'], 'ramp', reason: reason);
          } else {
            expect(utils.decodeBase64ToBytes(c['plaintext']), plaintext);
          }
        }
        expect(c['size'], plaintext.length, reason: reason);

        // Encrypting them again gives the committed bytes, ...
        final ciphertext = utils.decodeBase64ToBytes(c['ciphertext']);
        expect(
          await _encrypt(spec.cipher, key, spec.iv, stored),
          ciphertext,
          reason: reason,
        );
        expect(
          ciphertext.length,
          stored.length + (spec.cipher == Cipher.aes256gcm ? 16 : 0),
          reason: reason,
        );

        // ... and the buffered reader the app uses opens them.
        final opened = await decryptTransactionData(
          spec.cipher,
          c['iv'],
          ciphertext,
          SecretKey(key),
        );
        expect(opened, stored, reason: reason);
      }
    });

    test('the browser test constants are the fixture', () {
      final file = jsonDecode(fixtureFile.readAsStringSync());
      final c = (file['cases'] as List)
          .firstWhere((c) => c['name'] == 'ctr, 5000 bytes');
      final dart = File(
        '../../test/publication/fixtures/uploader/uploader_ctr_case.dart',
      ).readAsStringSync();

      expect(dart, contains("uploaderFixtureKey = '${file['key']}'"));
      expect(dart, contains("uploaderCtrCaseIv = '${c['iv']}'"));
      expect(dart, contains("'${c['ciphertext']}'"));
      expect(dart, contains('uploaderCtrCaseSize = ${c['size']}'));
    });

    test('the counter layout is iv || be32(n), and GCM starts at 2', () async {
      // Stated without the pipeline above: AES-CTR from an explicit counter
      // block, at block offsets that matter to a ranged read.
      Future<Uint8List> ctrAt(Uint8List iv, int block, Uint8List data) async {
        final counter = Uint8List(16)..setRange(0, 12, iv);
        ByteData.sublistView(counter).setUint32(12, block);
        const aes = DartAesCtr(macAlgorithm: MacAlgorithm.empty);
        return Uint8List.fromList(await aes.decrypt(
          SecretBox(data, nonce: counter, mac: Mac.empty),
          secretKey: SecretKey(key),
        ));
      }

      final file = jsonDecode(fixtureFile.readAsStringSync());
      for (final (i, spec) in specs.indexed) {
        final c = file['cases'][i] as Map<String, dynamic>;
        if (spec.size != null && spec.size! < 5000) continue;
        final ciphertext = utils.decodeBase64ToBytes(c['ciphertext']);
        final stored = spec.gzip
            ? utils.decodeBase64ToBytes(c['stored'])
            : spec.plaintext();
        final first = spec.cipher == Cipher.aes256gcm ? 2 : 0;
        // Offsets 0, 1, 15, 16, 4093 of the data, as a reader seeking would.
        for (final offset in [0, 1, 15, 16, 4093]) {
          if (offset >= stored.length) continue;
          final block = offset ~/ 16;
          final from = block * 16;
          final to = (from + 64).clamp(0, stored.length);
          final expected = await ctrAt(
            spec.iv,
            first + block,
            Uint8List.sublistView(ciphertext, from, to),
          );
          expect(
            expected,
            Uint8List.sublistView(stored, from, to),
            reason: '${spec.name} at $offset',
          );
        }
      }
    });

    test('the WebCrypto-backed AesCtrStream writes the same bytes', () async {
      final file = jsonDecode(fixtureFile.readAsStringSync());
      final spec = specs.firstWhere((s) => s.name == 'ctr, 5000 bytes');
      final c = (file['cases'] as List)
          .firstWhere((c) => c['name'] == spec.name) as Map<String, dynamic>;
      // Only the library lookup may skip the test: a real encryption of one
      // byte is what first loads it. Anything after that must fail the test.
      if (!await _webCryptoAvailable(key)) {
        markTestSkipped('WebCrypto native library is not loadable here');
        return;
      }
      final stream = await AesCtrStream.fromKeyData(key);
      final out = await _collect(
        Stream.value(spec.plaintext())
            .transform(stream.encryptTransformerForTest(spec.iv)),
      );
      expect(out, utils.decodeBase64ToBytes(c['ciphertext']));
    });
  });
}

Future<bool> _webCryptoAvailable(Uint8List keyBytes) async {
  try {
    final aesCtr = await AesCtrStream.fromKeyData(keyBytes);
    final encrypted = await aesCtr.encryptStream(
      Stream.value(Uint8List.fromList(const [0])),
      1,
    );
    await encrypted.stream.drain<void>();
    return true;
  } catch (_) {
    return false;
  }
}

class _Spec {
  _Spec({
    required this.name,
    required this.cipher,
    required int ivSeed,
    this.size,
    this.text,
    this.gzip = false,
  }) : iv = Uint8List.fromList(
          List<int>.generate(12, (i) => (i * 29 + ivSeed * 53 + 1) & 0xff),
        );

  final String name;
  final String cipher;
  final Uint8List iv;
  final int? size;
  final String? text;
  final bool gzip;

  Uint8List plaintext() => text != null
      ? Uint8List.fromList(utf8.encode(text!))
      : Uint8List.fromList(
          List<int>.generate(size!, (i) => (i * 7 + (i >> 8)) & 0xff),
        );

  /// What is encrypted: the plaintext, or its gzip when the writer compressed.
  Uint8List stored() => gzip
      ? Uint8List.fromList(GZipCodec(level: 9).encode(plaintext()))
      : plaintext();
}

/// Encrypts [data] under [key] and [iv] the way the uploader does.
Future<Uint8List> _encrypt(
  String cipher,
  Uint8List key,
  Uint8List iv,
  Uint8List data,
) async {
  if (cipher == Cipher.aes256gcm) {
    final box = await cipherBufferImpl(Cipher.aes256gcm).encrypt(
      data,
      secretKey: SecretKey(key),
      nonce: iv,
    );
    // The data item body: ciphertext then tag, no nonce.
    return Uint8List.fromList(box.concatenation(nonce: false));
  }
  final stream = _ReferenceCtrStream(key, iv);
  return _collect(
    Stream.value(data).transform(stream.encryptTransformer(iv, data.length)),
  );
}

Future<Uint8List> _collect(Stream<Uint8List> stream) async {
  final builder = BytesBuilder();
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

/// The production CTR pipeline ([AesStream.aesStreamTransformer], chunking
/// and counter advance included) over a pure-Dart AES block call, with the
/// counter block `AesCtrStream` uses.
class _ReferenceCtrStream extends AesStream with EncryptStream {
  _ReferenceCtrStream(Uint8List keyBytes, this._nonce)
      : _key = SecretKey(keyBytes);

  final SecretKey _key;
  final Uint8List _nonce;

  @override
  FutureOr<Uint8List> generateNonce([int lengthBytes = 12]) => _nonce;

  @override
  Uint8List counterBlock(Uint8List nonce, BigInt offset) =>
      AesCtrStream.counterBlockForOffset(nonce, offset);

  @override
  StreamTransformer<Uint8List, Uint8List> encryptTransformer(
    Uint8List nonce,
    int streamLength,
  ) =>
      aesStreamTransformer(_process, nonce);

  Future<Uint8List> _process(
    List<int> data,
    List<int> counterBlock,
    int counterBits,
  ) async {
    const cipher = DartAesCtr(macAlgorithm: MacAlgorithm.empty);
    return Uint8List.fromList(await cipher.decrypt(
      SecretBox(
        Uint8List.fromList(data),
        nonce: Uint8List.fromList(counterBlock),
        mac: Mac.empty,
      ),
      secretKey: _key,
    ));
  }
}

extension on AesCtrStream {
  /// [encryptTransformer] is protected; the real class, with a given nonce.
  StreamTransformer<Uint8List, Uint8List> encryptTransformerForTest(
    Uint8List nonce,
  ) =>
      // ignore: invalid_use_of_protected_member
      encryptTransformer(nonce, 0);
}
