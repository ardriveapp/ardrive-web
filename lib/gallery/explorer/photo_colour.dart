import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:ardrive/utils/key_value_store.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:flutter/painting.dart';

/// The average colour of [image], from a grid of at most [grid] x [grid]
/// pixels: cheap, and enough for a skeleton's tint. Null when the pixels
/// cannot be read.
Future<Color?> averageColourOf(ui.Image image, {int grid = 8}) async {
  if (image.width <= 0 || image.height <= 0) return null;
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (data == null) return null;
  var r = 0, g = 0, b = 0, n = 0;
  for (var gy = 0; gy < grid; gy++) {
    final y = math.min(image.height - 1, ((gy + 0.5) * image.height) ~/ grid);
    for (var gx = 0; gx < grid; gx++) {
      final x = math.min(image.width - 1, ((gx + 0.5) * image.width) ~/ grid);
      final i = (y * image.width + x) * 4;
      final a = data.getUint8(i + 3);
      if (a == 0) continue;
      r += data.getUint8(i);
      g += data.getUint8(i + 1);
      b += data.getUint8(i + 2);
      n++;
    }
  }
  if (n == 0) return null;
  return Color.fromARGB(255, r ~/ n, g ~/ n, b ~/ n);
}

/// The colour [provider] shows, once it has loaded; null if it never does.
/// It reads the image the tile already has, so it costs no request.
Future<Color?> dominantColourOfProvider(ImageProvider provider) {
  final done = Completer<Color?>();
  final stream = provider.resolve(ImageConfiguration.empty);
  late final ImageStreamListener listener;
  listener = ImageStreamListener((info, _) {
    stream.removeListener(listener);
    // The listener is handed its own copy of the image, and owes its
    // disposal, however the reading ends.
    averageColourOf(info.image)
        .then<void>(done.complete, onError: (_) => done.complete(null))
        .whenComplete(info.dispose);
  }, onError: (_, __) {
    stream.removeListener(listener);
    done.complete(null);
  });
  stream.addListener(listener);
  return done.future;
}

/// How far a photo's colour pulls its skeleton, and how far its brightness
/// may differ from the plain skeleton's, so a bright photo never flashes in
/// either theme.
const double photoTintStrength = 0.35;
const double photoTintMaxLuminanceStep = 0.06;

/// [skeleton] pulled toward [photo]: subtle in light and dark alike.
Color tintedSkeleton(Color skeleton, Color photo) {
  final base = skeleton.computeLuminance();
  // However bright or dark the photo, the skeleton stays within a hair of
  // the plain one's brightness: only its hue is borrowed. Brightness is not
  // linear in the blend, so the pull is eased until it is within bounds.
  var strength = photoTintStrength;
  var tinted = Color.lerp(skeleton, photo, strength)!;
  for (var i = 0;
      i < 16 &&
          (tinted.computeLuminance() - base).abs() > photoTintMaxLuminanceStep;
      i++) {
    strength *= 0.8;
    tinted = Color.lerp(skeleton, photo, strength)!;
  }
  return tinted;
}

/// A small, bounded memory of each public photo's colour, kept on this
/// device, so the next visit's skeletons are tinted before anything loads.
///
/// Public photos only: the colour of a private photo is a trace of what its
/// owner decrypted, and does not outlive the session, so it is never kept.
///
/// Read synchronously, so a tile's first frame has its tint. [store] is set
/// once at startup; without it (tests, or before startup) nothing is kept.
class GalleryPhotoColours {
  GalleryPhotoColours._();

  static KeyValueStore? store;

  static const key = 'gallery_photo_colours';

  /// The most photos remembered; the oldest go first.
  static const maxEntries = 1500;

  static final LinkedHashMap<String, int> _colours = LinkedHashMap();
  static bool _loaded = false;
  static Timer? _saveTimer;

  /// How long after a change the memory is written, so a screenful of new
  /// colours is one write.
  static const saveDelay = Duration(seconds: 2);

  static void _load() {
    if (_loaded) return;
    final s = store;
    if (s == null) return;
    _loaded = true;
    try {
      final stored = s.getString(key);
      if (stored is! String) return;
      final decoded = jsonDecode(stored);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (entry.key is String && value is int) {
          _colours[entry.key as String] = value;
        }
      }
    } catch (_) {
      _colours.clear();
    }
  }

  /// The remembered colour of [fileId], or null.
  static Color? read(String fileId) {
    _load();
    final value = _colours[fileId];
    return value == null ? null : Color(value);
  }

  /// Remembers [colour] for [fileId].
  static void write(String fileId, Color colour) {
    _load();
    _colours.remove(fileId);
    _colours[fileId] = colour.value;
    while (_colours.length > maxEntries) {
      _colours.remove(_colours.keys.first);
    }
    _scheduleSave();
  }

  static int get length {
    _load();
    return _colours.length;
  }

  /// However long colours keep arriving, the memory is written at least this
  /// often.
  static const maxSaveWait = Duration(seconds: 10);

  static DateTime? _pendingSince;
  static bool _observing = false;
  static final _flusher = _LifecycleFlusher();

  static void _scheduleSave() {
    if (store == null) return;
    _observe();
    final now = clock.now();
    final since = _pendingSince ??= now;
    final left = maxSaveWait - now.difference(since);
    final wait = left < saveDelay ? left : saveDelay;
    _saveTimer?.cancel();
    _saveTimer = Timer(wait.isNegative ? Duration.zero : wait, flush);
  }

  /// Writes the memory when the app is hidden or paused, so what a scroll
  /// learned is not lost with the tab.
  static void _observe() {
    if (_observing) return;
    try {
      WidgetsBinding.instance.addObserver(_flusher);
      _observing = true;
    } catch (_) {
      // No binding (a plain unit test): the timer alone saves.
    }
  }

  /// Writes the memory now.
  static void flush() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _pendingSince = null;
    final s = store;
    if (s == null) return;
    unawaited(() async {
      try {
        await s.putString(key, jsonEncode(_colours));
      } catch (_) {
        // Remembered for this session all the same.
      }
    }());
  }

  /// Forgets what is held in memory only, so the next read is from the
  /// device, as after a restart. For tests.
  @visibleForTesting
  static void forgetMemory() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _pendingSince = null;
    _colours.clear();
    _loaded = false;
  }

  /// Forgets everything, in memory and on the device. For tests, and for
  /// when the reader clears their data.
  static void reset() {
    _saveTimer?.cancel();
    _saveTimer = null;
    _pendingSince = null;
    _colours.clear();
    _loaded = false;
    final s = store;
    if (s != null) unawaited(s.remove(key));
  }
}

class _LifecycleFlusher with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if ((state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) &&
        GalleryPhotoColours._pendingSince != null) {
      GalleryPhotoColours.flush();
    }
  }
}
