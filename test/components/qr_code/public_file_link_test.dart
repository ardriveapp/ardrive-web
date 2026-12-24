import 'package:ardrive/components/qr_code/public_file_link.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the file link is the gateway and the data transaction', () {
    expect(
      publicFileLink('https://ardrive.net', 'abc123'),
      'https://ardrive.net/abc123',
    );
  });

  test('a gateway with a trailing slash does not double it', () {
    expect(
      publicFileLink('https://ardrive.net/', 'abc123'),
      'https://ardrive.net/abc123',
    );
  });
}
