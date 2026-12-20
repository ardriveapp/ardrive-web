import 'dart:convert';
import 'dart:typed_data';

/// One item listed in an ANS-104 bundle's header: its ID and its size in
/// bytes, header and data together.
class BundleHeaderEntry {
  const BundleHeaderEntry(this.id, this.size);

  final String id;
  final int size;
}

/// A bundle's header, read: where each item starts in the bundle's data.
class BundleHeader {
  BundleHeader._(this.entries, this.offsets);

  /// Every item, in the order the bundle holds them.
  final List<BundleHeaderEntry> entries;

  /// Where each of [entries] starts, in bytes from the start of the bundle's
  /// data. The first item starts right after the header.
  final List<int> offsets;

  /// How many bytes from the start a bundle's header takes, given the item
  /// count in its first 32 bytes.
  static int lengthFor(int count) => 32 + 64 * count;

  /// The item count in a bundle's first 32 bytes, or null when [bytes] is
  /// shorter than that or the count is out of range.
  static int? countOf(Uint8List bytes) {
    if (bytes.length < 32) return null;
    return _littleEndian(bytes, 0);
  }

  /// Reads the header at the start of [bytes], or returns null when [bytes]
  /// doesn't hold all of it or a size is out of range.
  static BundleHeader? parse(Uint8List bytes) {
    final count = countOf(bytes);
    if (count == null || bytes.length < lengthFor(count)) return null;
    final entries = <BundleHeaderEntry>[];
    final offsets = <int>[];
    var next = lengthFor(count);
    for (var i = 0; i < count; i++) {
      final at = 32 + 64 * i;
      final size = _littleEndian(bytes, at);
      if (size == null || size <= 0) return null;
      final id = base64Url
          .encode(Uint8List.sublistView(bytes, at + 32, at + 64))
          .replaceAll('=', '');
      entries.add(BundleHeaderEntry(id, size));
      offsets.add(next);
      next += size;
    }
    return BundleHeader._(entries, offsets);
  }

  /// A 32-byte little-endian number at [at], or null above 2^53, where a
  /// Dart int on the web stops being exact. No real size or count gets near.
  static int? _littleEndian(Uint8List bytes, int at) {
    var value = BigInt.zero;
    for (var i = 31; i >= 0; i--) {
      value = (value << 8) | BigInt.from(bytes[at + i]);
    }
    if (value > _maxExact) return null;
    return value.toInt();
  }

  static final _maxExact = BigInt.two.pow(53);
}
