import 'package:ardrive/drive_state_sqlite/artifact_sink.dart';
import 'package:ardrive/models/models.dart';
import 'package:drift/native.dart';

import 'source_database.dart';

/// Native and tests: SQLite in memory. Artifacts are temporary files, as for
/// the app's database: any connection can attach a file.
Future<SourceDatabase> openSourceDatabase({Uri? sqliteWasm}) async =>
    SourceDatabase(
      Database(NativeDatabase.memory()),
      const ArtifactPlace.appDatabase(),
    );
