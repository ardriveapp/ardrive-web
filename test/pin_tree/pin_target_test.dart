import 'package:ardrive/pin_tree/domain/pin_target.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const drive = '89ba1239-d576-4060-9c44-d263bc73d888';
  const folder = 'cdc1bf6d-2a15-4c58-967a-7f3d043777b9';
  const tx = 'v4qLhdjKPB8oOHy6xZw_hjfSGVT6EdJcv1es35uL72E';

  test('a bare ID, of a kind the network decides', () {
    expect(PinInput.parse(drive), const PinUuid(drive));
    expect(PinInput.parse('  ${drive.toUpperCase()}\n'), const PinUuid(drive));
  });

  test('a transaction ID', () {
    expect(PinInput.parse(tx), const PinTransaction(tx));
  });

  test('app links', () {
    expect(PinInput.parse('https://app.ardrive.io/#/drives/$drive'),
        const PinUuid(drive));
    expect(
        PinInput.parse(
            'https://app.ardrive.io/#/drives/$drive/folders/$folder'),
        const PinFolder(drive, folder));
    expect(PinInput.parse('https://app.ardrive.io/#/file/$folder/view'),
        const PinUuid(folder));
    expect(PinInput.parse('https://app.ardrive.io/#/view/$tx'),
        const PinTransaction(tx));
    // Path routed, and with a query or a key after it.
    expect(PinInput.parse('https://staging.ardrive.io/drives/$drive?x=1'),
        const PinUuid(drive));
    expect(PinInput.parse('https://app.ardrive.io/#/file/$folder/view?k=abc'),
        const PinUuid(folder));
  });

  test('a gateway link', () {
    expect(PinInput.parse('https://arweave.net/$tx'), const PinTransaction(tx));
  });

  test('nothing pinnable', () {
    for (final text in [
      '',
      '   ',
      'hello',
      '89ba1239-d576',
      'https://app.ardrive.io/#/drives',
      'https://example.com/about',
      '$tx!',
    ]) {
      expect(PinInput.parse(text), isNull, reason: text);
    }
  });
}
