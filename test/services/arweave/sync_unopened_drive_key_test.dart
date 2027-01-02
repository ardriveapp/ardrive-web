import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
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

/// After a private drive's password is changed, what is written carries a
/// `Drive-Key-Id` (docs/ArweaveFS.md, "Drive key versions"). A device that
/// has only the earlier key can't open it. That is not a broken entity: the
/// sync has to know, so it can come back to it once the key is here.
void main() {
  const driveId = 'drive-id';
  const ownerAddress = 'owner-address';
  const keyId = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';

  late _MockArweaveApi api;
  late ArweaveService arweave;
  final heldKey = SecretKey(List.filled(32, 1));

  DriveEntityHistoryTransactionModel folderTx(
    String id, {
    String? driveKeyId,
    String type = EntityTypeTag.folder,
    String? cipher = 'AES256-GCM',
    String from = ownerAddress,
    int height = 100,
  }) =>
      DriveEntityHistoryTransactionModel(
        transactionCommonMixin:
            DriveEntityHistory$Query$TransactionConnection$TransactionEdge$Transaction
                .fromJson({
          'id': id,
          'owner': {'address': from},
          'bundledIn': null,
          'tags': <dynamic>[
            {'name': EntityTag.entityType, 'value': type},
            {'name': EntityTag.driveId, 'value': driveId},
            {'name': EntityTag.folderId, 'value': 'folder-$id'},
            if (cipher != null) {'name': EntityTag.cipher, 'value': cipher},
            {
              'name': EntityTag.cipherIv,
              'value': base64Url.encode(List.filled(12, 3)),
            },
            {'name': EntityTag.unixTime, 'value': '1700000000'},
            if (driveKeyId != null)
              {'name': driveKeyIdTag, 'value': driveKeyId},
          ],
          'block': {'height': height, 'timestamp': 1700000000},
        }),
        cursor: 'cursor-$id',
      );

  /// Sealed with a key this device doesn't hold.
  void gatewayReturnsSealedBodies() {
    when(() => api.getSandboxedTx(any())).thenAnswer((_) async =>
        Response.bytes(Uint8List.fromList(List.filled(64, 9)), 200));
  }

  Future<DriveEntityHistory> parse(
          List<DriveEntityHistoryTransactionModel> txs) =>
      arweave.createDriveEntityHistoryFromTransactions(
        txs,
        heldKey,
        0,
        driveId: driveId,
        ownerAddress: ownerAddress,
      );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final configService = MockConfigService();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      maxConcurrentDataFetches: 3,
    ));
    api = _MockArweaveApi();
    when(() => api.gatewayUrl).thenReturn(Uri.parse('https://example.test'));
    arweave = ArweaveService(
      Arweave(api: api),
      ArDriveCrypto(),
      MockDriveDao(),
      configService,
      artemisClient: _MockArtemisClient(),
    );
  });

  test('an entity with a Drive-Key-Id that the key does not open is reported',
      () async {
    gatewayReturnsSealedBodies();

    final history = await parse([
      folderTx('newer', driveKeyId: keyId),
      folderTx('also-newer', driveKeyId: keyId),
    ]);

    expect(history.unopenedKeyedTxIds, ['newer', 'also-newer']);
    expect(history.blockHistory.expand((b) => b.entities), isEmpty);
  });

  test('the lowest block of what did not open is reported', () async {
    gatewayReturnsSealedBodies();

    final history = await parse([
      folderTx('at-120', driveKeyId: keyId, height: 120),
      folderTx('at-80', driveKeyId: keyId, height: 80),
    ]);

    expect(history.lowestUnopenedKeyedHeight, 80);
  });

  test("another wallet's transaction with this drive's tags holds nothing",
      () async {
    gatewayReturnsSealedBodies();

    final history = await parse([
      folderTx('foreign', driveKeyId: keyId, from: 'someone-else', height: 5),
    ]);

    expect(history.unopenedKeyedTxIds, isEmpty);
    expect(history.lowestUnopenedKeyedHeight, isNull);
  });

  test('one without the tag that does not open is only a broken entity',
      () async {
    gatewayReturnsSealedBodies();

    final history = await parse([folderTx('broken')]);

    expect(history.unopenedKeyedTxIds, isEmpty);
  });

  test(
      'one whose tags are broken is a broken entity whatever the key, '
      'not held for another', () async {
    gatewayReturnsSealedBodies();

    final history = await parse([
      folderTx('no-cipher', driveKeyId: keyId, cipher: null),
      folderTx('unknown-cipher', driveKeyId: keyId, cipher: 'AES256-XYZ'),
    ]);

    expect(history.unopenedKeyedTxIds, isEmpty);
  });

  test('one the key opens but whose body is not JSON is a broken entity',
      () async {
    final sealed = await AesGcm.with256bits().encrypt(
      utf8.encode('not json'),
      secretKey: heldKey,
      nonce: List.filled(12, 3),
    );
    when(() => api.getSandboxedTx(any())).thenAnswer((_) async =>
        Response.bytes(
            Uint8List.fromList(sealed.concatenation(nonce: false)), 200));

    final history = await parse([folderTx('garbled', driveKeyId: keyId)]);

    expect(history.unopenedKeyedTxIds, isEmpty);
  });

  test('one whose body never arrived is skipped, not held for a key', () async {
    when(() => api.getSandboxedTx(any())).thenThrow(Exception('offline'));

    final history = await parse([folderTx('unfetched', driveKeyId: keyId)]);

    expect(history.unopenedKeyedTxIds, isEmpty);
    expect(history.skippedTxIds, ['unfetched']);
  });

  test('the lowest block of what could not be read is reported', () async {
    when(() => api.getSandboxedTx(any())).thenThrow(Exception('offline'));

    final history = await parse([
      folderTx('at-120', height: 120),
      folderTx('at-80', height: 80),
    ]);

    expect(history.lowestSkippedHeight, 80);
  });

  test("another wallet's unreadable transaction holds nothing", () async {
    when(() => api.getSandboxedTx(any())).thenThrow(Exception('offline'));

    final history =
        await parse([folderTx('foreign', from: 'someone-else', height: 5)]);

    expect(history.skippedTxIds, ['foreign']);
    expect(history.lowestSkippedHeight, isNull);
  });

  test("a drive-key record's body is never asked for", () async {
    gatewayReturnsSealedBodies();

    final history = await parse([
      folderTx('record', driveKeyId: keyId, type: EntityTypeTag.driveKey),
    ]);

    verifyNever(() => api.getSandboxedTx(any()));
    expect(history.unopenedKeyedTxIds, isEmpty);
    expect(history.skippedTxIds, isEmpty);
  });
}
