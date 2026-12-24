import 'dart:io';

import 'package:drift/native.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';

LazyDatabase openConnection() {
  return LazyDatabase(() async {
    final dbFolder = await getApplicationDocumentsDirectory();
    final file = File(join(dbFolder.path, 'db.sqlite'));
    return NativeDatabase(file);
  });
}

/// Publications are web only; off the web this is a plain in-memory
/// database, so the same start-up code compiles and runs in tests.
LazyDatabase openPublicationConnection() {
  return LazyDatabase(() async => NativeDatabase.memory());
}

/// Web only: there are no older stores off the web.
Future<List<String>> deleteLegacyLocalStores() async => const [];

/// Off the web one process owns the database, and it is always on disk.
bool get webDatabaseIsStored => true;
