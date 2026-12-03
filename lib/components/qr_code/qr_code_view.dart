import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:qr/qr.dart';

/// The least a code is drawn at on screen, in logical pixels.
const double qrMinSize = 240;

/// The least a module is drawn at: under it a phone's camera cannot tell
/// one from the next.
const int qrMinModulePixels = 2;

/// The quiet zone around a code, in modules, as the QR standard asks.
const int qrQuietZoneModules = 4;

/// The side of the saved image, in pixels.
const int qrDownloadSize = 1024;

/// [link] as a QR code: error correction M, the smallest version that holds it.
///
/// Made on the device. The link goes nowhere.
QrImage qrImageFor(String link) => QrImage(
      QrCode.fromData(data: link, errorCorrectLevel: QrErrorCorrectLevel.M),
    );

/// How wide a code of [modules] modules, quiet zone included, is drawn, and
/// the pixels each module takes: whole pixels, so every edge is sharp.
///
/// At least [qrMinSize] wide, and never under [qrMinModulePixels] a module;
/// [maxSize] holds it in a narrow place, shrinking it down to the module
/// floor. Null when even that is wider than [maxSize]: no code of this many
/// modules fits there, and a clipped code is not a code.
({int modulePixels, double size})? qrLayout(int modules, {double? maxSize}) {
  final total = modules + 2 * qrQuietZoneModules;
  var pixels = (qrMinSize / total).ceil();
  if (maxSize != null && pixels * total > maxSize) {
    pixels = (maxSize / total).floor();
  }
  if (pixels < qrMinModulePixels) pixels = qrMinModulePixels;
  if (maxSize != null && pixels * total > maxSize) return null;
  return (modulePixels: pixels, size: (pixels * total).toDouble());
}

/// Draws [image] black on white, quiet zone included, in whole pixels.
///
/// Always black on white, in both themes: a phone's camera reads dark on
/// light, and some readers fail on the reverse.
class QrPainter extends CustomPainter {
  const QrPainter(this.image, {required this.modulePixels});

  final QrImage image;
  final double modulePixels;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..color = const Color(0xFFFFFFFF)
        ..isAntiAlias = false,
    );
    final path = Path();
    final origin = qrQuietZoneModules * modulePixels +
        // A canvas bigger than its modules (the saved image) centres them, on
        // a whole pixel: half of one would blur every edge.
        ((size.width -
                    (image.moduleCount + 2 * qrQuietZoneModules) *
                        modulePixels) /
                2)
            .floorToDouble();
    for (var row = 0; row < image.moduleCount; row++) {
      for (var col = 0; col < image.moduleCount; col++) {
        if (!image.isDark(row, col)) continue;
        path.addRect(Rect.fromLTWH(
          origin + col * modulePixels,
          origin + row * modulePixels,
          modulePixels,
          modulePixels,
        ));
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFF000000)
        ..isAntiAlias = false,
    );
  }

  @override
  bool shouldRepaint(QrPainter oldDelegate) =>
      oldDelegate.image != image || oldDelegate.modulePixels != modulePixels;
}

/// A code on screen: [QrPainter] at [qrLayout]'s size, announced as one image
/// named [semanticLabel].
class QrCodeView extends StatelessWidget {
  const QrCodeView({
    super.key,
    required this.image,
    required this.semanticLabel,
    required this.modulePixels,
  });

  final QrImage image;
  final String semanticLabel;
  final int modulePixels;

  @override
  Widget build(BuildContext context) {
    final side = (image.moduleCount + 2 * qrQuietZoneModules) * modulePixels;
    return Semantics(
      image: true,
      label: semanticLabel,
      excludeSemantics: true,
      child: CustomPaint(
        size: Size.square(side.toDouble()),
        painter: QrPainter(image, modulePixels: modulePixels.toDouble()),
      ),
    );
  }
}

/// The PNG to save: [qrDownloadSize] pixels square, the code in whole-pixel
/// modules centred on white.
Future<Uint8List> qrPng(QrImage image) async {
  final total = image.moduleCount + 2 * qrQuietZoneModules;
  final pixels = qrDownloadSize ~/ total;
  final recorder = ui.PictureRecorder();
  QrPainter(image, modulePixels: pixels.toDouble()).paint(
    Canvas(recorder),
    Size.square(qrDownloadSize.toDouble()),
  );
  final picture = recorder.endRecording();
  final raster = await picture.toImage(qrDownloadSize, qrDownloadSize);
  try {
    final data = await raster.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    raster.dispose();
    picture.dispose();
  }
}
