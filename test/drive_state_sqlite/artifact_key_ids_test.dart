import 'dart:convert';
import 'dart:io';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/drive_state_sqlite/artifact_key_ids.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:arweave/utils.dart' show encodeBytesToBase64;
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value, Variable;
import 'package:flutter_test/flutter_test.dart';

import '../test_utils/utils.dart';

/// The import half of "Drive key versions" in DRIVE_STATE_ARTIFACT.md, on an
/// attached artifact holding only the columns the pass reads.
void main() {
  const fileId = '5d2b3c1e-7a4f-4b8e-9c0d-1e2f3a4b5c6d';
  const folderId = 'folder-id';
  const newerId = '33333333-3333-4333-8333-333333333333';
  final originalBytes = List<int>.filled(32, 1);

  late Database db;
  late Directory dir;
  late DriveKeyRing ring;
  late String originalDataKey;

  setUp(() async {
    db = getTestDb();
    dir = Directory.systemTemp.createTempSync('key-ids');
    await db.customStatement(
        'ATTACH DATABASE ? AS artifact', ['${dir.path}/a.sqlite']);
    for (final sql in [
      'CREATE TABLE artifact.drives (id TEXT, customGQLTags TEXT, '
          'customJsonMetadata TEXT)',
      'CREATE TABLE artifact.folder_entries (id TEXT, driveId TEXT, '
          'customGQLTags TEXT, customJsonMetadata TEXT)',
      'CREATE TABLE artifact.file_entries (id TEXT, driveId TEXT, '
          'customGQLTags TEXT, customJsonMetadata TEXT)',
      'CREATE TABLE artifact.drive_revisions (driveId TEXT, '
          'dateCreated INTEGER, customGQLTags TEXT, customJsonMetadata TEXT)',
      'CREATE TABLE artifact.folder_revisions (folderId TEXT, driveId TEXT, '
          'dateCreated INTEGER, customGQLTags TEXT, customJsonMetadata TEXT)',
      'CREATE TABLE artifact.file_revisions (fileId TEXT, driveId TEXT, '
          'dateCreated INTEGER, customGQLTags TEXT, customJsonMetadata TEXT)',
    ]) {
      await db.customStatement(sql);
    }
    ring = DriveKeyRing.stored(
      current: DriveKeyVersion(newerId, List.filled(32, 9)),
      earlier: [DriveKeyVersion(originalDriveKeyId, originalBytes)],
    );
    final fileKey =
        await ArDriveCrypto().deriveFileKey(SecretKey(originalBytes), fileId);
    originalDataKey = encodeBytesToBase64(await fileKey.extractBytes());
  });

  tearDown(() async {
    await db.close();
    dir.deleteSync(recursive: true);
  });

  String tags(String? keyId, {bool topic = false}) => jsonEncode([
        if (topic) {'name': 'Topic', 'value': 'x'},
        if (keyId != null) {'name': 'Drive-Key-Id', 'value': keyId},
      ]);

  Future<void> putFile({String? tagsJson, String? metadataJson}) =>
      db.customStatement(
          'INSERT INTO artifact.file_entries VALUES (?, ?, ?, ?)',
          [fileId, 'drive', tagsJson, metadataJson]);

  Future<void> putFolder({String? tagsJson, String? metadataJson}) =>
      db.customStatement(
          'INSERT INTO artifact.folder_entries VALUES (?, ?, ?, ?)',
          [folderId, 'drive', tagsJson, metadataJson]);

  Future<Map<String, Object?>> row(String table, String id) async =>
      (await db.customSelect('SELECT * FROM artifact.$table WHERE id = ?',
              variables: [Variable<String>(id)]).getSingle())
          .data;

  Future<void> read(DriveKeyRing? ring) =>
      readArtifactKeyIds(db, alias: 'artifact', ring: ring);

  group('a private drive', () {
    test('takes the key id and the contents key out of the custom fields',
        () async {
      await putFile(
        tagsJson: tags(newerId, topic: true),
        metadataJson: jsonEncode({'dataKey': originalDataKey}),
      );
      await read(ring);

      final file = await row('file_entries', fileId);
      expect(file['driveKeyId'], newerId);
      expect(file['dataDriveKeyId'], originalDriveKeyId);
      expect(file['customGQLTags'], tags(null, topic: true));
      expect(file['customJsonMetadata'], isNull);
    });

    test('a tag naming the original key records none', () async {
      await putFile(tagsJson: tags(originalDriveKeyId));
      await read(ring);

      final file = await row('file_entries', fileId);
      expect(file['driveKeyId'], isNull);
      expect(file['customGQLTags'], isNull);
    });

    test('a key the ring lacks refuses the artifact', () async {
      await putFile(tagsJson: tags('44444444-4444-4444-8444-444444444444'));
      await expectLater(read(ring), throwsA(isA<ArtifactKeysUnavailable>()));
    });

    test('names spelled with JSON escapes read as the plain ones', () async {
      // "Drive-Key-Id" and "dataKey" with their K escaped: valid JSON that a
      // match on the text alone misses.
      await putFile(
        tagsJson: '[{"name":"Drive-\\u004bey-Id","value":"$newerId"}]',
        metadataJson: '{"data\\u004Bey":"$originalDataKey"}',
      );
      await read(ring);

      final file = await row('file_entries', fileId);
      expect(file['driveKeyId'], newerId);
      expect(file['dataDriveKeyId'], originalDriveKeyId);
      expect(file['customGQLTags'], isNull);
      expect(file['customJsonMetadata'], isNull);
    });

    test('a key id in capitals is read lowercased', () async {
      const lettered = 'abcdef12-3456-4789-8abc-def012345678';
      await putFile(tagsJson: tags(lettered.toUpperCase()));
      await read(DriveKeyRing.stored(
        current: DriveKeyVersion(lettered, List.filled(32, 9)),
        earlier: [DriveKeyVersion(originalDriveKeyId, originalBytes)],
      ));
      expect((await row('file_entries', fileId))['driveKeyId'], lettered);
    });

    test("the drive row's tag is dropped; its own metadata stays", () async {
      const own = '{"dataKey":"the-drive-s-own"}';
      await db.customStatement('INSERT INTO artifact.drives VALUES (?, ?, ?)',
          ['drive', tags(newerId, topic: true), own]);
      await read(ring);

      final drive = await row('drives', 'drive');
      expect(drive['customGQLTags'], tags(null, topic: true));
      expect(drive['customJsonMetadata'], own);
    });

    test("a folder's own dataKey is left in its metadata, unread", () async {
      const own = '{"dataKey":"not-a-file-key","colour":"red"}';
      await putFolder(tagsJson: tags(newerId), metadataJson: own);
      await read(ring);

      final folder = await row('folder_entries', folderId);
      expect(folder['driveKeyId'], newerId);
      expect(folder['customJsonMetadata'], own);
    });
  });

  group('a public drive', () {
    test('drops both names and records nothing, as sync does', () async {
      await putFile(
        tagsJson: tags('44444444-4444-4444-8444-444444444444', topic: true),
        metadataJson: jsonEncode({'dataKey': originalDataKey, 'k': 1}),
      );
      const own = '{"dataKey":"its-own"}';
      await putFolder(metadataJson: own);
      await read(null);

      final file = await row('file_entries', fileId);
      expect(file['driveKeyId'], isNull);
      expect(file['dataDriveKeyId'], isNull);
      expect(file['customGQLTags'], tags(null, topic: true));
      expect(file['customJsonMetadata'], '{"k":1}');
      expect(
          (await row('folder_entries', folderId))['customJsonMetadata'], own);
    });
  });

  group('export', () {
    test('drops a stale tag from the drive row, keeping its metadata',
        () async {
      const own = '{"dataKey":"the-drive-s-own"}';
      await db.customStatement('INSERT INTO artifact.drives VALUES (?, ?, ?)',
          ['drive', tags(newerId, topic: true), own]);
      await writeArtifactKeyIds(db, keys: null);

      final drive = await row('drives', 'drive');
      expect(drive['customGQLTags'], tags(null, topic: true));
      expect(drive['customJsonMetadata'], own);
    });

    test('a drive row tag it cannot read refuses as keys unavailable',
        () async {
      await db.customStatement('INSERT INTO artifact.drives VALUES (?, ?, ?)',
          ['drive', '[{"name":"Drive-Key-Id","value":123}]', null]);
      await expectLater(writeArtifactKeyIds(db, keys: null),
          throwsA(isA<ArtifactKeysUnavailable>()));
    });

    test('a cancel during the last row stops the export', () async {
      // The last row of the last keyed table, so no later row or table
      // would see the cancel.
      await db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
            fileId: fileId,
            driveId: 'drive',
            name: 'f',
            parentFolderId: folderId,
            size: 1,
            lastModifiedDate: DateTime(2026),
            metadataTxId: 'meta',
            dataTxId: 'data',
            action: 'create',
            dateCreated: Value(DateTime.fromMillisecondsSinceEpoch(1000000)),
            dataDriveKeyId: const Value(originalDriveKeyId),
          ));
      await db.customStatement(
          'INSERT INTO artifact.file_revisions VALUES (?, ?, ?, ?, ?)',
          [fileId, 'drive', 1000, null, null]);
      final keys = _CancellingKeys();

      await expectLater(
        writeArtifactKeyIds(db, keys: keys, stopIfCancelled: () {
          if (keys.cancelled) throw const _Cancelled();
        }),
        throwsA(isA<_Cancelled>()),
      );
      expect(keys.cancelled, isTrue);
    });

    test('stops when cancelled', () async {
      await expectLater(
        writeArtifactKeyIds(db,
            keys: null, stopIfCancelled: () => throw const _Cancelled()),
        throwsA(isA<_Cancelled>()),
      );
    });
  });
}

class _Cancelled implements Exception {
  const _Cancelled();
}

/// Holds every key, and is cancelled while it makes a `dataKey`.
class _CancellingKeys implements ArtifactRowKeys {
  var cancelled = false;

  @override
  bool holds(String keyId) => true;

  @override
  Future<String?> dataKey(String fileId, String keyId) async {
    cancelled = true;
    return 'a-data-key';
  }
}
