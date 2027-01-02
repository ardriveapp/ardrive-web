import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart' show CompressionPolicy;

/// The only value of a file's `dataContentEncoding` that is defined.
const storedEncodingGzip = 'gzip';

/// The largest file stored gzipped: the writer's cap
/// ([CompressionPolicy.maxCompressibleBytes], 8 MiB) and, as a reader's
/// limit, the largest `size` it will inflate to. `size` comes from metadata
/// the writer chose, so without this a file recording 4 GiB would be inflated
/// until the tab ran out of memory. The same number is `MAX_STORED_GZIP_BYTES`
/// in `tool/publication/seal.mjs`.
const maxStoredGzipBytes = CompressionPolicy.maxCompressibleBytes;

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
/// - [declared] is `gzip` and the magic is missing, [size] is over
///   [maxStoredGzipBytes], the stream does not decode, it is not exactly one
///   gzip member (nothing after it, no second member), its header CRC (when
///   the FHCRC flag is set), CRC32 or ISIZE trailer does not match, or the decoded length is not [size]:
///   throws [StoredEncodingException]. The stored bytes are never returned as
///   the file.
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
  if (size > maxStoredGzipBytes) {
    throw StoredEncodingException(
      'a file stored gzipped is at most $maxStoredGzipBytes bytes, '
      'not the recorded $size',
    );
  }

  // `archive`'s GZipDecoder.decodeStream skips the CRC32 and ISIZE trailer and
  // ignores whatever follows the first member, so the framing is done here.
  final input = InputStream(decrypted);
  final output = _BoundedOutputStream(size + 1);
  List<int> bytes;
  try {
    _readGzipHeader(input, decrypted);
    Inflate.stream(input, output);
    bytes = output.getBytes();
    final crc = input.readUint32();
    final isize = input.readUint32();
    if (!input.isEOS) {
      throw const StoredEncodingException(
        'the gzip stream has bytes after its first member',
      );
    }
    if (crc != getCrc32(bytes)) {
      throw const StoredEncodingException('the gzip CRC32 does not match');
    }
    if (isize != (bytes.length & 0xffffffff)) {
      throw const StoredEncodingException('the gzip ISIZE does not match');
    }
  } on StoredEncodingException {
    rethrow;
  } on _LimitExceeded {
    throw StoredEncodingException(
      'the data expands past its recorded size of $size bytes',
    );
  } catch (e) {
    throw StoredEncodingException('the data is not a valid gzip stream: $e');
  }

  if (bytes.length != size) {
    throw StoredEncodingException(
      'the data decodes to ${bytes.length} bytes, not the recorded $size',
    );
  }
  return bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
}

/// RFC 1952 header: deflate only, no reserved flag bits. Optional fields are
/// skipped, and the header CRC is verified when FHCRC is set: the low 16 bits
/// of the CRC32 of every header byte before it ([data] is the whole stream).
void _readGzipHeader(InputStream input, Uint8List data) {
  input.readUint16(); // the magic, already checked
  if (input.readByte() != 8) throw const FormatException('not deflate');
  final flags = input.readByte();
  if (flags & 0xe0 != 0) throw const FormatException('reserved flag bits');
  input.readUint32(); // modification time
  input.readByte(); // extra flags
  input.readByte(); // OS
  if (flags & 0x04 != 0) input.readBytes(input.readUint16());
  // FNAME and FCOMMENT are Latin-1 (RFC 1952), not UTF-8: skip the bytes.
  if (flags & 0x08 != 0) _skipZeroTerminated(input);
  if (flags & 0x10 != 0) _skipZeroTerminated(input);
  if (flags & 0x02 != 0) {
    final end = input.position;
    final crc16 = input.readUint16();
    if (crc16 != (getCrc32(Uint8List.sublistView(data, 0, end)) & 0xffff)) {
      throw const StoredEncodingException('the gzip header CRC does not match');
    }
  }
}

void _skipZeroTerminated(InputStream input) {
  while (true) {
    if (input.isEOS) throw const FormatException('unterminated header field');
    if (input.readByte() == 0) return;
  }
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
