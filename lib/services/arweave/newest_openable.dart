import 'package:ardrive/entities/entities.dart';

/// Opens [candidates], newest first, and returns the first that [open]
/// parses, or null when none on this page does.
///
/// After a drive's password changes, a link made before it holds a key that
/// opens only what was written before: the file's newest revisions are
/// under the newer key. The link still opens the newest revision its key
/// can open (docs/ArweaveFS.md, "Drive key versions").
///
/// A candidate [open] can't parse is skipped. One whose key was rejected
/// also skips every later one whose `Drive-Key-Id` ([keyIdOf]; none counts
/// as one key) is the same: that key fails on them too, and each try is a
/// gateway read. [tried] carries those key ids from one page to the next.
/// A damaged candidate skips only itself.
Future<T?> openNewest<C, T>(
  Iterable<C> candidates, {
  required String? Function(C) keyIdOf,
  required Future<T> Function(C) open,
  required Set<String?> tried,
  void Function(EntityTransactionParseException)? onSkipped,
}) async {
  for (final candidate in candidates) {
    final keyId = keyIdOf(candidate)?.toLowerCase();
    if (tried.contains(keyId)) continue;
    try {
      return await open(candidate);
    } on EntityTransactionParseException catch (e) {
      if (e.keyRejected) tried.add(keyId);
      onSkipped?.call(e);
    }
  }
  return null;
}
