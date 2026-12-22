import 'package:ardrive/item_locations/data/item_locations_store.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test_utils/utils.dart';

void main() {
  late Database db;
  late ItemLocationsStore store;

  setUp(() async {
    db = getTestDb();
    store = ItemLocationsStore(db);
    Future<void> tx(String id) => db.into(db.networkTransactions).insert(
        NetworkTransactionsCompanion.insert(id: id),
        mode: InsertMode.insertOrIgnore);
    for (final id in ['dm', 'fm', 'f1m', 'f1d', 'f2m', 'f2d', 'other-m']) {
      await tx(id);
    }
    await db.into(db.driveRevisions).insert(DriveRevisionsCompanion.insert(
          driveId: 'd',
          rootFolderId: 'root',
          ownerAddress: 'o',
          name: 'Drive',
          privacy: 'public',
          metadataTxId: 'dm',
          action: 'create',
          bundledIn: const Value('B1'),
        ));
    await db.into(db.folderRevisions).insert(FolderRevisionsCompanion.insert(
          folderId: 'root',
          driveId: 'd',
          name: 'Drive',
          metadataTxId: 'fm',
          action: 'create',
          bundledIn: const Value('B2'),
        ));
    await db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
          fileId: 'f1',
          driveId: 'd',
          name: 'a.jpg',
          parentFolderId: 'root',
          size: 1,
          lastModifiedDate: DateTime(2026),
          metadataTxId: 'f1m',
          dataTxId: 'f1d',
          action: 'create',
          bundledIn: const Value('B3'),
          licenseTxId: const Value('lic'),
          thumbnail: const Value(
              '{"variants":[{"name":"thumbnail","txId":"t1","size":1,'
              '"width":1,"height":1},{"name":"x","txId":"t2","size":1,'
              '"width":1,"height":1}]}'),
        ));
    await db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
          fileId: 'f2',
          driveId: 'other',
          name: 'b.txt',
          parentFolderId: 'r2',
          size: 1,
          lastModifiedDate: DateTime(2026),
          metadataTxId: 'other-m',
          dataTxId: 'f2d',
          action: 'create',
        ));
  });

  tearDown(() => db.close());

  test('lists every item of the drive, and only of the drive', () async {
    final items = await store.itemsOf('d');

    expect(items, {
      'dm': 'B1',
      'fm': 'B2',
      'f1m': 'B3',
      'f1d': null,
      'lic': null,
      't1': null,
      't2': null,
    });
  });

  test('items added since a time are only the new revisions\' items', () async {
    for (final id in ['old-m', 'old-d']) {
      await db.into(db.networkTransactions).insert(
          NetworkTransactionsCompanion.insert(id: id),
          mode: InsertMode.insertOrIgnore);
    }
    await db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
          fileId: 'f-old',
          driveId: 'd',
          name: 'old.txt',
          parentFolderId: 'root',
          size: 1,
          lastModifiedDate: DateTime(2020),
          metadataTxId: 'old-m',
          dataTxId: 'old-d',
          action: 'create',
          dateCreated: Value(DateTime(2020)),
        ));
    final dayAgo = DateTime.now().subtract(const Duration(days: 1));

    expect(await store.itemsAddedSince('d', dayAgo),
        {'dm', 'fm', 'f1m', 'f1d', 'lic', 't1', 't2'},
        reason: 'today\'s rows, thumbnails included; not 2020\'s, nor '
            'another drive\'s');
    expect(await store.itemsAddedSince('d', DateTime(2019)),
        containsAll(['old-m', 'old-d']));
    expect(
        await store.itemsAddedSince(
            'd', DateTime.now().add(const Duration(days: 1))),
        isEmpty);
  });

  test('records replace earlier ones and leave items located', () async {
    ItemLocation at(String id, int offset) => ItemLocation(
          id: id,
          bundledIn: 'B3',
          rootTxId: 'R',
          rootOffset: offset,
          size: 10,
          verified: true,
        );
    await store.save([at('f1m', 1), at('f1d', 2)]);
    await store.save([at('f1d', 3)]);

    final held = await store.recordsFor({'f1m', 'f1d', 'nope'});
    expect(held.keys.toSet(), {'f1m', 'f1d'});
    expect(held['f1d']!.rootOffset, 3);
    expect((await store.unlocatedItemsOf('d')).keys.toSet(),
        {'dm', 'fm', 'lic', 't1', 't2'});
  });

  test('thumbnail JSON that does not parse gives no IDs', () {
    expect(thumbnailIds('nope'), isEmpty);
    expect(thumbnailIds('{"variants":"x"}'), isEmpty);
    expect(thumbnailIds(null), isEmpty);
  });
}
