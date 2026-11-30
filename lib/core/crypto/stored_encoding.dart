import 'dart:typed_data';

import 'package:archive/archive.dart';

/// The only value of a file's `dataContentEncoding` that is defined.
const storedEncodingGzip = 'gzip';

/// The first two bytes of every gzip stream (RFC 1952).
const _gzipMagic = [0x1f, 0x8b];

/// A file whose metadata says its data was stored gzipped, but whose bytes
/// do not decode to the file the metadata describes.
///
/// A reader that catches this must not fall back to the stored bytes: they
/// are not the file. Show "can't open this file" instead.
class StoredEncodingException implements Exception {
  const StoredEncodingException(this.message);

  final String message;

  @override
  String toString() => 'StoredEncodingException: $message';
}

/// Whether [head] (the first bytes of decrypted data) is a gzip stream that
/// the file's metadata says to decode: [declared] is `gzip` **and** the data
/// starts with the gzip magic. Both signals are needed. The magic alone is
/// not enough, since an ordinary `.gz` file is gzip and must stay one.
bool isStoredGzip(String? declared, Uint8List head) =>
    declared == storedEncodingGzip &&
    head.length >= _gzipMagic.length &&
    head[0] == _gzipMagic[0] &&
    head[1] == _gzipMagic[1];

/// What a reader makes of a private file's [decrypted] bytes
/// (docs/ArweaveFS.md, "File": a private file MAY be stored gzipped).
///
/// - [declared] is null, or a value this reader does not know: [decrypted] is
///   returned as it is. The magic is never looked at, so a `.gz` file the user
///   uploaded stays a `.gz` file.
/// - [declared] is `gzip` and the data starts with `1f 8b`: the data is
///   gunzipped. The result must be exactly [size] bytes, the decoded length
///   the metadata records.
/// - [declared] is `gzip` and the magic is missing, the stream does not
///   decode, or the decoded length is not [size]: throws
///   [StoredEncodingException]. The stored bytes are never returned as the
///   file.
///
/// [size] is also the bound on a decompression bomb: inflation stops at
/// `size + 1` bytes, because the length a gzip trailer claims is chosen by
/// whoever wrote the stream. Call this after the data is authenticated and
/// decrypted, never before. Files stored this way are at most 8 MiB, so
/// buffering the whole result is fine.
Uint8List decodeStoredData(
  Uint8List decrypted, {
  required String? declared,
  required int size,
}) {
  if (declared != storedEncodingGzip) return decrypted;

  if (!isStoredGzip(declared, decrypted)) {
    throw const StoredEncodingException(
      'the file is marked gzip but its data is not a gzip stream',
    );
  }
  if (size < 0) {
    throw const StoredEncodingException('the file has no valid size');
  }

  final output = _BoundedOutputStream(size + 1);
  try {
    GZipDecoder().decodeStream(InputStream(decrypted), output);
  } on _LimitExceeded {
    throw StoredEncodingException(
      'the data expands past its recorded size of $size bytes',
    );
  } catch (e) {
    throw StoredEncodingException('the data is not a valid gzip stream: $e');
  }

  final bytes = output.getBytes();
  if (bytes.length != size) {
    throw StoredEncodingException(
      'the data decodes to ${bytes.length} bytes, not the recorded $size',
    );
  }
  return bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
}

class _LimitExceeded implements Exception {
  const _LimitExceeded();
}

/// An `archive` output stream that refuses to grow past [limit] bytes,
/// during inflation and not after it. Same idea as the one in
/// `lib/drive_state/domain/drive_state_envelope.dart`, whose comment explains
/// the two gates: the write methods refuse before the buffer grows, and
/// [length], which every write path must move, catches a method the first
/// gate has not heard of.
class _BoundedOutputStream extends OutputStream {
  _BoundedOutputStream(this.limit);

  final int limit;

  int _length = 0;

  @override
  int get length => _length;

  @override
  set length(int value) {
    if (value > limit) throw const _LimitExceeded();
    _length = value;
  }

  void _admit(int adding) {
    if (_length + adding > limit) throw const _LimitExceeded();
  }

  @override
  void writeByte(int value) {
    _admit(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, [int? len]) {
    _admit(len ?? bytes.length);
    super.writeBytes(bytes, len);
  }

  @override
  void writeInputStream(InputStreamBase stream) {
    _admit(stream.length);
    super.writeInputStream(stream);
  }
}
