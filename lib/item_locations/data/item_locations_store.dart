import 'dart:convert';

import 'package:ardrive/models/database/database.dart';
import 'package:drift/drift.dart';

/// The `item_locations` table, and which items a drive is made of.
///
/// docs/drive-state/ITEM_LOCATIONS.md, sections 2 and 6.
class ItemLocationsStore {
  ItemLocationsStore(this._db);

  final Database _db;

  /// Records [locations], replacing any earlier record of the same item.
  Future<void> save(Iterable<ItemLocation> locations) async {
    final rows = locations.toList();
    if (rows.isEmpty) return;
    await _db.batch((batch) {
      batch.insertAllOnConflictUpdate(_db.itemLocations, rows);
    });
  }

  /// The records held for [ids], by ID.
  Future<Map<String, ItemLocation>> recordsFor(Set<String> ids) async {
    final result = <String, ItemLocation>{};
    final list = ids.toList();
    for (var i = 0; i < list.length; i += 500) {
      final page =
          list.sublist(i, i + 500 > list.length ? list.length : i + 500);
      final rows = await (_db.select(_db.itemLocations)
            ..where((t) => t.id.isIn(page)))
          .get();
      for (final row in rows) {
        result[row.id] = row;
      }
    }
    return result;
  }

  /// Every item [driveId] is made of, with the bundle sync stored for it,
  /// or null where it stored none.
  ///
  /// The metadata of every drive, folder and file revision, every file
  /// revision's data, every thumbnail variant and every licence: what
  /// spec section 2 lists. A pin is a file row, so its data is in here too.
  Future<Map<String, String?>> itemsOf(String driveId) async {
    final items = <String, String?>{};
    void add(String? id, String? bundledIn) {
      if (id == null || id.isEmpty) return;
      // A bundle found for an item wins over none.
      items[id] = items[id] ?? bundledIn;
    }

    final rows = await _db.customSelect(
      'SELECT metadataTxId AS id, bundledIn FROM drive_revisions '
      'WHERE driveId = ?1 '
      'UNION ALL SELECT metadataTxId, bundledIn FROM folder_revisions '
      'WHERE driveId = ?1 '
      'UNION ALL SELECT metadataTxId, bundledIn FROM file_revisions '
      'WHERE driveId = ?1 '
      'UNION ALL SELECT dataTxId, NULL FROM file_revisions WHERE driveId = ?1 '
      // A licence ID travels on the revision too (core-js writes no
      // licenses rows).
      'UNION ALL SELECT licenseTxId, NULL FROM file_revisions '
      'WHERE driveId = ?1 '
      'UNION ALL SELECT licenseTxId, bundledIn FROM licenses '
      'WHERE driveId = ?1',
      variables: [Variable.withString(driveId)],
      readsFrom: {
        _db.driveRevisions,
        _db.folderRevisions,
        _db.fileRevisions,
        _db.licenses,
      },
    ).get();
    for (final row in rows) {
      add(row.readNullable<String>('id'),
          row.readNullable<String>('bundledIn'));
    }

    // Thumbnails are JSON on the revision: read in Dart rather than with
    // SQLite's JSON functions, which not every build carries.
    final thumbnails = await _db.customSelect(
      'SELECT DISTINCT thumbnail FROM file_revisions '
      'WHERE driveId = ?1 AND thumbnail IS NOT NULL',
      variables: [Variable.withString(driveId)],
      readsFrom: {_db.fileRevisions},
    ).get();
    for (final row in thumbnails) {
      for (final id in thumbnailIds(row.read<String>('thumbnail'))) {
        add(id, null);
      }
    }
    return items;
  }

  /// The IDs of [driveId]'s items from revisions made at or after [since]:
  /// the same items [itemsOf] lists, kept to the new ones. An item missing a
  /// location that is in here is most likely only waiting to be indexed.
  Future<Set<String>> itemsAddedSince(String driveId, DateTime since) async {
    final ids = <String>{};
    final rows = await _db.customSelect(
      'SELECT metadataTxId AS id, NULL AS thumbnail FROM drive_revisions '
      'WHERE driveId = ?1 AND dateCreated >= ?2 '
      'UNION ALL SELECT metadataTxId, NULL FROM folder_revisions '
      'WHERE driveId = ?1 AND dateCreated >= ?2 '
      'UNION ALL SELECT metadataTxId, thumbnail FROM file_revisions '
      'WHERE driveId = ?1 AND dateCreated >= ?2 '
      'UNION ALL SELECT dataTxId, NULL FROM file_revisions '
      'WHERE driveId = ?1 AND dateCreated >= ?2 '
      'UNION ALL SELECT licenseTxId, NULL FROM file_revisions '
      'WHERE driveId = ?1 AND dateCreated >= ?2 '
      'UNION ALL SELECT licenseTxId, NULL FROM licenses '
      'WHERE driveId = ?1 AND dateCreated >= ?2',
      variables: [Variable.withString(driveId), Variable<DateTime>(since)],
      readsFrom: {
        _db.driveRevisions,
        _db.folderRevisions,
        _db.fileRevisions,
        _db.licenses,
      },
    ).get();
    for (final row in rows) {
      final id = row.readNullable<String>('id');
      if (id != null && id.isNotEmpty) ids.add(id);
      ids.addAll(thumbnailIds(row.readNullable<String>('thumbnail')));
    }
    return ids;
  }

  /// The IDs of [driveId]'s items that have no record yet.
  Future<Map<String, String?>> unlocatedItemsOf(String driveId) async {
    final items = await itemsOf(driveId);
    final held = await recordsFor(items.keys.toSet());
    items.removeWhere((id, _) => held.containsKey(id));
    return items;
  }
}

/// The `txId` of every variant in a file's `thumbnail` JSON. Anything that
/// doesn't parse gives none.
List<String> thumbnailIds(String? json) {
  if (json == null || json.isEmpty) return const [];
  try {
    final decoded = jsonDecode(json);
    final variants = decoded is Map ? decoded['variants'] : null;
    if (variants is! List) return const [];
    return [
      for (final v in variants)
        if (v is Map && v['txId'] is String && (v['txId'] as String).isNotEmpty)
          v['txId'] as String,
    ];
  } on FormatException {
    return const [];
  }
}
