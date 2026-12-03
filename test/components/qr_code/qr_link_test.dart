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

  group('qrDisplayLink', () {
    test('a short link is shown whole', () {
      expect(qrDisplayLink('https://ardrive.net/abc'), 'ardrive.net/abc');
    });

    test('a long link is shortened in the middle', () {
      final link = 'https://ardrive.net/${'a' * 20}${'b' * 40}XYZ';
      final shown = qrDisplayLink(link);
      expect(shown.length, 30);
      expect(shown, contains('...'));
      expect(shown, startsWith('ardrive.net/'));
      expect(shown, endsWith('XYZ'));
    });

    test('a key never shows, not even its ends', () {
      const key = 'SECRETKEYVALUE0123456789abcdefghijklmnop';
      for (final param in ['k', 'fileKey', 'driveKey']) {
        const link = 'https://app.ardrive.io/#/file/f1';
        // Whole and shortened: the key shows in neither.
        for (final shown in [
          qrDisplayLink('$link?$param=$key', maxLength: 80),
          qrDisplayLink('$link?$param=$key'),
        ]) {
          expect(shown, isNot(contains('SECRET')), reason: param);
          expect(shown, isNot(contains('mnop')), reason: param);
        }
        expect(
          qrDisplayLink('$link?$param=$key', maxLength: 80),
          contains('$param=[key]'),
          reason: param,
        );
      }
    });

    test('a key in a #k= fragment is hidden too', () {
      final shown = qrDisplayLink('https://app.ardrive.io/#k=SECRETKEY&d=1');
      expect(shown, isNot(contains('SECRET')));
    });
  });

  group('qrFileName', () {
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
