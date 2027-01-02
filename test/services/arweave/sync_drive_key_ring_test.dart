import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/sync/domain/models/drive_entity_history.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:artemis/artemis.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/mocks.dart';

class _MockArtemisClient extends Mock implements ArtemisClient {}

class _MockArweaveApi extends Mock implements ArweaveApi {}

/// Once a drive's password has changed, sync opens each entity with the key
/// its `Drive-Key-Id` names, then the rest of the ring, and records which
/// key opened it (docs/ArweaveFS.md, "Drive key versions").
void main() {
  const driveId = 'a1b2c3d4-0000-4000-8000-000000000001';
  const ownerAddress = 'owner-address';
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  const keyId2 = '7c1d2e3f-4a5b-4c6d-8e7f-901234567890';
  const fileId = 'f0e1d2c3-b4a5-4968-8776-655443322110';

  final original = List<int>.filled(32, 1);
  final key1 = List<int>.filled(32, 2);
  final key2 = List<int>.filled(32, 3);
  final iv = List<int>.filled(12, 3);

  late _MockArweaveApi api;
  late ArweaveService arweave;
  late Map<String, Uint8List> bodies;

  final ring = DriveKeyRing.stored(
    current: DriveKeyVersion(keyId1, key1),
    earlier: [DriveKeyVersion(originalDriveKeyId, original)],
  );

  DriveEntityHistoryTransactionModel tx(
    String id, {
    required String type,
    String? driveKeyId,
    String cipher = 'AES256-GCM',
    List<int>? cipherIv,
  }) =>
      DriveEntityHistoryTransactionModel(
        transactionCommonMixin:
            DriveEntityHistory$Query$TransactionConnection$TransactionEdge$Transaction
                .fromJson({
          'id': id,
          'owner': {'address': ownerAddress},
          'bundledIn': null,
          'tags': <dynamic>[
            {'name': EntityTag.arFs, 'value': '0.15'},
            {'name': EntityTag.entityType, 'value': type},
            {'name': EntityTag.driveId, 'value': driveId},
            if (type == EntityTypeTag.folder)
              {'name': EntityTag.folderId, 'value': 'folder-$id'},
            if (type == EntityTypeTag.file) ...[
              {'name': EntityTag.fileId, 'value': fileId},
              {'name': EntityTag.parentFolderId, 'value': 'root'},
            ],
            {'name': EntityTag.cipher, 'value': cipher},
            {
              'name': EntityTag.cipherIv,
              'value': base64Url.encode(cipherIv ?? iv)
            },
            {'name': EntityTag.unixTime, 'value': '1700000000'},
            if (driveKeyId != null)
              {'name': driveKeyIdTag, 'value': driveKeyId},
          ],
          'block': {'height': 100, 'timestamp': 1700000000},
        }),
        cursor: 'cursor-$id',
      );

  Future<Uint8List> seal(Map<String, dynamic> json, SecretKey key) async {
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode(json)),
      secretKey: key,
      nonce: iv,
    );
    return Uint8List.fromList(box.concatenation(nonce: false));
  }

  /// Sealed the way ArDrive web 2.15.0 to 2.19.1 wrote folder metadata:
  /// AES256-CTR with a 12-byte nonce. Returns the nonce.
  Future<List<int>> ctrFolderUnder(String id, List<int> driveKey) async {
    final nonce = List<int>.generate(12, (i) => i * 17 + 3);
    final box = await AesCtr.with256bits(macAlgorithm: MacAlgorithm.empty)
        .encrypt(utf8.encode(jsonEncode({'name': id})),
            secretKey: SecretKey(driveKey), nonce: nonce);
    bodies[id] = Uint8List.fromList(box.cipherText);
    return nonce;
  }

  Future<SecretKey> fileKeyOf(List<int> driveKey) =>
      ArDriveCrypto().deriveFileKey(SecretKey(driveKey), fileId);

  Future<void> folderUnder(String id, List<int> driveKey) async =>
      bodies[id] = await seal({'name': id}, SecretKey(driveKey));

  Future<void> fileUnder(String id, List<int> driveKey,
          {String? dataKey}) async =>
      bodies[id] = await seal({
        'name': id,
        'size': 1,
        'lastModifiedDate': 1700000000000,
        'dataTxId': 'data-$id',
        'dataContentType': 'text/plain',
        if (dataKey != null) 'dataKey': dataKey,
      }, await fileKeyOf(driveKey));

  Future<DriveEntityHistory> parse(
    List<DriveEntityHistoryTransactionModel> txs, {
    DriveKeyRing? withRing,
  }) =>
      arweave.createDriveEntityHistoryFromTransactions(
        txs,
        SecretKey(key1),
        0,
        driveId: driveId,
        ownerAddress: ownerAddress,
        ring: withRing,
      );

  Map<String, Entity> byTxId(DriveEntityHistory history) => {
        for (final e in history.blockHistory.expand((b) => b.entities))
          if (e != null) e.txId: e,
      };

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final configService = MockConfigService();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      maxConcurrentDataFetches: 3,
    ));
    bodies = {};
    api = _MockArweaveApi();
    when(() => api.gatewayUrl).thenReturn(Uri.parse('https://example.test'));
    when(() => api.getSandboxedTx(any())).thenAnswer((i) async {
      final id = i.positionalArguments.first as String;
      return Response.bytes(bodies[id]!, 200);
    });
    arweave = ArweaveService(
      Arweave(api: api),
      ArDriveCrypto(),
      MockDriveDao(),
      configService,
      artemisClient: _MockArtemisClient(),
    );
  });

  test('each entity opens with its own key and records which', () async {
    await folderUnder('before', original);
    await folderUnder('after', key1);

    final history = await parse([
      tx('before', type: EntityTypeTag.folder),
      tx('after', type: EntityTypeTag.folder, driveKeyId: keyId1),
    ], withRing: ring);

    final entities = byTxId(history);
    expect(entities.keys, unorderedEquals(['before', 'after']));
    expect(entities['before']!.driveKeyId, isNull);
    expect(entities['after']!.driveKeyId, keyId1);
    expect(history.unopenedKeyedTxIds, isEmpty);
  });

  test('a tag naming the wrong key is a hint: the key that opens it counts',
      () async {
    await folderUnder('mislabelled', original);

    final history = await parse([
      tx('mislabelled', type: EntityTypeTag.folder, driveKeyId: keyId1),
    ], withRing: ring);

    expect(byTxId(history)['mislabelled']!.driveKeyId, isNull);
  });

  test('without a ring, only the key given is tried, as before', () async {
    await folderUnder('before', original);
    await folderUnder('after', key1);

    final history = await parse([
      tx('before', type: EntityTypeTag.folder),
      tx('after', type: EntityTypeTag.folder, driveKeyId: keyId1),
    ]);

    expect(byTxId(history).keys, ['after']);
  });

  test('one under a key the ring lacks is still held for it', () async {
    await folderUnder('later', key2);

    final history = await parse([
      tx('later', type: EntityTypeTag.folder, driveKeyId: keyId2),
    ], withRing: ring);

    expect(history.unopenedKeyedTxIds, ['later']);
  });

  group('a file whose data is under an earlier key', () {
    test('its dataKey is matched to the key that makes it', () async {
      final dataKey = base64Url
          .encode(await (await fileKeyOf(original)).extractBytes())
          .replaceAll('=', '');
      await fileUnder('renamed', key1, dataKey: dataKey);

      final history = await parse([
        tx('renamed', type: EntityTypeTag.file, driveKeyId: keyId1),
      ], withRing: ring);

      final file = byTxId(history)['renamed'] as FileEntity;
      expect(file.driveKeyId, keyId1);
      expect(file.dataDriveKeyId, originalDriveKeyId);
      // A key, never custom metadata.
      expect(file.customJsonMetadata?.containsKey('dataKey') ?? false, isFalse);
    });

    test('a dataKey no key on the ring makes is unmatched', () async {
      await fileUnder('stray', key1,
          dataKey: base64Url.encode(List.filled(32, 7)).replaceAll('=', ''));

      final history = await parse([
        tx('stray', type: EntityTypeTag.file, driveKeyId: keyId1),
      ], withRing: ring);

      expect((byTxId(history)['stray'] as FileEntity).dataDriveKeyId,
          FileEntity.dataKeyUnmatched);
    });

    // No ring loaded: the key given is the drive's one key, so a dataKey
    // it makes is matched, and one it doesn't stays unmatched.
    test('without a ring, a dataKey of the key given is matched to it',
        () async {
      final dataKey = base64Url
          .encode(await (await fileKeyOf(key1)).extractBytes())
          .replaceAll('=', '');
      await fileUnder('own', key1, dataKey: dataKey);
      await fileUnder('stray', key1,
          dataKey: base64Url.encode(List.filled(32, 7)).replaceAll('=', ''));

      final history = await parse([
        tx('own', type: EntityTypeTag.file),
        tx('stray', type: EntityTypeTag.file),
      ]);

      final files = byTxId(history);
      expect((files['own'] as FileEntity).dataDriveKeyId, originalDriveKeyId);
      expect((files['stray'] as FileEntity).dataDriveKeyId,
          FileEntity.dataKeyUnmatched);
    });

    test('no dataKey: the data is under the key of the metadata', () async {
      await fileUnder('plain', key1);

      final history = await parse([
        tx('plain', type: EntityTypeTag.file, driveKeyId: keyId1),
      ], withRing: ring);

      final file = byTxId(history)['plain'] as FileEntity;
      expect(file.driveKeyId, keyId1);
      expect(file.dataDriveKeyId, isNull);
    });
  });

  group('folder metadata written as AES256-CTR (2023)', () {
    test('opens with the original key', () async {
      final nonce = await ctrFolderUnder('legacy', original);

      final history = await parse([
        tx('legacy',
            type: EntityTypeTag.folder, cipher: 'AES256-CTR', cipherIv: nonce),
      ], withRing: ring);

      expect((byTxId(history)['legacy'] as FolderEntity?)?.name, 'legacy');
    });

    test(
        'opens with the original key after the key a gateway-added hint '
        'names fails', () async {
      final nonce = await ctrFolderUnder('legacy', original);

      final history = await parse([
        tx('legacy',
            type: EntityTypeTag.folder,
            driveKeyId: keyId1,
            cipher: 'AES256-CTR',
            cipherIv: nonce),
      ], withRing: ring);

      final legacy = byTxId(history)['legacy'];
      expect((legacy as FolderEntity?)?.name, 'legacy');
      // The original key: recorded as no key id.
      expect(legacy?.driveKeyId, isNull);
      expect(history.unopenedKeyedTxIds, isEmpty);
    });

    test(
        'a GCM entity a gateway relabels CTR opens under no key, and does not '
        'hold the drive, though it names a key', () async {
      await folderUnder('relabelled', key1);

      final history = await parse([
        tx('relabelled',
            type: EntityTypeTag.folder,
            driveKeyId: keyId1,
            cipher: 'AES256-CTR'),
      ], withRing: ring);

      expect(byTxId(history), isEmpty);
      expect(history.unopenedKeyedTxIds, isEmpty);
      expect(history.lowestUnopenedKeyedHeight, isNull);
    });
  });
}
