@TestOn('browser')
library;

import 'dart:typed_data';

import 'package:ardrive_crypto/ardrive_crypto.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:flutter_test/flutter_test.dart';

import '../../publication/fixtures/uploader/uploader_ctr_case.dart';

/// AES-CTR bytes the uploader's pipeline wrote (see
/// packages/ardrive_crypto/test/uploader_byte_fixtures_test.dart), opened by
/// the real WebCrypto-backed [AesCtrStream]. The VM test cannot load the
/// native WebCrypto library, so the real implementation is checked here, in
/// the browser, where it is the platform's own.
void main() {
  test('the real AesCtrStream opens the uploader CTR fixture', () async {
    final key = utils.decodeBase64ToBytes(uploaderFixtureKey);
    final iv = utils.decodeBase64ToBytes(uploaderCtrCaseIv);
    final ciphertext = utils.decodeBase64ToBytes(uploaderCtrCaseCiphertext);
    expect(iv.length, 12);

    final stream = await AesCtrStream.fromKeyData(key);
    final res = await stream.decryptStream(
      iv,
      Stream.value(ciphertext),
      ciphertext.length,
    );
    final builder = BytesBuilder();
    await for (final chunk in res.stream) {
      builder.add(chunk);
    }

    // The fixture's "ramp" plaintext.
    final expected = Uint8List.fromList(
      List<int>.generate(
        uploaderCtrCaseSize,
        (i) => (i * 7 + (i >> 8)) & 0xff,
      ),
    );
    expect(builder.takeBytes(), expected);
  });
}
