import 'package:ardrive/publication/domain/password_charset.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('characters assigned by Unicode 15.1 are accepted', () {
    for (final password in [
      'correct horse battery staple',
      'pässwörd ✓',
      'パスワード',
      '\u{1F600}', // emoji, 6.1
      '\u{2FA1D}', // the last CJK compatibility ideograph
      '\u{31350}', // CJK Extension H, added in 15.0
      '\u{2EBF0}', // CJK Extension I, added in 15.1
    ]) {
      expect(isAssignedInUnicode151(password), isTrue, reason: password);
    }
  });

  test('a character assigned after 15.1 is refused (shared vector)', () {
    // Unicode 16 composes U+113C2 U+113C2 to U+113C5; 15.1 leaves the pair
    // alone, so two runtimes would derive different keys.
    expect(isAssignedInUnicode151('\u{113C2}\u{113C2}'), isFalse);
    expect(isAssignedInUnicode151('ok \u{113C2}'), isFalse);
  });

  test('an unassigned code point is refused', () {
    expect(isAssignedInUnicode151('a\u{D7A4}b'), isFalse);
    expect(isAssignedInUnicode151('\u{E0080}'), isFalse);
  });
}
