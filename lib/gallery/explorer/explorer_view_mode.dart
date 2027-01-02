import 'package:ardrive/utils/key_value_store.dart';

/// How a folder's contents are shown: the table, the photo gallery, or
/// Finder-style columns.
///
/// [columns] is for a wide screen only. A phone has no room for three
/// columns, so it shows a drive saved as columns as the list (see
/// [ExplorerViewModeX.onPhone]).
enum ExplorerViewMode { list, gallery, columns }

extension ExplorerViewModeX on ExplorerViewMode {
  /// The view a phone draws for this mode: columns do not fit, so the list.
  ExplorerViewMode get onPhone =>
      this == ExplorerViewMode.columns ? ExplorerViewMode.list : this;
}

/// Remembers the view per drive, on this device.
///
/// Per drive, so a photo drive opens as a gallery and a work drive as a list.
/// One key per drive in the app's key-value store, next to the explorer's
/// other local choices (columns, rows per page).
class ExplorerViewModeStore {
  const ExplorerViewModeStore(this._store);

  final KeyValueStore _store;

  static String keyFor(String driveId) => 'drive_detail_view_mode_$driveId';

  /// The saved view for [driveId]; the list when none, or an unknown value.
  Future<ExplorerViewMode> read(String driveId) async {
    try {
      final stored = await _store.getString(keyFor(driveId));
      return ExplorerViewMode.values.firstWhere(
        (mode) => mode.name == stored,
        orElse: () => ExplorerViewMode.list,
      );
    } catch (_) {
      return ExplorerViewMode.list;
    }
  }

  /// The view [driveId] was given on this device, or null when none was: for
  /// a drive that opens by a rule (a shared album, a publication's default)
  /// until someone chooses. A choice of the list counts, when it was saved
  /// with [writeChoice].
  Future<ExplorerViewMode?> readSaved(String driveId) async {
    try {
      final stored = await _store.getString(keyFor(driveId));
      for (final mode in ExplorerViewMode.values) {
        if (mode.name == stored) return mode;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Saves [mode] even when it is the list, for a drive whose default is not
  /// the list: forgetting the entry would hand the choice back to the rule.
  Future<void> writeChoice(String driveId, ExplorerViewMode mode) async {
    try {
      await _store.putString(keyFor(driveId), mode.name);
    } catch (_) {
      // The view still switches; it just is not remembered.
    }
  }

  /// A list is the default, so choosing it forgets the entry.
  Future<void> write(String driveId, ExplorerViewMode mode) async {
    try {
      if (mode == ExplorerViewMode.list) {
        await _store.remove(keyFor(driveId));
      } else {
        await _store.putString(keyFor(driveId), mode.name);
      }
    } catch (_) {
      // The view still switches; it just is not remembered.
    }
  }
}
