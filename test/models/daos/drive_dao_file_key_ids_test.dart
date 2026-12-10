import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:test/test.dart';

import '../../test_utils/utils.dart';

/// Which of a drive's keys a file is under goes from what sync parsed to the
/// rows, and back out for the readers (docs/ArweaveFS.md, "Drive key
/// versions").
void main() {
  const driveId = 'drive';
  const fileId = 'file';
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';

  late Database db;

  setUp(() => db = getTestDb());
  tearDown(() async => db.close());

  FileEntity revision(
    String metadataTxId,
    String dataTxId, {
    String? driveKeyId,
    String? dataDriveKeyId,
  }) =>
      FileEntity(
        id: fileId,
        driveId: driveId,
        parentFolderId: 'root',
        name: 'a.txt',
        size: 1,
        lastModifiedDate: DateTime(2026, 12, 6),
        dataTxId: dataTxId,
        dataContentType: 'text/plain',
      )
        ..txId = metadataTxId
        ..ownerAddress = 'owner'
        ..createdAt = DateTime(2026, 12, 6)
        ..driveKeyId = driveKeyId
        ..dataDriveKeyId = dataDriveKeyId;

  /// Stores [file] as sync does: a revision, and the entry made from it.
  Future<void> store(FileEntity file, {required DateTime at}) async {
    final dated = file
        .toRevisionCompanion(performedAction: 'create')
        .copyWith(dateCreated: Value(at));
    await db.into(db.fileRevisions).insert(dated);
    await db
        .into(db.fileEntries)
        .insertOnConflictUpdate(dated.toEntryCompanion());
  }

  test('a file never touched by a password change has no key ids', () async {
    await store(revision('m1', 'd1'), at: DateTime(2026, 1, 1));

    expect(await db.driveDao.fileKeyIds(driveId: driveId, fileId: fileId),
        (driveKeyId: null, dataDriveKeyId: null));
  });

  test('the entry and each revision keep their own key ids', () async {
    await store(revision('m1', 'd1'), at: DateTime(2026, 1, 1));
    await store(
      revision('m2', 'd1',
          driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId),
      at: DateTime(2026, 2, 1),
    );
    await store(revision('m3', 'd2', driveKeyId: keyId1),
        at: DateTime(2026, 3, 1));

    expect(await db.driveDao.fileKeyIds(driveId: driveId, fileId: fileId),
        (driveKeyId: keyId1, dataDriveKeyId: null));
    // The older data, renamed under the new key: its newest revision says
    // where the data is.
    expect(
        await db.driveDao
            .fileKeyIds(driveId: driveId, fileId: fileId, dataTxId: 'd1'),
        (driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));
    expect(
        await db.driveDao
            .fileKeyIds(driveId: driveId, fileId: fileId, dataTxId: 'gone'),
        isNull);
  });

  test("a revision's key ids, by its metadata", () async {
    await store(revision('m1', 'd1'), at: DateTime(2026, 1, 1));
    await store(
      revision('m2', 'd1',
          driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId),
      at: DateTime(2026, 2, 1),
    );

    expect(
        await db.driveDao.revisionKeyIds(
            driveId: driveId, fileId: fileId, metadataTxId: 'm1'),
        (driveKeyId: null, dataDriveKeyId: null));
    expect(
        await db.driveDao.revisionKeyIds(
            driveId: driveId, fileId: fileId, metadataTxId: 'm2'),
        (driveKeyId: keyId1, dataDriveKeyId: originalDriveKeyId));
    expect(
        await db.driveDao.revisionKeyIds(
            driveId: driveId, fileId: fileId, metadataTxId: 'gone'),
        isNull);
  });

  test('a file this device has no row for has no key ids', () async {
    expect(await db.driveDao.fileKeyIds(driveId: driveId, fileId: 'other'),
        isNull);
  });

  test('folders and drives keep the key that opened them too', () {
    final folder = FolderEntity(id: 'f', driveId: driveId, name: 'f')
      ..txId = 'fm'
      ..ownerAddress = 'owner'
      ..driveKeyId = keyId1;
    final drive = DriveEntity(
      id: driveId,
      name: 'd',
      rootFolderId: 'root',
      privacy: DrivePrivacyTag.private,
      authMode: DriveAuthModeTag.password,
    )
      ..txId = 'dm'
      ..ownerAddress = 'owner'
      ..driveKeyId = keyId1;

    final folderRow = folder.toRevisionCompanion(performedAction: 'create');
    expect(folderRow.driveKeyId.value, keyId1);
    expect(folderRow.toEntryCompanion().driveKeyId.value, keyId1);
    expect(
        drive.toRevisionCompanion(performedAction: 'create').driveKeyId.value,
        keyId1);
  });

  test(
      'a new version stored by an upload replaces the last one\'s keys with '
      'its own', () async {
    await store(revision('m1', 'd1', driveKeyId: keyId1, dataDriveKeyId: 'x'),
        at: DateTime(2026, 1, 1));

    // An upload under the original key: no ids, so none may linger.
    await db.driveDao.writeFileEntity(revision('m2', 'd2'));
    expect(await db.driveDao.fileKeyIds(driveId: driveId, fileId: fileId),
        (driveKeyId: null, dataDriveKeyId: null));

    await db.driveDao.writeFileEntity(revision('m3', 'd3', driveKeyId: keyId1));
    expect(await db.driveDao.fileKeyIds(driveId: driveId, fileId: fileId),
        (driveKeyId: keyId1, dataDriveKeyId: null));
  });
}
