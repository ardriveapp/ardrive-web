import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/core/crypto/crypto.dart' show DriveKey;
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/core/upload/cost_calculator.dart';
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_publish_cost.dart';
import 'package:ardrive/drive_state/domain/drive_state_sync_skip_status.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/domain/private_app.dart';
import 'package:ardrive/publication/domain/private_page.dart'
    show ownerPublicationKey, pageSlots;
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/publication_publisher.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show SealedAppEntry, b64u, padSealedBlock;
import 'package:ardrive/publication/domain/sealed/sealing.dart' show Sealing;
import 'package:ardrive/publication/presentation/publish/publish_cubit.dart';
import 'package:ardrive/turbo/models/free_upload_status.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/fake_user.dart';
import '../../test_utils/utils.dart';
import '../publication_test_files.dart';

const _driveId = 'dddddddd-0000-4000-8000-00000000000a';
const _root = 'eeeeeeee-0000-4000-8000-00000000000b';
const _appFolder = 'aaaaaaaa-0000-4000-8000-0000000000a1';
const _emptyApp = 'aaaaaaaa-0000-4000-8000-0000000000a2';
const _publicationId = 'bbbbbbbb-0000-4000-8000-0000000000b1';

class _Repository extends Mock implements PublicationRepository {}

class _Publisher extends Mock implements PublicationPublisher {}

class _Creation extends Mock implements DriveStateCreationService {}

class _Estimator extends Mock implements DriveStatePublishCostEstimator {}

class _Skip implements DriveStateSyncSkipSource {
  @override
  DriveStateSyncSkipStatus statusFor(String driveId) =>
      const DriveStateSyncSkipStatus.clean();
}

class _Discovery implements DriveStateDiscovery {
  @override
  Future<DriveStateDiscoveryResult> findCandidates({
    required String driveId,
    required String ownerAddress,
    int? minBlockHeight,
  }) async =>
      const DriveStateDiscoveryResult(candidates: []);
}

DriveStatePublishCost _cost() => DriveStatePublishCost(
      costEstimateAr: UploadCostEstimate.zero(),
      costEstimateTurbo: UploadCostEstimate.zero(),
      isTurboUploadPossible: true,
      hasNoTurboBalance: false,
      arBalance: '1',
      turboCredits: '1',
      sufficientArBalance: true,
      sufficientTurboBalance: true,
      freeStatus: FreeUploadStatus.notEligible,
    );

PublicationRelease _release({int apps = 1}) => PublicationRelease(
      manifestId: 'RELEASE_MANIFEST_00000000000000000000000000',
      manifest: const {},
      indexHtml: '',
      version: '3.1.0',
      publicationVersion: 3,
      privateApps: apps,
      unlockHtml: apps > 0 ? '<html></html>' : null,
    );

void main() {
  late Database db;
  late _Repository repository;
  late _Publisher publisher;
  late _Estimator estimator;
  late MockProfileCubit profile;
  late Drive drive;
  late FolderEntry appFolder;
  final driveKey = DriveKey(SecretKey(List.filled(32, 7)), true);
  var cipherTags = <String, DataCipherTags>{};

  setUpAll(() {
    registerFallbackValue(getTestWallet());
    registerFallbackValue(BigInt.zero);
    registerFallbackValue(PublicationJob(
      publicationId: 'p',
      driveId: _driveId,
      rootFolderId: _root,
      scope: const PublicationDriveScope(),
      owner: 'o',
      ownerName: null,
      title: 't',
      description: '',
      keywords: const [],
      license: null,
      icon: null,
      cover: null,
      social: const ExistingPublicationImage({}),
      snapshot: const NoSnapshot(),
      release: _release(),
      files: const [],
      fileCount: 0,
      labels: const PublicationLabels(
          filesPage: 'a', openPage: 'b', moreFiles: 'c'),
      method: UploadMethod.turbo,
    ));
  });

  Future<void> folder(String id, String? parent, String name) =>
      db.into(db.folderEntries).insert(FolderEntriesCompanion.insert(
            id: id,
            driveId: _driveId,
            name: name,
            parentFolderId: Value(parent),
            path: '',
          ));

  Future<void> file(String id, String name, String parent,
      {String status = TransactionStatus.confirmed}) async {
    await insertPublicationFile(db,
        driveId: _driveId,
        id: id,
        name: name,
        parentFolderId: parent,
        status: status);
    cipherTags['${id}Data'] =
        DataCipherTags(cipher: 'AES256-GCM', iv: b64u(List.filled(12, 3)));
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    cipherTags = {};
    db = getTestDb();
    await db.into(db.drives).insert(DrivesCompanion.insert(
          id: _driveId,
          rootFolderId: _root,
          ownerAddress: fakeUserJson.walletAddress,
          name: 'Private',
          privacy: DrivePrivacyTag.private,
        ));
    await folder(_root, null, 'Private');
    await folder(_appFolder, _root, 'site');
    await folder(_emptyApp, _root, 'docs');
    await file(
        'ffffffff-0000-4000-8000-000000000001', 'index.html', _appFolder);
    await file('ffffffff-0000-4000-8000-000000000002', 'app.js', _appFolder);
    await file('ffffffff-0000-4000-8000-000000000003', 'notes.txt', _emptyApp);
    drive = await db.driveDao.driveById(driveId: _driveId).getSingle();
    appFolder = await db.driveDao.folderById(folderId: _appFolder).getSingle();
    await db.driveDao
        .keepDriveKeyForSession(driveId: _driveId, driveKey: driveKey);

    repository = _Repository();
    publisher = _Publisher();
    estimator = _Estimator();
    profile = MockProfileCubit();
    when(() => profile.state)
        .thenReturn(ProfileLoggedIn(user: fakeUserJson, useTurbo: true));
    when(() => profile.logoutIfWalletMismatch()).thenAnswer((_) async => false);
    when(() => repository.readRelease(any()))
        .thenAnswer((_) async => _release());
    when(() => repository.readTransactionOwner(any()))
        .thenAnswer((_) async => fakeUserJson.walletAddress);
    when(() => repository.bytesAgreeOnSecondGateway(any(), any()))
        .thenAnswer((_) async => true);
    when(() => repository.readDataCiphers(any())).thenAnswer((i) async => {
          for (final id in i.positionalArguments.first as Iterable<String>)
            if (cipherTags[id] != null) id: cipherTags[id]!,
        });
    when(() => publisher.sizeOf(any())).thenReturn(5000);
    when(() => publisher.itemSizesOf(any())).thenReturn([2000, 3000]);
    when(() => publisher.gatewayUrl).thenReturn('https://turbo-gateway.com');
    when(() => estimator.estimate(
          sizeInBytes: any(named: 'sizeInBytes'),
          itemSizes: any(named: 'itemSizes'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).thenAnswer((_) async => _cost());
  });

  tearDown(() => db.close());

  PublishCubit cubit({
    FolderEntry? folderEntry,
    bool asApp = true,
    Publication? previous,
    ArNSFlowNameCubit? names,
    FileKeys? fileKeys,
  }) =>
      PublishCubit(
        drive: drive,
        folder: folderEntry ?? appFolder,
        asApp: asApp,
        previous: previous,
        names: names,
        holdGuard: (_) {},
        releaseGuard: (_) {},
        dependencies: PublishDependencies(
          driveDao: db.driveDao,
          fileKeys: fileKeys ?? FileKeys(driveDao: db.driveDao),
          profileCubit: profile,
          syncSkipSource: _Skip(),
          repository: repository,
          publisher: publisher,
          creationService: _Creation(),
          discovery: _Discovery(),
          costEstimator: estimator,
          viewer: 'ardrive',
          labels: const PublicationLabels(
              filesPage: 'All files', openPage: 'Open', moreFiles: '{count}'),
          cardMark: () async {
            final recorder = ui.PictureRecorder();
            ui.Canvas(recorder);
            return recorder.endRecording().toImage(4, 4);
          },
          fileCountLabel: (n) => '$n files',
        ),
      );

  List<PublicationJob> capture() {
    final priced = <PublicationJob>[];
    when(() => publisher.sizeOf(any())).thenAnswer((i) {
      priced.add(i.positionalArguments.first as PublicationJob);
      return 5000;
    });
    return priced;
  }

  group('the app dialog', () {
    test('is an app on a private folder asked for as one, a page otherwise',
        () async {
      final app = cubit();
      expect(app.isApp, isTrue);
      expect(app.isPrivatePage, isTrue);
      final page = cubit(asApp: false);
      expect(page.isApp, isFalse);
      // The drive itself (no folder) is never an app.
      final whole = PublishCubit(
        drive: drive,
        folder: null,
        asApp: true,
        dependencies: PublishDependencies(
          driveDao: db.driveDao,
          fileKeys: FileKeys(driveDao: db.driveDao),
          profileCubit: profile,
          syncSkipSource: _Skip(),
          repository: repository,
          publisher: publisher,
          creationService: _Creation(),
          discovery: _Discovery(),
          costEstimator: estimator,
          viewer: 'ardrive',
          labels: const PublicationLabels(
              filesPage: 'a', openPage: 'b', moreFiles: 'c'),
          cardMark: () async => throw UnimplementedError(),
          fileCountLabel: (n) => '$n',
        ),
      );
      expect(whole.isApp, isFalse);
      for (final c in [app, page, whole]) {
        await c.close();
      }
    });

    test('waits for a release that carries the loader', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => _release(apps: 0));
      final c = cubit();
      await c.load();
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blocked, PublishBlock.needsRelease);
      await c.close();
    });

    test('needs the drive unlocked', () async {
      const locked = 'dddddddd-0000-4000-8000-00000000000c';
      const lockedFolder = 'aaaaaaaa-0000-4000-8000-0000000000c1';
      await db.into(db.drives).insert(DrivesCompanion.insert(
            id: locked,
            rootFolderId: lockedFolder,
            ownerAddress: fakeUserJson.walletAddress,
            name: 'Locked',
            privacy: DrivePrivacyTag.private,
          ));
      await db.into(db.folderEntries).insert(FolderEntriesCompanion.insert(
          id: lockedFolder, driveId: locked, name: 'Locked', path: ''));
      await insertPublicationFile(db,
          driveId: locked,
          id: 'ffffffff-0000-4000-8000-0000000000c2',
          name: 'index.html',
          parentFolderId: lockedFolder);
      drive = await db.driveDao.driveById(driveId: locked).getSingle();
      appFolder =
          await db.driveDao.folderById(folderId: lockedFolder).getSingle();
      final c = cubit();
      await c.load();
      expect(c.state.blocked, PublishBlock.locked);
      await c.close();
    });

    test('a folder with no files is empty, and opens on the look otherwise',
        () async {
      await folder('aaaaaaaa-0000-4000-8000-0000000000a3', _root, 'none');
      final none = await db.driveDao
          .folderById(folderId: 'aaaaaaaa-0000-4000-8000-0000000000a3')
          .getSingle();
      final empty = cubit(folderEntry: none);
      await empty.load();
      expect(empty.state.blocked, PublishBlock.empty);
      await empty.close();

      final c = cubit();
      await c.load();
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      expect(c.state.isApp, isTrue);
      expect(c.state.title, '', reason: 'a private title is never prefilled');
      expect(c.state.appIndex, 'index.html');
      expect(c.state.appSinglePage, isTrue);
      expect(c.state.appOpens, AppOpensWith.link);
      await c.close();
    });

    test('prices a job that carries the plan, the folder scope and a fallback',
        () async {
      final priced = capture();
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      final job = priced.last;
      expect(job.privateApp, isNotNull);
      expect(job.privacy, DrivePrivacyTag.private);
      expect(job.scope, const PublicationFolderScope(_appFolder));
      expect(job.privateApp!.index, 'index.html');
      expect(job.privateApp!.fallback, 'index.html');
      expect(job.privateApp!.paths.keys, ['app.js', 'index.html']);
      expect(job.privateApp!.hasPassword, isFalse);
      expect(c.state.appReview!.report.fileCount, 2);
      expect(c.state.appReview!.compressed, 0);

      c.back();
      c.setAppSinglePage(false);
      await c.review();
      expect(priced.last.privateApp!.fallback, isNull);
      await c.close();
    });

    test('a folder without its index says so, and Back returns to the look',
        () async {
      final docs =
          await db.driveDao.folderById(folderId: _emptyApp).getSingle();
      final c = cubit(folderEntry: docs);
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blocked, PublishBlock.appFiles);
      expect(c.state.appReview!.report.blockers.map((b) => b.kind),
          contains(AppBlockerKind.noIndex));
      verifyNever(() => estimator.estimate(
            sizeInBytes: any(named: 'sizeInBytes'),
            itemSizes: any(named: 'itemSizes'),
            wallet: any(named: 'wallet'),
            walletBalance: any(named: 'walletBalance'),
          ));
      c.back();
      expect(c.state.stage, PublishStage.look);
      // Another index file fixes it.
      c.setAppIndex('notes.txt');
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      await c.close();
    });

    test('a file the gateway has not indexed blocks, and trying again passes',
        () async {
      cipherTags.remove('ffffffff-0000-4000-8000-000000000002Data');
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.blocked, PublishBlock.appFiles);
      expect(c.state.appReview!.report.blockers.single.kind,
          AppBlockerKind.notIndexedYet);
      cipherTags['ffffffff-0000-4000-8000-000000000002Data'] =
          DataCipherTags(cipher: 'AES256-GCM', iv: b64u(List.filled(12, 3)));
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      await c.close();
    });

    test('files not confirmed yet stop the publish until the owner chooses',
        () async {
      await file('ffffffff-0000-4000-8000-000000000009', 'late.js', _appFolder,
          status: TransactionStatus.pending);
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.blocked);
      final report = c.state.appReview!.report;
      expect(report.canLeaveOut, isTrue);
      expect(report.blockers.single.kind, AppBlockerKind.pendingFiles);
      expect(report.blockers.single.paths, ['late.js']);

      await c.publishWithoutThem();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(c.state.appReview!.report.leftOut.pending, ['late.js']);
      await c.close();
    });

    test('a pending newer version of a published file is never dropped',
        () async {
      const id = 'ffffffff-0000-4000-8000-00000000000a';
      await file(id, 'main.js', _appFolder);
      // Version 2, uploaded and not confirmed yet.
      for (final tx in ['${id}Meta2', '${id}Data2']) {
        await db.into(db.networkTransactions).insert(
            NetworkTransactionsCompanion.insert(
                id: tx, status: const Value(TransactionStatus.pending)));
      }
      await db.into(db.fileRevisions).insert(FileRevisionsCompanion.insert(
            fileId: id,
            driveId: _driveId,
            name: 'main.js',
            parentFolderId: _appFolder,
            size: 2,
            lastModifiedDate: DateTime.utc(2026),
            // After version 1, which is dated as it is inserted.
            dateCreated: Value(DateTime.now().add(const Duration(minutes: 1))),
            metadataTxId: '${id}Meta2',
            dataTxId: '${id}Data2',
            action: RevisionAction.uploadNewVersion,
          ));
      const newest = Value('${id}Data2');
      await (db.update(db.fileEntries)..where((f) => f.id.equals(id)))
          .write(const FileEntriesCompanion(dataTxId: newest));
      cipherTags['${id}Data'] =
          DataCipherTags(cipher: 'AES256-GCM', iv: b64u(List.filled(12, 3)));
      final priced = capture();
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.blocked);
      final report = c.state.appReview!.report;
      expect(report.blocker(AppBlockerKind.newerPending)!.paths, ['main.js']);

      await c.publishWithoutThem();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(priced.last.privateApp!.paths['main.js']!.dataTxId, '${id}Data');
      expect(c.state.appReview!.report.earlierUsed, ['main.js']);
      await c.close();
    });

    test('Publish without them pressed twice starts one review', () async {
      await file('ffffffff-0000-4000-8000-00000000000b', 'late.js', _appFolder,
          status: TransactionStatus.pending);
      final priced = capture();
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.blocked);
      await Future.wait([c.publishWithoutThem(), c.publishWithoutThem()]);
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      // One review, so one pricing of the job.
      expect(priced, hasLength(1));
      final pricings = priced.length;
      await c.publishWithoutThem();
      expect(priced.length, pricings, reason: 'not blocked any more');
      await c.close();
    });

    test('a gateway that cannot answer is not "not indexed"', () async {
      when(() => repository.readDataCiphers(any()))
          .thenThrow(const PublicationReadException('down'));
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.failed);
      expect(c.state.failure, contains('encryption details'));
      await c.close();
    });

    test('a password is needed once Password is chosen, and a weak one asks',
        () async {
      final priced = capture();
      final c = cubit();
      await c.load();
      expect(c.state.lookIsReady, isTrue);
      c.setAppOpens(AppOpensWith.password);
      expect(c.state.lookIsReady, isFalse, reason: 'no password typed yet');
      c.setPassword('tiger');
      expect(c.state.passwordIsWeak, isTrue);
      expect(c.state.lookIsReady, isFalse);
      c.acceptWeakPassword(true);
      expect(c.state.lookIsReady, isTrue);
      c.setPassword('correct horse battery staple wobble');
      expect(c.state.passwordIsWeak, isFalse);
      expect(c.state.lookIsReady, isTrue);
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(priced.last.privateApp!.hasPassword, isTrue);

      // Back to Link drops the password: none is sealed for a link.
      c.back();
      c.setAppOpens(AppOpensWith.link);
      expect(c.state.password, '');
      await c.review();
      expect(priced.last.privateApp!.hasPassword, isFalse);
      await c.close();
    });

    test('a link app shares the key; a password app shares a link without it',
        () async {
      final priced = capture();
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async => PublishedVersion(
                txId: 'MANIFEST',
                publicationId: 'p',
                driveId: _driveId,
                scope: const PublicationFolderScope(_appFolder),
                publishedAt: DateTime.utc(2026),
                isApp: true,
              ));
      final c = cubit();
      await c.load();
      await c.review();
      await c.publish();
      expect(c.state.stage, PublishStage.done, reason: c.state.failure);
      final key = priced.last.privateApp!.linkKey;
      expect(c.state.link, 'https://turbo-gateway.com/MANIFEST/#/?k=$key');
      expect(c.state.ownerLink, c.state.link);
      await c.close();

      final p = cubit();
      await p.load();
      p.setAppOpens(AppOpensWith.password);
      p.setPassword('correct horse battery staple wobble');
      await p.review();
      await p.publish();
      expect(p.state.stage, PublishStage.done, reason: p.state.failure);
      expect(p.state.link, 'https://turbo-gateway.com/MANIFEST/');
      expect(p.state.link, isNot(contains('k=')));
      expect(p.state.ownerLink,
          'https://turbo-gateway.com/MANIFEST/#/?k=${priced.last.privateApp!.linkKey}');
      await p.close();
    });
  });

  group('an update', () {
    Future<(Map<String, dynamic>, PrivateAppPlan)> firstVersion(
        {String? password, Map<String, Object?>? extraBlockKeys}) async {
      final ring = await FileKeys(driveDao: db.driveDao)
          .forDrive(_driveId, cipherKey: fakeUserJson.cipherKey);
      final tree = await db.driveDao.getFolderTree(_driveId, _appFolder);
      final statuses = {
        for (final f in tree.files.values) f.id: TransactionStatus.confirmed
      };
      final result = await PrivateAppPlan.prepare(
        tree: tree,
        statuses: statuses,
        lookup: (ids) async => {
          for (final id in ids) id: cipherTags[id]!,
        },
        keys: ring!,
        publicationId: _publicationId,
        driveKey: List.filled(32, 7),
        password: password,
      );
      final plan = result.plan!;
      final settings = <String, dynamic>{
        'version': 3,
        'privacy': 'private',
        'publicationId': _publicationId,
        'driveId': _driveId,
        'scope': {'type': 'app', 'folderId': _appFolder},
        'owner': 'O' * 43,
        'title': 'Old title',
        'description': 'Old words',
        'sealed': {
          'path': 'sealed',
          'txId': 'S' * 43,
          'cipher': 'AES256-GCM',
          'iv': b64u(List.filled(12, 1)),
        },
        'slots': plan.slots,
        'viewer': {'release': 'v3.1.0', 'manifest': 'V' * 43},
      };
      // The sealed list the earlier version published, which an update opens
      // to carry forward what this reader does not define.
      final sealed = await Sealing().sealBlock(
          plan.publicationKey,
          Uint8List.fromList(List.filled(12, 1)),
          padSealedBlock({
            'v': 1,
            'scope': {'type': 'app', 'folderId': _appFolder},
            'index': 'index.html',
            'paths': {
              'index.html': SealedAppEntry(
                dataTxId: 'D' * 43,
                size: 1,
                type: 'text/html',
                cipher: 'AES256-GCM',
                iv: Uint8List.fromList(List.filled(12, 3)),
                key: Uint8List.fromList(List.filled(32, 5)),
              ).toJson(),
            },
            ...?extraBlockKeys,
          }),
          settings);
      when(() => repository.readData('S' * 43)).thenAnswer((_) async => sealed);
      return (settings, plan);
    }

    Publication previousOf() => Publication([
          PublishedVersion(
            txId: 'OLD',
            publicationId: _publicationId,
            driveId: _driveId,
            scope: const PublicationFolderScope(_appFolder),
            publishedAt: DateTime.utc(2026, 11, 1),
            isApp: true,
          )
        ]);

    test('keeps the key and the slots, and reads an app back with its reader',
        () async {
      final (settings, first) = await firstVersion();
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async =>
          PublishedApp(
              configTxId: 'OLDCFG',
              configSha256: const [1],
              manifestSha256: const [2],
              paths: {'sealed': 'S' * 43},
              settings: settings,
              folderId: _appFolder,
              title: 'Old title',
              description: 'Old words',
              keywords: const ['k']));
      final priced = capture();
      final c = cubit(asApp: false, previous: previousOf());
      expect(c.isApp, isTrue, reason: 'an update follows what it updates');
      await c.load();
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      expect(c.state.title, 'Old title');
      expect(c.state.description, 'Old words');
      expect(c.state.keywords, ['k']);
      verifyNever(() => repository.readContent(any()));

      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      final second = priced.last.privateApp!;
      expect(second.publicationKey, first.publicationKey);
      expect(second.slots, first.slots);
      expect(priced.last.publicationId, _publicationId);
      await c.close();
    });

    Future<PublishCubit> loadedUpdate(
      Map<String, dynamic> settings, {
      Publication? previous,
      String? configTxId = 'OLDCFG',
    }) async {
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async =>
          PublishedApp(
              configTxId: configTxId,
              configSha256: const [1],
              manifestSha256: const [2],
              paths: {'sealed': 'S' * 43},
              settings: settings,
              folderId: _appFolder,
              title: 't',
              description: ''));
      final c = cubit(previous: previous ?? previousOf());
      await c.load();
      return c;
    }

    final newerDriveKey = DriveKeyVersion(
        '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10', List.filled(32, 9));

    /// The drive's newest key is another, and the one the app was made with
    /// is an earlier key on its ring.
    Future<void> changeDrivePassword() async {
      await db.driveDao.keepDriveKeyForSession(
          driveId: _driveId, driveKey: DriveKey(newerDriveKey.key, true));
      await db.driveDao.putDriveKeyRing(
        driveId: _driveId,
        ring: DriveKeyRing.stored(
          current: newerDriveKey,
          earlier: [DriveKeyVersion(originalDriveKeyId, List.filled(32, 7))],
        ),
      );
    }

    /// [settings] with a list sealed under [plan]'s key, as published with
    /// it (the plan's own has this test's short transaction IDs).
    Future<Map<String, dynamic>> resealed(
        Map<String, dynamic> settings, PrivateAppPlan plan) async {
      final sealed = await Sealing().sealBlock(
          plan.publicationKey,
          Uint8List.fromList(List.filled(12, 1)),
          padSealedBlock({
            'v': 1,
            'scope': {'type': 'app', 'folderId': _appFolder},
            'index': 'index.html',
            'paths': {
              'index.html': SealedAppEntry(
                dataTxId: 'D' * 43,
                size: 1,
                type: 'text/html',
                cipher: 'AES256-GCM',
                iv: Uint8List.fromList(List.filled(12, 3)),
                key: Uint8List.fromList(List.filled(32, 5)),
              ).toJson(),
            },
          }),
          settings);
      when(() => repository.readData('S' * 43)).thenAnswer((_) async => sealed);
      return settings;
    }

    test('keys this reader does not define are written forward', () async {
      final (settings, first) = await firstVersion(extraBlockKeys: {
        'future': {'a': 1},
        'x-note': 'kept',
      });
      final priced = capture();
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      final block = priced.last.privateApp!.sealedBlock();
      expect(block['future'], {'a': 1});
      expect(block['x-note'], 'kept');
      expect(block['v'], 1, reason: 'the keys it defines are this reader\'s');
      expect(first, isNotNull);
      await c.close();
    });

    test(
        'an app published before the drive\'s password changed gets a key of '
        'its own, which the old drive key can not read', () async {
      final (settings, first) =
          await firstVersion(extraBlockKeys: {'x-note': 'kept'});
      await changeDrivePassword();
      final priced = capture();

      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      // Read from its sealed list, which only that key opens: it has no
      // fallback, so not the default single page.
      expect(c.state.appSinglePage, isFalse);
      await c.review();

      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      final second = priced.last.privateApp!;
      // Its sealed list was read with the key that opened its owner slot.
      expect(second.sealedBlock()['x-note'], 'kept');
      expect(priced.last.publicationId, _publicationId);
      expect(c.state.hasNewKey, isTrue);
      expect(c.state.hadPassword, isFalse);
      expect(second.publicationKey, isNot(first.publicationKey));
      final updated = {...settings, 'slots': second.slots};
      expect(
          await ownerPublicationKey(updated, List.filled(32, 7),
              allowApp: true),
          isNull,
          reason: 'the old drive key opens no slot of it');
      expect(
          await ownerPublicationKey(updated, newerDriveKey.bytes,
              allowApp: true),
          second.publicationKey);

      // Pricing again keeps the new key.
      c.back();
      await c.review();
      expect(priced.last.privateApp!.publicationKey, second.publicationKey);
      await c.close();

      // The update after it has nothing to replace.
      final next = await loadedUpdate(await resealed(updated, second));
      expect(next.state.stage, PublishStage.look,
          reason: next.state.blockedReason);
      expect(next.state.hasNewKey, isFalse);
      await next.review();
      expect(priced.last.privateApp!.publicationKey, second.publicationKey);
      expect(priced.last.privateApp!.slots, second.slots);
      await next.close();
    });

    test(
        'an app with a password asks for it again after the drive\'s password '
        'changed', () async {
      final (settings, first) =
          await firstVersion(password: 'a long password here!');
      await changeDrivePassword();
      final priced = capture();

      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      expect(c.state.hasNewKey, isTrue);
      expect(c.state.hadPassword, isTrue);
      expect(c.state.hasPassword, isFalse);
      expect(c.state.appOpens, AppOpensWith.password);
      expect(c.state.lookIsReady, isFalse, reason: 'no password is set yet');
      c.setPassword('correct horse battery staple wobble');
      expect(c.state.lookIsReady, isTrue);
      expect(c.state.appAddsPassword, isFalse,
          reason: 'the earlier link does not open this version');
      await c.review();

      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      final second = priced.last.privateApp!;
      expect([for (final s in second.slots) s['type']], ['owner', 'password']);
      expect(second.slots, isNot(contains(first.slots.last)));
      await c.close();
    });

    for (final paid in [true, false]) {
      test(
          'the drive password changed after a publish failed: '
          '${paid ? 'a bundle the wallet paid for is finished' : 'one not '
              'posted is refused'}', () async {
        addTearDown(() => DriveWriteKeys.keyCheck = null);
        var attempts = 0;
        when(() =>
                publisher.publish(any(), any(), onStep: any(named: 'onStep')))
            .thenAnswer((i) async {
          (i.positionalArguments.first as PublicationJob).bundlePosted = paid;
          attempts++;
          throw const PublicationFailure(PublicationStep.publication, 'Nope.');
        });
        final (settings, _) = await firstVersion();
        final c = await loadedUpdate(settings);
        await c.review();
        await c.publish();
        expect(c.state.stage, PublishStage.failed, reason: c.state.failure);

        DriveWriteKeys.keyCheck = (_, {required profileKey}) async => false;
        await c.retry();

        expect(attempts, paid ? 2 : 1);
        expect(
            c.state.stage, paid ? PublishStage.failed : PublishStage.blocked);
        await c.close();
      });
    }

    test('a list this version can not read refuses the update', () async {
      final (settings, first) = await firstVersion();
      final unknown = await Sealing().sealBlock(
          first.publicationKey,
          Uint8List.fromList(List.filled(12, 1)),
          padSealedBlock({
            'v': 99,
            'scope': {'type': 'app', 'folderId': _appFolder},
            'index': 'index.html',
            'paths': <String, Object?>{},
          }),
          settings);
      when(() => repository.readData('S' * 43))
          .thenAnswer((_) async => unknown);
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains("can't be updated here"));
      await c.close();
    });

    test('settings signed by someone else are never built on', () async {
      final (settings, _) = await firstVersion();
      when(() => repository.readTransactionOwner('OLDCFG'))
          .thenAnswer((_) async => 'someone-else');
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains("weren't signed by this drive"));
      await c.close();
    });

    test('a signer not indexed yet is "try again", not an accusation',
        () async {
      final (settings, _) = await firstVersion();
      when(() => repository.readTransactionOwner('OLDCFG'))
          .thenAnswer((_) async => null);
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains("isn't confirmed yet"));
      expect(c.state.blockedReason, isNot(contains('signed')));
      await c.close();
      expect((await loadedUpdate(settings, configTxId: null)).state.stage,
          PublishStage.blocked);
    });

    test('a failed read of the earlier list is "try again", not the format',
        () async {
      final (settings, _) = await firstVersion();
      when(() => repository.readData('S' * 43))
          .thenThrow(const PublicationReadException('down'));
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('Try again in a minute'));
      await c.close();
    });

    test('a signer that can not be asked is "try again"', () async {
      final (settings, _) = await firstVersion();
      when(() => repository.readTransactionOwner('OLDCFG'))
          .thenThrow(const PublicationReadException('down'));
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('Try again'));
      await c.close();
    });

    test('settings of another scope than the oldest version are refused',
        () async {
      final (settings, _) = await firstVersion();
      final other = {
        ...settings,
        'scope': {'type': 'folder', 'folderId': _appFolder},
      };
      final c = await loadedUpdate(other);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('began as'));
      await c.close();
    });

    test('settings that differ on a second gateway refuse the update',
        () async {
      final (settings, _) = await firstVersion();
      when(() => repository.bytesAgreeOnSecondGateway('OLDCFG', any()))
          .thenAnswer((_) async => false);
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('differ between gateways'));
      await c.close();
    });

    test('a manifest that differs on a second gateway refuses the update',
        () async {
      final (settings, _) = await firstVersion();
      when(() => repository.bytesAgreeOnSecondGateway('OLD', any()))
          .thenAnswer((_) async => false);
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('differ between gateways'));
      await c.close();
    });

    test('a manifest no second gateway can confirm is try again', () async {
      final (settings, _) = await firstVersion();
      when(() => repository.bytesAgreeOnSecondGateway('OLD', any()))
          .thenAnswer((_) async => null);
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('Try again in a minute'));
      await c.close();
    });

    test('no second gateway to ask is try again', () async {
      final (settings, _) = await firstVersion();
      when(() => repository.bytesAgreeOnSecondGateway('OLDCFG', any()))
          .thenAnswer((_) async => null);
      final c = await loadedUpdate(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('Try again in a minute'));
      await c.close();
    });

    test('settings of another publication are refused', () async {
      final (settings, _) = await firstVersion();
      final c = await loadedUpdate(
          {...settings, 'publicationId': 'someone-elses-publication'});
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains("aren't those of this"));
      await c.close();
    });

    test('settings naming another folder than the publication are refused',
        () async {
      final (settings, _) = await firstVersion();
      final other = {
        ...settings,
        'scope': {'type': 'app', 'folderId': 'someone-elses-folder'},
      };
      final c = await loadedUpdate(other);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('began as'));
      await c.close();
    });

    test('a latest version that is not of the oldest kind is refused',
        () async {
      final (settings, _) = await firstVersion();
      final mixed = Publication([
        PublishedVersion(
          txId: 'OLD',
          publicationId: _publicationId,
          driveId: _driveId,
          scope: const PublicationFolderScope(_appFolder),
          publishedAt: DateTime.utc(2026, 11, 2),
          isApp: true,
        ),
        PublishedVersion(
          txId: 'FIRST',
          publicationId: _publicationId,
          driveId: _driveId,
          scope: const PublicationFolderScope(_appFolder),
          publishedAt: DateTime.utc(2026, 11, 1),
        ),
      ]);
      final c = await loadedUpdate(settings, previous: mixed);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains('began as'));
      await c.close();
    });

    test('an app with a password keeps it, and can not drop it', () async {
      final (settings, _) =
          await firstVersion(password: 'a long password here!');
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async =>
          PublishedApp(
              configTxId: 'OLDCFG',
              configSha256: const [1],
              manifestSha256: const [2],
              paths: {'sealed': 'S' * 43},
              settings: settings,
              folderId: _appFolder,
              title: 't',
              description: ''));
      final priced = capture();
      final c = cubit(previous: previousOf());
      await c.load();
      expect(c.state.hasPassword, isTrue);
      expect(c.state.appOpens, AppOpensWith.password);
      c.setAppOpens(AppOpensWith.link);
      expect(c.state.appOpens, AppOpensWith.password);
      expect(c.state.lookIsReady, isTrue);
      await c.review();
      expect(priced.last.privateApp!.hasPassword, isTrue);
      await c.close();
    });

    test('a password is refused when its slot would be past the readable ones',
        () async {
      final (settings, _) = await firstVersion();
      final crowded = {
        ...settings,
        'slots': [
          ...settings['slots'] as List,
          for (var i = 0; i < 7; i++) {'type': 'future', 'n': i},
        ],
      };
      expect((crowded['slots'] as List), hasLength(8));
      final priced = capture();
      final c = await loadedUpdate(crowded);
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      // Priced for a link first, so a job and a cost exist to go stale.
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(c.state.cost, isNotNull);
      c.back();
      priced.clear();
      c.setAppOpens(AppOpensWith.password);
      c.setPassword('correct horse battery staple wobble');
      await c.review();
      expect(c.state.stage, PublishStage.failed);
      expect(c.state.failure, contains('too many access entries'));
      expect(priced, isEmpty, reason: 'nothing was priced');
      // Publish can't send a job priced before: there is none, and no cost.
      expect(c.state.cost, isNull);
      await c.publish();
      expect(c.state.stage, PublishStage.failed);
      verifyNever(
          () => publisher.publish(any(), any(), onStep: any(named: 'onStep')));
      await c.close();
    });

    test('a password can be added once, to an app that had none', () async {
      final (settings, _) = await firstVersion();
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async =>
          PublishedApp(
              configTxId: 'OLDCFG',
              configSha256: const [1],
              manifestSha256: const [2],
              paths: {'sealed': 'S' * 43},
              settings: settings,
              folderId: _appFolder,
              title: 't',
              description: ''));
      final priced = capture();
      final c = cubit(previous: previousOf());
      await c.load();
      expect(c.state.hasPassword, isFalse);
      c.setAppOpens(AppOpensWith.password);
      c.setPassword('correct horse battery staple wobble');
      await c.review();
      expect(priced.last.privateApp!.hasPassword, isTrue);
      await c.close();
    });
  });

  group('the index the publisher could not open', () {
    for (final failed in [true, false]) {
      test('${failed ? 'is' : 'is not'} said on the done screen', () async {
        when(() =>
                publisher.publish(any(), any(), onStep: any(named: 'onStep')))
            .thenAnswer((i) async {
          (i.positionalArguments.first as PublicationJob).indexCheck =
              failed ? AppIndexCheck.failed : AppIndexCheck.ok;
          return PublishedVersion(
            txId: 'MANIFEST',
            publicationId: 'p',
            driveId: _driveId,
            scope: const PublicationFolderScope(_appFolder),
            publishedAt: DateTime.utc(2026),
            isApp: true,
            indexFailed: failed,
          );
        });
        final c = cubit();
        await c.load();
        await c.review();
        await c.publish();
        expect(c.state.stage, PublishStage.done, reason: c.state.failure);
        expect(c.state.indexFailed, failed);
        expect(c.state.link, isNotNull, reason: 'the link is made either way');
        await c.close();
      });
    }
  });

  group('a release whose loader is not this build\'s', () {
    test('says so on the look, and the review is never reached', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => const PublicationRelease(
                manifestId: 'RELEASE_MANIFEST_00000000000000000000000000',
                manifest: {},
                indexHtml: '',
                version: '3.1.0',
                publicationVersion: 3,
                privateApps: 1,
                unlockHtml: '<html></html>',
                loaderProblem: 'The loader is not this build’s.',
              ));
      final c = cubit();
      await c.load();
      expect(c.state.stage, PublishStage.look);
      expect(c.state.appProblem, 'The loader is not this build’s.');
      expect(c.state.lookIsReady, isFalse);
      c.next();
      await c.review();
      expect(c.state.stage, PublishStage.look);
      verifyNever(() => estimator.estimate(
            sizeInBytes: any(named: 'sizeInBytes'),
            itemSizes: any(named: 'itemSizes'),
            wallet: any(named: 'wallet'),
            walletBalance: any(named: 'walletBalance'),
          ));
      await c.close();
    });

    test('a loader that matches says nothing', () async {
      final c = cubit();
      await c.load();
      expect(c.state.appProblem, isNull);
      await c.close();
    });
  });

  group('an update starts from what the app was', () {
    Future<(Map<String, dynamic>, Uint8List)> earlier(
        {required String index, String? fallback}) async {
      final ring = await FileKeys(driveDao: db.driveDao)
          .forDrive(_driveId, cipherKey: fakeUserJson.cipherKey);
      final key = Uint8List.fromList(List.filled(32, 9));
      final slots = await pageSlots(
        publicationKey: key,
        publicationId: _publicationId,
        driveKey: List.filled(32, 7),
      );
      expect(ring, isNotNull);
      final settings = <String, dynamic>{
        'version': 3,
        'privacy': 'private',
        'publicationId': _publicationId,
        'driveId': _driveId,
        'scope': {'type': 'app', 'folderId': _appFolder},
        'owner': 'O' * 43,
        'title': 'Old title',
        'description': '',
        'sealed': {
          'path': 'sealed',
          'txId': 'S' * 43,
          'cipher': 'AES256-GCM',
          'iv': b64u(List.filled(12, 1)),
        },
        'slots': slots,
        'viewer': {'release': 'v3.1.0', 'manifest': 'V' * 43},
      };
      final entry = SealedAppEntry(
        dataTxId: 'D' * 43,
        size: 1,
        type: 'text/html',
        cipher: 'AES256-GCM',
        iv: Uint8List.fromList(List.filled(12, 3)),
        key: Uint8List.fromList(List.filled(32, 5)),
      ).toJson();
      final block = padSealedBlock({
        'v': 1,
        'scope': {'type': 'app', 'folderId': _appFolder},
        'index': index,
        if (fallback != null) 'fallback': fallback,
        'paths': {index: entry, if (fallback != null) fallback: entry},
      });
      final sealed = await Sealing().sealBlock(
          key, Uint8List.fromList(List.filled(12, 1)), block, settings);
      return (settings, sealed);
    }

    Publication previousOf() => Publication([
          PublishedVersion(
            txId: 'OLD',
            publicationId: _publicationId,
            driveId: _driveId,
            scope: const PublicationFolderScope(_appFolder),
            publishedAt: DateTime.utc(2026, 11, 1),
            isApp: true,
          )
        ]);

    Future<PublishCubit> opened(Map<String, dynamic> settings,
        {Uint8List? sealed}) async {
      when(() => repository.readAppContent('OLD')).thenAnswer((_) async =>
          PublishedApp(
              configTxId: 'OLDCFG',
              configSha256: const [1],
              manifestSha256: const [2],
              settings: settings,
              folderId: _appFolder,
              title: 'Old title',
              description: '',
              paths: {'sealed': 'S' * 43}));
      if (sealed == null) {
        when(() => repository.readData('S' * 43))
            .thenAnswer((_) async => throw Exception('gateway'));
      } else {
        when(() => repository.readData('S' * 43))
            .thenAnswer((_) async => sealed);
      }
      final c = cubit(previous: previousOf());
      await c.load();
      return c;
    }

    test('its index and a single-page fallback come back', () async {
      final (settings, sealed) =
          await earlier(index: 'index.html', fallback: 'index.html');
      final c = await opened(settings, sealed: sealed);
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      expect(c.state.appIndex, 'index.html');
      expect(c.state.appSinglePage, isTrue);
      await c.close();
    });

    test('another index and no fallback come back too', () async {
      final (settings, sealed) = await earlier(index: 'docs/home.html');
      final c = await opened(settings, sealed: sealed);
      expect(c.state.appIndex, 'docs/home.html');
      expect(c.state.appSinglePage, isFalse);
      await c.close();
    });

    test('a list that cannot be read is why an update is refused', () async {
      final (settings, _) = await earlier(index: 'other.html');
      final c = await opened(settings);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains("can't be updated here"));
      await c.close();
    });
  });

  group('the gateway is asked once for each file', () {
    String ids(Invocation i) =>
        ((i.positionalArguments.first as Iterable<String>).toList()..sort())
            .join(',');

    test('Back then Next asks nothing more, and the key stays', () async {
      final asked = <String>[];
      when(() => repository.readDataCiphers(any())).thenAnswer((i) async {
        asked.add(ids(i));
        return {
          for (final id in i.positionalArguments.first as Iterable<String>)
            if (cipherTags[id] != null) id: cipherTags[id]!,
        };
      });
      final priced = capture();
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(asked, hasLength(1));

      c.back();
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(asked, hasLength(1), reason: 'every file was known');
      expect(priced.last.privateApp!.publicationKey,
          priced.first.privateApp!.publicationKey,
          reason: 'one key for the whole dialog');
      expect(priced.last.privateApp!.slots.first,
          priced.first.privateApp!.slots.first);

      // A password typed since is added to the same key.
      c.back();
      c.setAppOpens(AppOpensWith.password);
      c.setPassword('correct horse battery staple wobble');
      await c.review();
      expect(asked, hasLength(1));
      expect(priced.last.privateApp!.publicationKey,
          priced.first.privateApp!.publicationKey);
      expect(priced.last.privateApp!.hasPassword, isTrue);
      expect(priced.last.privateApp!.slots.first,
          priced.first.privateApp!.slots.first);
      await c.close();
    });

    test('Try again asks only for what is missing', () async {
      const late = 'ffffffff-0000-4000-8000-000000000002Data';
      final held = cipherTags.remove(late)!;
      final asked = <String>[];
      when(() => repository.readDataCiphers(any())).thenAnswer((i) async {
        asked.add(ids(i));
        return {
          for (final id in i.positionalArguments.first as Iterable<String>)
            if (cipherTags[id] != null) id: cipherTags[id]!,
        };
      });
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.blocked, PublishBlock.appFiles);
      expect(asked, hasLength(1));
      expect(asked.single, contains('000000000001Data'));

      cipherTags[late] = held;
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(asked, hasLength(2));
      expect(asked.last, late, reason: 'only the one that was not indexed');
      await c.close();
    });
  });

  group('a dialog closed while publishing', () {
    test('tells the owner the link that opens a password app', () async {
      final gate = Completer<PublishedVersion>();
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) => gate.future);
      final told = <String?>[];
      final priced = capture();
      final c = PublishCubit(
        drive: drive,
        folder: appFolder,
        asApp: true,
        onSettledAfterClose: told.add,
        holdGuard: (_) {},
        releaseGuard: (_) {},
        dependencies: PublishDependencies(
          driveDao: db.driveDao,
          fileKeys: FileKeys(driveDao: db.driveDao),
          profileCubit: profile,
          syncSkipSource: _Skip(),
          repository: repository,
          publisher: publisher,
          creationService: _Creation(),
          discovery: _Discovery(),
          costEstimator: estimator,
          viewer: 'ardrive',
          labels: const PublicationLabels(
              filesPage: 'a', openPage: 'b', moreFiles: 'c'),
          cardMark: () async => throw UnimplementedError(),
          fileCountLabel: (n) => '$n',
        ),
      );
      await c.load();
      c.setAppOpens(AppOpensWith.password);
      c.setPassword('correct horse battery staple wobble');
      await c.review();
      final publishing = c.publish();
      await pumpEventQueue();
      await c.close();
      gate.complete(PublishedVersion(
        txId: 'MANIFEST',
        publicationId: 'p',
        driveId: _driveId,
        scope: const PublicationFolderScope(_appFolder),
        publishedAt: DateTime.utc(2026),
        isApp: true,
      ));
      await publishing;
      expect(
          told,
          [
            'https://turbo-gateway.com/MANIFEST/#/?k=${priced.last.privateApp!.linkKey}'
          ],
          reason: 'the owner link, with the key: Open needs no password');
    });
  });

  group('the state', () {
    test('every app field is part of its equality', () {
      const base = PublishState(stage: PublishStage.look, isApp: true);
      expect(base.copyWith(appIndex: 'x.html'), isNot(base));
      expect(base.copyWith(appSinglePage: false), isNot(base));
      expect(base.copyWith(appOpens: AppOpensWith.password), isNot(base));
      expect(base.copyWith(ownerLink: 'https://x'), isNot(base));
      expect(base.copyWith(isApp: false), isNot(base));
    });

    test('an empty index is not ready', () {
      const s = PublishState(
          stage: PublishStage.look, isPrivatePage: true, isApp: true);
      expect(s.lookIsReady, isTrue);
      expect(s.copyWith(appIndex: '  ').lookIsReady, isFalse);
    });
  });
}
