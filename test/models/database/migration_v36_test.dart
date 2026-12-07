import 'dart:io';

import 'package:ardrive/models/models.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Schema 36 adds `drive_key_changes`, the password changes in progress.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('migration_v36'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<File> version35() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final file = File('${dir.path}/db.sqlite');
    final created = Database(NativeDatabase(file));
    await created.customStatement('DROP TABLE drive_key_changes');
    await created.customStatement('''
      INSERT INTO drives (id, rootFolderId, ownerAddress, name, privacy,
        lastBlockHeight) VALUES
        ('drive', 'root', 'owner', 'Private', 'private', 77)''');
    await created.customStatement('PRAGMA user_version = 35');
    await created.close();
    return file;
  }

  test('a version 35 database keeps its drive and has no change in progress',
      () async {
    final upgraded = Database(NativeDatabase(await version35()));
    addTearDown(upgraded.close);

    final drive = await upgraded.select(upgraded.drives).getSingle();
    expect(drive.lastBlockHeight, 77);
    expect(await upgraded.select(upgraded.driveKeyChanges).get(), isEmpty);
    expect(
      (await upgraded.customSelect('PRAGMA user_version').getSingle())
          .data
          .values
          .single,
      upgraded.schemaVersion,
    );
  });

  test('a new database has the same table as an upgraded one', () async {
    final upgraded = Database(NativeDatabase(await version35()));
    addTearDown(upgraded.close);
    final fresh = Database(NativeDatabase.memory());
    addTearDown(fresh.close);

    Future<Set<String>> columns(Database db) async =>
        (await db.customSelect('PRAGMA table_info("drive_key_changes")').get())
            .map((c) => '${c.read<String>('name')} ${c.read<String>('type')} '
                '${c.read<int>('notnull')} ${c.read<int>('pk')}')
            .toSet();

    expect(await columns(upgraded), await columns(fresh));
  });
}
