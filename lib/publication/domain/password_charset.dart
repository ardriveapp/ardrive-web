import 'package:ardrive/publication/domain/unicode_assigned_15_1.dart';

/// Whether every code point of [password] is one Unicode 15.1 assigned.
///
/// A password is normalised to NFC before it makes a key. Unicode's stability
/// policy fixes the normalisation of every character assigned by 15.1 for
/// ever, but a newer Unicode may compose characters it assigned later (for
/// example U+113C2 U+113C2), which an older runtime leaves alone: the same
/// password would make different keys on different runtimes. A writer refuses
/// such a password (docs/ArweaveFS.md, "Unicode version"). The table is
/// checked in, since the browser's own Unicode version varies.
bool isAssignedInUnicode151(String password) {
  for (final rune in password.runes) {
    if (!_assigned(rune)) return false;
  }
  return true;
}

bool _assigned(int rune) {
  var low = 0;
  var high = unicode151Assigned.length ~/ 2 - 1;
  while (low <= high) {
    final mid = (low + high) >> 1;
    if (rune < unicode151Assigned[mid * 2]) {
      high = mid - 1;
    } else if (rune > unicode151Assigned[mid * 2 + 1]) {
      low = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}
