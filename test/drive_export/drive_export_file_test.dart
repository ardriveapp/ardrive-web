import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:ardrive/drive_export/data/drive_export_file.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_entity.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

import '../test_utils/utils.dart';

void main() {
  late Database db;
  setUp(() => db = getTestDb());
  tearDown(() => db.close());

  PreparedDriveStateArtifact artifact(Uint8List data, {String? cipher}) =>
      PreparedDriveStateArtifact(
        entity: DriveStateEntity(
          id: 'STATE',
          driveId: 'DRIVE',
          blockEnd: 10,
          dataStart: 1,
          dataEnd: 10,
          entityCount: 3,
          cipher: cipher,
          cipherIv: cipher == null ? null : 'IVIVIV',
          data: data,
        ),
        driveId: 'DRIVE',
        driveName: 'Drive',
        entityCount: 3,
        sizeInBytes: data.length,
      );

  test('a public drive exports the artifact itself, uncompressed', () async {
    final sqlite =
        Uint8List.fromList([...ascii.encode('SQLite format 3'), 0, 1, 2]);
    final gz = Uint8List.fromList(GZipEncoder().encode(sqlite)!);

    final file = await driveExportFile(
        db: db, artifact: artifact(gz), ownerAddress: 'OWNER');

    expect(file, sqlite);
  });

  test('a private drive exports the sealed body with its owner and tags',
      () async {
    final sealed = Uint8List.fromList(List.generate(64, (i) => i));

    final file = await driveExportFile(
      db: db,
      artifact: artifact(sealed, cipher: 'AES256-GCM'),
      ownerAddress: 'OWNER',
    );

    final dir = Directory.systemTemp.createTempSync('export');
    final path = '${dir.path}/x.sqlite';
    File(path).writeAsBytesSync(file);
    final opened = sqlite3.open(path);
    final rows = opened.select('SELECT owner, tags, body FROM sealed');
    expect(rows, hasLength(1));
    expect(rows.first['owner'], 'OWNER');
    final tags = jsonDecode(rows.first['tags'] as String) as Map;
    expect(tags['Drive-Id'], 'DRIVE');
    expect(tags['Cipher'], 'AES256-GCM');
    expect(tags['Cipher-IV'], 'IVIVIV');
    expect(rows.first['body'], sealed);
    opened.dispose();
    dir.deleteSync(recursive: true);
  });
}
