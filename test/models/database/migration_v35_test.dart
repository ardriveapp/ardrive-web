import 'dart:io';

import 'package:ardrive/models/models.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Schema 35 gives each held transaction the key ID it waits for, and adds
/// `drive_key_records_unopened` and `drive_key_ids_ignored`. Held rows from
/// 34 (dev and staging only) are kept with no key ID yet, so no artifact or
/// snapshot is taken past them before a walk reads them again.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('migration_v35'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<File> version34() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final file = File('${dir.path}/db.sqlite');
    final created = Database(NativeDatabase(file));
    await created.customStatement('DROP TABLE drives_held_for_keys');
    await created.customStatement('DROP TABLE drive_key_records_unopened');
    await created.customStatement('DROP TABLE drive_key_ids_ignored');
    await created.customStatement('CREATE TABLE drives_held_for_keys '
        '(driveId TEXT NOT NULL, txId TEXT NOT NULL, '
        'PRIMARY KEY (driveId, txId))');
    await created.customStatement('''
      INSERT INTO drives (id, rootFolderId, ownerAddress, name, privacy,
        lastBlockHeight) VALUES
        ('drive', 'root', 'owner', 'Private', 'private', 77)''');
    await created.customStatement(
        "INSERT INTO drives_held_for_keys VALUES ('drive', 'tx-held')");
    await created.customStatement('PRAGMA user_version = 34');
    await created.close();
    return file;
  }

  test(
      'a version 34 database keeps its drive, its position and its held '
      'rows, which wait for a key ID', () async {
    final upgraded = Database(NativeDatabase(await version34()));
    addTearDown(upgraded.close);

    final drive = await upgraded.select(upgraded.drives).getSingle();
    expect(drive.lastBlockHeight, 77);
    expect(await upgraded.driveDao.heldTxs('drive'), {'tx-held': ''});

    await upgraded.driveDao.setHeldTxs('drive', {'a': 'key-1'});
    expect(await upgraded.driveDao.heldTxs('drive'), {'a': 'key-1'});
    await upgraded.driveDao.setUnopenedKeyRecords('drive', {'r': 'key-2'});
    expect(await upgraded.driveDao.unopenedKeyRecords('drive'), {'r': 'key-2'});
    await upgraded.driveDao.ignoreUnreadKeys('drive');
    expect(await upgraded.driveDao.ignoredKeyIds('drive'), {'key-1', 'key-2'});

    expect(
      (await upgraded.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .single,
      upgraded.schemaVersion,
    );
  });

  test('a new database has the same tables as an upgraded one', () async {
    final upgraded = Database(NativeDatabase(await version34()));
    addTearDown(upgraded.close);
    final fresh = Database(NativeDatabase.memory());
    addTearDown(fresh.close);

    Future<Set<String>> columns(Database db, String table) async =>
        (await db.customSelect('PRAGMA table_info("$table")').get())
            .map((c) => '${c.read<String>('name')} ${c.read<String>('type')} '
                '${c.read<int>('notnull')} ${c.read<int>('pk')}')
            .toSet();

    for (final table in [
      'drives_held_for_keys',
      'drive_key_records_unopened',
      'drive_key_ids_ignored',
    ]) {
      expect(await columns(upgraded, table), await columns(fresh, table),
          reason: table);
    }
  });
}
