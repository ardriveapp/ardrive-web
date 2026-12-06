import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:artemis/artemis.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/mocks.dart';

class _MockArtemisClient extends Mock implements ArtemisClient {}

class _MockArweaveApi extends Mock implements ArweaveApi {}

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

  test('a drive whose password changed: the first metadata is read', () async {
    arweave.noteNewestDriveTx(driveId, ['Drive-Id', driveKeyIdTag]);

    // The mocked client answers nothing, so it can't tell: no.
    expect(await arweave.driveKeyPredatesChange(driveId, key, driveOwner: 'o'),
        isFalse);
    // It asked the gateway.
    expect(() => verifyZeroInteractions(artemis), throwsA(anything));
  });
}
