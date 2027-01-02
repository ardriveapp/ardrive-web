import 'package:ardrive/drive_state/domain/drive_state_entity.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/entities/snapshot_entity.dart';
import 'package:ardrive/locked_drives/domain/read_only_drives.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:arweave/arweave.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/utils.dart';

/// Every metadata write is prepared by [ArweaveService], so this is the last
/// word on writes to a drive that turned read-only while a dialog was open.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  PackageInfo.setMockInitialValues(
    appName: 'ArDrive',
    packageName: 'ardrive',
    version: '3.0.0',
    buildNumber: '1',
    buildSignature: '',
  );
  late ArweaveService service;
  late MockConfigService configService;
  final wallet = getTestWallet();

  setUp(() {
    configService = MockConfigService();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
    ));
    service = ArweaveService(
      Arweave(api: ArweaveApi(gatewayUrl: Uri.parse('https://example.test'))),
      MockArDriveCrypto(),
      MockDriveDao(),
      configService,
      isDriveReadOnly: (driveId) => driveId == 'locked',
    );
  });

  final writes = <String, Entity Function(String driveId)>{
    'a drive': (driveId) => DriveEntity(id: driveId),
    'a folder': (driveId) => FolderEntity(driveId: driveId),
    'a file': (driveId) => FileEntity(driveId: driveId),
    'a snapshot': (driveId) => SnapshotEntity(driveId: driveId),
    'a drive state artifact': (driveId) => DriveStateEntity(driveId: driveId),
  };

  for (final MapEntry(key: what, value: entity) in writes.entries) {
    test('$what on a read-only drive is refused before it is signed', () async {
      await expectLater(
        service.prepareEntityDataItem(entity('locked'), wallet),
        throwsA(isA<DriveReadOnlyException>()),
      );
      await expectLater(
        service.prepareEntityTx(entity('locked'), wallet, null),
        throwsA(isA<DriveReadOnlyException>()),
      );
    });
  }

  test('a drive that turns read-only while the item is prepared is not signed',
      () async {
    var checks = 0;
    final turning = ArweaveService(
      Arweave(api: ArweaveApi(gatewayUrl: Uri.parse('https://example.test'))),
      MockArDriveCrypto(),
      MockDriveDao(),
      configService,
      // Writable when preparing starts, read-only by the time it would sign.
      isDriveReadOnly: (_) => ++checks > 1,
    );
    await expectLater(
      turning.prepareEntityDataItem(
        FolderEntity(id: 'folder', driveId: 'drive', name: 'Photos'),
        wallet,
      ),
      throwsA(isA<DriveReadOnlyException>()),
    );
    expect(checks, 2);
  });

  test('a write to another drive is prepared as before', () async {
    final item = await service.prepareEntityDataItem(
      FolderEntity(
        id: 'folder',
        driveId: 'open',
        name: 'Photos',
      ),
      wallet,
      skipSignature: true,
    );

    expect(item.tags, isNotEmpty);
  });
}
