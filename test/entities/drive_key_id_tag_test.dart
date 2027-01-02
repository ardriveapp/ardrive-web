import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:test/test.dart';

/// A write names the key it is under with `Drive-Key-Id`, from the entity's
/// own field and never from a stored tag (docs/ArweaveFS.md, "Drive key
/// versions").
void main() {
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  const staleId = '7c1d2e3f-4a5b-4c6d-8e7f-901234567890';
  final key = SecretKey(List.filled(32, 3));

  setUp(() => PackageInfo.setMockInitialValues(
        appName: 'ardrive',
        packageName: 'ardrive',
        version: '3.0.0',
        buildNumber: '1',
        buildSignature: '',
      ));

  FolderEntity folder({String? driveKeyId}) =>
      FolderEntity(id: 'f', driveId: 'd', name: 'Plans', parentFolderId: 'r')
        ..driveKeyId = driveKeyId
        // As a row stored before the tag was reserved could hold it.
        ..customGqlTags = [Tag(driveKeyIdTag, staleId), Tag('Kept', 'yes')];

  List<String> keyIdTags(TransactionBase tx) => [
        for (final t in tx.tags)
          if (decodeBase64ToString(t.name) == driveKeyIdTag)
            decodeBase64ToString(t.value),
      ];

  bool hasTag(TransactionBase tx, String name) =>
      tx.tags.any((t) => decodeBase64ToString(t.name) == name);

  test('an encrypted write under a later key names it, once', () async {
    final item = await folder(driveKeyId: keyId1).asDataItem(key);
    final tx = await folder(driveKeyId: keyId1).asTransaction(key: key);

    expect(keyIdTags(item), [keyId1]);
    expect(keyIdTags(tx), [keyId1]);
    // Other custom tags still travel.
    expect(hasTag(item, 'Kept'), isTrue);
    expect(hasTag(tx, 'Kept'), isTrue);
  });

  test('under the original key: no tag, and the stored one is dropped',
      () async {
    expect(keyIdTags(await folder().asDataItem(key)), isEmpty);
    expect(keyIdTags(await folder().asTransaction(key: key)), isEmpty);
  });

  test('a public write never carries one', () async {
    expect(
        keyIdTags(await folder(driveKeyId: keyId1).asDataItem(null)), isEmpty);
  });

  test('a stored tag is never kept as custom metadata', () {
    final custom = EntityWithCustomMetadata.getCustomGqlTags(
        folder(), [Tag(driveKeyIdTag, staleId), Tag('Kept', 'yes')]);

    expect(custom.map((t) => t.name), ['Kept']);
  });
}
