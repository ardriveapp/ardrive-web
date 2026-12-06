import 'dart:io';

import 'package:ardrive/models/models.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Schema 34 adds `drives_held_for_keys`: drives whose last sync found
/// entities their key doesn't open, kept across restarts. A version 33
/// database holds none.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('migration_v34'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<File> version33() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final file = File('${dir.path}/db.sqlite');
    final created = Database(NativeDatabase(file));
    await created.customStatement('DROP TABLE drives_held_for_keys');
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
    expect(await upgraded.driveDao.isHeldForKeys('drive'), isFalse);

    await upgraded.driveDao.setHeldForKeys('drive', held: true);
    expect(await upgraded.driveDao.isHeldForKeys('drive'), isTrue);
    await upgraded.driveDao.setHeldForKeys('drive', held: false);
    expect(await upgraded.driveDao.isHeldForKeys('drive'), isFalse);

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
