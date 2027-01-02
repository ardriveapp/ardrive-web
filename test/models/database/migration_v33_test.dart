import 'dart:io';

import 'package:ardrive/models/models.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Schema 33 adds drive key versions: the `drive_keys` and
/// `drives_with_key_versions` tables, and which key each drive, folder and
/// file was encrypted with. Everything a version 32 database holds reads as
/// "the drive's original key", which is what it was.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('migration_v33'));
  tearDown(() => dir.deleteSync(recursive: true));

  const added = {
    'drives': ['currentKeyId'],
    'drive_revisions': ['driveKeyId'],
    'folder_entries': ['driveKeyId'],
    'folder_revisions': ['driveKeyId'],
    'file_entries': ['driveKeyId', 'dataDriveKeyId'],
    'file_revisions': ['driveKeyId', 'dataDriveKeyId'],
  };

  /// [halfUpgraded]: what a cut partway through would have left had the
  /// upgrade not been one transaction.
  Future<File> version32({bool halfUpgraded = false}) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final file = File('${dir.path}/db.sqlite');
    final created = Database(NativeDatabase(file));
    await created.customStatement('DROP TABLE drives_with_key_versions');
    if (!halfUpgraded) await created.customStatement('DROP TABLE drive_keys');
    for (final entry in added.entries) {
      for (final column in entry.value) {
        if (halfUpgraded && entry.key == 'drives') continue;
        await created
            .customStatement('ALTER TABLE ${entry.key} DROP COLUMN $column');
      }
    }
    await created.customStatement('''
      INSERT INTO drives (id, rootFolderId, ownerAddress, name, privacy,
        encryptedKey, keyEncryptionIv, lastBlockHeight) VALUES
        ('drive', 'root', 'owner', 'Private', 'private', x'0102', x'03', 77)''');
    await created.customStatement('''
      INSERT INTO folder_entries (id, driveId, name, path) VALUES
        ('root', 'drive', 'Private', '')''');
    await created.customStatement('''
      INSERT INTO file_entries (id, driveId, parentFolderId, name, path, size,
        lastModifiedDate, dataTxId) VALUES
        ('file', 'drive', 'root', 'a.txt', '/a.txt', 3, 0, 'tx')''');
    await created.customStatement('PRAGMA user_version = 32');
    await created.close();
    return file;
  }

  Future<void> check(Database upgraded) async {
    final drive = await upgraded.select(upgraded.drives).getSingle();
    expect(drive.id, 'drive');
    expect(drive.encryptedKey, [1, 2]);
    expect(drive.keyEncryptionIv, [3]);
    expect(drive.lastBlockHeight, 77);
    expect(drive.currentKeyId, isNull);

    final folder = await upgraded.select(upgraded.folderEntries).getSingle();
    expect(folder.driveKeyId, isNull);
    final file = await upgraded.select(upgraded.fileEntries).getSingle();
    expect(file.name, 'a.txt');
    expect(file.driveKeyId, isNull);
    expect(file.dataDriveKeyId, isNull);

    expect(await upgraded.select(upgraded.driveKeys).get(), isEmpty);
    expect(await upgraded.driveDao.hasKeyVersions('drive'), isFalse);
    expect(
      (await upgraded.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .single,
      upgraded.schemaVersion,
    );
  }

  test('a version 32 database keeps its drives, keys and files', () async {
    final upgraded = Database(NativeDatabase(await version32()));
    addTearDown(upgraded.close);
    await check(upgraded);
  });

  test('an upgrade cut short and run again finishes', () async {
    final upgraded =
        Database(NativeDatabase(await version32(halfUpgraded: true)));
    addTearDown(upgraded.close);
    await check(upgraded);
  });

  test('a new database has the same columns as an upgraded one', () async {
    final upgraded = Database(NativeDatabase(await version32()));
    addTearDown(upgraded.close);
    final fresh = Database(NativeDatabase.memory());
    addTearDown(fresh.close);

    Future<Set<String>> columns(Database db, String table) async =>
        (await db.customSelect('PRAGMA table_info("$table")').get())
            .map((c) => '${c.read<String>('name')} ${c.read<String>('type')}')
            .toSet();

    for (final table in [
      ...added.keys,
      'drive_keys',
      'drives_with_key_versions',
    ]) {
      expect(await columns(upgraded, table), await columns(fresh, table),
          reason: table);
    }
  });
}
