@TestOn('vm')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/core/crypto/stored_encoding.dart';
import 'package:ardrive/models/daos/drive_dao/drive_dao.dart';
import 'package:ardrive_crypto/ardrive_crypto.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:ardrive_uploader/ardrive_uploader.dart';
import 'package:ardrive_uploader/src/data_bundler.dart' hide deriveFileKey;
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart';
import 'package:cryptography/cryptography.dart' hide Cipher;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockDriveDao extends Mock implements DriveDao {}

class _MockAppInfoServices extends Mock implements AppInfoServices {}

/// A private file written by the real uploader with "Compress text and code"
/// on, then read the way the app reads one: decrypt with the key [FileKeys]
/// gives, then [decodeStoredData].
void main() {
  test('prepare, decrypt with FileKeys, decode: the original comes back',
      () async {
    final original = Uint8List.fromList(
      utf8.encode('function hello() { return "hello hello"; }\n' * 500),
    );
    final wallet = await Wallet.generate();
    final appInfo = _MockAppInfoServices();
    when(() => appInfo.appInfo).thenReturn(AppInfo(
      version: '3.0.0',
      platform: 'FlutterTest',
      arfsVersion: '0.15',
      appName: 'ardrive',
    ));
    when(() => appInfo.loadAppInfo()).thenAnswer((_) async {});
    final generator = ARFSUploadMetadataGenerator(
      tagsGenerator: ARFSTagsGenerator(appInfoServices: appInfo),
    );

    final driveKey = SecretKey(List<int>.generate(32, (i) => 255 - i));
    final file = await IOFile.fromData(
      original,
      name: 'app.js',
      lastModifiedDate: DateTime(2026, 11, 30),
    );
    final metadata = await generator.generateMetadata(
      file,
      arguments: ARFSUploadMetadataArgs(
        isPrivate: true,
        type: UploadType.turbo,
        driveId: 'drive-id',
        parentFolderId: 'folder-id',
        compressDeployment: true,
      ),
    ) as ARFSFileUploadMetadata;
    final preparation = await prepareDataItems(
      file: file,
      metadata: metadata,
      wallet: wallet,
      driveKey: driveKey,
      addThumbnail: false,
    );

    // The ciphertext as stored: the tail of the signed data item.
    final signed = preparation.dataSignedDataItemResult!;
    final item = <int>[];
    await for (final chunk in signed.streamGenerator()) {
      item.addAll(chunk);
    }
    final ciphertext =
        Uint8List.fromList(item.sublist(item.length - signed.dataSize));
    String tagValue(String name) =>
        metadata.getDataTags().singleWhere((t) => t.name == name).value;
    expect(tagValue('Cipher'), 'AES256-GCM');
    expect(ciphertext.length, lessThan(original.length));

    // The key the app gives a reader of this file, derived by the app's own
    // crypto package, not by the writer under test.
    final fileKey = await deriveFileKey(driveKey, metadata.id);
    final keys = FileKeys(driveDao: _MockDriveDao())
      ..usePageKeys(
        'drive-id',
        {metadata.id: Uint8List.fromList(await fileKey.extractBytes())},
      );
    final key = await keys.keyFor(
      driveId: 'drive-id',
      fileId: metadata.id,
      cipherKey: null,
    );

    final decrypted = await decryptTransactionData(
      tagValue('Cipher'),
      tagValue('Cipher-IV'),
      ciphertext,
      key!,
    );
    // Still gzip after decrypting, and the metadata says so.
    expect(decrypted.length, lessThan(original.length));
    final declared = metadata.toJson()['dataContentEncoding'] as String?;
    expect(declared, 'gzip');

    final decoded = decodeStoredData(
      decrypted,
      declared: declared,
      size: metadata.toJson()['size'] as int,
    );
    expect(decoded, original);
    expect(
      () => decodeStoredData(
        decrypted,
        declared: declared,
        size: original.length - 1,
      ),
      throwsA(isA<StoredEncodingException>()),
    );
    // Without the field a reader would hand over the gzip: the field matters.
    expect(decodeStoredData(decrypted, declared: null, size: original.length),
        isNot(original));
    // Keep the unused import honest.
    expect(decodeBase64ToBytes(tagValue('Cipher-IV')), hasLength(12));
  });
}
