import 'package:ardrive/utils/address_wrapping.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an address breaks after a dot, never at a hyphen', () {
    final wrapped = wrapAddressAtParts('blog_ardrive-e2e-1.ar.io');

    expect(wrapped, 'blog_ardrive-⁠e2e-⁠1.​ar.​io');
    // Invisible: the same text once the marks are gone.
    expect(wrapped.replaceAll(RegExp('[⁠​]'), ''),
        'blog_ardrive-e2e-1.ar.io');
  });
}
