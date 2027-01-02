import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart' show GZipEncoder;
import 'package:ardrive/core/crypto/stored_encoding.dart';
import 'package:ardrive/pages/drive_detail/components/drive_explorer_item_tile.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:flutter_test/flutter_test.dart';

FileDataTableItem _note({String? encoding, required int size}) =>
    FileDataTableItem(
      driveId: 'd',
      lastUpdated: DateTime(2024),
      name: 'note.md',
      size: size,
      dateCreated: DateTime(2024),
      contentType: 'text/markdown',
      index: 0,
      isOwner: true,
      fileId: 'f',
      parentFolderId: 'p',
      dataTxId: 'tx',
      lastModifiedDate: DateTime(2024),
      metadataTx: null,
      dataTx: null,
      pinnedDataOwnerAddress: null,
      dataContentEncoding: encoding,
    );

/// The note editor opens on what a decrypted note says, and a note stored
/// gzipped is not what its bytes say until it is decoded. When it cannot be,
/// the editor does not open: the reader gets the same "could not open the
/// note" as for any other note that will not open, never the stored bytes.
void main() {
  final text = 'a note ' * 20;
  final stored = Uint8List.fromList(
    GZipEncoder().encode(utf8.encode(text))!,
  );

  test('a gzipped note opens as its text', () {
    final bytes = decodeNoteBytes(
      stored,
      _note(encoding: 'gzip', size: utf8.encode(text).length),
    );

    expect(utf8.decode(bytes), text);
  });

  test('a note that is not marked is left as it is', () {
    expect(decodeNoteBytes(stored, _note(size: 1)), stored);
  });

  test('a note marked gzip that is not, or is the wrong size, is refused', () {
    expect(
      () => decodeNoteBytes(
        Uint8List.fromList(utf8.encode(text)),
        _note(encoding: 'gzip', size: text.length),
      ),
      throwsA(isA<StoredEncodingException>()),
    );
    expect(
      () => decodeNoteBytes(stored, _note(encoding: 'gzip', size: 3)),
      throwsA(isA<StoredEncodingException>()),
    );
  });
}
