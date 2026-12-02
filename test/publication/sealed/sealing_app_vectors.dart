import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/stored_encoding.dart' as stored;
import 'package:ardrive/publication/domain/sealed/seal_codec.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/sealed/vectors_app.dart';
import 'sealing_vectors.dart' show bytes, fromHex, hexOf, listOf, sealError;

/// The private app vectors (vectors-app.json, written by
/// tool/publication/vectors.mjs), run against the Dart port. Shared by the VM
/// test and the browser test, so Dart's NFC and the browser's String.normalize
/// are held to the same file.
final appVectors = jsonDecode(sealedAppVectorsJson) as Map<String, dynamic>;

List<Map<String, dynamic>> appListOf(String name) =>
    (appVectors[name] as List).cast<Map<String, dynamic>>();

void sealingAppVectorTests() {
  final sealing = Sealing();

  test('the limits are the vectors', () {
    final limits = appVectors['limits'] as Map;
    expect(maxAppPaths, limits['maxPaths']);
    expect(maxAppPathBytes, limits['maxPathBytes']);
    expect(maxStoredGzipBytes, limits['maxGzipBytes']);
  });

  test('serving vectors: the type essence, and which types CTR may carry', () {
    final cases = appListOf('serving');
    expect(cases, isNotEmpty);
    for (final v in cases) {
      final type = v['type'];
      final reason = jsonEncode(type);
      expect(typeEssence(type), v['essence'], reason: reason);
      expect(isCtrType(type), v['ctrAllowed'], reason: reason);
      expect(isExecutableType(type), v['executable'], reason: reason);
    }
  });

  test('reserved path vectors', () {
    final cases = appListOf('reserved');
    expect(cases, isNotEmpty);
    for (final v in cases) {
      expect(isReservedAppPath(v['path'] as String), v['reserved'],
          reason: v['path'] as String);
    }
  });

  test('app associated data vectors', () {
    for (final v in appListOf('sealedAad')) {
      final config = jsonDecode(v['publicationJson'] as String) as Map;
      expect(hexOf(utf8.encode(sealedAad(config))), v['aadUtf8Hex'],
          reason: v['name'] as String);
    }
  });

  test('each app page opens by link, typed key, password and owner', () async {
    for (final v in appListOf('pages')) {
      final name = v['name'] as String;
      final config = jsonDecode(v['publicationJson'] as String);
      final sealed = bytes(v['sealed'] as String);
      final expected = jsonDecode(v['sealedPlaintext'] as String);
      final ways = <OpenedVia, Future<OpenedApp> Function()>{
        OpenedVia.link: () => sealing.openApp(
            config: config,
            sealedBytes: sealed,
            linkKey: v['linkKey'] as String),
        OpenedVia.key: () => sealing.openApp(
            config: config, sealedBytes: sealed, input: v['linkKey'] as String),
        OpenedVia.owner: () => sealing.openApp(
            config: config,
            sealedBytes: sealed,
            driveKey: bytes(v['driveKey'] as String)),
        if (v['password'] != null)
          OpenedVia.password: () => sealing.openApp(
              config: config,
              sealedBytes: sealed,
              input: v['password'] as String),
      };
      for (final MapEntry(key: via, value: open) in ways.entries) {
        final opened = await open();
        expect(opened.via, via, reason: '$name via ${via.name}');
        expect(opened.block.json, expected, reason: '$name via ${via.name}');
        expect(b64u(opened.publicationKey), v['linkKey']);
      }
      expect(canonicalJson(expected), v['sealedPlaintext']);
    }
  });

  test('the block reads as typed entries, and writes back as it was', () async {
    for (final v in appListOf('pages')) {
      final name = v['name'] as String;
      final opened = await sealing.openApp(
        config: jsonDecode(v['publicationJson'] as String),
        sealedBytes: bytes(v['sealed'] as String),
        linkKey: v['linkKey'] as String,
      );
      final plain = jsonDecode(v['sealedPlaintext'] as String) as Map;
      final block = opened.block;
      expect(block.index, plain['index'], reason: name);
      expect(block.fallback, plain['fallback'], reason: name);
      expect(block.paths.keys.toSet(), (plain['paths'] as Map).keys.toSet(),
          reason: name);
      for (final MapEntry(:key, :value) in block.paths.entries) {
        final raw = (plain['paths'] as Map)[key] as Map;
        expect(value.dataTxId, raw['dataTxId']);
        expect(value.size, raw['size']);
        expect(value.type, raw['type']);
        expect(value.cipher, raw['cipher']);
        expect(b64u(value.iv), raw['iv']);
        expect(b64u(value.key), raw['key']);
        expect(value.fileId, raw['fileId']);
        // gzip is the one encoding there is: any other is refused.
        expect(value.encoding, raw['encoding'], reason: '$name $key');
        expect(
            value.toJson()
              ..remove('extra')
              ..remove('headers')
              ..remove('charset'),
            Map.of(raw)
              ..remove('extra')
              ..remove('headers')
              ..remove('charset'),
            reason: '$name $key');
      }
    }
  });

  test('the writer makes each app page byte for byte', () async {
    for (final v in appListOf('pages')) {
      final name = v['name'] as String;
      final config = jsonDecode(v['publicationJson'] as String) as Map;
      final publicationKey = bytes(v['linkKey'] as String);
      final publicationId = config['publicationId'] as String;
      final slots = <Map<String, Object>>[];
      for (final slot in (config['slots'] as List).cast<Map>()) {
        if (slot['type'] == 'password') {
          slots.add(await sealing.passwordSlot(
            password: v['password'] as String,
            salt: bytes(slot['salt'] as String),
            iv: bytes(slot['iv'] as String),
            settings: Argon2Settings(
                m: slot['m'] as int, t: slot['t'] as int, p: slot['p'] as int),
            publicationKey: publicationKey,
            publicationId: publicationId,
          ));
        } else {
          slots.add(await sealing.ownerSlot(
            driveKey: bytes(v['driveKey'] as String),
            iv: bytes(slot['iv'] as String),
            publicationKey: publicationKey,
            publicationId: publicationId,
          ));
        }
      }
      final json = buildPrivatePublicationJson(
        publicationId: publicationId,
        driveId: config['driveId'] as String,
        appFolderId: (config['scope'] as Map)['folderId'] as String,
        owner: config['owner'] as String,
        sealedTxId: (config['sealed'] as Map)['txId'] as String,
        sealedIv: (config['sealed'] as Map)['iv'] as String,
        slots: slots,
        title: config['title'] as String,
        description: config['description'] as String?,
        publishedAt: config['publishedAt'] as String?,
        viewer: (
          release: (config['viewer'] as Map)['release'] as String,
          manifest: (config['viewer'] as Map)['manifest'] as String,
        ),
      );
      expect(json, v['publicationJson'], reason: name);

      final sealed = await sealing.sealBlock(
        publicationKey,
        bytes((config['sealed'] as Map)['iv'] as String),
        jsonDecode(v['sealedPlaintext'] as String) as Map<String, Object?>,
        config,
      );
      expect(b64u(sealed), v['sealed'], reason: name);
    }
  });

  test('app refusals', () async {
    for (final v in appListOf('refusals')) {
      final name = v['name'] as String;
      await expectLater(
        sealing.openApp(
          config: jsonDecode(v['publicationJson'] as String),
          sealedBytes: bytes(v['sealed'] as String),
          linkKey: v['linkKey'] as String?,
          input: v['input'] as String?,
          driveKey:
              v['driveKey'] == null ? null : bytes(v['driveKey'] as String),
        ),
        throwsA(sealError(v['error'] == 'invalid'
            ? SealErrorCode.invalid
            : SealErrorCode.noMatch)),
        reason: name,
      );
    }
  });

  test('a viewer never takes an app for a page, nor a page for an app',
      () async {
    final app = appListOf('pages').first;
    await expectLater(
      sealing.openPage(
        config: jsonDecode(app['publicationJson'] as String),
        sealedBytes: bytes(app['sealed'] as String),
        linkKey: app['linkKey'] as String,
      ),
      throwsA(sealError(SealErrorCode.invalid)),
    );
    expect(() => readPrivatePublication(jsonDecode(app['publicationJson'])),
        throwsA(sealError(SealErrorCode.invalid)));
    expect(
        readPrivatePublication(jsonDecode(app['publicationJson']),
                allowApp: true)
            .publicationId,
        isNotEmpty);
    // A drive or folder page, opened with its own key, has no list of paths.
    final page = listOf('pages').first;
    await expectLater(
      sealing.openApp(
        config: jsonDecode(page['publicationJson'] as String),
        sealedBytes: bytes(page['sealed'] as String),
        linkKey: page['linkKey'] as String,
      ),
      throwsA(sealError(SealErrorCode.invalid)),
    );
  });

  Map<String, dynamic> entry(int i) => {
        'dataTxId': 'A' * 43,
        'size': i,
        'type': 'text/plain',
        'cipher': 'AES256-GCM',
        'iv': b64u(Uint8List(12)),
        'key': b64u(Uint8List(32)),
      };

  Map<String, dynamic> blockOf(int count) => {
        'v': 1,
        'scope': {
          'type': 'app',
          'folderId': '0b9a8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d'
        },
        'index': 'f0.txt',
        'paths': {for (var i = 0; i < count; i++) 'f$i.txt': entry(i)},
      };
  final appConfig = {
    'scope': {
      'type': 'app',
      'folderId': '0b9a8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d'
    },
  };

  test('20,000 paths are read, 20,001 are refused', () {
    expect(readSealedAppBlock(blockOf(maxAppPaths), appConfig).paths,
        hasLength(maxAppPaths));
    expect(() => readSealedAppBlock(blockOf(maxAppPaths + 1), appConfig),
        throwsA(sealError(SealErrorCode.invalid)));
  });

  Map<String, dynamic> withEntry(Map<String, dynamic> changes) {
    final block = blockOf(1);
    ((block['paths'] as Map)['f0.txt'] as Map).addAll(changes);
    return block;
  }

  test('a gzip entry is GCM, and at most 8 MiB', () {
    bool reads(Map<String, dynamic> changes) {
      try {
        readSealedAppBlock(withEntry(changes), appConfig);
        return true;
      } on SealError {
        return false;
      }
    }

    expect(reads({'encoding': 'gzip', 'size': maxStoredGzipBytes}), isTrue);
    expect(
        reads({'encoding': 'gzip', 'size': maxStoredGzipBytes + 1}), isFalse);
    expect(
        reads(
            {'encoding': 'gzip', 'cipher': 'AES256-CTR', 'type': 'video/mp4'}),
        isFalse);
    // Not a gzip entry: any size. An encoding that is not gzip is refused,
    // since it would change how the bytes are decoded.
    expect(reads({'size': maxStoredGzipBytes + 1}), isTrue);
    for (final encoding in ['br', '', 'GZIP', null, true, 1]) {
      expect(reads({'encoding': encoding, 'size': 1}), isFalse,
          reason: '$encoding');
    }
  });

  test('gzip vectors: one member; CRC32, ISIZE, FHCRC and size are checked',
      () {
    final cases = appListOf('gzip');
    expect(cases.length, greaterThanOrEqualTo(20));
    for (final v in cases) {
      final name = v['name'] as String;
      final data = bytes(v['stored'] as String);
      if (v['error'] != null) {
        expect(
          () => stored.decodeStoredData(data,
              declared: 'gzip', size: v['size'] as int),
          throwsA(isA<stored.StoredEncodingException>()),
          reason: name,
        );
      } else {
        expect(
          b64u(stored.decodeStoredData(data,
              declared: 'gzip', size: v['size'] as int)),
          v['plaintext'],
          reason: name,
        );
      }
    }
  });

  test('a CTR entry has a type CTR may carry; a type must parse', () {
    bool reads(String type, {String cipher = 'AES256-CTR'}) {
      try {
        readSealedAppBlock(
            withEntry({'type': type, 'cipher': cipher}), appConfig);
        return true;
      } on SealError {
        return false;
      }
    }

    for (final ok in [
      'image/png',
      'IMAGE/PNG',
      'video/mp4; codecs="avc1"',
      'audio/x-foo',
      'font/woff2',
      'application/pdf',
      'application/octet-stream',
      'application/zip',
    ]) {
      expect(reads(ok), isTrue, reason: ok);
    }
    for (final bad in [
      'application/json',
      'text/plain',
      'text/plain; charset=utf-8',
      'text/html',
      'image/svg+xml',
      'application/xhtml+xml',
      'text/javascript',
      'application/wasm',
      'text/css',
      'application/xml',
      'x',
      'text/ html',
      'audio/',
      'video/mp4/x',
      'application/vnd.foo',
    ]) {
      expect(reads(bad), isFalse, reason: bad);
    }
    // GCM serves anything that parses, and nothing that does not.
    expect(reads('text/html', cipher: 'AES256-GCM'), isTrue);
    expect(reads('x', cipher: 'AES256-GCM'), isFalse);
  });

  test('a path is NFC, well formed, and at most 1,024 bytes', () {
    expect(isAppPath('café/日本.html'), isTrue);
    expect(isAppPath('café.html'), isFalse);
    expect(isAppPath('x\ud800.js'), isFalse);
    expect(isAppPath('${'a' * (maxAppPathBytes - 3)}.js'), isTrue);
    expect(isAppPath('${'a' * (maxAppPathBytes - 2)}.js'), isFalse);
    // 2 bytes a character: the byte length counts, not the characters.
    expect(isAppPath('é' * (maxAppPathBytes ~/ 2)), isTrue);
    expect(isAppPath('é' * (maxAppPathBytes ~/ 2 + 1)), isFalse);
    for (final bad in [
      '',
      '/a',
      'a/',
      'a//b',
      './a',
      'a/../b',
      'a\\b',
      'a?b',
      'a#b',
      'a\u0007',
      'a\u0085',
      'a\u007f'
    ]) {
      expect(isAppPath(bad), isFalse, reason: jsonEncode(bad));
    }
    expect(isAppPath(7), isFalse);
  });

  test('the hex helper agrees with the vectors', () {
    expect(hexOf(fromHex('00ff')), '00ff');
  });
}
