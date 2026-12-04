import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:ardrive/components/qr_code/qr_link.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('qrKeyNoteFor', () {
    test('a public link has nothing to say', () {
      expect(qrKeyNoteFor('https://ardrive.net/abc123'), QrKeyNote.none);
      expect(
        qrKeyNoteFor('https://app.ardrive.io/#/drives/d1/folders/f1'),
        QrKeyNote.none,
      );
    });

    test('k, fileKey and driveKey in the fragment route are a key', () {
      for (final param in ['k', 'fileKey', 'driveKey']) {
        expect(
          qrKeyNoteFor('https://app.ardrive.io/#/file/f1/view?$param=AbC_-1'),
          QrKeyNote.keyInLink,
          reason: param,
        );
      }
    });

    test('a fragment of only parameters is read', () {
      expect(
        qrKeyNoteFor('https://app.ardrive.io/#k=AbC&d=xyz'),
        QrKeyNote.keyInLink,
      );
    });

    test('a key in the ordinary query is a key', () {
      expect(
        qrKeyNoteFor('https://app.ardrive.io/?driveKey=AbC#/drives/d1'),
        QrKeyNote.keyInLink,
      );
    });

    test('a parameter that only starts with k is not a key', () {
      expect(
        qrKeyNoteFor('https://app.ardrive.io/#/x?kind=1&keys=2&file=f'),
        QrKeyNote.none,
      );
    });

    test('an empty key is not a key', () {
      expect(qrKeyNoteFor('https://app.ardrive.io/#/x?k='), QrKeyNote.none);
      expect(qrKeyNoteFor('https://app.ardrive.io/#/x?k'), QrKeyNote.none);
    });

    test('a key elsewhere in the path is not a key', () {
      expect(qrKeyNoteFor('https://ardrive.net/k=abc'), QrKeyNote.none);
    });

    test('an access key sent apart is said when the link has no key', () {
      expect(
        qrKeyNoteFor('https://app.ardrive.io/#/file/f1/view',
            needsAccessKey: true),
        QrKeyNote.needsAccessKey,
      );
      // A key in the link is the stronger fact.
      expect(
        qrKeyNoteFor('https://app.ardrive.io/#/file/f1/view?k=AbC',
            needsAccessKey: true),
        QrKeyNote.keyInLink,
      );
      expect(
        qrKeyNoteFor('https://ardrive.net/abc',
            needsAccessKey: true, needsPassword: true),
        QrKeyNote.needsPassword,
      );
    });

    test('a password wins, with a key in the link or without', () {
      expect(
        qrKeyNoteFor('https://ardrive.net/abc/', needsPassword: true),
        QrKeyNote.needsPassword,
      );
      expect(
        qrKeyNoteFor('https://app.ardrive.io/#/x?k=AbC', needsPassword: true),
        QrKeyNote.needsPassword,
      );
    });
  });

  group('qrFileName', () {
    test('drops a file\'s own extension, when it is a file\'s name', () {
      String file(String name) => qrFileName(name, stripsExtension: true);
      expect(file('bosh.png'), 'bosh-qr.png');
      expect(file('A Short Story of Madness.docx'),
          'A Short Story of Madness-qr.png');
      expect(file('archive.tar.gz'), 'archive.tar-qr.png');
      // A number is not an extension; a bare dot-name keeps its name.
      expect(file('v1.2'), 'v1.2-qr.png');
      expect(file('.env'), 'env-qr.png');
      expect(file('no extension'), 'no extension-qr.png');
    });

    test('keeps the dots of any other title', () {
      // An ArNS name, a version, a drive: none has an extension.
      expect(qrFileName('name.ar.io'), 'name.ar.io-qr.png');
      expect(qrFileName('Plan.v2'), 'Plan.v2-qr.png');
      expect(qrFileName('archive.tar.gz'), 'archive.tar.gz-qr.png');
    });

    test('a file link\'s code has its own suffix', () {
      expect(
        qrFileName('notes.txt', stripsExtension: true, suffix: 'file-link-qr'),
        'notes-file-link-qr.png',
      );
    });

    test('is the name and -qr.png', () {
      expect(qrFileName('Family photos'), 'Family photos-qr.png');
    });

    test('replaces what a file name cannot hold', () {
      expect(qrFileName('a/b\\c:d*e?f"g<h>i|j'), 'a-b-c-d-e-f-g-h-i-j-qr.png');
    });

    test('drops control characters and collapses runs', () {
      expect(qrFileName('a\u0000b\n\tc   d'), 'a-b-c d-qr.png');
      expect(qrFileName('a///b'), 'a-b-qr.png');
    });

    test('has no leading dot or trailing dot', () {
      expect(qrFileName('..hidden.'), 'hidden-qr.png');
    });

    test('drops direction marks too', () {
      expect(qrFileName('a\u200eb\u200fc\u061cd'), 'a-b-c-d-qr.png');
    });

    test('drops bidi controls that can disguise an extension', () {
      expect(qrFileName('report\u202Egnp.exe'), 'report-gnp.exe-qr.png');
      expect(qrFileName('a\u2066b\u2069c'), 'a-b-c-qr.png');
    });

    test('falls back when nothing is left', () {
      expect(qrFileName(''), 'qr-code-qr.png');
      expect(qrFileName('///'), 'qr-code-qr.png');
      expect(qrFileName('...'), 'qr-code-qr.png');
    });

    test('is cut to a length a file system takes', () {
      final name = qrFileName('x' * 300);
      expect(name.length, 80 + '-qr.png'.length);
    });

    test('is not cut inside an emoji', () {
      final name = qrFileName('${'x' * 79}\u{1F600}tail');
      expect(name, '${'x' * 79}\u{1F600}-qr.png');
    });

    test('keeps other scripts and emoji', () {
      expect(qrFileName('サイト 2024'), 'サイト 2024-qr.png');
    });
  });

  group('qrLayout', () {
    test('is at least 240 wide, in whole pixels per module', () {
      for (final modules in [21, 25, 41, 57, 77, 101]) {
        final layout = qrLayout(modules)!;
        final total = modules + 2 * qrQuietZoneModules;
        expect(layout.size, greaterThanOrEqualTo(240), reason: '$modules');
        expect(layout.size, layout.modulePixels * total);
        expect(layout.modulePixels, greaterThanOrEqualTo(2));
      }
    });

    test('a narrow place shrinks it, never under 2 px a module', () {
      final fits = qrLayout(57, maxSize: 300);
      expect(fits!.size, lessThanOrEqualTo(300));
      final floor = qrLayout(57, maxSize: 130);
      expect(floor!.modulePixels, 2);
    });

    test('no layout when even 2 px a module is too wide', () {
      // 169 modules and the quiet zone is 177 across, 354 at 2 px.
      expect(qrLayout(169, maxSize: 312), isNull);
      expect(qrLayout(169)!.modulePixels, 2);
    });
  });
}
