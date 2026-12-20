@TestOn('vm')
library;

import 'dart:io';

import 'package:ardrive/drive_state/data/drive_state_export.dart'
    show DriveStateFormatException;
import 'package:ardrive/drive_state_sqlite/artifact_for_merge.dart';
import 'package:ardrive/drive_state_sqlite/drive_state_artifact_export.dart';
import 'package:ardrive/drive_state_sqlite/drive_state_artifact_schema.dart';
import 'package:ardrive/models/models.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' as raw;
import 'package:test/test.dart';

import 'artifact_fixture.dart';

/// Format 0.3: `item_locations`, and `bundledIn` on the folder tables
/// (docs/drive-state/ITEM_LOCATIONS.md section 4).
void main() {
  late Directory dir;
  late Database producer;
  late Database consumer;

  String p(String name) => '${dir.path}/$name';

  setUp(() {
    dir = Directory.systemTemp.createTempSync('artifact-locations');
    producer = Database(NativeDatabase.memory());
    consumer = Database(NativeDatabase.memory());
  });

  tearDown(() async {
    await producer.close();
    await consumer.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<DriveStateArtifact> export() => exportDriveState(
        producer,
        driveId: testDriveId,
        producer: 'ArDrive-App/test',
        sink: FileArtifactSink(p('artifact.db')),
        blockEnd: 1814228,
      );

  Future<void> locate(
    Database db,
    String id, {
    String? bundledIn,
    String root = 'root-tx',
    int rootOffset = 160,
    int size = 700,
    int? weaveOffset,
    int verified = 1,
  }) =>
      db.customStatement(
        'INSERT OR REPLACE INTO item_locations (id, bundledIn, rootTxId, '
        'rootOffset, size, weaveOffset, verified) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [id, bundledIn, root, rootOffset, size, weaveOffset, verified],
      );

  Future<String> one(Database db, String sql) async =>
      (await db.customSelect(sql).getSingle()).data.values.first as String;

  /// The artifact's own rows, read the way a second client would.
  List<Map<String, Object?>> rowsOf(DriveStateArtifact artifact, String sql) {
    final path = p('read.db');
    File(path).writeAsBytesSync(artifact.bytes);
    final db = raw.sqlite3.open(path);
    try {
      return [
        for (final row in db.select(sql)) Map<String, Object?>.from(row),
      ];
    } finally {
      db.dispose();
    }
  }

  /// A producer holding a drive, its items' records, and everything the
  /// export must leave out.
  late String metadataTx;
  late String dataTx;
  late String folderTx;
  late String thumbnailTx;
  late String unlocatedTx;
  late String licenceTx;

  Future<void> seedLocations() async {
    await seedDrive(producer, files: 4, folders: 2);
    await seedDrive(producer, files: 3, folders: 1, driveId: 'other-drive-id');

    metadataTx = await one(producer,
        "SELECT metadataTxId FROM file_revisions WHERE fileId = 'file-0' AND driveId = '$testDriveId'");
    dataTx = await one(producer,
        "SELECT dataTxId FROM file_revisions WHERE fileId = 'file-0' AND driveId = '$testDriveId'");
    folderTx = await one(producer,
        "SELECT metadataTxId FROM folder_revisions WHERE folderId = 'folder-0' AND driveId = '$testDriveId'");
    unlocatedTx = await one(producer,
        "SELECT metadataTxId FROM file_revisions WHERE fileId = 'file-1' AND driveId = '$testDriveId'");
    thumbnailTx = txId();
    licenceTx = txId();
    await producer.customStatement(
      'UPDATE file_revisions SET licenseTxId = ? WHERE fileId = ? '
      'AND driveId = ?',
      [licenceTx, 'file-2', testDriveId],
    );
    await locate(producer, licenceTx);
    await producer.customStatement(
      'UPDATE file_revisions SET thumbnail = ? WHERE fileId = ? '
      'AND driveId = ?',
      [
        '{"variants":[{"name":"t","txId":"$thumbnailTx"}]}',
        'file-0',
        testDriveId
      ],
    );

    await locate(producer, metadataTx, bundledIn: 'bundle-a', weaveOffset: 99);
    await locate(producer, dataTx, bundledIn: 'bundle-a', rootOffset: 860);
    await locate(producer, folderTx, bundledIn: 'bundle-b', verified: 0);
    await locate(producer, thumbnailTx, rootOffset: 0, size: 2300);
    // Another drive's item, and an ID no drive references.
    await locate(
      producer,
      await one(
          producer,
          "SELECT dataTxId FROM file_revisions WHERE fileId = 'file-0' "
          "AND driveId = 'other-drive-id'"),
    );
    await locate(producer, 'an-id-no-row-references');
  }

  group('export', () {
    test('writes the drive items that have a record, and only those', () async {
      await seedLocations();

      final artifact = await export();
      final ids = {
        for (final row in rowsOf(artifact, 'SELECT id FROM item_locations'))
          row['id'],
      };

      expect(ids, {metadataTx, dataTx, folderTx, thumbnailTx, licenceTx});
      expect(ids, isNot(contains(unlocatedTx)),
          reason: 'an item with no record is simply absent');
      expect(ids, isNot(contains('an-id-no-row-references')));
    });

    test('carries the record whole, with verified as 0 or 1', () async {
      await seedLocations();

      final row = rowsOf(
        await export(),
        "SELECT * FROM item_locations WHERE id = '$metadataTx'",
      ).single;

      expect(row, {
        'id': metadataTx,
        'bundledIn': 'bundle-a',
        'rootTxId': 'root-tx',
        'rootOffset': 160,
        'size': 700,
        'weaveOffset': 99,
        'verified': 1,
      });
    });

    test('is empty, not missing, when nothing is located yet', () async {
      await seedDrive(producer, files: 2, folders: 1);

      final artifact = await export();

      expect(rowsOf(artifact, 'SELECT * FROM item_locations'), isEmpty);
    });

    test('writes the folders\' bundledIn', () async {
      await seedDrive(producer, files: 2, folders: 2);
      await producer.customStatement(
          "UPDATE folder_entries SET bundledIn = 'folder-bundle' "
          "WHERE id = 'folder-0'");
      await producer.customStatement(
          "UPDATE folder_revisions SET bundledIn = 'folder-bundle' "
          "WHERE folderId = 'folder-0' AND driveId = '$testDriveId'");

      final artifact = await export();

      expect(
        rowsOf(
            artifact, 'SELECT id, bundledIn FROM folder_entries ORDER BY id'),
        [
          {'id': 'folder-0', 'bundledIn': 'folder-bundle'},
          {'id': 'folder-1', 'bundledIn': null},
        ],
      );
      expect(
        rowsOf(artifact,
            'SELECT folderId, bundledIn FROM folder_revisions ORDER BY 1'),
        [
          {'folderId': 'folder-0', 'bundledIn': 'folder-bundle'},
          {'folderId': 'folder-1', 'bundledIn': null},
        ],
      );
    });

    test('has the frozen DDL, with bundledIn last on the folder tables',
        () async {
      await seedDrive(producer, files: 1, folders: 1);
      final artifact = await export();

      final ddl = {
        for (final row in rowsOf(artifact,
            "SELECT name, sql FROM sqlite_master WHERE type = 'table'"))
          row['name']: row['sql'],
      };

      expect(
        ddl['item_locations'],
        'CREATE TABLE item_locations (id TEXT NOT NULL PRIMARY KEY, '
        'bundledIn TEXT, '
        'rootTxId TEXT NOT NULL, rootOffset INTEGER NOT NULL, '
        'size INTEGER NOT NULL, weaveOffset INTEGER, '
        'verified INTEGER NOT NULL)',
      );
      for (final table in ['folder_entries', 'folder_revisions']) {
        expect(ddl[table], endsWith('bundledIn TEXT)'), reason: table);
      }
      expect(ddl, hasLength(10));
    });
  });

  group('the reader', () {
    late DriveStateArtifact good;

    setUp(() async {
      await seedLocations();
      good = await export();
    });

    /// Attaches [good] with [sql] applied, as the importer does, and reads it
    /// for the merge.
    Future<ArtifactForMerge> read([String? sql]) async {
      final path = p('received.db');
      File(path).writeAsBytesSync(good.bytes);
      if (sql != null) {
        final db = raw.sqlite3.open(path);
        db.execute(sql);
        db.dispose();
      }
      await consumer.customStatement('ATTACH DATABASE ? AS received', [path]);
      try {
        return await readArtifactForMerge(consumer, alias: 'received');
      } finally {
        await consumer.customStatement('DETACH DATABASE received');
      }
    }

    test('accepts the artifact as exported', () async {
      expect((await read()).fileCount, 4);
    });

    Future<void> refuses(String sql, Pattern why) => expectLater(
          read(sql),
          throwsA(isA<DriveStateFormatException>()
              .having((e) => e.toString(), 'message', contains(why))),
        );

    test('refuses a record for an item no row references', () {
      return refuses(
        "INSERT INTO item_locations VALUES ('unlisted', NULL, 'r', 0, 5, NULL, 1)",
        'no row of the artifact references',
      );
    });

    test('accepts a record for a thumbnail, which has no row of its own',
        () async {
      expect(
        rowsOf(good, "SELECT id FROM item_locations WHERE id = '$thumbnailTx'"),
        hasLength(1),
      );
      await read();
    });

    test('refuses a size of 0', () {
      return refuses('UPDATE item_locations SET size = 0', 'outside');
    });

    test('refuses a negative rootOffset', () {
      return refuses('UPDATE item_locations SET rootOffset = -1', 'outside');
    });

    test('refuses a negative weaveOffset, and accepts a null one', () async {
      await refuses(
        'UPDATE item_locations SET weaveOffset = -1 WHERE weaveOffset IS NOT NULL',
        'outside',
      );
      // The good artifact has both.
      expect(
        rowsOf(good,
                'SELECT count(*) AS c FROM item_locations WHERE weaveOffset IS NULL')
            .single['c'],
        greaterThan(0),
      );
      await read();
    });

    test('refuses a verified of 2', () {
      return refuses('UPDATE item_locations SET verified = 2', 'outside');
    });

    test('refuses a text offset', () {
      return refuses(
        "UPDATE item_locations SET rootOffset = 'zero'",
        'item_locations.rootOffset',
      );
    });

    test('refuses a weaveOffset that is text', () {
      return refuses(
        "UPDATE item_locations SET weaveOffset = 'x' WHERE weaveOffset IS NOT NULL",
        'item_locations.weaveOffset',
      );
    });

    test('refuses an integer above 2^53 - 1', () async {
      for (final column in ['rootOffset', 'size', 'weaveOffset']) {
        await refuses(
          'UPDATE item_locations SET $column = 9007199254740992 '
              'WHERE weaveOffset IS NOT NULL',
          'outside',
        );
      }
      await read('UPDATE item_locations SET size = 9007199254740991');
    });

    test('accepts a record for a licence named only by its file revision',
        () async {
      expect(
        rowsOf(good, "SELECT id FROM item_locations WHERE id = '$licenceTx'"),
        hasLength(1),
      );
      await read();
    });

    test('refuses a folder bundledIn that is not text', () async {
      await refuses(
        "UPDATE folder_entries SET bundledIn = X'00'",
        'folder_entries.bundledIn',
      );
      await refuses(
        "UPDATE folder_revisions SET bundledIn = X'00'",
        'folder_revisions.bundledIn',
      );
    });

    test('reads the folders\' bundledIn into the folder rows', () async {
      final artifact = await read(
          "UPDATE folder_entries SET bundledIn = 'b' WHERE id = 'folder-0'");

      expect(
        {for (final f in artifact.folders) f.id: f.bundledIn},
        {'folder-0': 'b', 'folder-1': null},
      );
    });
  });

  group('the merge SQL', () {
    Future<void> merge(DriveStateArtifact artifact) async {
      final path = p('received.db');
      File(path).writeAsBytesSync(artifact.bytes);
      await consumer.customStatement('ATTACH DATABASE ? AS received', [path]);
      try {
        await consumer.customStatement(importItemLocationsSql('received'));
      } finally {
        await consumer.customStatement('DETACH DATABASE received');
      }
    }

    Future<Map<String, Object?>> held(String id) async => (await consumer
            .customSelect('SELECT * FROM item_locations WHERE id = ?',
                variables: [Variable<String>(id)]).getSingle())
        .data;

    test('lands every record', () async {
      await seedLocations();
      await merge(await export());

      expect(
        (await consumer.customSelect('SELECT id FROM item_locations').get())
            .map((r) => r.read<String>('id'))
            .toSet(),
        {metadataTx, dataTx, folderTx, thumbnailTx, licenceTx},
      );
      expect((await held(metadataTx))['weaveOffset'], 99);
    });

    test('fills what the reader did not know, such as a weaveOffset', () async {
      await seedLocations();
      await locate(consumer, metadataTx,
          bundledIn: 'bundle-a', weaveOffset: null);

      await merge(await export());

      expect((await held(metadataTx))['weaveOffset'], 99);
    });

    test('never replaces a verified record with an unverified one', () async {
      await seedLocations();
      await locate(consumer, folderTx,
          bundledIn: 'bundle-b', root: 'kept-root', verified: 1);

      // The producer holds this one unverified.
      await merge(await export());

      expect((await held(folderTx))['rootTxId'], 'kept-root');
    });
  });
}
