@Tags(['e2e'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/upload/metadata_write_cost.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/pin_tree/data/pin_tree_reader.dart';
import 'package:ardrive/pin_tree/data/pin_tree_writer.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_cubit.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/data/snapshot_validation_service.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/utils/batch_processor.dart';
import 'package:ardrive/turbo/services/payment_service.dart';
import 'package:ardrive/turbo/services/upload_service.dart';
import 'package:ardrive/turbo/utils/get_signature_headers_for_turbo.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/user/user.dart';
import 'package:ardrive/user/user_preferences.dart';
import 'package:ardrive_http/ardrive_http.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/arweave.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'package:ardrive/entities/drive_signature_type.dart';
import '../test_utils/utils.dart';

class _Config extends Mock implements ConfigService {}

class _Prefs extends Mock implements UserPreferencesRepository {}

/// Pins on mainnet with the e2e test wallet, then reads the copies back from
/// the network the way any reader does. Writes free-size bundles to
/// Turbo, into new drives named `pin-e2e …` in the test wallet.
///
///   set -a; . ~/.config/ardrive-e2e/env; set +a
///   flutter test test/pin_tree/pin_tree_e2e_test.dart --run-skipped \
///     --tags=e2e [--dart-define=PIN_E2E_BIG_SOURCE=<public drive id>] \
///     [--dart-define=PIN_E2E_ALLOW_CREDITS=true]
///
/// Stops before signing anything that isn't free, unless credits are
/// allowed: the test wallet's free allowance can run out.
///
/// Prints the drive IDs it made, to open in the app. Never prints the
/// keyfile's path or the password.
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
  const bigSource = String.fromEnvironment('PIN_E2E_BIG_SOURCE');
  const allowCredits = bool.fromEnvironment('PIN_E2E_ALLOW_CREDITS');

  const verify = String.fromEnvironment('PIN_E2E_VERIFY');
  if (verify.isNotEmpty) {
    if (keyfile.isNotEmpty) verifyOnly(verify, password, keyfile);
    return;
  }

  test('pin a drive and a folder into public and private drives', () async {
    final wallet = Wallet.fromJwk(
        jsonDecode(File(keyfile).readAsStringSync()) as Map<String, dynamic>);
    final address = await wallet.getAddress();
    final profileKey = SecretKey(List.generate(32, (i) => i * 7 % 256));

    final json = jsonDecode(File('assets/config/prod.json').readAsStringSync())
        as Map<String, dynamic>;
    final config = AppConfig.fromJson(json);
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
    final payments = PaymentService(
      turboPaymentUri: Uri.parse(config.defaultTurboPaymentUrl!),
      httpClient: ArDriveHTTP(),
      turboSignatureHeadersManager: TurboSignatureHeadersManager.getInstance(
        tabVisibility: TabVisibilitySingleton(),
      ),
    );
    final costReader = MetadataWriteCostReader(
      payments: payments,
      turbo: turbo,
      arweave: arweave,
    );
    final writer = PinTreeWriter(arweave: arweave, turbo: turbo, driveDao: dao);
    final reader =
        PinTreeReader(arweave: arweave, configService: configService);
    final profile = MockProfileCubit();
    when(() => profile.state).thenReturn(ProfileLoggedIn(
      user: User(
        password: password,
        wallet: wallet,
        walletAddress: address,
        walletBalance: BigInt.zero,
        cipherKey: profileKey,
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      ),
      useTurbo: true,
    ));

    final stamp = DateTime.now().toUtc().toIso8601String().substring(0, 16);

    // A drive, made the way the app makes one, posted in one bundle.
    Future<CreateDriveResult> makeDrive(String name, String privacy) async {
      final made = await dao.createDrive(
        name: name,
        ownerAddress: address,
        privacy: privacy,
        wallet: wallet,
        password: password,
        profileKey: profileKey,
        signatureType: privacy == DrivePrivacyTag.private ? '2' : null,
      );
      final drive = DriveEntity(
        id: made.driveId,
        name: name,
        rootFolderId: made.rootFolderId,
        privacy: privacy,
        authMode: privacy == DrivePrivacyTag.private
            ? DriveAuthModeTag.password
            : null,
        signatureType:
            privacy == DrivePrivacyTag.private ? DriveSignatureType.v2 : null,
      );
      final root = FolderEntity(
          id: made.rootFolderId, driveId: made.driveId, name: name);
      final items = [
        await arweave.prepareEntityDataItem(drive, wallet, key: made.driveKey),
        await arweave.prepareEntityDataItem(root, wallet, key: made.driveKey),
      ];
      final bundle = await arweave.prepareBundledDataItem(
          await DataBundle.fromDataItems(items: items), wallet);
      await turbo.postDataItem(dataItem: bundle, wallet: wallet);
      root.txId = items[1].id;
      await dao.insertFolderRevision(
          root.toRevisionCompanion(performedAction: RevisionAction.create));
      return made;
    }

    // Real public data to pin: files of a public drive.
    const dataSourceDrive = '89ba1239-d576-4060-9c44-d263bc73d888';
    final dataFiles = (await reader.read(driveId: dataSourceDrive))!.files;
    final someData = dataFiles.take(6).toList();

    // 1. A source drive of our own:
    //    root ─ Albums ─ 2024 ─ pin2, pin3 (a pin of a pin)
    //         │        └ Hidden (hidden) ─ pin4
    //         ├ pin0, pin1 (hidden)
    final source = await makeDrive('pin-e2e source $stamp', 'public');
    final albums = FolderEntity(
        id: _uuid(),
        driveId: source.driveId,
        parentFolderId: source.rootFolderId,
        name: 'Albums');
    final year = FolderEntity(
        id: _uuid(),
        driveId: source.driveId,
        parentFolderId: albums.id,
        name: '2024')
      ..customJsonMetadata = {'e2eNote': 'kept'};
    final hidden = FolderEntity(
        id: _uuid(),
        driveId: source.driveId,
        parentFolderId: albums.id,
        name: 'Hidden',
        isHidden: true);
    FileEntity pin(int i, String parent,
            {bool isHidden = false, String? owner}) =>
        FileEntity(
          id: _uuid(),
          driveId: source.driveId,
          parentFolderId: parent,
          name: someData[i].name,
          size: someData[i].size,
          lastModifiedDate: someData[i].lastModifiedDate,
          dataTxId: someData[i].dataTxId,
          dataContentType: someData[i].dataContentType,
          pinnedDataOwnerAddress: owner ?? someData[i].pinnedDataOwnerAddress,
          isHidden: isHidden,
        );
    final dataOwner =
        (await arweave.getOwnerForDriveEntityWithId(dataSourceDrive))!;
    final sourceFiles = [
      pin(0, source.rootFolderId, owner: dataOwner),
      pin(1, source.rootFolderId, isHidden: true, owner: dataOwner),
      pin(2, year.id!, owner: dataOwner),
      pin(3, year.id!, owner: dataOwner),
      pin(4, hidden.id!, owner: dataOwner),
    ];
    final sourcePrepared = await writer.prepare(
      plan: PinTreePlan(folders: [albums, year, hidden], files: sourceFiles),
      destination: PinTreeDestination(
          driveId: source.driveId,
          parentFolderId: source.rootFolderId,
          isPrivate: false),
      wallet: wallet,
      profileKey: null,
    );
    await writer.sign(sourcePrepared, wallet);
    for (final bundle in sourcePrepared.bundles) {
      await writer.post(bundle,
          wallet: wallet, destinationDriveId: source.driveId);
    }

    final publicDest = await makeDrive('pin-e2e public $stamp', 'public');
    final privateDest = await makeDrive('pin-e2e private $stamp', 'private');
    // ignore: avoid_print
    print('E2E drives: source ${source.driveId}, public '
        '${publicDest.driveId}, private ${privateDest.driveId}');

    // Turbo indexes what it was given before it is mined; wait until a
    // fresh read sees the whole source.
    PinTreeSource? seen;
    for (var i = 0; i < 120; i++) {
      seen = await _tryRead(reader, source.driveId);
      if (seen != null && seen.files.length == 3) break;
      await Future.delayed(const Duration(seconds: 15));
    }
    expect(seen!.files.length, 3, reason: 'the source never became readable');
    expect(seen.folders.map((f) => f.name), ['Albums', '2024']);

    Future<PinTreeState> pinInto({
      required String sourceDrive,
      String? sourceFolder,
      required CreateDriveResult dest,
    }) async {
      final cubit = PinTreeCubit(
        sourceDriveId: sourceDrive,
        sourceFolderId: sourceFolder,
        destinationDriveId: dest.driveId,
        destinationFolderId: dest.rootFolderId,
        reader: reader,
        writer: writer,
        costReader: costReader,
        driveDao: dao,
        profileCubit: profile,
      );
      final sw = Stopwatch()..start();
      await cubit.start();
      final review = cubit.state;
      expect(review, isA<PinTreeReview>(), reason: '$review');
      review as PinTreeReview;
      // ignore: avoid_print
      print('review: ${review.fileCount} files, ${review.folderCount} '
          'folders, ${review.prepared.bundles.length} bundles, free '
          '${review.cost?.summary.isFree}, covered ${review.canConfirm} '
          '(${sw.elapsedMilliseconds} ms)');
      // Spending credits needs a person's go-ahead: PIN_E2E_ALLOW_CREDITS.
      if (!allowCredits && !(review.cost?.summary.isFree ?? false)) {
        await cubit.close();
        fail('not free (the free allowance may be used up); set '
            '--dart-define=PIN_E2E_ALLOW_CREDITS=true to pay in credits');
      }
      await cubit.confirm();
      // ignore: avoid_print
      print('pinned: ${cubit.state} (${sw.elapsedMilliseconds} ms)');
      final end = cubit.state;
      await cubit.close();
      return end;
    }

    // 2. The whole source drive into the public drive.
    final drivePin =
        await pinInto(sourceDrive: source.driveId, dest: publicDest);
    expect(drivePin, isA<PinTreeDone>());
    // The copy isn't mined yet: pinning it now would miss it, and the read
    // says so rather than copying nothing.
    final unmined =
        await arweave.countUnminedDriveEntities(publicDest.driveId, address);
    // ignore: avoid_print
    print('unmined in the public copy right after pinning: $unmined');
    expect(unmined, greaterThan(0));
    await expectLater(
      reader.read(driveId: publicDest.driveId),
      throwsA(isA<PinTreeSourcePending>()),
    );
    // 3. Its Albums folder into the private drive.
    final folderPin = await pinInto(
        sourceDrive: source.driveId,
        sourceFolder: albums.id,
        dest: privateDest);
    expect(folderPin, isA<PinTreeDone>());
    // 4. Optionally, a big third-party drive into the private drive.
    var bigFiles = 0;
    if (bigSource.isNotEmpty) {
      final big = await pinInto(sourceDrive: bigSource, dest: privateDest);
      expect(big, isA<PinTreeDone>());
      bigFiles = (big as PinTreeDone).fileCount;
    }

    // 5. Read the copies back from the network into fresh databases.
    final publicCopy = await _readBack(
      configService: configService,
      arweave: arweave,
      driveId: publicDest.driveId,
      wallet: wallet,
      password: password,
      // pin0, pin2 and pin3: the source's visible files.
      expectFiles: 3,
    );
    expect(publicCopy.files, hasLength(3));
    final copyRoot = publicCopy.folders
        .firstWhere((f) => f.parentFolderId == publicDest.rootFolderId);
    expect(copyRoot.name, 'pin-e2e source $stamp');
    expect(
        publicCopy.folders.map((f) => f.name), containsAll(['Albums', '2024']));
    expect(publicCopy.folders.map((f) => f.name), isNot(contains('Hidden')));
    final copiedYear = publicCopy.folders.firstWhere((f) => f.name == '2024');
    expect(jsonDecode(copiedYear.customJsonMetadata!)['e2eNote'], 'kept');
    for (final file in publicCopy.files) {
      final original =
          sourceFiles.firstWhere((s) => s.dataTxId == file.dataTxId);
      expect(file.name, original.name);
      expect(file.pinnedDataOwnerAddress, dataOwner);
      final custom = jsonDecode(file.customJsonMetadata!);
      expect(custom[pinnedFromDriveIdKey], source.driveId);
      expect(custom[pinnedFromEntityIdKey], original.id);
    }

    final privateCopy = await _readBack(
      configService: configService,
      arweave: arweave,
      driveId: privateDest.driveId,
      wallet: wallet,
      password: password,
      driveKey: privateDest.driveKey,
      // The Albums copy's two files, and every file of the big source.
      expectFiles: 2 + bigFiles,
    );
    expect(privateCopy.files, hasLength(2 + bigFiles));
    final albumsCopy = privateCopy.folders.firstWhere((f) =>
        f.parentFolderId == privateDest.rootFolderId && f.name == 'Albums');
    final yearCopy = privateCopy.folders
        .firstWhere((f) => f.parentFolderId == albumsCopy.id);
    final inYear =
        privateCopy.files.where((f) => f.parentFolderId == yearCopy.id);
    expect(inYear.map((f) => f.dataTxId).toSet(),
        {sourceFiles[2].dataTxId, sourceFiles[3].dataTxId});
    for (final f in inYear) {
      expect(f.pinnedDataOwnerAddress, dataOwner);
      expect(f.thumbnail, isNull);
    }

    await db.close();
  },
      skip: keyfile.isEmpty || password.isEmpty
          ? 'load ~/.config/ardrive-e2e/env first'
          : false,
      timeout: const Timeout(Duration(minutes: 60)));
}

/// Reads back drives an earlier run wrote, writing nothing: for when the
/// copies weren't mined before that run ended.
///
///   --dart-define=PIN_E2E_VERIFY=<source>,<public>,<private>[,<big source>]
void verifyOnly(String ids, String password, String keyfile) {
  test('read back the copies of an earlier run', () async {
    final [sourceId, publicId, privateId, ...rest] = ids.split(',');
    final wallet = Wallet.fromJwk(
        jsonDecode(File(keyfile).readAsStringSync()) as Map<String, dynamic>);
    final config = AppConfig.fromJson(
        jsonDecode(File('assets/config/prod.json').readAsStringSync())
            as Map<String, dynamic>);
    final configService = _Config();
    when(() => configService.config).thenReturn(config);
    final db = getTestDb();
    final arweave = ArweaveService(
      Arweave(api: ArweaveApi(gatewayUrl: Uri.parse('https://ardrive.net'))),
      ArDriveCrypto(),
      db.driveDao,
      configService,
    );
    final reader =
        PinTreeReader(arweave: arweave, configService: configService);
    final source = (await reader.read(driveId: sourceId))!;

    final publicCopy = await _readBack(
      configService: configService,
      arweave: arweave,
      driveId: publicId,
      wallet: wallet,
      password: password,
      expectFiles: 3,
    );
    final top = publicCopy.folders.firstWhere((f) =>
        jsonDecode(f.customJsonMetadata ?? '{}')[pinnedFromEntityIdKey] ==
        source.rootFolderId);
    expect(top.name, source.rootName);
    expect(
        publicCopy.folders.map((f) => f.name), containsAll(['Albums', '2024']));
    expect(publicCopy.folders.map((f) => f.name), isNot(contains('Hidden')));
    expect(publicCopy.files, hasLength(source.files.length));
    for (final file in publicCopy.files) {
      final original = source.files.firstWhere((s) =>
          s.id == jsonDecode(file.customJsonMetadata!)[pinnedFromEntityIdKey]);
      expect(file.name, original.name);
      expect(file.dataTxId, original.dataTxId);
      expect(file.pinnedDataOwnerAddress, original.pinnedDataOwnerAddress);
      expect(
          jsonDecode(file.customJsonMetadata!)[pinnedFromDriveIdKey], sourceId);
    }
    final year = publicCopy.folders.firstWhere((f) => f.name == '2024');
    expect(jsonDecode(year.customJsonMetadata!)['e2eNote'], 'kept');

    final driveKey = await ArDriveCrypto().deriveDriveKey(
        wallet, privateId, password, DriveSignatureType.v2, null);
    final privateCopy = await _readBack(
      configService: configService,
      arweave: arweave,
      driveId: privateId,
      wallet: wallet,
      password: password,
      driveKey: driveKey.key,
      expectFiles: rest.isEmpty ? 2 : 2 + 2692,
    );
    final albums = privateCopy.folders.firstWhere((f) => f.name == 'Albums');
    final yearCopy =
        privateCopy.folders.firstWhere((f) => f.parentFolderId == albums.id);
    final inYear =
        privateCopy.files.where((f) => f.parentFolderId == yearCopy.id);
    expect(inYear, hasLength(2));
    for (final f in inYear) {
      expect(f.pinnedDataOwnerAddress, isNotNull);
      expect(f.thumbnail, isNull);
    }
    if (rest.isNotEmpty) {
      final big = (await reader.read(driveId: rest.first))!;
      final bigTop = privateCopy.folders.firstWhere((f) =>
          jsonDecode(f.customJsonMetadata ?? '{}')[pinnedFromEntityIdKey] ==
          big.rootFolderId);
      // Every file and folder of the source, under the copy's top folder.
      final under = <String>{bigTop.id};
      var grew = true;
      while (grew) {
        grew = false;
        for (final f in privateCopy.folders) {
          if (under.contains(f.parentFolderId) && under.add(f.id)) grew = true;
        }
      }
      expect(under.length - 1, big.folders.length);
      expect(privateCopy.files.where((f) => under.contains(f.parentFolderId)),
          hasLength(big.files.length));
    }
    await db.close();
  }, timeout: const Timeout(Duration(minutes: 60)));
}

String _uuid() => const Uuid().v4();

Future<PinTreeSource?> _tryRead(PinTreeReader reader, String driveId) async {
  try {
    return await reader.read(driveId: driveId);
  } on PinTreeReadException {
    return null;
  }
}

/// Reads one of the wallet's own drives from the network into a new
/// database, as a second device would, until [expectFiles] files are there.
Future<({List<FolderEntry> folders, List<FileEntry> files})> _readBack({
  required ConfigService configService,
  required ArweaveService arweave,
  required String driveId,
  required Wallet wallet,
  required String password,
  SecretKey? driveKey,
  int? expectFiles,
}) async {
  for (var attempt = 0;; attempt++) {
    final db = getTestDb();
    final profileKey = SecretKey(List.filled(32, 3));
    final drive =
        await arweave.getLatestDriveEntityWithId(driveId, driveKey: driveKey);
    if (drive != null) {
      await db.driveDao.writeDriveEntity(
        name: drive.name!,
        entity: drive,
        driveKey: driveKey == null ? null : DriveKey(driveKey, false),
        profileKey: profileKey,
      );
      final prefs = _Prefs();
      when(() => prefs.load()).thenAnswer((_) async => const UserPreferences(
          currentTheme: ArDriveThemes.light, lastSelectedDriveId: null));
      when(() => prefs.saveUserHasHiddenItem(any())).thenAnswer((_) async {});
      final sync = SyncRepository(
        arweave: arweave,
        driveDao: db.driveDao,
        configService: configService,
        batchProcessor: BatchProcessor(),
        snapshotValidationService:
            SnapshotValidationService(configService: configService),
        userPreferencesRepository: prefs,
      );
      await for (final _ in sync.syncSingleDrive(
        driveId: driveId,
        wallet: wallet,
        password: password,
        cipherKey: profileKey,
      )) {}
      final folders = await (db.select(db.folderEntries)
            ..where((f) => f.driveId.equals(driveId)))
          .get();
      final files = await (db.select(db.fileEntries)
            ..where((f) => f.driveId.equals(driveId)))
          .get();
      await db.close();
      if (expectFiles == null || files.length >= expectFiles || attempt > 160) {
        // ignore: avoid_print
        print('read back $driveId: ${folders.length} folders, '
            '${files.length} files (try ${attempt + 1})');
        return (folders: folders, files: files);
      }
    } else {
      await db.close();
    }
    await Future.delayed(const Duration(seconds: 15));
  }
}
