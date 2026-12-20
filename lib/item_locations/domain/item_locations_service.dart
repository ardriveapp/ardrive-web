import 'package:ardrive/item_locations/data/item_locations_store.dart';
import 'package:ardrive/item_locations/data/item_locator.dart';
import 'package:ardrive/utils/logger.dart';

/// How a drive's locating went: how many of its items have a record now, and
/// how many still have none (too new to find, or not found at all).
class ItemLocationsProgress {
  const ItemLocationsProgress({required this.located, required this.missing});

  final int located;
  final int missing;

  int get total => located + missing;
}

/// Finds and records where a drive's items live.
///
/// docs/drive-state/ITEM_LOCATIONS.md, section 3. Used after a sync, in the
/// background, and by Create snapshot before it exports, which waits for it.
class ItemLocationsService {
  ItemLocationsService({
    required ItemLocationsStore store,
    required ItemLocator Function({required bool background}) locator,
  })  : _store = store,
        _locator = locator;

  final ItemLocationsStore _store;

  /// A locator for one pass: the background pass reads fewer bundles at
  /// once than a step someone is waiting on.
  final ItemLocator Function({required bool background}) _locator;

  /// Items already asked for in this session and not found, so the
  /// background pass doesn't ask again after every sync. Create snapshot
  /// asks again regardless.
  final _notFound = <String>{};

  /// Locates [driveId]'s items that have no record and records what it
  /// finds. [onProgress] counts the bundles read; [isCanceled] stops it
  /// between bundles, keeping what was found by then.
  Future<ItemLocationsProgress> locateDrive(
    String driveId, {
    /// The pass after a sync: fewer bundles at once, and items already
    /// asked for in this session and not found aren't asked for again.
    bool background = false,
    void Function(int done, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    final items = await _store.itemsOf(driveId);
    final held = await _store.recordsFor(items.keys.toSet());
    final wanted = <String, String?>{
      for (final entry in items.entries)
        if (!held.containsKey(entry.key) &&
            (!background || !_notFound.contains(entry.key)))
          entry.key: entry.value,
    };
    if (wanted.isEmpty) {
      return ItemLocationsProgress(
        located: held.length,
        missing: items.length - held.length,
      );
    }

    final found = await _locator(background: background).locate(
      wanted.keys.toSet(),
      bundledIn: {
        for (final entry in wanted.entries)
          if (entry.value != null) entry.key: entry.value!,
      },
      onProgress: onProgress,
      isCanceled: isCanceled,
    );
    await _store.save(found);

    final foundIds = {for (final l in found) l.id};
    if (!(isCanceled?.call() ?? false)) {
      _notFound.addAll(wanted.keys.where((id) => !foundIds.contains(id)));
    }
    _notFound.removeAll(foundIds);
    logger.d('Located ${found.length} of ${wanted.length} items in a drive');

    final located = held.length + found.length;
    return ItemLocationsProgress(
      located: located,
      missing: items.length - located,
    );
  }
}
