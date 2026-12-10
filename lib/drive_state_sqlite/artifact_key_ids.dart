/// Which of a drive's keys each artifact row was written with
/// (docs/ArweaveFS.md, "Drive key versions"; docs/DRIVE_STATE_ARTIFACT.md,
/// "Drive key versions").
///
/// The artifact schema is frozen, so a row's key id travels where the chain
/// carries it: `Drive-Key-Id` in `customGQLTags`, and the contents' file key
/// as `dataKey` in `customJsonMetadata`. The local tables keep both in their
/// own columns (`driveKeyId`, `dataDriveKeyId`), so the export writes them
/// into the custom fields and the import takes them back out.
///
/// The artifact says no more than the chain does: `dataKey` is written only
/// for a row whose own metadata carried one.
library;

import 'dart:convert';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show EntityTag;
import 'package:drift/drift.dart';

/// The keys an export's rows may name, and the file keys `dataKey` carries.
abstract interface class ArtifactRowKeys {
  /// Whether the drive's ring holds the key [keyId] (`original` included).
  bool holds(String keyId);

  /// [fileId]'s file key under the drive key [keyId], base64url, or null
  /// when the ring doesn't hold that key.
  Future<String?> dataKey(String fileId, String keyId);
}

/// A row names a key the reader or the producer doesn't hold, or contents
/// under a key nobody could match: publishing or importing it would open the
/// row with the wrong key.
class ArtifactKeysUnavailable implements Exception {
  ArtifactKeysUnavailable(this.detail);
  final String detail;
  @override
  String toString() => 'ArtifactKeysUnavailable: $detail';
}

/// `dataDriveKeyId` for contents whose `dataKey` no ring key makes
/// (`FileEntity.dataKeyUnmatched`).
const _unmatched = 'unmatched';

const _dataKeyField = 'dataKey';

/// The tables whose rows carry a key id, the column naming each row's
/// entity, and the columns that identify a row.
const _keyedTables = <({
  String table,
  String entityId,
  List<String> rowKey,
  bool hasData,
})>[
  (
    table: 'folder_entries',
    entityId: 'id',
    rowKey: ['id', 'driveId'],
    hasData: false,
  ),
  (
    table: 'file_entries',
    entityId: 'id',
    rowKey: ['id', 'driveId'],
    hasData: true,
  ),
  (
    table: 'drive_revisions',
    entityId: 'driveId',
    rowKey: ['driveId', 'dateCreated'],
    hasData: false,
  ),
  (
    table: 'folder_revisions',
    entityId: 'folderId',
    rowKey: ['folderId', 'driveId', 'dateCreated'],
    hasData: false,
  ),
  (
    table: 'file_revisions',
    entityId: 'fileId',
    rowKey: ['fileId', 'driveId', 'dateCreated'],
    hasData: true,
  ),
];

/// The tables an import adds `driveKeyId` (and `dataDriveKeyId`) to, for
/// the copy statements to read.
Map<String, bool> get artifactKeyedTables =>
    {for (final t in _keyedTables) t.table: t.hasData};

/// [tagsJson] without any `Drive-Key-Id` tag, and the value of the last one.
///
/// Throws [FormatException] for anything but a JSON list of
/// `{name, value}` objects.
({List<Object?>? tags, String? keyId}) _takeKeyTag(String? tagsJson) {
  if (tagsJson == null) return (tags: null, keyId: null);
  final decoded = jsonDecode(tagsJson);
  if (decoded is! List) throw const FormatException('tags are not a list');
  String? keyId;
  final kept = <Object?>[];
  for (final tag in decoded) {
    if (tag is! Map) throw const FormatException('a tag is not an object');
    if (tag['name'] == EntityTag.driveKeyId) {
      final value = tag['value'];
      if (value is! String) {
        throw const FormatException('a Drive-Key-Id tag is not text');
      }
      keyId = value;
    } else {
      kept.add(tag);
    }
  }
  return (tags: kept, keyId: keyId);
}

/// [metadataJson] without `dataKey`, and its value.
({Map<String, Object?>? metadata, String? dataKey}) _takeDataKey(
  String? metadataJson,
) {
  if (metadataJson == null) return (metadata: null, dataKey: null);
  final decoded = jsonDecode(metadataJson);
  if (decoded is! Map) {
    throw const FormatException('custom metadata is not an object');
  }
  final metadata = Map<String, Object?>.from(decoded);
  final dataKey = metadata.remove(_dataKeyField);
  if (dataKey != null && dataKey is! String) {
    throw const FormatException('a dataKey is not text');
  }
  return (metadata: metadata, dataKey: dataKey as String?);
}

/// The SQL that picks the rows worth reading: those that carry either field
/// already. `dataKey` is a file's field only: a folder's or a drive's custom
/// metadata may hold one of its own, and keeps it, as sync keeps it.
///
/// A JSON string may spell a name with `\u` escapes, which the text
/// match misses, so a field with any escape is read too and decoded, which
/// is the only reading that counts.
String _mentionsKeys(String prefix, {required bool hasData}) {
  String mentions(String column, String name) =>
      "instr(coalesce($prefix$column, ''), '$name') > 0 "
      "OR instr(coalesce($prefix$column, ''), '\\u') > 0";
  return '(${mentions('customGQLTags', EntityTag.driveKeyId)}'
      '${hasData ? ' OR ${mentions('customJsonMetadata', _dataKeyField)}' : ''})';
}

/// Drops any `Drive-Key-Id` tag from the drive row of the artifact attached
/// as [alias]. The drive's own key ids are on its revisions; a tag on the
/// row is a stale copy an older build stored. Its custom metadata, `dataKey`
/// included, is the drive's own and stays.
Future<void> _stripDriveRowKeyTag(GeneratedDatabase db, String alias) async {
  final rows = await db
      .customSelect(
        'SELECT rowid AS rid, customGQLTags AS tags FROM $alias.drives '
        'WHERE ${_mentionsKeys('', hasData: false)}',
      )
      .get();
  for (final row in rows) {
    final stored = row.readNullable<String>('tags');
    final tags = _takeKeyTag(stored).tags;
    await db.customStatement(
      'UPDATE $alias.drives SET customGQLTags = ? WHERE rowid = ?',
      [
        tags == null || tags.isEmpty ? null : jsonEncode(tags),
        row.read<int>('rid'),
      ],
    );
  }
}

/// Writes each artifact row's key ids into its custom fields, while the
/// artifact is attached as `artifact` and the export's transaction is open.
///
/// Any `Drive-Key-Id` tag or `dataKey` a row already carried (stored by an
/// older build, before either was reserved) is dropped first: the row's
/// columns are the only source.
///
/// Throws [ArtifactKeysUnavailable] when a row names a key [keys] doesn't
/// hold, when a row's contents are under a key that couldn't be matched, and
/// when a row has a key id and [keys] is null.
///
/// With [stripOnly] (a private page's catalog) the fields are only dropped:
/// a page's readers take each file's key from the page's own list, and no
/// `dataKey` enters a catalog.
///
/// [stopIfCancelled] is called between rows and throws to stop the export.
Future<void> writeArtifactKeyIds(
  GeneratedDatabase db, {
  required ArtifactRowKeys? keys,
  bool stripOnly = false,
  void Function()? stopIfCancelled,
}) async {
  try {
    await _stripDriveRowKeyTag(db, 'artifact');
  } on FormatException catch (e) {
    throw ArtifactKeysUnavailable(
      'the drive row has custom tags this device cannot read: $e',
    );
  }
  for (final t in _keyedTables) {
    stopIfCancelled?.call();
    final join = t.rowKey.map((c) => 'm.$c = a.$c').join(' AND ');
    final dataColumn = t.hasData ? 'm.dataDriveKeyId' : 'NULL';
    final rows = await db
        .customSelect(
          'SELECT a.rowid AS rid, a.${t.entityId} AS entityId, '
          'a.customGQLTags AS tags, a.customJsonMetadata AS metadata, '
          'm.driveKeyId AS keyId, $dataColumn AS dataKeyId '
          'FROM artifact.${t.table} a JOIN main.${t.table} m ON $join '
          'WHERE m.driveKeyId IS NOT NULL OR $dataColumn IS NOT NULL '
          'OR ${_mentionsKeys('a.', hasData: t.hasData)}',
        )
        .get();

    for (final row in rows) {
      stopIfCancelled?.call();
      final stored = stripOnly ? null : row.readNullable<String>('keyId');
      // The original key is named by no tag.
      final keyId = stored == originalDriveKeyId ? null : stored;
      final dataKeyId =
          stripOnly ? null : row.readNullable<String>('dataKeyId');
      final storedTags = row.readNullable<String>('tags');
      final storedMetadata = row.readNullable<String>('metadata');

      if ((keyId != null || dataKeyId != null) && keys == null) {
        throw ArtifactKeysUnavailable(
          '${t.table} names a drive key, and no keys were given',
        );
      }
      if (keyId != null && !keys!.holds(keyId)) {
        throw ArtifactKeysUnavailable(
          '${t.table} names a drive key this device does not hold',
        );
      }

      final List<Object?>? tags;
      final Map<String, Object?>? metadata;
      try {
        tags = _takeKeyTag(storedTags).tags;
        // A folder's or drive's metadata is left as it is.
        metadata = t.hasData ? _takeDataKey(storedMetadata).metadata : null;
      } on FormatException catch (e) {
        throw ArtifactKeysUnavailable(
          '${t.table} has custom fields this device cannot read: $e',
        );
      }
      final newTags = [
        ...?tags,
        if (keyId != null) {'name': EntityTag.driveKeyId, 'value': keyId},
      ];
      final newMetadata = <String, Object?>{...?metadata};
      if (dataKeyId != null) {
        final dataKey = dataKeyId == _unmatched
            ? null
            : await keys!.dataKey(row.read<String>('entityId'), dataKeyId);
        if (dataKey == null) {
          throw ArtifactKeysUnavailable(
            "a file's contents are under a drive key this device does not "
            'hold',
          );
        }
        newMetadata[_dataKeyField] = dataKey;
      }

      final String? metadataOut;
      if (!t.hasData) {
        metadataOut = storedMetadata;
      } else if (newMetadata.isEmpty && storedMetadata == null) {
        metadataOut = null;
      } else {
        metadataOut = jsonEncode(newMetadata);
      }

      await db.customStatement(
        'UPDATE artifact.${t.table} '
        'SET customGQLTags = ?, customJsonMetadata = ? WHERE rowid = ?',
        [
          newTags.isEmpty && storedTags == null ? null : jsonEncode(newTags),
          metadataOut,
          row.read<int>('rid'),
        ],
      );
    }
  }
  // A cancel that came during the last row's await.
  stopIfCancelled?.call();
}

/// Takes each row's key ids back out of the artifact attached as [alias] into
/// `driveKeyId` and `dataDriveKeyId` columns this adds to its key-bearing
/// tables, after the artifact has passed the schema gate and before anything
/// is copied. The artifact is a throwaway copy; the columns exist only for
/// the copy statements to read.
///
/// A file's `dataKey` is matched against [ring]'s keys, as sync matches one;
/// no match records `unmatched`. Throws [ArtifactKeysUnavailable] when a row
/// names a key [ring] doesn't hold, so the drive syncs from its transactions
/// instead, which hold what this device can't open. With no [ring] (a public
/// drive) both names are dropped and record nothing, as sync drops them; a
/// tag naming the original key records none either. A tag on the drive row
/// is dropped too. Throws [FormatException] for custom fields that aren't
/// what the format says.
Future<void> readArtifactKeyIds(
  GeneratedDatabase db, {
  required String alias,
  required DriveKeyRing? ring,
  ArDriveCrypto? crypto,
}) async {
  crypto ??= ArDriveCrypto();
  await _stripDriveRowKeyTag(db, alias);
  for (final t in _keyedTables) {
    await db.customStatement(
      'ALTER TABLE $alias.${t.table} ADD COLUMN driveKeyId TEXT',
    );
    if (t.hasData) {
      await db.customStatement(
        'ALTER TABLE $alias.${t.table} ADD COLUMN dataDriveKeyId TEXT',
      );
    }

    final rows = await db
        .customSelect(
          'SELECT rowid AS rid, ${t.entityId} AS entityId, '
          'customGQLTags AS tags, customJsonMetadata AS metadata '
          'FROM $alias.${t.table} '
          'WHERE ${_mentionsKeys('', hasData: t.hasData)}',
        )
        .get();

    for (final row in rows) {
      final storedTags = row.readNullable<String>('tags');
      final storedMetadata = row.readNullable<String>('metadata');
      final tagged = _takeKeyTag(storedTags);
      // A public drive has no keys: the reserved names are dropped, as sync
      // drops them, and name nothing.
      // Key ids are lowercase; readers lowercase what they read
      // (docs/ArweaveFS.md, "Drive key versions").
      final named = ring == null ? null : tagged.keyId?.toLowerCase();
      final keyId = named == originalDriveKeyId ? null : named;
      if (keyId != null && ring!.byId(keyId) == null) {
        throw ArtifactKeysUnavailable(
          '${t.table} names a drive key this device does not hold',
        );
      }

      final taken = t.hasData
          ? _takeDataKey(storedMetadata)
          : (metadata: null, dataKey: null);
      String? dataKeyId;
      if (ring != null && taken.dataKey != null) {
        dataKeyId = await ringKeyIdOfDataKey(
              taken.dataKey!,
              fileId: row.read<String>('entityId'),
              ring: ring,
              crypto: crypto,
            ) ??
            _unmatched;
      }

      final tags = tagged.tags;
      final metadata = taken.metadata;
      await db.customStatement(
        'UPDATE $alias.${t.table} SET customGQLTags = ?, '
        'customJsonMetadata = ?, driveKeyId = ?'
        '${t.hasData ? ', dataDriveKeyId = ?' : ''} WHERE rowid = ?',
        [
          tags == null || tags.isEmpty ? null : jsonEncode(tags),
          if (!t.hasData)
            storedMetadata
          else if (metadata == null || metadata.isEmpty)
            null
          else
            jsonEncode(metadata),
          keyId,
          if (t.hasData) dataKeyId,
          row.read<int>('rid'),
        ],
      );
    }
  }
}
