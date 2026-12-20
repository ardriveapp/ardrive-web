import 'package:ardrive/pin_tree/domain/pin_tree_freshness.dart';
import 'package:flutter_test/flutter_test.dart';

/// A pin of a folder used to be refused while anything anywhere in its drive
/// was new: a drive someone is still adding to could never be pinned from.
/// Only what lands in the folder's tree holds a pin up now.
void main() {
  RecentDriveEntity file(String id, String parent, {bool pending = false}) =>
      RecentDriveEntity(
        txId: 'tx-$id',
        entityType: 'file',
        entityId: id,
        parentFolderId: parent,
        pending: pending,
      );
  RecentDriveEntity folder(String id, String? parent, {bool pending = false}) =>
      RecentDriveEntity(
        txId: 'tx-$id',
        entityType: 'folder',
        entityId: id,
        parentFolderId: parent,
        pending: pending,
      );

  // root
  // ├── pinned (being pinned)
  // │   └── inner
  // │       └── kept.txt
  // └── other
  final folders = [
    (id: 'root', parentFolderId: null),
    (id: 'pinned', parentFolderId: 'root'),
    (id: 'inner', parentFolderId: 'pinned'),
    (id: 'other', parentFolderId: 'root'),
  ];
  final tree = folderTreeIds(rootFolderId: 'pinned', folders: folders);
  const treeFiles = {'kept.txt'};

  List<RecentDriveEntity> inTree(List<RecentDriveEntity> recent) =>
      recentInTree(recent: recent, folderIds: tree, fileIds: treeFiles);

  test('the tree is the folder and everything under it', () {
    expect(tree, {'pinned', 'inner'});
  });

  test('a cycle in the folders does not loop', () {
    expect(
      folderTreeIds(rootFolderId: 'a', folders: [
        (id: 'a', parentFolderId: 'b'),
        (id: 'b', parentFolderId: 'a'),
      ]),
      {'a', 'b'},
    );
  });

  test('new items elsewhere in the drive do not hold the pin up', () {
    expect(
      inTree([
        file('new.txt', 'other', pending: true),
        folder('newer', 'other', pending: true),
        file('deep.txt', 'newer', pending: true),
        file('top.txt', 'root'),
      ]),
      isEmpty,
    );
  });

  test('a new item in the folder, or deeper in it, counts', () {
    final a = file('a.txt', 'pinned', pending: true);
    final b = file('b.txt', 'inner');
    expect(inTree([a, b, file('x.txt', 'other')]), [a, b]);
  });

  test('an item in a new folder of the tree counts, however deep', () {
    // Newest first, as the gateway answers: the deepest item comes before
    // the folders it is in.
    final deep = file('deep.txt', 'n2', pending: true);
    final n2 = folder('n2', 'n1', pending: true);
    final n1 = folder('n1', 'inner', pending: true);
    expect(inTree([deep, n2, n1]), [deep, n2, n1]);
  });

  test('a later revision of something in the tree counts', () {
    // Moved out of the tree, or the pinned folder itself renamed: the copy
    // would show what is no longer so.
    final movedOut = file('kept.txt', 'other');
    final renamed = folder('pinned', 'root');
    final innerMoved = folder('inner', 'other');
    expect(inTree([movedOut, renamed, innerMoved]),
        [movedOut, renamed, innerMoved]);
  });

  test('an item that cannot be placed counts: the check fails closed', () {
    const untagged = RecentDriveEntity(
      txId: 'tx-u',
      entityType: '',
      entityId: null,
      parentFolderId: null,
      pending: true,
    );
    const noId = RecentDriveEntity(
      txId: 'tx-n',
      entityType: 'file',
      entityId: null,
      parentFolderId: 'other',
      pending: false,
    );
    expect(inTree([untagged, noId]), [untagged, noId]);
  });

  group('PinTreeFreshness', () {
    PinTreeFreshness of(List<RecentDriveEntity> missed, {int pass = 1}) =>
        PinTreeFreshness.of(missed, pass: pass, maxPasses: 3);

    test('nothing new: complete', () {
      expect(of(const []), PinTreeFreshness.complete);
    });

    test('new items already mined: read again', () {
      expect(of([file('a', 'pinned')]), PinTreeFreshness.readAgain);
      expect(of([file('a', 'pinned')], pass: 2), PinTreeFreshness.readAgain);
    });

    test('an item still pending: not yet, without reading again', () {
      expect(of([file('a', 'pinned'), file('b', 'pinned', pending: true)]),
          PinTreeFreshness.notYet);
    });

    test('a read again starts below the oldest new item', () {
      RecentDriveEntity at(int? h) => RecentDriveEntity(
            txId: 'tx-$h',
            entityType: 'file',
            entityId: 'f$h',
            parentFolderId: 'pinned',
            pending: h == null,
            blockHeight: h,
          );
      // Indexed late, in a block an earlier read had passed: the read again
      // must go back for it, not start where sync stopped.
      expect(
          PinTreeFreshness.readAgainFrom([at(1500), at(1200), at(1400)]), 1199);
      expect(PinTreeFreshness.readAgainFrom([at(null)]), isNull);
      expect(PinTreeFreshness.readAgainFrom(const []), isNull);
    });

    test('still new after the last read allowed: not yet', () {
      expect(of([file('a', 'pinned')], pass: 3), PinTreeFreshness.notYet);
    });
  });
}
