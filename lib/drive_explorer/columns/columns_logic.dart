import 'dart:convert';

import 'package:ardrive/models/models.dart';
import 'package:ardrive/pages/drive_detail/models/data_table_item.dart';
import 'package:ardrive/utils/key_value_store.dart';

/// What a column's width may be, and starts as.
const double kColumnMinWidth = 160;
const double kColumnMaxWidth = 480;
const double kColumnDefaultWidth = 220;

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

/// A name split for middle truncation: [head] is cut with an ellipsis when
/// the row is narrow, [tail] is always shown, so `alfama-sunrise…-02.jpg`
/// still says which photo it is. A short name is all [head].
({String head, String tail}) splitNameForMiddle(String name) {
  if (name.length <= 22) return (head: name, tail: '');
  final withExtension = RegExp(r'^(.*?)(.{0,10}\.[^.]+)$').firstMatch(name);
  if (withExtension != null && withExtension.group(1)!.isNotEmpty) {
    return (head: withExtension.group(1)!, tail: withExtension.group(2)!);
  }
  final cut = name.length - 8;
  return (head: name.substring(0, cut), tail: name.substring(cut));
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
