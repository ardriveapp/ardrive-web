import 'dart:typed_data';

import 'package:ardrive/drive_state_sqlite/artifact_sink.dart';
import 'package:ardrive/drive_state_sqlite/drive_state_artifact_import.dart';
import 'package:ardrive/models/models.dart';
import 'package:drift/wasm.dart';
import 'package:sqlite3/wasm.dart';

import 'source_database.dart';

/// How many have been opened, so each gets a filesystem name of its own.
int _opened = 0;

/// The browser: a SQLite instance of its own, on a filesystem in memory.
///
/// Not the app's instance: the app's database may run in a worker, and an
/// artifact attaches only inside the instance that holds the database. With
/// its own instance and filesystem, an artifact of the source drive is a
/// file there, as it is for a publication's database (`openPublicationConnection`).
/// The app's `webSqlite` is left alone.
Future<SourceDatabase> openSourceDatabase({Uri? sqliteWasm}) async {
  final sqlite3 =
      await WasmSqlite3.loadFromUrl(sqliteWasm ?? Uri.parse('sqlite3.wasm'));
  final fs = InMemoryFileSystem(name: 'ardrive-pin-source-${_opened++}');
  sqlite3.registerVirtualFileSystem(fs, makeDefault: true);
  final db = Database(WasmDatabase(sqlite3: sqlite3, path: '/source.sqlite'));
  var artifacts = 0;
  return SourceDatabase(
    db,
    ArtifactPlace.custom(
      createSource: (label, bytes) async {
        final path = '/artifact_${label}_${artifacts++}.db';
        fs.fileData[path] = Uint8List.fromList(bytes);
        return _MemorySource(path, fs);
      },
    ),
  );
}

class _MemorySource implements ArtifactSource {
  _MemorySource(this.path, this._fs);

  @override
  final String path;
  final InMemoryFileSystem _fs;

  @override
  Future<void> dispose() async => _fs.fileData.remove(path);
}
