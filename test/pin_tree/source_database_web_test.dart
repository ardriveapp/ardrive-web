@TestOn('browser')
library;

import 'package:ardrive/pin_tree/data/source_database.dart';
import 'package:sqlite3/wasm.dart';
import 'package:test/test.dart';

final _wasm = Uri.parse('http://127.0.0.1:8099/sqlite3.wasm');

/// An artifact: any SQLite file, here with one row in it.
Future<List<int>> _artifact() async {
  final sqlite = await WasmSqlite3.loadFromUrl(_wasm);
  final fs = InMemoryFileSystem(name: 'artifact-maker');
  sqlite.registerVirtualFileSystem(fs, makeDefault: true);
  sqlite.open('/made.db')
    ..execute('CREATE TABLE rows (a TEXT)')
    ..execute("INSERT INTO rows VALUES ('from the artifact')")
    ..dispose();
  return fs.fileData['/made.db']!;
}

/// The database a pin reads its source into, in a browser. It has its own
/// SQLite instance and filesystem, so an artifact of the source drive
/// attaches there, not beside the app's database (which may be in a worker
/// where this database can't reach it).
void main() {
  test('attaches an artifact put in its own place', () async {
    final artifact = await _artifact();
    final source = await openSourceDatabase(sqliteWasm: _wasm);
    final db = source.db;

    // A new database with the app's schema and nothing in it.
    expect(await db.select(db.drives).get(), isEmpty);

    final placed = await source.artifactPlace.createSource('drive', artifact);
    await db.customStatement('ATTACH DATABASE ? AS artifact_0', [placed.path]);
    final rows = await db.customSelect('SELECT a FROM artifact_0.rows').get();
    expect(rows.single.read<String>('a'), 'from the artifact');
    await db.customStatement('DETACH DATABASE artifact_0');
    await placed.dispose();

    await source.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('two source databases share nothing', () async {
    final one = await openSourceDatabase(sqliteWasm: _wasm);
    final two = await openSourceDatabase(sqliteWasm: _wasm);

    await two.db.customStatement('CREATE TABLE only_here (a TEXT)');
    final seen = await one.db
        .customSelect("SELECT name FROM sqlite_master WHERE name = 'only_here'")
        .get();
    expect(seen, isEmpty);

    await one.close();
    await two.close();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
