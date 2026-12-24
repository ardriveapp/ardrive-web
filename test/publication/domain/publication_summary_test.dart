import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/publication_scope.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';

import '../../test_utils/utils.dart';
import '../publication_test_files.dart';

const _drive = 'c863be1f-a725-4554-9a9e-18268ed8a035';
const _root = '41520b33-28c1-4892-886b-b845a5709085';
const _photos = 'aaaaaaaa-0000-4000-8000-000000000001';
const _deep = 'bbbbbbbb-0000-4000-8000-000000000002';
const _hidden = '99999999-0000-4000-8000-000000000007';
const _ghost = '77777777-0000-4000-8000-000000000009';

void main() {
  late Database db;

  Future<void> folder(String id, String? parent,
          {bool hidden = false, bool ghost = false, String? name}) =>
      db.into(db.folderEntries).insert(FolderEntriesCompanion.insert(
            id: id,
            driveId: _drive,
            name: name ?? id,
            parentFolderId: Value(parent),
            isHidden: Value(hidden),
            isGhost: Value(ghost),
            path: '',
          ));

  Future<void> file(String id, String parent,
          {int size = 10,
          bool hidden = false,
          String? contentType,
          String status = TransactionStatus.confirmed}) =>
      insertPublicationFile(db,
          driveId: _drive,
          id: id,
          name: '$id.txt',
          parentFolderId: parent,
          size: size,
          hidden: hidden,
          contentType: contentType,
          status: status);

  setUp(() async {
    db = getTestDb();
    //   root: a, h (hidden), p (pending), f (failed)
    //   ├── Photos: b
    //   │   └── Deep: c
    //   ├── hidden folder: d (left out with its folder)
    //   └── ghost folder: g
    await folder(_root, null);
    await folder(_photos, _root, name: 'Photos');
    await folder(_deep, _photos, name: 'Deep');
    await folder(_hidden, _root, hidden: true);
    await folder(_ghost, _root, ghost: true);
    await file('a', _root, size: 100);
    await file('h', _root, hidden: true);
    await file('p', _root, status: TransactionStatus.pending);
    await file('f', _root, status: TransactionStatus.failed);
    await file('b', _photos, size: 20);
    await file('c', _deep, size: 3);
    await file('d', _hidden);
    await file('g', _ghost);
  });

  tearDown(() => db.close());

  Future<PublicationContents> scope(String top) =>
      PublicationContents.loadScope(db.driveDao,
          driveId: _drive, rootFolderId: _root, scopeRootFolderId: top);

  test('a drive counts what it lists and says what it leaves out', () async {
    final summary = (await scope(_root)).summarize();
    expect(summary.fileCount, 3);
    expect(summary.totalSize, 123);
    expect(summary.folderCount, 2);
    expect(summary.hiddenItems, 2, reason: 'the hidden file and folder');
    expect(summary.inHiddenFolders, 1, reason: 'd');
    expect(summary.inGhostFolders, 1, reason: 'g');
    expect(summary.pendingFiles, 1);
    expect(summary.failedFiles, 1);
    expect(summary.leavesOut, isTrue);
  });

  test('a folder counts only what is under it', () async {
    final summary = (await scope(_photos)).summarize();
    expect(summary.fileCount, 2);
    expect(summary.totalSize, 23);
    expect(summary.folderCount, 1);
    expect(summary.leavesOut, isFalse);
  });

  test('a folder with nothing listed is empty', () async {
    await folder('eeeeeeee-0000-4000-8000-00000000000e', _root);
    final summary =
        (await scope('eeeeeeee-0000-4000-8000-00000000000e')).summarize();
    expect(summary.isEmpty, isTrue);
  });

  group('opensMostlyMedia', () {
    Future<void> photos(String folderId, int count,
        {String type = 'image/jpeg'}) async {
      for (var i = 0; i < count; i++) {
        await file('$folderId-${type.hashCode}-$i', folderId,
            contentType: type);
      }
    }

    test('a folder of photos opens as a gallery by default', () async {
      await photos(_photos, 8);
      // 8 photos among 10 items: the text file and the Deep folder.
      expect((await scope(_photos)).opensMostlyMedia(), isTrue);
    });

    test('videos count with the photos', () async {
      await photos(_photos, 4);
      await photos(_photos, 4, type: 'video/mp4');
      expect((await scope(_photos)).opensMostlyMedia(), isTrue);
    });

    test('a folder of documents opens as a list', () async {
      await photos(_photos, 8, type: 'application/pdf');
      expect((await scope(_photos)).opensMostlyMedia(), isFalse);
    });

    test('fewer than five items is a list', () async {
      // Photos holds b and the Deep folder.
      await photos(_photos, 2);
      expect((await scope(_photos)).opensMostlyMedia(), isFalse);
    });

    test('hidden, pending and failed files do not count', () async {
      await photos(_photos, 8);
      for (final (id, status, hidden) in [
        ('h1', TransactionStatus.confirmed, true),
        ('h2', TransactionStatus.confirmed, true),
        ('h3', TransactionStatus.pending, false),
        ('h4', TransactionStatus.failed, false),
      ]) {
        await file(id, _photos,
            contentType: 'application/pdf', hidden: hidden, status: status);
      }
      // 8 photos among the 10 items the page lists; counted, the four left
      // out would make it 8 among 14.
      expect((await scope(_photos)).opensMostlyMedia(), isTrue);
    });

    test('hidden and ghost subfolders are not items', () async {
      await photos(_photos, 8);
      for (final id in [
        '11111111-0000-4000-8000-000000000001',
        '11111111-0000-4000-8000-000000000002',
      ]) {
        await folder(id, _photos, hidden: true);
      }
      await folder('22222222-0000-4000-8000-000000000003', _photos,
          ghost: true);
      // 8 photos among 10 items; counted, the three would make it 8 of 13.
      expect((await scope(_photos)).opensMostlyMedia(), isTrue);
    });

    test('only the folder it opens on counts, not what is below', () async {
      await photos(_deep, 12);
      expect((await scope(_photos)).opensMostlyMedia(), isFalse);
      expect((await scope(_deep)).opensMostlyMedia(), isTrue);
    });
  });

  test('files.html lists paths below the top folder, sorted', () async {
    final listed = (await scope(_root)).listedFiles();
    expect(
      [for (final f in listed) f.path.join('/')],
      ['Photos/Deep/c.txt', 'Photos/b.txt', 'a.txt'],
    );
    expect(listed.last.dataTxId, 'aData');
    final inFolder = (await scope(_photos)).listedFiles();
    expect(
        [for (final f in inFolder) f.path.join('/')], ['Deep/c.txt', 'b.txt']);
  });
}
