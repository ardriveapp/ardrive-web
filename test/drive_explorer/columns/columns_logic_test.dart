import 'package:ardrive/drive_explorer/columns/columns_logic.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../gallery/explorer/gallery_test_items.dart';

class _MemoryStore implements KeyValueStore {
  final values = <String, String>{};

  @override
  Future<bool> putString(String key, String value) async {
    values[key] = value;
    return true;
  }

  @override
  String? getString(String key) => values[key];

  @override
  Future<bool> remove(String key) async => values.remove(key) != null;

  @override
  Future<bool> putBool(String key, bool value) async => true;

  @override
  bool? getBool(String key) => null;

  @override
  Set<String> getKeys() => values.keys.toSet();
}

void main() {
  group('column widths', () {
    test('stay between 160 and 480', () {
      expect(clampColumnWidth(40), 160);
      expect(clampColumnWidth(300), 300);
      expect(clampColumnWidth(900), 480);
    });

    test('are kept per drive, by depth, and read back clamped', () async {
      final store = ColumnWidthsStore(_MemoryStore());
      await store.write('a', {0: 300.0, 2: 410.0});
      expect(await store.read('a'), {0: 300.0, 2: 410.0});
      expect(await store.read('b'), isEmpty);
    });

    test('clearing the widths forgets them', () async {
      final memory = _MemoryStore();
      final store = ColumnWidthsStore(memory);
      await store.write('a', {1: 250.0});
      await store.write('a', {});
      expect(memory.values, isEmpty);
    });

    test('a damaged value reads as no widths', () async {
      final memory = _MemoryStore()
        ..values[ColumnWidthsStore.keyFor('a')] = 'not json';
      expect(await ColumnWidthsStore(memory).read('a'), isEmpty);
      memory.values[ColumnWidthsStore.keyFor('a')] = '{"0": 300}';
      expect(await ColumnWidthsStore(memory).read('a'), isEmpty);
      memory.values[ColumnWidthsStore.keyFor('a')] = '[300, "x", -5, 9999]';
      expect(await ColumnWidthsStore(memory).read('a'), {0: 300.0, 3: 480.0});
    });
  });

  group('names cut in the middle', () {
    test('a short name is left whole', () {
      final parts = splitNameForMiddle('readme.txt');
      expect(parts.head, 'readme.txt');
      expect(parts.tail, '');
    });

    test('a long name keeps its extension and the end of its stem', () {
      final parts =
          splitNameForMiddle('alfama-sunrise-over-the-rooftops-02.jpg');
      expect(parts.tail, 'ooftops-02.jpg');
      expect(parts.head, 'alfama-sunrise-over-the-r');
      expect(
          parts.head + parts.tail, 'alfama-sunrise-over-the-rooftops-02.jpg');
    });

    test('a long name with no extension keeps its last characters', () {
      final parts = splitNameForMiddle('a-folder-with-a-very-long-name-indeed');
      expect(parts.tail, 'e-indeed');
      expect(parts.tail.length, 8);
      expect(parts.head + parts.tail, 'a-folder-with-a-very-long-name-indeed');
    });
  });

  group('type to select', () {
    final names = ['Berlin', 'Lisbon', 'Lima', 'Tokyo'];
    final t0 = DateTime(2026, 12, 19, 10);

    test('letters typed together search for a longer name', () {
      final typing = TypeToSelect();
      expect(typing.type('l', names, t0), 1);
      expect(typing.type('i', names, t0.add(const Duration(milliseconds: 300))),
          1);
      expect(typing.type('m', names, t0.add(const Duration(milliseconds: 600))),
          2);
    });

    test('a pause starts a new search', () {
      final typing = TypeToSelect();
      expect(typing.type('l', names, t0), 1);
      expect(typing.type('t', names, t0.add(const Duration(seconds: 2))), 3);
    });

    test('no match gives none, and ignores case', () {
      final typing = TypeToSelect();
      expect(typing.type('z', names, t0), isNull);
      typing.reset();
      expect(typing.type('B', names, t0), 0);
    });
  });

  group('what is drawn as chosen', () {
    final inRoot = fileItem('f1');
    final folder = folderItem('trips');

    test('what is chosen, and nothing else when it is in the deepest column',
        () {
      expect(
        strongIdsFor(
            multiSelected: const [], selected: inRoot, deepestFolderId: 'root'),
        {'f1'},
      );
    });

    test('a folder that opened the deepest column reads as chosen', () {
      // The folder was chosen in the column before, so nothing sits in the
      // deepest one: its own row is the chosen one.
      expect(
        strongIdsFor(
            multiSelected: const [],
            selected: folder,
            deepestFolderId: 'trips'),
        {'trips'},
      );
      expect(
        strongIdsFor(
            multiSelected: const [], selected: null, deepestFolderId: 'trips'),
        {'trips'},
      );
    });

    test('several chosen replace the single choice', () {
      expect(
        strongIdsFor(
            multiSelected: [inRoot, fileItem('f2')],
            selected: folder,
            deepestFolderId: 'root'),
        {'f1', 'f2'},
      );
    });
  });

  group('which folders have a column', () {
    test('the root and each folder of the trail down to the current one', () {
      expect(
        columnFolderIds(
            rootId: 'root', currentId: 'c', pathIds: ['a', 'b', 'c']),
        ['root', 'a', 'b', 'c'],
      );
      expect(
        columnFolderIds(rootId: 'root', currentId: 'root', pathIds: []),
        ['root'],
      );
    });

    test('a trail that has not caught up gives the folder under the root', () {
      expect(
        columnFolderIds(rootId: 'root', currentId: 'c', pathIds: ['a']),
        ['root', 'c'],
      );
      expect(
        columnFolderIds(rootId: 'root', currentId: 'root', pathIds: ['a']),
        ['root'],
      );
    });
  });
}
