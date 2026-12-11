import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:artemis/artemis.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/locked_drive_fixtures.dart';
import '../../test_utils/mocks.dart';
import '../../test_utils/test_wallet.dart';

class _MockArtemisClient extends Mock implements ArtemisClient {}

class _MockArweaveApi extends Mock implements ArweaveApi {}

/// A gateway that serves one drive's first metadata, and finds no newest one
/// unless given.
class _FirstMetadataArweave extends ArweaveService {
  _FirstMetadataArweave(
      super.arweave, super.crypto, super.driveDao, super.configService,
      {required this.first, required this.data, super.artemisClient});

  final TransactionCommonMixin first;
  final Uint8List data;
  TransactionCommonMixin? newest;

  @override
  Future<TransactionCommonMixin?> getEarliestDriveTx(
          String driveId, String driveOwner,
          {int maxRetries = 0}) async =>
      first;

  @override
  Future<TransactionCommonMixin?> getLatestDriveTx(
          String driveId, String driveOwner,
          {int maxRetries = 0}) async =>
      newest;

  @override
  Future<Uint8List> getEntityDataBytes(String txId,
          {bool configuredGatewayOnly = false}) async =>
      data;
}

/// Telling an old drive link from a wrong key costs requests only for a
/// drive whose password has changed.
void main() {
  const driveId = 'a1b2c3d4-0000-4000-8000-000000000001';
  final key = SecretKey(List.filled(32, 9));

  late _MockArtemisClient artemis;
  late _MockArweaveApi api;
  late ArweaveService arweave;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final configService = MockConfigService();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
      maxConcurrentDataFetches: 3,
    ));
    artemis = _MockArtemisClient();
    api = _MockArweaveApi();
    when(() => api.gatewayUrl).thenReturn(Uri.parse('https://example.test'));
    arweave = ArweaveService(
      Arweave(api: api),
      ArDriveCrypto(),
      MockDriveDao(),
      configService,
      artemisClient: artemis,
    );
  });

  test('a drive not read yet, or not found: no, and no request', () async {
    expect(await arweave.driveKeyPredatesChange(driveId, key, driveOwner: 'o'),
        isFalse);
    verifyZeroInteractions(artemis);
  });

  test('a drive whose newest metadata has no key id: no, and no request',
      () async {
    arweave.noteNewestDriveTx(driveId, ['Drive-Id', 'Cipher']);

    expect(await arweave.driveKeyPredatesChange(driveId, key, driveOwner: 'o'),
        isFalse);
    verifyZeroInteractions(artemis);
  });

  group('with the first metadata served', () {
    late PrivateDriveFixture drive;
    late _FirstMetadataArweave gateway;

    setUp(() async {
      drive = await makePrivateDrive(
          wallet: getTestWallet(),
          driveId: driveId,
          passwordInfo: utf8.encode('first password'));
      final configService = MockConfigService();
      when(() => configService.config).thenReturn(AppConfig(
        allowedDataItemSizeForTurbo: 0,
        stripePublishableKey: '',
        maxConcurrentDataFetches: 3,
      ));
      gateway = _FirstMetadataArweave(
          Arweave(api: api), ArDriveCrypto(), MockDriveDao(), configService,
          first: drive.tx, data: drive.data, artemisClient: artemis);
      gateway.noteNewestDriveTx(driveId, ['Drive-Id', driveKeyIdTag]);
    });

    test('the original key opens it: yes', () async {
      expect(
          await gateway.driveKeyPredatesChange(driveId, drive.key.key,
              driveOwner: 'o'),
          isTrue);
    });

    test('an unrelated key does not: no', () async {
      expect(
          await gateway.driveKeyPredatesChange(driveId, key, driveOwner: 'o'),
          isFalse);
    });

    test('a later read that finds no drive drops the probe', () async {
      await gateway.getLatestDriveEntityWithId(driveId, driveOwner: 'o');
      expect(
          await gateway.driveKeyPredatesChange(driveId, drive.key.key,
              driveOwner: 'o'),
          isFalse);
    });
  });

  test('a drive whose password changed: the first metadata is read', () async {
    arweave.noteNewestDriveTx(driveId, ['Drive-Id', driveKeyIdTag]);

    // The mocked client answers nothing, so it can't tell: no.
    expect(await arweave.driveKeyPredatesChange(driveId, key, driveOwner: 'o'),
        isFalse);
    // It asked the gateway.
    expect(() => verifyZeroInteractions(artemis), throwsA(anything));
  });
}
