import 'package:ardrive/drive_explorer/columns/columns_logic.dart';
import 'package:ardrive/utils/key_value_store.dart';
import 'package:characters/characters.dart';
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
    // Every character is 10 wide, so a width is a count.
    double ten(String text) => text.characters.length * 10.0;

    String fit(String name, int characters, {bool isFile = true}) =>
        fitNameMiddle(name,
            isFile: isFile, maxWidth: characters * 10.0, measure: ten);

    const folder =
        '1986 ALBUM\u{1F3B5}A Quiet Moment_MattJohnsonMusic.x \u{1F3B5}';
    const logo = '01. ARKIVE - MattJohnsonMusic.x_logo \u{1F3B5}';
    const video = 'A Quiet Moment_MattJohnsonMusic.x_VIDEO.mp4';
    const pdf = 'A Quiet Moment of a very long title ER [pdf:a].pdf';

    test('a name that fits is left whole', () {
      expect(fit('readme.txt', 20), 'readme.txt');
      expect(fit(video, video.length), video);
    });

    test('a real extension is one to five letters or digits at the end', () {
      expect(realExtensionOf(video, isFile: true), '.mp4');
      expect(realExtensionOf(pdf, isFile: true), '.pdf');
      expect(realExtensionOf('a.tar.gz', isFile: true), '.gz');
      // Not extensions: more than five, a trailing emoji, a folder's dot, a
      // hidden file's name.
      expect(realExtensionOf('Music.x_logo', isFile: true), '');
      expect(realExtensionOf(logo, isFile: true), '');
      expect(realExtensionOf('v1.2 final', isFile: false), '');
      expect(realExtensionOf('Music.x', isFile: false), '');
      expect(realExtensionOf('.gitignore', isFile: true), '');
      expect(realExtensionOf('archive.abcdef', isFile: true), '');
    });

    test('a file keeps its extension whole and is cut in one place', () {
      final shown = fit(video, 20);
      expect(shown.endsWith('.mp4'), isTrue);
      expect(shown.split('…'), hasLength(2));
      expect(shown.characters.length, lessThanOrEqualTo(20));
      expect(shown.startsWith('A Quiet'), isTrue);

      final inPdf = fit(pdf, 24);
      expect(inPdf.endsWith('.pdf'), isTrue);
      expect(inPdf.split('…'), hasLength(2));
    });

    test('a dot inside the name is not an extension', () {
      final shown = fit(folder, 24, isFile: false);
      expect(shown.split('…'), hasLength(2));
      expect(shown.startsWith('1986 ALBUM'), isTrue);
      // The end of the name is kept, not a mid-name fragment.
      expect(shown.endsWith('.x \u{1F3B5}'), isTrue);
      expect(shown.characters.length, lessThanOrEqualTo(24));

      final inLogo = fit(logo, 20);
      expect(inLogo.split('…'), hasLength(2));
      expect(inLogo.endsWith('logo \u{1F3B5}'), isTrue);
    });

    test('an emoji is never cut in two', () {
      for (var width = 4; width < folder.characters.length; width++) {
        final shown = fit(folder, width, isFile: false);
        for (final unit in shown.runes) {
          expect(unit, isNot(inInclusiveRange(0xD800, 0xDFFF)));
        }
        expect(shown.characters.length, lessThanOrEqualTo(width),
            reason: 'at $width');
        expect(shown.split('…').length, lessThanOrEqualTo(2));
      }
    });

    test('a wider row keeps more of the name', () {
      expect(fit(video, 30).characters.length,
          greaterThan(fit(video, 20).characters.length));
    });

    test('when nothing fits it is still the ellipsis and the extension', () {
      expect(fit(video, 1), '….mp4');
      expect(fit(folder, 1, isFile: false), '…');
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
