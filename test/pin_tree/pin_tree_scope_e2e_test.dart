@Tags(['e2e'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/data/pin_tree_reader.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive_http/ardrive_http.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../test_utils/utils.dart';

class _Config extends Mock implements ConfigService {}

/// A folder of a drive someone is still adding to can be pinned: a new item
/// elsewhere in the drive used to refuse every folder pin ("This was changed
/// in the last hour"), however often it was tried.
///
/// Makes a public drive `pin-scope-e2e …` with folders X and Y in the
/// wallet, waits until it is mined, adds one item to X and at once reads:
/// Y must read, X and the whole drive must say an item is pending. Writes
/// three free-size bundles to Turbo.
///
///   set -a; . <env with ARDRIVE_E2E_KEYFILE and ARDRIVE_E2E_PASSWORD>; set +a
///   flutter test test/pin_tree/pin_tree_scope_e2e_test.dart --run-skipped \
///     --tags=e2e
///
/// Never prints the keyfile's path or the password.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => HttpOverrides.global = null);
  SharedPreferences.setMockInitialValues({});
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/connectivity'),
          (call) async => call.method == 'check' ? ['wifi'] : null);
  PackageInfo.setMockInitialValues(
      appName: 'ArDrive',
      packageName: 'ardrive',
      version: '3.0.0',
      buildNumber: '1',
      buildSignature: '');

  final keyfile = Platform.environment['ARDRIVE_E2E_KEYFILE'] ?? '';
  final password = Platform.environment['ARDRIVE_E2E_PASSWORD'] ?? '';

  test('a new item in one folder does not hold up a pin of another', () async {
    final wallet = Wallet.fromJwk(
        jsonDecode(File(keyfile).readAsStringSync()) as Map<String, dynamic>);
    final address = await wallet.getAddress();
    final profileKey = SecretKey(List.generate(32, (i) => i * 7 % 256));

    final config = AppConfig.fromJson(
        jsonDecode(File('assets/config/prod.json').readAsStringSync())
            as Map<String, dynamic>);
    final configService = _Config();
    when(() => configService.config).thenReturn(config);

    final db = getTestDb();
    final dao = db.driveDao;
    final arweave = ArweaveService(
      Arweave(api: ArweaveApi(gatewayUrl: Uri.parse('https://ardrive.net'))),
      ArDriveCrypto(),
      dao,
      configService,
    );
    final turbo = TurboUploadService(
      turboUploadUri: Uri.parse(config.defaultTurboUploadUrl!),
      allowedDataItemSize: config.allowedDataItemSizeForTurbo,
      httpClient: ArDriveHTTP(),
    );
    await turbo.refreshMaxItemBytes();
    final writer = PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: dao);
    final reader =
        PinTreeReader(arweave: arweave, configService: configService);

    // Real public data to point at.
    const dataSourceDrive = '89ba1239-d576-4060-9c44-d263bc73d888';
    final data = (await reader.read(driveId: dataSourceDrive))!.files;
    final dataOwner =
        (await arweave.getOwnerForDriveEntityWithId(dataSourceDrive))!;

    final stamp = DateTime.now().toUtc().toIso8601String().substring(0, 16);
    final name = 'pin-scope-e2e $stamp';
    final made = await dao.createDrive(
      name: name,
      ownerAddress: address,
      privacy: DrivePrivacyTag.public,
      wallet: wallet,
      password: password,
      profileKey: profileKey,
      signatureType: null,
    );
    final driveId = made.driveId;
    final rootId = made.rootFolderId;
    final drive = DriveEntity(
        id: driveId,
        name: name,
        rootFolderId: rootId,
        privacy: DrivePrivacyTag.public);
    final root = FolderEntity(id: rootId, driveId: driveId, name: name);
    final items = [
      await arweave.prepareEntityDataItem(drive, wallet),
      await arweave.prepareEntityDataItem(root, wallet),
    ];
    await turbo.postDataItem(
        dataItem: await arweave.prepareBundledDataItem(
            await DataBundle.fromDataItems(items: items), wallet),
        wallet: wallet);
    root.txId = items[1].id;
    await dao.insertFolderRevision(
        root.toRevisionCompanion(performedAction: RevisionAction.create));

    FolderEntity folder(String folderName) => FolderEntity(
        id: const Uuid().v4(),
        driveId: driveId,
        parentFolderId: rootId,
        name: folderName);
    FileEntity pin(int i, String parent) => FileEntity(
          id: const Uuid().v4(),
          driveId: driveId,
          parentFolderId: parent,
          name: data[i].name,
          size: data[i].size,
          lastModifiedDate: data[i].lastModifiedDate,
          dataTxId: data[i].dataTxId,
          dataContentType: data[i].dataContentType,
          pinnedDataOwnerAddress: dataOwner,
        );
    Future<void> write(PinTreePlan plan, String parent) async {
      final prepared = await writer.prepare(
        plan: plan,
        destination: PinTreeDestination(
            driveId: driveId, parentFolderId: parent, isPrivate: false),
        wallet: wallet,
        profileKey: null,
      );
      await writer.sign(prepared, wallet);
      for (final bundle in prepared.bundles) {
        await writer.post(bundle, wallet: wallet, destinationDriveId: driveId);
      }
    }

    final x = folder('X');
    final y = folder('Y');
    await write(
        PinTreePlan(folders: [x, y], files: [pin(0, x.id!), pin(1, y.id!)]),
        rootId);
    // ignore: avoid_print
    print('E2E drive: $driveId (X ${x.id}, Y ${y.id})');

    // Until the drive is mined, a read says it is pending.
    PinTreeSource? whole;
    // A gateway can list a bundle only some time after Turbo took it, not
    // even as pending: until then a read sees a drive without it. Wait for
    // the whole drive.
    for (var i = 0; i < 160 && (whole?.files.length ?? 0) < 2; i++) {
      try {
        whole = await reader.read(driveId: driveId);
      } on PinTreeReadException catch (e) {
        // ignore: avoid_print
        if (i % 4 == 0) print('waiting for the drive to be mined: $e');
      }
      if ((whole?.files.length ?? 0) < 2) {
        await Future.delayed(const Duration(seconds: 15));
      }
    }
    expect(whole, isNotNull, reason: 'the drive was never mined');
    expect(whole!.files, hasLength(2));
    // Just mined, gateways behind a load balancer can still disagree on the
    // current block for a minute or two, and a read that asks a lagging one
    // sees nothing yet: let them settle.
    await Future.delayed(const Duration(minutes: 3));

    // One new item in X: pending for a while.
    await write(PinTreePlan(folders: const [], files: [pin(2, x.id!)]), x.id!);
    final pending = await arweave.countUnminedDriveEntities(driveId, address);
    // ignore: avoid_print
    print('pending in the drive after the new item: $pending');
    expect(pending, greaterThan(0), reason: 'the new item was mined at once');

    final ofY = await reader.read(driveId: driveId, folderId: y.id);
    expect(ofY, isNotNull);
    expect(ofY!.files.map((f) => f.name), [data[1].name]);

    await expectLater(reader.read(driveId: driveId, folderId: x.id),
        throwsA(isA<PinTreeSourcePending>()));
    await expectLater(
        reader.read(driveId: driveId), throwsA(isA<PinTreeSourcePending>()));

    await db.close();
  },
      skip: keyfile.isEmpty || password.isEmpty
          ? 'load an env with ARDRIVE_E2E_KEYFILE and ARDRIVE_E2E_PASSWORD'
          : false,
      timeout: const Timeout(Duration(minutes: 60)));
}
