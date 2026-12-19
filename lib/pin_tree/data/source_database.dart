/// A database of its own for reading a source drive (docs/ArweaveFS.md,
/// "Pinned trees"), so the drive is never attached to the user's: it isn't
/// listed, synced again or kept, and closing this throws it away.
library;

import 'package:ardrive/drive_state_sqlite/artifact_sink.dart';
import 'package:ardrive/models/models.dart';

import 'source_database_unsupported.dart'
    if (dart.library.html) 'source_database_web.dart'
    if (dart.library.io) 'source_database_io.dart' as impl;

/// An empty database in memory, and where its drive state artifacts go.
class SourceDatabase {
  SourceDatabase(this.db, this.artifactPlace);

  final Database db;

  /// Where an artifact of the source drive is put so [db] can attach it.
  /// On the web the app's own place is beside the app's database, which
  /// [db] can't reach.
  final ArtifactPlace artifactPlace;

  Future<void> close() => db.close();
}

/// Opens a new [SourceDatabase]. Nothing in it is shared with the app's.
///
/// [sqliteWasm] is where the browser loads SQLite from: the app's own copy
/// unless a test serves it elsewhere.
Future<SourceDatabase> openSourceDatabase({Uri? sqliteWasm}) =>
    impl.openSourceDatabase(sqliteWasm: sqliteWasm);
