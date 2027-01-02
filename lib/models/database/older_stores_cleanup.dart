import 'package:ardrive/utils/logger.dart';

/// The older stores a database was moved out of, deleted once this tab owns
/// the database on OPFS (docs/WEB_DATABASE.md §4).
///
/// The move marks [setPending] at once, and it is cleared only once the
/// stores are gone: a start that moved the database but then fell back to
/// IndexedDB (which is still that store) leaves it for the next start that
/// owns the database on OPFS. Never throws; returns whether it deleted.
Future<bool> deleteOlderStoresIfPending({
  required bool ownsOpfsDatabase,
  required bool Function() isPending,
  required void Function(bool pending) setPending,
  required Future<List<String>> Function() deleteStores,
}) async {
  try {
    if (!ownsOpfsDatabase || !isPending()) return false;
    await deleteStores();
    setPending(false);
    return true;
  } catch (e) {
    // Tried again on the next start, and by sign-out.
    logger.w('[web-db] could not delete the store migrated from: $e');
    return false;
  }
}
