import 'dart:io';

import 'package:ardrive/models/models.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Schema 34 adds `drives_held_for_keys`: the transactions holding a drive
/// for a key it lacks, kept across restarts. A version 33 database holds
/// none.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('migration_v34'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<File> version33() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final file = File('${dir.path}/db.sqlite');
    final created = Database(NativeDatabase(file));
    await created.customStatement('DROP TABLE drives_held_for_keys');
    await created.customStatement('DROP TABLE drive_key_records_unopened');
    await created.customStatement('DROP TABLE drive_key_ids_ignored');
    await created.customStatement('''
      INSERT INTO drives (id, rootFolderId, ownerAddress, name, privacy,
        lastBlockHeight) VALUES
        ('drive', 'root', 'owner', 'Private', 'private', 77)''');
    await created.customStatement('PRAGMA user_version = 33');
    await created.close();
    return file;
  }

  test('a version 33 database keeps its drives, none of them held', () async {
    final upgraded = Database(NativeDatabase(await version33()));
    addTearDown(upgraded.close);

    final drive = await upgraded.select(upgraded.drives).getSingle();
    expect(drive.lastBlockHeight, 77);
    expect(await upgraded.driveDao.heldTxIds('drive'), isEmpty);

    await upgraded.driveDao.setHeldTxs('drive', {'a': 'k', 'b': 'k'});
    expect(await upgraded.driveDao.heldTxIds('drive'), {'a', 'b'});
    await upgraded.driveDao.setHeldTxs('drive', {'b': 'k'});
    expect(await upgraded.driveDao.heldTxIds('drive'), {'b'});
    await upgraded.driveDao.setHeldTxs('drive', const {});
    expect(await upgraded.driveDao.heldTxIds('drive'), isEmpty);

    expect(
      (await upgraded.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .single,
      upgraded.schemaVersion,
    );
  });

  test('a new database has the same table as an upgraded one', () async {
    final upgraded = Database(NativeDatabase(await version33()));
    addTearDown(upgraded.close);
    final fresh = Database(NativeDatabase.memory());
    addTearDown(fresh.close);

    Future<Set<String>> columns(Database db) async => (await db
            .customSelect('PRAGMA table_info("drives_held_for_keys")')
            .get())
        .map((c) => '${c.read<String>('name')} ${c.read<String>('type')} '
            '${c.read<int>('pk')}')
        .toSet();

    expect(await columns(upgraded), await columns(fresh));
  });
}
