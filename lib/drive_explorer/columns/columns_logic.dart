import 'dart:convert';

import 'package:characters/characters.dart';

import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/key_value_store.dart';

/// What a column's width may be, and starts as.
const double kColumnMinWidth = 160;
const double kColumnMaxWidth = 480;
const double kColumnDefaultWidth = 260;

/// The height of a row, which is what lets a column scroll to a row without
/// measuring anything.
const double kColumnRowHeight = 32;

/// The space around a column's rows.
const double kColumnListPadding = 6;

/// What a column adds to its longest name when fitted: the icon, the chevron
/// and the row's padding around the name.
const double kColumnFitExtra = 76;

double clampColumnWidth(double width) =>
    width.clamp(kColumnMinWidth, kColumnMaxWidth).toDouble();

/// A folder's rows as the columns show them: folders, then files, in the
/// order the database gave them.
List<ArDriveDataTableItem> columnItemsFrom(
  FolderWithContents contents, {
  required bool isOwner,
}) {
  var index = 0;
  return [
    for (final folder in contents.subfolders)
      DriveDataTableItemMapper.fromFolderEntry(folder, index++, isOwner),
    for (final file in contents.files)
      DriveDataTableItemMapper.toFileDataTableItem(file, index++, isOwner),
  ];
}

/// The folders that have a column: the root, then each folder down to the
/// current one. [pathIds] is the breadcrumb trail below the root. It is built
/// a moment after a folder opens, so until it ends at [currentId] the view
/// shows the current folder directly under the root rather than a path to
/// somewhere else.
List<String> columnFolderIds({
  required String rootId,
  required String currentId,
  required List<String> pathIds,
}) {
  final ids = [rootId, ...pathIds];
  if (ids.last == currentId) return ids;
  return currentId == rootId ? [rootId] : [rootId, currentId];
}

/// The folder an item sits in; null for the drive itself.
String? parentFolderOf(ArDriveDataTableItem item) => switch (item) {
      FolderDataTableItem(:final parentFolderId) => parentFolderId,
      FileDataTableItem(:final parentFolderId) => parentFolderId,
      _ => null,
    };

/// The ids drawn as selected: what is chosen, and, when nothing chosen sits
/// in the deepest column, the folder that column shows, so the row that
/// opened it reads as chosen as it does in Finder.
Set<String> strongIdsFor({
  required List<ArDriveDataTableItem> multiSelected,
  required ArDriveDataTableItem? selected,
  required String deepestFolderId,
}) {
  final chosen = multiSelected.isNotEmpty
      ? multiSelected
      : [if (selected != null) selected];
  final ids = {for (final item in chosen) item.id};
  final inDeepest = chosen.any((i) => parentFolderOf(i) == deepestFolderId);
  if (!inDeepest) ids.add(deepestFolderId);
  return ids;
}

/// The end a file name keeps whole: its extension, when it has a real one,
/// which is a dot and one to five letters or digits at the very end. Folders
/// have none, and `Music.x_logo` is not an extension.
String realExtensionOf(String name, {required bool isFile}) {
  if (!isFile) return '';
  final match = RegExp(r'\.[A-Za-z0-9]{1,5}$').firstMatch(name);
  // A dot at the very start is a hidden file's name, not an extension.
  return match == null || match.start == 0 ? '' : match.group(0)!;
}

/// [name] cut in one place, in the middle, to fit [maxWidth] as [measure]
/// draws it: whole when it fits, otherwise as much of its start and its end
/// as fit around a single `…`, the end always carrying a real extension. It
/// is never cut inside a grapheme (an emoji stays one piece).
///
/// The `…` is part of the returned string rather than left to the engine's
/// text overflow, which does not fall back to another font for it: the app's
/// font has no `…`, and the engine's own one drew as a gap.
String fitNameMiddle(
  String name, {
  required bool isFile,
  required double maxWidth,
  required double Function(String) measure,
}) {
  if (measure(name) <= maxWidth) return name;
  final pieces = name.characters.toList();
  final extension = realExtensionOf(name, isFile: isFile);
  final extensionCount = extension.characters.length;
  final stemCount = pieces.length - extensionCount;

  String build(int kept) {
    final tailBody = kept ~/ 3;
    final headCount = kept - tailBody;
    return '${pieces.take(headCount).join()}…'
        '${pieces.sublist(stemCount - tailBody, stemCount).join()}$extension';
  }

  // The most that can be kept and still be a cut at all.
  var low = 0;
  var high = stemCount - 1;
  if (high < 0) return '…$extension';
  while (low < high) {
    final mid = (low + high + 1) ~/ 2;
    if (measure(build(mid)) <= maxWidth) {
      low = mid;
    } else {
      high = mid - 1;
    }
  }
  return build(low);
}

/// Type to select: letters typed close together make one search, a pause
/// starts another. Time is given, so a test does not wait for it.
class TypeToSelect {
  TypeToSelect({this.pause = const Duration(milliseconds: 800)});

  final Duration pause;
  String _typed = '';
  DateTime? _at;

  /// Adds [character] and returns the index of the first name that starts
  /// with what has been typed, or null for none.
  int? type(String character, List<String> names, DateTime now) {
    final last = _at;
    if (last == null || now.difference(last) > pause) _typed = '';
    _at = now;
    _typed += character.toLowerCase();
    final index = names.indexWhere((n) => n.toLowerCase().startsWith(_typed));
    return index < 0 ? null : index;
  }

  void reset() {
    _typed = '';
    _at = null;
  }

  String get typed => _typed;
}

/// The width of each column of a drive, kept on this device: a list by
/// depth, with 0 where a column was never resized.
class ColumnWidthsStore {
  const ColumnWidthsStore(this._store);

  final KeyValueStore _store;

  static String keyFor(String driveId) => 'drive_detail_column_widths_$driveId';

  Future<Map<int, double>> read(String driveId) async {
    try {
      final stored = await _store.getString(keyFor(driveId));
      if (stored == null) return {};
      final list = jsonDecode(stored);
      if (list is! List) return {};
      return {
        for (var i = 0; i < list.length; i++)
          if (list[i] is num && list[i] > 0)
            i: clampColumnWidth((list[i] as num).toDouble()),
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> write(String driveId, Map<int, double> widths) async {
    try {
      if (widths.isEmpty) {
        await _store.remove(keyFor(driveId));
        return;
      }
      final last = widths.keys.reduce((a, b) => a > b ? a : b);
      await _store.putString(
        keyFor(driveId),
        jsonEncode([
          for (var i = 0; i <= last; i++) widths[i]?.round() ?? 0,
        ]),
      );
    } catch (_) {
      // The widths still apply; they are just not remembered.
    }
  }
}
