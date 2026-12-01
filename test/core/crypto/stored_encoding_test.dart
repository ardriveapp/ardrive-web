import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/stored_encoding.dart';
import 'package:archive/archive.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:flutter_test/flutter_test.dart';

Uint8List _gzip(List<int> data) =>
    Uint8List.fromList(GZipEncoder().encode(data)!);

Matcher get _throwsStoredEncoding => throwsA(isA<StoredEncodingException>());

void main() {
  final text = Uint8List.fromList(
    utf8.encode('<html>${'hello private app ' * 200}</html>'),
  );
  final stored = _gzip(text);

  group('decodeStoredData', () {
    test('gzip declared, magic present, length equal: decoded', () {
      expect(stored.length, lessThan(text.length));

      final out = decodeStoredData(stored, declared: 'gzip', size: text.length);

      expect(out, text);
    });

    test('an empty file stored gzipped decodes to an empty file', () {
      final out = decodeStoredData(_gzip([]), declared: 'gzip', size: 0);

      expect(out, isEmpty);
    });

    test('nothing declared: the bytes come back untouched, even a gzip', () {
      // A .gz file the user uploaded stays a .gz file.
      final out = decodeStoredData(stored, declared: null, size: stored.length);

      expect(identical(out, stored), isTrue);
    });

    test('an unknown value is not decoded and not refused', () {
      for (final declared in ['br', 'GZIP', 'gzip ', 'deflate', '']) {
        final out = decodeStoredData(stored, declared: declared, size: 1);

        expect(identical(out, stored), isTrue, reason: '"$declared"');
      }
    });

    test('plain bytes with nothing declared are not looked at', () {
      final plain = Uint8List.fromList(utf8.encode('just text'));

      expect(
        identical(decodeStoredData(plain, declared: null, size: 0), plain),
        isTrue,
      );
    });

    test('gzip declared but no magic: refused, never returned', () {
      final plain = Uint8List.fromList(utf8.encode('not a gzip stream'));

      expect(
        () => decodeStoredData(plain, declared: 'gzip', size: plain.length),
        _throwsStoredEncoding,
      );
    });

    test('gzip declared and the data is empty or one byte: refused', () {
      for (final data in [
        Uint8List(0),
        Uint8List.fromList([0x1f])
      ]) {
        expect(
          () => decodeStoredData(data, declared: 'gzip', size: 0),
          _throwsStoredEncoding,
          reason: '${data.length} bytes',
        );
      }
    });

    test('the second magic byte matters', () {
      final almost = Uint8List.fromList([0x1f, 0x8c, ...stored.skip(2)]);

      expect(
        () => decodeStoredData(almost, declared: 'gzip', size: text.length),
        _throwsStoredEncoding,
      );
    });

    test('a decoded length that is not size is refused, either way', () {
      for (final size in [text.length - 1, text.length + 1, 0]) {
        expect(
          () => decodeStoredData(stored, declared: 'gzip', size: size),
          _throwsStoredEncoding,
          reason: 'size $size',
        );
      }
    });

    test('a negative size is refused for what it is', () {
      expect(
        () => decodeStoredData(stored, declared: 'gzip', size: -1),
        throwsA(
          isA<StoredEncodingException>().having(
            (e) => e.message,
            'message',
            contains('no valid size'),
          ),
        ),
      );
    });

    test('a truncated gzip stream is refused', () {
      final cut = Uint8List.sublistView(stored, 0, stored.length ~/ 2);

      expect(
        () => decodeStoredData(cut, declared: 'gzip', size: text.length),
        _throwsStoredEncoding,
      );
    });

    test('magic followed by junk is refused', () {
      final junk = Uint8List.fromList([0x1f, 0x8b, ...List.filled(40, 0x55)]);

      expect(
        () => decodeStoredData(junk, declared: 'gzip', size: 10),
        _throwsStoredEncoding,
      );
    });

    test('a bomb larger than size stops at the bound', () {
      // 8 MiB of zeros is a few KiB of gzip. The record says 100 bytes.
      final bomb = _gzip(Uint8List(8 * 1024 * 1024));
      expect(bomb.length, lessThan(64 * 1024));

      expect(
        () => decodeStoredData(bomb, declared: 'gzip', size: 100),
        throwsA(
          isA<StoredEncodingException>().having(
            (e) => e.message,
            'message',
            contains('expands past'),
          ),
        ),
      );
    });

    test('one byte over size is refused; exactly size is accepted', () {
      final data = Uint8List(5000);
      final gz = _gzip(data);

      expect(decodeStoredData(gz, declared: 'gzip', size: 5000), data);
      expect(
        () => decodeStoredData(gz, declared: 'gzip', size: 4999),
        _throwsStoredEncoding,
      );
      expect(
        () => decodeStoredData(gz, declared: 'gzip', size: 4998),
        throwsA(
          isA<StoredEncodingException>().having(
            (e) => e.message,
            'message',
            contains('expands past'),
          ),
        ),
      );
    });

    test('a trailer that understates the length does not defeat the bound', () {
      // ISIZE, the last four bytes, is whatever the writer chose.
      final bomb = _gzip(Uint8List(2 * 1024 * 1024));
      bomb[bomb.length - 4] = 1;
      bomb[bomb.length - 3] = 0;
      bomb[bomb.length - 2] = 0;
      bomb[bomb.length - 1] = 0;

      expect(
        () => decodeStoredData(bomb, declared: 'gzip', size: 1),
        _throwsStoredEncoding,
      );
    });
  });

  group('gzip framing', () {
    final data = Uint8List.fromList(utf8.encode('framing ' * 50));
    Uint8List fresh() => _gzip(data);

    String message(Object? Function() body) {
      try {
        body();
      } on StoredEncodingException catch (e) {
        return e.message;
      }
      fail('did not throw');
    }

    test('a wrong CRC32 is refused', () {
      final gz = fresh();
      gz[gz.length - 8] ^= 0x01;

      expect(
        message(
            () => decodeStoredData(gz, declared: 'gzip', size: data.length)),
        contains('CRC32'),
      );
    });

    test('a wrong ISIZE is refused', () {
      final gz = fresh();
      gz[gz.length - 4] ^= 0x01;

      expect(
        message(
            () => decodeStoredData(gz, declared: 'gzip', size: data.length)),
        contains('ISIZE'),
      );
    });

    test('bytes after the member are refused', () {
      final gz = Uint8List.fromList([...fresh(), 0]);

      expect(
        message(
            () => decodeStoredData(gz, declared: 'gzip', size: data.length)),
        contains('after its first member'),
      );
    });

    test('a second member is refused, even when it would fit size', () {
      final second = _gzip(utf8.encode('more'));
      final both = Uint8List.fromList([...fresh(), ...second]);

      for (final size in [data.length, data.length + 4]) {
        expect(
          () => decodeStoredData(both, declared: 'gzip', size: size),
          _throwsStoredEncoding,
          reason: 'size $size',
        );
      }
    });

    test('a missing trailer is refused', () {
      final gz = fresh();
      final cut = Uint8List.sublistView(gz, 0, gz.length - 8);

      expect(
        () => decodeStoredData(cut, declared: 'gzip', size: data.length),
        _throwsStoredEncoding,
      );
    });

    test('reserved header flags are refused', () {
      final gz = fresh();
      gz[3] |= 0x20;

      expect(
        () => decodeStoredData(gz, declared: 'gzip', size: data.length),
        _throwsStoredEncoding,
      );
    });

    test('a header with a file name and a comment is read', () {
      // FNAME and FCOMMENT set; the member is otherwise the same.
      final gz = fresh();
      final withFields = Uint8List.fromList([
        ...gz.sublist(0, 3),
        gz[3] | 0x08 | 0x10,
        ...gz.sublist(4, 10),
        ...utf8.encode('a.txt'),
        0,
        ...utf8.encode('c'),
        0,
        ...gz.sublist(10),
      ]);

      expect(
        decodeStoredData(withFields, declared: 'gzip', size: data.length),
        data,
      );
    });

    test('Latin-1 in the file name and the comment is skipped, not decoded',
        () {
      // 0xe9 and 0xff alone are not valid UTF-8; RFC 1952 says Latin-1.
      for (final (flag, field) in [
        (0x08, [0x63, 0x61, 0x66, 0xe9, 0x2e, 0x74, 0x78, 0x74, 0]),
        (0x10, [0x63, 0x61, 0x66, 0xe9, 0]),
        (0x18, [0xe9, 0xff, 0, 0xe8, 0xfe, 0]),
      ]) {
        final gz = fresh();
        final withFields = Uint8List.fromList([
          ...gz.sublist(0, 3),
          gz[3] | flag,
          ...gz.sublist(4, 10),
          ...field,
          ...gz.sublist(10),
        ]);

        expect(
          decodeStoredData(withFields, declared: 'gzip', size: data.length),
          data,
          reason: 'flags $flag',
        );
      }
    });

    test('an unterminated file name is refused', () {
      final gz = fresh();
      final broken = Uint8List.fromList([
        ...gz.sublist(0, 3),
        gz[3] | 0x08,
        ...gz.sublist(4, 10),
        ...List.filled(gz.length, 0x41),
      ]);

      expect(
        () => decodeStoredData(broken, declared: 'gzip', size: data.length),
        _throwsStoredEncoding,
      );
    });

    test('a size over the 8 MiB cap is refused before anything is inflated',
        () {
      final gz = fresh();

      expect(maxStoredGzipBytes, 8 * 1024 * 1024);
      for (final size in [maxStoredGzipBytes + 1, 4 * 1024 * 1024 * 1024]) {
        expect(
          message(() => decodeStoredData(gz, declared: 'gzip', size: size)),
          contains('at most'),
          reason: 'size $size',
        );
      }
    });

    test('a file of exactly the cap decodes', () {
      final big = Uint8List(maxStoredGzipBytes);

      expect(
        decodeStoredData(_gzip(big), declared: 'gzip', size: big.length),
        big,
      );
    });
  });

  group('the shared gzip vectors', () {
    // Written by tool/publication/vectors.mjs and read by the JS reference
    // and the loader too: one framing rule in three implementations.
    final vectors = jsonDecode(
      File('test/publication/fixtures/sealed/vectors-app.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;

    test('every vector decodes or is refused as written', () {
      final cases = vectors['gzip'] as List;
      expect(cases.length, greaterThanOrEqualTo(15));
      for (final c in cases) {
        final stored = utils.decodeBase64ToBytes(c['stored'] as String);
        final size = c['size'] as int;
        if (c['error'] != null) {
          expect(
            () => decodeStoredData(stored, declared: 'gzip', size: size),
            _throwsStoredEncoding,
            reason: c['name'] as String,
          );
        } else {
          expect(
            decodeStoredData(stored, declared: 'gzip', size: size),
            utils.decodeBase64ToBytes(c['plaintext'] as String),
            reason: c['name'] as String,
          );
        }
      }
    });

    test('the limit is the one in the vectors', () {
      expect(vectors['limits']['maxGzipBytes'], maxStoredGzipBytes);
    });
  });

  group('isStoredGzip', () {
    final head = Uint8List.fromList([0x1f, 0x8b, 0x08]);

    test('needs the field and the magic', () {
      expect(isStoredGzip('gzip', head), isTrue);
      expect(isStoredGzip(null, head), isFalse);
      expect(isStoredGzip('br', head), isFalse);
      expect(isStoredGzip('gzip', Uint8List.fromList([0x1f, 0x00])), isFalse);
      expect(isStoredGzip('gzip', Uint8List.fromList([0x1f])), isFalse);
      expect(isStoredGzip('gzip', Uint8List(0)), isFalse);
    });
  });
}
