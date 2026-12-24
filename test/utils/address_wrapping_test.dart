import 'package:ardrive/utils/address_wrapping.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an address breaks after a dot, never at a hyphen', () {
    final wrapped = wrapAddressAtParts('blog_ardrive-e2e-1.ar.io');

    expect(wrapped, 'blog_ardrive-\u2060e2e-\u20601.\u200Bar.\u200Bio');
    // Invisible: the same text once the marks are gone.
    expect(wrapped.replaceAll(RegExp('[\u2060\u200B]'), ''),
        'blog_ardrive-e2e-1.ar.io');
  });

  test('a shortened ID stays whole', () {
    expect(wrapAddressAtParts('ardrive.net/abc\u2026xyz'),
        'ardrive.\u200Bnet/\u200Babc\u2060\u2026\u2060xyz');
    // The three dots web page links shorten with.
    expect(wrapAddressAtParts('ardrive.net/abc...xyz'),
        'ardrive.\u200Bnet/\u200Babc\u2060.\u2060.\u2060.\u2060xyz');
  });

  test('a link breaks after a slash, even before a digit, never in "//"', () {
    expect(
        wrapAddressAtParts('ardrive.net/1abc'), 'ardrive.\u200Bnet/\u200B1abc');
    expect(wrapAddressAtParts('a//b'), 'a//b');
  });
}
