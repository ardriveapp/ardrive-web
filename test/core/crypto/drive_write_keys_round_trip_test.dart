import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/sync/domain/models/drive_entity_history.dart';
import 'package:artemis/artemis.dart';
import 'package:arweave/arweave.dart';
import 'package:arweave/utils.dart'
    show decodeBase64ToBytes, decodeBase64ToString;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/mocks.dart';

class _MockArtemisClient extends Mock implements ArtemisClient {}

class _MockArweaveApi extends Mock implements ArweaveApi {}

/// What DriveWriteKeys writes, sync reads back: after a password change an
/// edit lands under the newest key, and a file's contents stay under the key
/// they were uploaded with (docs/ArweaveFS.md, "Drive key versions"; design
/// D5).
void main() {
  const driveId = 'a1b2c3d4-0000-4000-8000-000000000001';
  const ownerAddress = 'owner-address';
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  const fileId = 'f0e1d2c3-b4a5-4968-8776-655443322110';
  const folderId = 'c0ffee00-1111-4222-8333-444455556666';

  final original = List<int>.filled(32, 1);
  final key1 = List<int>.filled(32, 2);
  final ring = DriveKeyRing.stored(
    current: DriveKeyVersion(keyId1, key1),
    earlier: [DriveKeyVersion(originalDriveKeyId, original)],
  );
  final crypto = ArDriveCrypto();

  late ArweaveService arweave;
  late Map<String, Uint8List> bodies;
  late DriveWriteKey writeKey;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'app',
      packageName: 'package',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    final configService = MockConfigService();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      maxConcurrentDataFetches: 3,
    ));
    bodies = {};
    final api = _MockArweaveApi();
    when(() => api.gatewayUrl).thenReturn(Uri.parse('https://example.test'));
    when(() => api.getSandboxedTx(any())).thenAnswer((i) async =>
        Response.bytes(bodies[i.positionalArguments.first as String]!, 200));
    final dao = MockDriveDao();
    when(() => dao.getDriveKeyRing(driveId, profileKey: null))
        .thenAnswer((_) async => ring);
    when(() => dao.attachedDriveKeyRing(driveId, profileKey: null)).thenAnswer(
        (_) async => (privacy: DrivePrivacyTag.private, ring: ring));
    arweave = ArweaveService(
      Arweave(api: api),
      crypto,
      dao,
      configService,
      artemisClient: _MockArtemisClient(),
    );
    writeKey = (await DriveWriteKeys(driveDao: dao, crypto: crypto)
        .forDrive(driveId, profileKey: null))!;
  });

  /// Posts [item] as [txId]: its data and tags, as a gateway serves them.
  DriveEntityHistoryTransactionModel posted(String txId, DataItem item) {
    bodies[txId] = Uint8List.fromList(item.data);
    return DriveEntityHistoryTransactionModel(
      transactionCommonMixin:
          DriveEntityHistory$Query$TransactionConnection$TransactionEdge$Transaction
              .fromJson({
        'id': txId,
        'owner': {'address': ownerAddress},
        'bundledIn': null,
        'tags': [
          for (final tag in item.tags)
            {
              'name': decodeBase64ToString(tag.name),
              'value': decodeBase64ToString(tag.value),
            },
        ],
        'block': {'height': 100, 'timestamp': 1700000000},
      }),
      cursor: 'cursor-$txId',
    );
  }

  Future<Entity> readBack(String txId, DataItem item) async {
    final history = await arweave.createDriveEntityHistoryFromTransactions(
      [posted(txId, item)],
      SecretKey(key1),
      0,
      driveId: driveId,
      ownerAddress: ownerAddress,
      ring: ring,
    );
    return history.blockHistory.expand((b) => b.entities).single!;
  }

  test(
      'a file renamed after the change reads back under the newest key, '
      'and its contents key is the one they were uploaded with', () async {
    final renamed = FileEntity(
      id: fileId,
      driveId: driveId,
      parentFolderId: folderId,
      name: 'renamed.txt',
      size: 1,
      lastModifiedDate: DateTime(2026),
      dataTxId: 'data-tx',
      dataContentType: 'text/plain',
    );
    // Uploaded before the change: no ids on its row.
    final key = await writeKey
        .forFileEdit(renamed, ids: (driveKeyId: null, dataDriveKeyId: null));

    final read =
        await readBack('rename', await renamed.asDataItem(key)) as FileEntity;

    expect(read.name, 'renamed.txt');
    expect(read.driveKeyId, keyId1);
    expect(read.dataDriveKeyId, originalDriveKeyId);
    final contentsKey = await crypto.deriveFileKey(SecretKey(original), fileId);
    // The old contents open with what the new details carry.
    expect(
        decodeBase64ToBytes(read.dataKey!), await contentsKey.extractBytes());
  });

  test('a file uploaded after the change needs no dataKey', () async {
    final upload = FileEntity(
      id: fileId,
      driveId: driveId,
      parentFolderId: folderId,
      name: 'new.txt',
      size: 1,
      lastModifiedDate: DateTime(2026),
      dataTxId: 'data-tx',
      dataContentType: 'text/plain',
    );
    final key = await writeKey.forNewFile(upload);

    final read =
        await readBack('upload', await upload.asDataItem(key)) as FileEntity;

    expect(read.driveKeyId, keyId1);
    expect(read.dataDriveKeyId, isNull);
  });

  test('a folder moved after the change reads back under the newest key',
      () async {
    final folder = FolderEntity(
      id: folderId,
      driveId: driveId,
      parentFolderId: 'root',
      name: 'moved',
    );
    final key = writeKey.forDriveOrFolder(folder);

    final read = await readBack('move', await folder.asDataItem(key));

    expect((read as FolderEntity).name, 'moved');
    expect(read.driveKeyId, keyId1);
  });
}
