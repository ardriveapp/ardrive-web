import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ardrive/components/qr_code/qr_code_view.dart';
import 'package:flutter_test/flutter_test.dart';

/// The image Download saves: 1024 px, the code centred on white in whole-pixel
/// modules, with its four-module quiet zone.
void main() {
  for (final link in [
    'https://ardrive.net/3c5Ahsp2VQR0aoXgXCVB8iEp2yI6hz1qS3B2uAbFXkA',
    'https://ardrive.net/${'a' * 300}',
  ]) {
    testWidgets(
        'the saved image is sharp and has its quiet zone '
        '(${link.length} chars)', (tester) async {
      final image = qrImageFor(link);
      final total = image.moduleCount + 2 * qrQuietZoneModules;
      final pixels = qrDownloadSize ~/ total;
      final origin = (qrDownloadSize - pixels * total) ~/ 2;
      final codeStart = origin + qrQuietZoneModules * pixels;

      late Uint8List rgba;
      await tester.runAsync(() async {
        final png = await qrPng(image);
        final codec = await ui.instantiateImageCodec(png);
        final frame = await codec.getNextFrame();
        expect(frame.image.width, qrDownloadSize);
        expect(frame.image.height, qrDownloadSize);
        rgba = (await frame.image.toByteData())!.buffer.asUint8List();
      });

      int at(int x, int y) {
        final i = (y * qrDownloadSize + x) * 4;
        return (rgba[i] << 16) | (rgba[i + 1] << 8) | rgba[i + 2];
      }

      // Only black and white: no pixel is a blend, so every module edge falls
      // on a whole pixel.
      final blended = [
        for (var i = 0; i < rgba.length; i += 4)
          if (!((rgba[i] == 0 && rgba[i + 1] == 0 && rgba[i + 2] == 0) ||
              (rgba[i] == 255 && rgba[i + 1] == 255 && rgba[i + 2] == 255)))
            i,
      ];
      expect(blended, isEmpty);

      // Everything outside the code, the quiet zone and the centring, is white,
      // and the code starts exactly four modules in: the finder's corner.
      for (var y = 0; y < codeStart; y++) {
        for (var x = 0; x < qrDownloadSize; x += 7) {
          expect(at(x, y), 0xFFFFFF, reason: 'row $y above the code');
        }
      }
      for (var x = 0; x < codeStart; x++) {
        for (var y = 0; y < qrDownloadSize; y += 7) {
          expect(at(x, y), 0xFFFFFF, reason: 'column $x left of the code');
        }
      }
      expect(at(codeStart, codeStart), 0x000000, reason: 'finder corner');
      expect(at(codeStart - 1, codeStart), 0xFFFFFF);
      expect(at(codeStart, codeStart - 1), 0xFFFFFF);
      // A module's edge: the first finder is seven modules across.
      expect(at(codeStart + 7 * pixels - 1, codeStart), 0x000000);
      expect(at(codeStart + 7 * pixels, codeStart), 0xFFFFFF);
    });
  }
}
