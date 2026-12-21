import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state_sqlite/artifact_sink.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart' as utils;

/// The drive export file: docs/drive-state/ITEM_LOCATIONS.md section 6.
///
/// Always a SQLite file. A public drive's is the artifact itself,
/// uncompressed, so any SQLite viewer opens it. A private drive's is a
/// wrapper holding the sealed body with what opening it needs: the owner
/// and the tags (the cipher's IV and the key version among them).
Future<Uint8List> driveExportFile({
  required Database db,
  required PreparedDriveStateArtifact artifact,
  required String ownerAddress,
}) async {
  final body = artifact.entity.data!;
  if (!artifact.isEncrypted) {
    return Uint8List.fromList(GZipDecoder().decodeBytes(body));
  }
  return sealedExportFile(
    db: db,
    ownerAddress: ownerAddress,
    tags: artifactTags(artifact),
    body: body,
  );
}

/// The tags the artifact would be uploaded with, decoded.
Map<String, String> artifactTags(PreparedDriveStateArtifact artifact) {
  final item = DataItem.withBlobData(data: Uint8List(0));
  artifact.entity.addEntityTagsToTransaction(item);
  return {
    for (final tag in item.tags)
      utils.decodeBase64ToString(tag.name):
          utils.decodeBase64ToString(tag.value),
  };
}

/// The private drive wrapper: one table, one row.
Future<Uint8List> sealedExportFile({
  required Database db,
  required String ownerAddress,
  required Map<String, String> tags,
  required Uint8List body,
}) async {
  final sink = await createArtifactSink('export-${tags['Drive-Id']}');
  try {
    await db.customStatement('ATTACH DATABASE ? AS export', [sink.path]);
    try {
      await db.customStatement('CREATE TABLE export.sealed '
          '(owner TEXT NOT NULL, tags TEXT NOT NULL, body BLOB NOT NULL)');
      await db.customStatement(
        'INSERT INTO export.sealed (owner, tags, body) VALUES (?, ?, ?)',
        [ownerAddress, jsonEncode(tags), body],
      );
    } finally {
      await db.customStatement('DETACH DATABASE export');
    }
    return await sink.read();
  } finally {
    await sink.dispose();
  }
}
