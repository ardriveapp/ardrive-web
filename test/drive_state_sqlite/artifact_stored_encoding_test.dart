@TestOn('vm')
library;

import 'dart:io';

import 'package:ardrive/drive_state_sqlite/drive_state_artifact_export.dart';
import 'package:ardrive/drive_state_sqlite/drive_state_artifact_import.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/custom_metadata.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'artifact_fixture.dart';

/// A private file stored gzipped says so in `dataContentEncoding`, in the
/// custom JSON metadata it keeps with the file. A visitor who opens a
/// published catalog gets its rows through this import, and the field is the
/// only thing that tells a reader to decode what it decrypts. A column the
/// import dropped would hand them gzip bytes as the file.
void main() {
  const gzipped = '{"dataContentEncoding":"gzip"}';

  late Directory dir;
  late Database producer;
  late Database consumer;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('stored-encoding');
    producer = Database(NativeDatabase.memory());
    consumer = Database(NativeDatabase.memory());
  });

  tearDown(() async {
    await producer.close();
    await consumer.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> roundTrip() async {
    final artifact = await exportDriveState(
      producer,
      driveId: testDriveId,
      producer: 'ArDrive-App/test',
      sink: FileArtifactSink('${dir.path}/a.db'),
      blockEnd: 1814228,
    );
    await importDriveState(
      consumer,
      driveId: testDriveId,
      source: await FileArtifactSource.of('${dir.path}/r.db', artifact.bytes),
      knownOwner: testOwner,
      knownPrivacy: 'private',
      syncedToBlock: 0,
    );
  }

  Future<String?> custom(Database db, String table, String idColumn) async {
    final row = await db
        .customSelect(
          'SELECT customJsonMetadata AS c FROM $table '
          "WHERE $idColumn = 'file-1'",
        )
        .getSingle();
    return row.read<String?>('c');
  }

  test('the file row and its revision arrive with the field', () async {
    await seedDrive(producer, files: 3, folders: 1);
    for (final table in ['file_entries', 'file_revisions']) {
      await producer.customStatement(
        'UPDATE $table SET customJsonMetadata = ? '
        "WHERE ${table == 'file_entries' ? 'id' : 'fileId'} = 'file-1'",
        [gzipped],
      );
    }

    await roundTrip();

    expect(await custom(consumer, 'file_entries', 'id'), gzipped);
    expect(await custom(consumer, 'file_revisions', 'fileId'), gzipped);
    // And a file that has none arrives with none.
    final other = await consumer
        .customSelect(
          'SELECT customJsonMetadata AS c FROM file_entries '
          "WHERE id = 'file-2'",
        )
        .getSingle();
    expect(other.read<String?>('c'), isNull);
  });

  test('the row an explorer item is made from gives the field back', () async {
    await seedDrive(producer, files: 3, folders: 1);
    await producer.customStatement(
      'UPDATE file_entries SET customJsonMetadata = ? '
      "WHERE id = 'file-1'",
      [gzipped],
    );
    await roundTrip();

    final entry = await (consumer.select(consumer.fileEntries)
          ..where((f) => f.id.equals('file-1')))
        .getSingle();
    final item = DriveDataTableItemMapper.fromFileEntryForSearchModal(entry);

    expect(item.dataContentEncoding, 'gzip');
  });

  group('dataContentEncodingOf', () {
    test('reads a string value', () {
      expect(dataContentEncodingOf(gzipped), 'gzip');
    });

    test('is null for everything else', () {
      expect(dataContentEncodingOf(null), isNull);
      expect(dataContentEncodingOf(''), isNull);
      expect(dataContentEncodingOf('{}'), isNull);
      expect(dataContentEncodingOf('not json'), isNull);
      expect(dataContentEncodingOf('[1]'), isNull);
      expect(dataContentEncodingOf('{"dataContentEncoding":5}'), isNull);
      expect(dataContentEncodingOf('{"dataContentEncoding":""}'), isNull);
    });

    test('hands an unknown value on, for the reader to ignore', () {
      expect(dataContentEncodingOf('{"dataContentEncoding":"br"}'), 'br');
    });
  });
}
