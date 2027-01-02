import 'package:ardrive/item_locations/data/item_locations_store.dart';
import 'package:ardrive/item_locations/data/item_locator.dart';
import 'package:ardrive/utils/logger.dart';

/// How long after it is made an item missing a location is taken to be
/// waiting to be indexed. Past it, waiting won't place it, so nobody is told.
const kRecentItemWindow = Duration(days: 1);

/// How a drive's locating went: how many of its items have a record now, and
/// how many still have none (too new to find, or not found at all).
class ItemLocationsProgress {
  const ItemLocationsProgress({
    required this.located,
    required this.missing,
    this.recentMissing = 0,
  });

  final int located;
  final int missing;

  /// Of [missing], the items made within [kRecentItemWindow]: most likely
  /// only waiting to be indexed, so a later pass places them. These are the
  /// only ones worth telling someone about. An older item with no location
  /// is a gateway that can't map its bundle, not lost data: it still opens
  /// and travels in every export.
  final int recentMissing;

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
    DateTime Function()? now,
  })  : _store = store,
        _locator = locator,
        _now = now ?? DateTime.now;

  final DateTime Function() _now;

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
        recentMissing: await _recentAmong(
          driveId,
          items.keys.where((id) => !held.containsKey(id)).toSet(),
        ),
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
      recentMissing: await _recentAmong(
        driveId,
        items.keys
            .where((id) => !held.containsKey(id) && !foundIds.contains(id))
            .toSet(),
      ),
    );
  }

  /// How many of [missing] were made within [kRecentItemWindow].
  Future<int> _recentAmong(String driveId, Set<String> missing) async {
    if (missing.isEmpty) return 0;
    final recent = await _store.itemsAddedSince(
      driveId,
      _now().subtract(kRecentItemWindow),
    );
    final count = missing.where(recent.contains).length;
    if (count < missing.length) {
      logger.d('${missing.length - count} older items in a drive have no '
          'location; not reported');
    }
    return count;
  }
}
