import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ardrive/drive_state/domain/drive_state_format_version.dart';
import 'package:ardrive/core/crypto/crypto.dart' show ArDriveCrypto, DriveKey;
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/arns/domain/arns_nameable_item.dart' show arnsUrlFor;
import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/core/upload/cost_calculator.dart';
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_entity.dart';
import 'package:ardrive/drive_state_sqlite/drive_state_artifact_export.dart'
    show ArtifactScope;
import 'package:ardrive/drive_state/domain/drive_state_publish_cost.dart';
import 'package:ardrive/drive_state/domain/drive_state_sync_skip_status.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/private_page.dart'
    show ownerPublicationKey, pageSlots;
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show b64u, padSealedBlock;
import 'package:ardrive/publication/domain/sealed/sealing.dart' show Sealing;
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/publication_publisher.dart';
import 'package:ardrive/publication/presentation/publish/publish_cubit.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/license/license.dart';
import 'package:ardrive/turbo/models/free_upload_status.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../test_utils/fake_user.dart';
import '../../test_utils/utils.dart';
import '../publication_test_files.dart';

const _drive = 'c863be1f-a725-4554-9a9e-18268ed8a035';
const _root = '41520b33-28c1-4892-886b-b845a5709085';
const _folder = 'aaaaaaaa-0000-4000-8000-000000000001';
const _hiddenFolder = '99999999-0000-4000-8000-000000000007';
const _release = 'RELEASE_MANIFEST_00000000000000000000000000';

class _Repository extends Mock implements PublicationRepository {}

class _Publisher extends Mock implements PublicationPublisher {}

class _Names extends Mock implements ArNSFlowNameCubit {}

class _Creation extends Mock implements DriveStateCreationService {}

class _Estimator extends Mock implements DriveStatePublishCostEstimator {}

class _Skip implements DriveStateSyncSkipSource {
  DriveStateSyncSkipStatus status = const DriveStateSyncSkipStatus.clean();

  @override
  DriveStateSyncSkipStatus statusFor(String driveId) => status;
}

class _Discovery implements DriveStateDiscovery {
  List<DriveStateArtifactCandidate> candidates = [];

  @override
  Future<DriveStateDiscoveryResult> findCandidates({
    required String driveId,
    required String ownerAddress,
    int? minBlockHeight,
  }) async =>
      DriveStateDiscoveryResult(candidates: candidates);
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

void main() {
  late Database db;
  late Drive drive;
  late _Repository repository;
  late _Publisher publisher;
  late _Creation creation;
  late _Estimator estimator;
  late _Skip skip;
  late _Discovery discovery;
  late MockProfileCubit profile;
  final guard = <String>[];

  setUpAll(() {
    registerFallbackValue(getTestWallet());
    registerFallbackValue(BigInt.zero);
    registerFallbackValue(const ArtifactScope(''));
    registerFallbackValue(SecretKey(const [0]));
    registerFallbackValue(PublicationJob(
      publicationId: 'p',
      driveId: _drive,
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
      snapshot: const ReusedSnapshot(txId: 's', tags: {}),
      release: const PublicationRelease(
          manifestId: _release, manifest: {}, indexHtml: '', version: null),
      files: const [],
      fileCount: 0,
      labels: const PublicationLabels(
          filesPage: 'a', openPage: 'b', moreFiles: 'c'),
      method: UploadMethod.turbo,
    ));
  });

  Future<void> folder(String id, String? parent, {bool hidden = false}) =>
      db.into(db.folderEntries).insert(FolderEntriesCompanion.insert(
            id: id,
            driveId: _drive,
            name: id == _root ? 'My drive' : 'Projects',
            parentFolderId: Value(parent),
            isHidden: Value(hidden),
            path: '',
          ));

  setUp(() async {
    guard.clear();
    SharedPreferences.setMockInitialValues({});
    db = getTestDb();
    await db.into(db.drives).insert(DrivesCompanion.insert(
          id: _drive,
          rootFolderId: _root,
          ownerAddress: fakeUserJson.walletAddress,
          name: 'My drive',
          privacy: DrivePrivacyTag.public,
        ));
    drive = await db.driveDao.driveById(driveId: _drive).getSingle();
    await folder(_root, null);
    await folder(_folder, _root);
    await folder(_hiddenFolder, _root, hidden: true);
    await insertPublicationFile(db,
        driveId: _drive, id: 'a', name: 'a.txt', parentFolderId: _root);
    await insertPublicationFile(db,
        driveId: _drive, id: 'b', name: 'b.txt', parentFolderId: _folder);

    repository = _Repository();
    publisher = _Publisher();
    creation = _Creation();
    estimator = _Estimator();
    skip = _Skip();
    discovery = _Discovery();
    profile = MockProfileCubit();
    when(() => profile.state)
        .thenReturn(ProfileLoggedIn(user: fakeUserJson, useTurbo: true));
    when(() => profile.logoutIfWalletMismatch()).thenAnswer((_) async => false);
    when(() => repository.readRelease(any())).thenAnswer((_) async =>
        const PublicationRelease(
            manifestId: _release,
            manifest: {},
            indexHtml: '',
            version: '2.91.0'));
    when(() => publisher.sizeOf(any())).thenReturn(5000);
    when(() => publisher.itemSizesOf(any())).thenReturn([2000, 3000]);
    when(() => publisher.snapshotServes(any())).thenAnswer((_) async => true);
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
    FileEntry? fileEntry,
    Drive? onDrive,
    Future<({String cipher, String cipherIv})?> Function(String dataTxId)?
        cipherOf,
    Publication? previous,
    ArNSFlowNameCubit? names,
    void Function(String? link)? onSettledAfterClose,
    FileKeys? fileKeys,
    Future<bool> Function(
      String driveId, {
      required bool deep,
      required bool Function() isCancelled,
    })? syncDrive,
  }) =>
      PublishCubit(
        drive: onDrive ?? drive,
        folder: folderEntry,
        file: fileEntry,
        previous: previous,
        names: names,
        onSettledAfterClose: onSettledAfterClose,
        holdGuard: (_) => guard.add('hold'),
        releaseGuard: (_) => guard.add('release'),
        dependencies: PublishDependencies(
          driveDao: db.driveDao,
          fileKeys: fileKeys ?? FileKeys(driveDao: db.driveDao),
          profileCubit: profile,
          syncSkipSource: skip,
          repository: repository,
          publisher: publisher,
          creationService: creation,
          discovery: discovery,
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
          syncDrive: syncDrive,
          cipherOf: cipherOf ?? (_) async => null,
        ),
      );

  DriveStateArtifactCandidate freshSnapshot() => DriveStateArtifactCandidate(
        txId: 'NEWEST',
        ownerAddress: fakeUserJson.walletAddress,
        minedAtHeight: 100,
        tags: {
          'Drive-Id': _drive,
          'Entity-Type': 'drive-state',
          'State-Version': '0.3',
          'Entity-Count': '3',
          'Unix-Time': '${DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60}',
        },
      );

  PublishedVersion latest() => PublishedVersion(
        txId: 'LATEST',
        publicationId: 'pub-1',
        driveId: _drive,
        scope: const PublicationDriveScope(),
        publishedAt: DateTime.utc(2026, 10, 20),
      );

  PublishedContent content({
    required bool generatedCard,
    String license = '',
  }) =>
      PublishedContent(
        config: PublicationConfig.parse('''
{"version":1,"driveId":"$_drive","rootFolderId":"$_root",
 "scope":{"type":"drive"},"privacy":"public",
 "owner":"iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA",
 "snapshot":{"path":"snapshot","txId":"SNAPSHOT_TX_ID_0000000000000000000000000000","tags":{}},
 "title":"Phil's Archive","description":"Old words."$license,
 "images":{"social":"social.jpg"},"publishedAt":"2026-10-20T00:00:00Z"}'''),
        paths: const {'social.jpg': 'OLD_CARD'},
        generatedCard: generatedCard,
      );

  test('a release that opens no page is never published against', () async {
    // 2.90 has no page viewer: a page pinned to it would never open.
    when(() => repository.readRelease(any())).thenAnswer((_) async =>
        const PublicationRelease(
            manifestId: _release,
            manifest: {},
            indexHtml: '',
            version: '2.90.0',
            publicationVersion: 0));
    final c = cubit();
    await c.load();
    expect(c.state.stage, PublishStage.blocked);
    expect(c.state.blocked, PublishBlock.needsRelease);
    verifyNever(() => publisher.sizeOf(any()));
    await c.close();

    when(() => repository.readRelease(any())).thenAnswer((_) async =>
        const PublicationRelease(
            manifestId: _release,
            manifest: {},
            indexHtml: '',
            version: '3.0.0',
            publicationVersion: 1));
    final opens = cubit();
    await opens.load();
    expect(opens.state.stage, PublishStage.look);
    await opens.close();
  });

  test('a release that can\'t read the snapshot is never published against',
      () async {
    // The page would keep that release for ever, and never open.
    for (final version in [null, const DriveStateFormatVersion(0, 2)]) {
      when(() => repository.readRelease(any())).thenAnswer((_) async =>
          PublicationRelease(
              manifestId: _release,
              manifest: const {},
              indexHtml: '',
              version: '3.0.0',
              publicationVersion: 3,
              driveStateVersion: version));
      final c = cubit();
      await c.load();
      expect(c.state.blocked, PublishBlock.needsRelease, reason: '$version');
      verifyNever(() => publisher.sizeOf(any()));
      await c.close();
    }
  });

  test('closing while the release is read emits nothing more', () async {
    final read = Completer<PublicationRelease>();
    when(() => repository.readRelease(any())).thenAnswer((_) => read.future);
    final c = cubit();
    final loading = c.load();
    await pumpEventQueue();
    await c.close();
    read.complete(const PublicationRelease(
        manifestId: _release,
        manifest: {},
        indexHtml: '',
        version: '2.90.0',
        publicationVersion: 0));
    await loading;
  });

  test('a drive that is still syncing is not offered', () async {
    skip.status = const DriveStateSyncSkipStatus.unknown('Still syncing.');
    final c = cubit();
    await c.load();
    expect(c.state.stage, PublishStage.blocked);
    expect(c.state.blocked, PublishBlock.sync);
    expect(c.state.blockedReason, 'Still syncing.');
  });

  group('Sync drive, from a dialog blocked by sync', () {
    test('a drive this device has not read syncs on open, once', () async {
      // A new device, or after signing in again: the person would have to
      // sync anyway, so the dialog does it rather than asking.
      skip.status = const DriveStateSyncSkipStatus.unknown('Never synced.');
      final synced = <(String, bool)>[];
      final c = cubit(
          syncDrive: (driveId, {required deep, required isCancelled}) async {
        synced.add((driveId, deep));
        skip.status = const DriveStateSyncSkipStatus.clean();
        return true;
      });
      final stages = <PublishStage>[];
      final sub = c.stream.listen((s) => stages.add(s.stage));
      await c.load();
      await sub.cancel();

      expect(synced, [(_drive, false)]);
      expect(stages, contains(PublishStage.syncing));
      expect(stages, isNot(contains(PublishStage.blocked)));
      expect(c.state.stage, PublishStage.look);
    });

    test('syncs the drive and checks it again', () async {
      // The sync on open left the drive unread: Sync again is offered.
      skip.status = const DriveStateSyncSkipStatus.unknown('Never synced.');
      final synced = <(String, bool)>[];
      var calls = 0;
      final c = cubit(
          syncDrive: (driveId, {required deep, required isCancelled}) async {
        synced.add((driveId, deep));
        if (++calls == 2) skip.status = const DriveStateSyncSkipStatus.clean();
        return true;
      });
      await c.load();
      expect(c.state.blocked, PublishBlock.sync);
      expect(c.canSyncDrive, isTrue);

      final stages = <PublishStage>[];
      final sub = c.stream.listen((s) => stages.add(s.stage));
      await c.syncDrive();
      await sub.cancel();

      expect(synced, [(_drive, false), (_drive, false)]);
      expect(stages.first, PublishStage.syncing);
      expect(c.state.stage, PublishStage.look);
    });

    test('stays blocked, and can sync again, when the sync fails', () async {
      skip.status = const DriveStateSyncSkipStatus.unknown('Never synced.');
      final c = cubit(
          syncDrive: (_, {required deep, required isCancelled}) async =>
              throw Exception('offline'));
      await c.load();
      await c.syncDrive();

      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blocked, PublishBlock.sync);
      expect(c.canSyncDrive, isTrue);
    });

    test('skipped items are not synced on open: the owner is asked', () async {
      skip.status = const DriveStateSyncSkipStatus.skipped(
          skippedEntityCount: 3, reason: 'Could not read 3 items.');
      var calls = 0;
      final c =
          cubit(syncDrive: (_, {required deep, required isCancelled}) async {
        calls++;
        return true;
      });
      await c.load();
      expect(calls, 0);
      expect(c.state.blocked, PublishBlock.sync);
    });

    test('re-reads the drive from its start when items were skipped', () async {
      // A plain sync starts where the last one stopped: it would clear the
      // record of the skipped items without reading them, and the page would
      // leave them out for good.
      skip.status = const DriveStateSyncSkipStatus.skipped(
          skippedEntityCount: 3, reason: 'Could not read 3 items.');
      bool? deepAsked;
      final c =
          cubit(syncDrive: (_, {required deep, required isCancelled}) async {
        deepAsked = deep;
        return true;
      });
      await c.load();
      await c.syncDrive();

      expect(deepAsked, isTrue);
    });

    test('Continue anyway publishes as a clean drive would, for skipped items',
        () async {
      skip.status = const DriveStateSyncSkipStatus.skipped(
          skippedEntityCount: 3, reason: 'Could not read 3 items.');
      final c = cubit(
          syncDrive: (_, {required deep, required isCancelled}) async => true);
      await c.load();
      expect(c.state.blocked, PublishBlock.sync);
      expect(c.canContinueWithSkipped, isTrue);
      expect(c.skippedItemCount, 3);

      await c.continueWithSkipped();

      expect(c.state.stage, PublishStage.look);
      expect(c.state.blocked, isNull);
    });

    test('Continue anyway is not offered for any other sync block', () async {
      skip.status = const DriveStateSyncSkipStatus.unknown('Never synced.');
      final c = cubit(
          syncDrive: (_, {required deep, required isCancelled}) async => true);
      await c.load();
      expect(c.canContinueWithSkipped, isFalse);
      expect(c.skippedItemCount, isNull);

      await c.continueWithSkipped();

      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blocked, PublishBlock.sync);
    });

    test('the choice waives skipped items only: another block still blocks',
        () async {
      skip.status = const DriveStateSyncSkipStatus.skipped(
          skippedEntityCount: 3, reason: 'Could not read 3 items.');
      final c = cubit(
          syncDrive: (_, {required deep, required isCancelled}) async => true);
      await c.load();
      await c.continueWithSkipped();
      expect(c.state.stage, PublishStage.look);

      skip.status = const DriveStateSyncSkipStatus.unknown('Still syncing.');
      await c.load();
      expect(c.state.blocked, PublishBlock.sync);
      expect(c.state.blockedReason, 'Still syncing.');
    });

    test('a later sync that skipped a different number blocks again', () async {
      skip.status = const DriveStateSyncSkipStatus.skipped(
          skippedEntityCount: 3, reason: 'Could not read 3 items.');
      final c = cubit(
          syncDrive: (_, {required deep, required isCancelled}) async => true);
      await c.load();
      await c.continueWithSkipped();
      expect(c.state.stage, PublishStage.look);

      // An automatic sync finished meanwhile and skipped more.
      skip.status = const DriveStateSyncSkipStatus.skipped(
          skippedEntityCount: 5, reason: 'Could not read 5 items.');
      await c.load();
      expect(c.state.blocked, PublishBlock.sync);
      expect(c.skippedItemCount, 5);
    });

    test('says why when no sync could start', () async {
      skip.status = const DriveStateSyncSkipStatus.unknown('Never synced.');
      final c = cubit(
          syncDrive: (_, {required deep, required isCancelled}) async => false);
      await c.load();
      await c.syncDrive();

      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blockedReason, contains("couldn't start"));
      expect(c.canSyncDrive, isTrue);
    });

    test('tells the sync when the dialog has closed', () async {
      skip.status = const DriveStateSyncSkipStatus.unknown('Never synced.');
      final release = Completer<void>();
      bool Function()? cancelled;
      final c =
          cubit(syncDrive: (_, {required deep, required isCancelled}) async {
        cancelled = isCancelled;
        await release.future;
        return !isCancelled();
      });
      // The sync on open is the one running.
      final running = c.load();
      await Future<void>.delayed(Duration.zero);
      expect(cancelled!(), isFalse);
      await c.close();
      expect(cancelled!(), isTrue);
      release.complete();
      await running;
    });

    test('is not offered for other blocks, or without a way to sync', () async {
      skip.status = const DriveStateSyncSkipStatus.unknown('Never synced.');
      final c = cubit();
      await c.load();
      expect(c.canSyncDrive, isFalse, reason: 'no way to sync');

      skip.status = const DriveStateSyncSkipStatus.clean();
      final open = cubit(
          syncDrive: (_, {required deep, required isCancelled}) async => true);
      await open.load();
      expect(open.state.blocked, isNull);
      expect(open.canSyncDrive, isFalse);
    });
  });

  test('a hidden folder, unconfirmed uploads and an empty folder block',
      () async {
    final hidden =
        await db.driveDao.folderById(folderId: _hiddenFolder).getSingle();
    var c = cubit(folderEntry: hidden);
    await c.load();
    expect(c.state.blocked, PublishBlock.hiddenFolder);

    final empty = await db.driveDao.folderById(folderId: _folder).getSingle();
    await db.delete(db.fileEntries).go();
    c = cubit(folderEntry: empty);
    await c.load();
    expect(c.state.blocked, PublishBlock.empty);

    await insertPublicationFile(db,
        driveId: _drive,
        id: 'p',
        name: 'p.txt',
        parentFolderId: _root,
        status: TransactionStatus.pending);
    c = cubit();
    await c.load();
    expect(c.state.blocked, PublishBlock.pendingUploads);
  });

  // The dialog said "some uploads" and named nothing (issue #2366): it counts
  // what waits, each item once, the same items that block it.
  test('unconfirmed changes block, counted once per item', () async {
    Future<void> pendingTx(String id) => db
        .into(db.networkTransactions)
        .insertOnConflictUpdate(NetworkTransactionsCompanion.insert(
            id: id, status: const Value(TransactionStatus.pending)));

    // Two new uploads: metadata and data both pending, one item each.
    for (final id in ['p1', 'p2']) {
      await insertPublicationFile(db,
          driveId: _drive,
          id: id,
          name: '$id.txt',
          parentFolderId: _root,
          status: TransactionStatus.pending);
    }
    // A folder renamed, moved back and hidden: three pending changes, one
    // item.
    for (final (i, tx) in ['renameTx', 'moveTx', 'hideTx'].indexed) {
      await pendingTx(tx);
      await db.into(db.folderRevisions).insert(FolderRevisionsCompanion.insert(
            folderId: _folder,
            driveId: _drive,
            name: 'Projects',
            parentFolderId: const Value(_root),
            metadataTxId: tx,
            dateCreated: Value(DateTime.utc(2026, 10, 27, 18, i)),
            action: RevisionAction.rename,
          ));
    }
    // An upload into a hidden folder still blocks: a new snapshot would
    // refuse its metadata.
    await insertPublicationFile(db,
        driveId: _drive,
        id: 'h',
        name: 'h.txt',
        parentFolderId: _hiddenFolder,
        status: TransactionStatus.pending);
    // Data still on its way after its metadata was confirmed.
    await insertPublicationFile(db,
        driveId: _drive, id: 'd', name: 'd.txt', parentFolderId: _root);
    await pendingTx('dData');

    final c = cubit();
    await c.load();
    expect(c.state.blocked, PublishBlock.pendingUploads);
    expect(c.state.pendingChanges, 5,
        reason: 'p1, p2, the folder, h and d; not a or b');
  });

  test('nothing pending, nothing counted', () async {
    final c = cubit();
    await c.load();
    expect(c.state.blocked, isNull);
    expect(c.state.pendingChanges, 0);
  });

  test('choosing an image from the drive swaps the look, and Back returns',
      () async {
    final c = cubit();
    await c.load();
    c.openImageChooser(PublicationImageSlot.cover);
    expect(c.state.choosingSlot, PublicationImageSlot.cover);
    c.next();
    expect(c.state.stage, PublishStage.look, reason: 'Next waits for Back');
    expect(c.state.choosingSlot, PublicationImageSlot.cover);
    c.back();
    expect(c.state.choosingSlot, isNull);
    expect(c.state.stage, PublishStage.look);
  });

  test(
      'the look of a folder is its first step: Back goes nowhere (the dialog '
      'shows Cancel there)', () async {
    final c = cubit();
    await c.load();
    c.back();
    expect(c.state.stage, PublishStage.look);
  });

  test('a second Next while pricing does not price again', () async {
    final c = cubit();
    await c.load();
    c.next();
    final stage = c.state.stage;
    c.next();
    expect(stage, PublishStage.pricing);
    expect(c.state.stage, PublishStage.pricing);
  });

  test('the dialog opens on the look, titled with the name', () async {
    final c = cubit();
    await c.load();
    expect(c.state.stage, PublishStage.look);
    expect(c.state.summary!.fileCount, 2);
    expect(c.state.title, 'My drive');
    c.setTitle('   ');
    c.next();
    expect(c.state.stage, PublishStage.look, reason: 'a title is required');
    c.setTitle('x' * 90);
    expect(c.state.title.length, publicationTitleMax);
  });

  test('keywords: five at most, no repeats', () async {
    final c = cubit();
    await c.load();
    for (final k in ['a', 'b', 'a', 'c', 'd', 'e', 'f']) {
      c.addKeyword(k);
    }
    expect(c.state.keywords, ['a', 'b', 'c', 'd', 'e']);
    c.removeKeyword('b');
    expect(c.state.keywords, ['a', 'c', 'd', 'e']);
  });

  // GraphQL lags a new version: the name just pointed at it read "Points
  // elsewhere" until it caught up.
  test('the name step is told the new version is a publication', () async {
    discovery.candidates = [freshSnapshot()];
    when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
        .thenAnswer((_) async => PublishedVersion(
              txId: 'MANIFEST',
              publicationId: 'p',
              driveId: _drive,
              scope: const PublicationFolderScope('folder-1'),
              publishedAt: DateTime.utc(2026),
            ));
    final names = _Names();
    when(() => names.plannedNames).thenReturn(['news_acme']);
    when(() => names.hasWork).thenReturn(true);
    late PublishCubit c;
    // The name is the last step shown, and has begun once the page is up.
    final namingWhenApplied = <(List<String>, bool)>[];
    when(() => names.applyTo(any(), publication: any(named: 'publication')))
        .thenAnswer((_) async {
      namingWhenApplied.add((c.state.naming, c.state.namingStarted));
      return const ArNSFlowOutcome(live: ['news_acme']);
    });
    when(() => names.close()).thenAnswer((_) async {});

    c = cubit(names: names);
    await c.load();
    await c.review();
    final publishing = <PublishState>[];
    final sub = c.stream.listen(publishing.add);
    await c.publish();
    await sub.cancel();

    expect(c.state.stage, PublishStage.done);
    final first =
        publishing.firstWhere((s) => s.stage == PublishStage.publishing);
    expect(first.naming, ['news_acme']);
    expect(first.namingStarted, isFalse);
    expect(namingWhenApplied, hasLength(1));
    expect(namingWhenApplied.single.$1, ['news_acme']);
    expect(namingWhenApplied.single.$2, isTrue);
    verify(() => names.applyTo(
          'MANIFEST',
          publication: const ArNSPublicationItem(
            publicationId: 'p',
            driveId: _drive,
            scope: PublicationFolderScope('folder-1'),
            isLatestVersion: true,
          ),
        )).called(1);
  });

  test('an unchanged drive reuses its newest snapshot', () async {
    // Revisions in the fixture are dated now; a snapshot made later covers
    // them.
    discovery.candidates = [freshSnapshot()];
    final c = cubit();
    await c.load();
    await c.review();
    expect(c.state.stage, PublishStage.review);
    expect(c.state.reusesSnapshot, isTrue);
    verifyNever(() => creation.prepare(
          driveId: any(named: 'driveId'),
          driveKey: any(named: 'driveKey'),
          wallet: any(named: 'wallet'),
          isCancelled: any(named: 'isCancelled'),
        ));
  });

  test('a changed drive gets a new snapshot, and publishing gives a link',
      () async {
    discovery.candidates = [
      DriveStateArtifactCandidate(
        txId: 'OLD',
        ownerAddress: fakeUserJson.walletAddress,
        tags: const {
          'Drive-Id': _drive,
          'Entity-Type': 'drive-state',
          'State-Version': '0.3',
          'Unix-Time': '1000',
        },
      ),
    ];
    when(() => creation.prepare(
          driveId: any(named: 'driveId'),
          driveKey: any(named: 'driveKey'),
          wallet: any(named: 'wallet'),
          isCancelled: any(named: 'isCancelled'),
        )).thenAnswer((_) async => DriveStateCreationResult.prepared(
          PreparedDriveStateArtifact(
            entity: DriveStateEntity(
                id: 'x',
                driveId: _drive,
                blockEnd: 1,
                dataStart: 0,
                dataEnd: 1,
                entityCount: 4),
            driveId: _drive,
            driveName: 'My drive',
            entityCount: 4,
            sizeInBytes: 900,
          ),
        ));
    when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
        .thenAnswer((_) async => PublishedVersion(
              txId: 'MANIFEST',
              publicationId: 'p',
              driveId: _drive,
              scope: const PublicationDriveScope(),
              publishedAt: DateTime.utc(2026),
            ));
    final c = cubit();
    await c.load();
    c.setOwnerName('Phil');
    await c.review();
    expect(c.state.reusesSnapshot, isFalse);
    expect(c.state.canPublish, isTrue);
    await c.publish();
    expect(c.state.stage, PublishStage.done);
    expect(c.state.link, 'https://turbo-gateway.com/MANIFEST/');
    final job = verify(() => publisher.publish(captureAny(), any(),
        onStep: any(named: 'onStep'))).captured.single as PublicationJob;
    expect(job.snapshot, isA<NewSnapshot>());
    expect(job.ownerName, 'Phil');
    expect(job.fileCount, 2);
    expect(job.social, isA<NewPublicationImage>(),
        reason: 'the generated card');

    // The display name is offered again next time.
    final next = cubit();
    await next.load();
    expect(next.state.ownerName, 'Phil');
  });

  group('the wallet check before publishing', () {
    test('on another wallet, publishes nothing', () async {
      discovery.candidates = [freshSnapshot()];
      when(() => profile.logoutIfWalletMismatch())
          .thenAnswer((_) async => true);
      final c = cubit();
      await c.load();
      await c.review();
      await c.publish();

      expect(c.state.stage, PublishStage.review);
      verifyNever(
          () => publisher.publish(any(), any(), onStep: any(named: 'onStep')));
    });

    test(
        'Wander unavailable, then Cancel: publishes nothing, the review '
        'stays', () async {
      discovery.candidates = [freshSnapshot()];
      when(() => profile.logoutIfWalletMismatch()).thenThrow(
        const ArConnectUnavailableException(
          ArConnectUnavailableReason.noAnswer,
        ),
      );
      final c = cubit();
      await c.load();
      await c.review();
      await c.publish();

      expect(c.state.stage, PublishStage.review);
      expect(c.state.canPublish, isTrue);
      verifyNever(
          () => publisher.publish(any(), any(), onStep: any(named: 'onStep')));
    });

    // The Publish button stays enabled while the wallet is checked, so a
    // second tap reaches the cubit before the first has left the review.
    test('a second tap while the wallet is checked publishes once', () async {
      discovery.candidates = [freshSnapshot()];
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async => latest());
      final checked = Completer<bool>();
      when(() => profile.logoutIfWalletMismatch())
          .thenAnswer((_) => checked.future);
      final c = cubit();
      await c.load();
      await c.review();

      final first = c.publish();
      final second = c.publish();
      checked.complete(false);
      await Future.wait([first, second]);

      expect(c.state.stage, PublishStage.done);
      verify(() =>
              publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .called(1);
    });

    test('the method shown at Publish is the one that pays', () async {
      discovery.candidates = [freshSnapshot()];
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async => latest());
      final checked = Completer<bool>();
      when(() => profile.logoutIfWalletMismatch())
          .thenAnswer((_) => checked.future);
      final c = cubit();
      await c.load();
      await c.review();
      final before = c.state.method;
      final other =
          before == UploadMethod.turbo ? UploadMethod.ar : UploadMethod.turbo;

      final publishing = c.publish();
      c.setUploadMethod(other);
      checked.complete(false);
      await publishing;

      final job = verify(() => publisher.publish(captureAny(), any(),
          onStep: any(named: 'onStep'))).captured.single as PublicationJob;
      expect(job.method, before);
    });

    test('the review knows while the wallet is checked', () async {
      discovery.candidates = [freshSnapshot()];
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async => latest());
      final checked = Completer<bool>();
      when(() => profile.logoutIfWalletMismatch())
          .thenAnswer((_) => checked.future);
      final c = cubit();
      await c.load();
      await c.review();
      expect(c.state.checkingWallet, isFalse);

      final publishing = c.publish();
      expect(c.state.checkingWallet, isTrue);
      checked.complete(false);
      await publishing;

      expect(c.state.checkingWallet, isFalse);
    });

    test('Next waits for a picked image still being cropped', () async {
      final c = cubit();
      await c.load();
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      c.emit(c.state.copyWith(
        stage: PublishStage.look,
        title: 'Archive',
        imageProcessing: true,
      ));

      c.next();

      expect(c.state.stage, PublishStage.look);
    });

    test('Back while the wallet is checked publishes nothing', () async {
      discovery.candidates = [freshSnapshot()];
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async => latest());
      final checked = Completer<bool>();
      when(() => profile.logoutIfWalletMismatch())
          .thenAnswer((_) => checked.future);
      final c = cubit();
      await c.load();
      await c.review();

      final publishing = c.publish();
      c.back();
      checked.complete(false);
      await publishing;

      expect(c.state.stage, PublishStage.look);
      verifyNever(
          () => publisher.publish(any(), any(), onStep: any(named: 'onStep')));
    });

    test('a second Try again while the wallet is checked publishes once',
        () async {
      discovery.candidates = [freshSnapshot()];
      var attempts = 0;
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async {
        if (attempts++ == 0) {
          throw const PublicationFailure(PublicationStep.publication, 'Nope.');
        }
        return latest();
      });
      final c = cubit();
      await c.load();
      await c.review();
      await c.publish();
      expect(c.state.stage, PublishStage.failed);

      final checked = Completer<bool>();
      when(() => profile.logoutIfWalletMismatch())
          .thenAnswer((_) => checked.future);
      final first = c.retry();
      final second = c.retry();
      checked.complete(false);
      await Future.wait([first, second]);

      expect(c.state.stage, PublishStage.done);
      expect(attempts, 2, reason: 'the failed try, then one retry');
    });
  });

  test('a failed publish says why and can be tried again', () async {
    discovery.candidates = [freshSnapshot()];
    var attempts = 0;
    when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
        .thenAnswer((_) async {
      if (attempts++ == 0) {
        throw const PublicationFailure(PublicationStep.publication, 'Nope.');
      }
      return PublishedVersion(
        txId: 'MANIFEST',
        publicationId: 'p',
        driveId: _drive,
        scope: const PublicationDriveScope(),
        publishedAt: DateTime.utc(2026),
      );
    });
    final c = cubit();
    await c.load();
    await c.review();
    await c.publish();
    expect(c.state.stage, PublishStage.failed);
    expect(c.state.failure, 'Nope.');
    await c.retry();
    expect(c.state.stage, PublishStage.done);
    final jobs = verify(() => publisher.publish(captureAny(), any(),
        onStep: any(named: 'onStep'))).captured;
    expect(identical(jobs[0], jobs[1]), isTrue,
        reason: 'the same job, so nothing is paid for twice');
  });

  group('priced again after a failure, back through the look', () {
    void failOnce() {
      var attempts = 0;
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async {
        if (attempts++ == 0) {
          throw const PublicationFailure(PublicationStep.publication, 'Nope.');
        }
        return PublishedVersion(
          txId: 'MANIFEST',
          publicationId: 'p',
          driveId: _drive,
          scope: const PublicationDriveScope(),
          publishedAt: DateTime.utc(2026),
        );
      });
    }

    List<PublicationJob> jobs() =>
        verify(() => publisher.publish(captureAny(), any(),
            onStep: any(named: 'onStep'))).captured.cast<PublicationJob>();

    test('an unchanged look keeps the job, with all it sent', () async {
      discovery.candidates = [freshSnapshot()];
      failOnce();
      final c = cubit();
      await c.load();
      await c.review();
      await c.publish();
      c
        ..back() // to the review
        ..back(); // to the look
      expect(c.state.stage, PublishStage.look);
      await c.review();
      await c.publish();
      expect(c.state.stage, PublishStage.done);
      final run = jobs();
      expect(identical(run[0], run[1]), isTrue,
          reason: 'nothing signed or sent is redone');
    });

    test('a changed look is a new job for the same publication', () async {
      discovery.candidates = [freshSnapshot()];
      failOnce();
      final c = cubit();
      await c.load();
      await c.review();
      await c.publish();
      c
        ..back()
        ..back()
        ..setTitle('A new title');
      await c.review();
      await c.publish();
      final run = jobs();
      expect(identical(run[0], run[1]), isFalse);
      expect(run[1].title, 'A new title');
      expect(run[1].publicationId, run[0].publicationId,
          reason: 'never a second publication of the same thing');
    });
  });

  test(
      'an update is prefilled from the published version and opens on the '
      'look', () async {
    discovery.candidates = [freshSnapshot()];
    when(() => repository.readContent('LATEST'))
        .thenAnswer((_) async => PublishedContent(
              config: PublicationConfig.parse('''
{"version":1,"driveId":"$_drive","rootFolderId":"$_root",
 "scope":{"type":"drive"},"privacy":"public",
 "owner":"iKryOeZQMONi2965nKz528htMMN_sBcjlhc-VncoRjA","ownerName":"Phil",
 "snapshot":{"path":"snapshot","txId":"SNAPSHOT_TX_ID_0000000000000000000000000000","tags":{}},
 "title":"Phil's Archive","description":"Old words.",
 "images":{"social":"social.jpg"},"publishedAt":"2026-10-20T00:00:00Z"}'''),
              paths: const {},
              keywords: const ['photos'],
            ));
    final previous = Publication([
      PublishedVersion(
        txId: 'LATEST',
        publicationId: 'pub-1',
        driveId: _drive,
        scope: const PublicationDriveScope(),
        publishedAt: DateTime.utc(2026, 10, 20),
      ),
    ]);
    final c = cubit(previous: previous);
    await c.load();
    expect(c.state.isUpdate, isTrue);
    expect(c.state.title, "Phil's Archive");
    expect(c.state.description, 'Old words.');
    expect(c.state.keywords, ['photos']);
    expect(c.state.stage, PublishStage.look, reason: 'an update opens on it');
  });

  test('a pricing failure after an edit never publishes the earlier job',
      () async {
    discovery.candidates = [freshSnapshot()];
    final c = cubit();
    await c.load();
    await c.review();
    expect(c.state.stage, PublishStage.review);
    c.back();
    c.setTitle('A new title');
    when(() => estimator.estimate(
          sizeInBytes: any(named: 'sizeInBytes'),
          itemSizes: any(named: 'itemSizes'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).thenThrow(Exception('timeout'));
    await c.review();
    expect(c.state.stage, PublishStage.failed);
    when(() => estimator.estimate(
          sizeInBytes: any(named: 'sizeInBytes'),
          itemSizes: any(named: 'itemSizes'),
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).thenAnswer((_) async => _cost());
    await c.retry();
    expect(c.state.stage, PublishStage.review, reason: 'priced again');
    verifyNever(
        () => publisher.publish(any(), any(), onStep: any(named: 'onStep')));
  });

  test('a folder inside a hidden folder is blocked like a hidden one',
      () async {
    const inside = 'abababab-0000-4000-8000-00000000000a';
    await folder(inside, _hiddenFolder);
    await insertPublicationFile(db,
        driveId: _drive, id: 'z', name: 'z.txt', parentFolderId: inside);
    final c = cubit(
        folderEntry:
            await db.driveDao.folderById(folderId: inside).getSingle());
    await c.load();
    expect(c.state.blocked, PublishBlock.hiddenFolder);
  });

  test("an update keeps the owner's own card and a UDL's terms", () async {
    discovery.candidates = [freshSnapshot()];
    when(() => repository.readContent('LATEST'))
        .thenAnswer((_) async => content(
              generatedCard: false,
              license: ',"license":{"name":"Universal Data License",'
                  '"shortName":"UDL","definitionTxId":'
                  '"${udlLicenseMetaV2.licenseDefinitionTxId}",'
                  '"params":{"License-Fee":"One-Time-0.1"}}',
            ));
    // The card cannot be read back; it is still kept as it was.
    when(() => repository.readData(any())).thenThrow(Exception('offline'));
    when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
        .thenAnswer((_) async => latest());
    final c = cubit(previous: Publication([latest()]));
    await c.load();
    expect(c.state.licence?.params, {'License-Fee': 'One-Time-0.1'});
    await c.review();
    await c.publish();
    final job = verify(() => publisher.publish(captureAny(), any(),
        onStep: any(named: 'onStep'))).captured.single as PublicationJob;
    expect(job.social, isA<ExistingPublicationImage>());
    expect((job.social as ExistingPublicationImage).files,
        {'social.jpg': 'OLD_CARD'});
    expect(job.generatedCard, isFalse);
    expect(job.license?['params'], {'License-Fee': 'One-Time-0.1'});
  });

  test('a generated card is kept while nothing it shows changes', () async {
    discovery.candidates = [freshSnapshot()];
    when(() => repository.readContent('LATEST'))
        .thenAnswer((_) async => content(generatedCard: true));
    when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
        .thenAnswer((_) async => latest());
    final c = cubit(previous: Publication([latest()]));
    await c.load();
    await c.review();
    await c.publish();
    var job = verify(() => publisher.publish(captureAny(), any(),
        onStep: any(named: 'onStep'))).captured.single as PublicationJob;
    expect(job.social, isA<ExistingPublicationImage>());
    expect(job.generatedCard, isTrue);

    final edited = cubit(
      previous: Publication([latest()]),
    );
    await edited.load();
    edited.setTitle('Something else');
    await edited.review();
    await edited.publish();
    job = verify(() => publisher.publish(captureAny(), any(),
        onStep: any(named: 'onStep'))).captured.single as PublicationJob;
    expect(job.social, isA<NewPublicationImage>(), reason: 'redrawn');
  });

  void publishes() =>
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async => latest());

  group('the view visitors see', () {
    Future<FolderEntry> photoFolder(int photos,
        {String type = 'image/jpeg'}) async {
      for (var i = 0; i < photos; i++) {
        await insertPublicationFile(db,
            driveId: _drive,
            id: 'photo$i$type',
            name: 'photo$i.jpg',
            parentFolderId: _folder,
            contentType: type);
      }
      return db.driveDao.folderById(folderId: _folder).getSingle();
    }

    test('starts as the list for a drive of text files', () async {
      final c = cubit();
      await c.load();

      expect(c.state.stage, PublishStage.look);
      expect(c.state.defaultView, ExplorerViewMode.list);
    });

    test('starts as the gallery for a folder that is mostly photos', () async {
      final folderEntry = await photoFolder(8);
      final c = cubit(folderEntry: folderEntry);
      await c.load();

      expect(c.state.defaultView, ExplorerViewMode.gallery);
    });

    test('starts as the list for a folder that is mostly documents', () async {
      final folderEntry = await photoFolder(8, type: 'application/pdf');
      final c = cubit(folderEntry: folderEntry);
      await c.load();

      expect(c.state.defaultView, ExplorerViewMode.list);
    });

    test('the owner can change it, and the page is published as chosen',
        () async {
      discovery.candidates = [freshSnapshot()];
      publishes();
      final c = cubit();
      await c.load();
      expect(c.state.defaultView, ExplorerViewMode.list);

      c.setDefaultView(ExplorerViewMode.gallery);
      expect(c.state.defaultView, ExplorerViewMode.gallery);
      await c.review();
      await c.publish();
      var job = verify(() => publisher.publish(captureAny(), any(),
          onStep: any(named: 'onStep'))).captured.single as PublicationJob;
      expect(job.defaultView, ExplorerViewMode.gallery);
      expect(job.defaultViewField, 'gallery');

      final other = cubit();
      await other.load();
      await other.review();
      await other.publish();
      job = verify(() => publisher.publish(captureAny(), any(),
          onStep: any(named: 'onStep'))).captured.single as PublicationJob;
      expect(job.defaultView, ExplorerViewMode.list);
      expect(job.defaultViewField, isNull);

      final third = cubit();
      await third.load();
      third.setDefaultView(ExplorerViewMode.columns);
      await third.review();
      await third.publish();
      job = verify(() => publisher.publish(captureAny(), any(),
          onStep: any(named: 'onStep'))).captured.single as PublicationJob;
      expect(job.defaultViewField, 'columns');
    });

    test('an update starts from the published page, not from the rule',
        () async {
      discovery.candidates = [freshSnapshot()];
      publishes();
      // A drive of text files, published before the choice existed.
      when(() => repository.readContent('LATEST'))
          .thenAnswer((_) async => content(generatedCard: true));
      var c = cubit(previous: Publication([latest()]));
      await c.load();
      expect(c.state.defaultView, ExplorerViewMode.list);

      // Published as a gallery: the update opens on it.
      when(() => repository.readContent('LATEST')).thenAnswer((_) async =>
          content(generatedCard: true, license: ',"defaultView":"gallery"'));
      c = cubit(previous: Publication([latest()]));
      await c.load();
      expect(c.state.defaultView, ExplorerViewMode.gallery);
      await c.review();
      await c.publish();
      final job = verify(() => publisher.publish(captureAny(), any(),
          onStep: any(named: 'onStep'))).captured.single as PublicationJob;
      expect(job.defaultView, ExplorerViewMode.gallery);
    });
  });

  group('the leave-page guard', () {
    test('is held while publishing and released when done', () async {
      discovery.candidates = [freshSnapshot()];
      final during = <String>[];
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async {
        during.addAll(guard);
        return latest();
      });
      final c = cubit();
      await c.load();
      await c.review();
      expect(guard.where((g) => g == 'hold'), isEmpty,
          reason: 'nothing is at risk before Publish');
      await c.publish();
      expect(during.last, 'hold');
      expect(c.state.stage, PublishStage.done);
      expect(guard.last, 'release');
    });

    test('is released when publishing fails', () async {
      discovery.candidates = [freshSnapshot()];
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenThrow(
              const PublicationFailure(PublicationStep.publication, 'Nope.'));
      final c = cubit();
      await c.load();
      await c.review();
      await c.publish();
      expect(c.state.stage, PublishStage.failed);
      expect(guard, contains('hold'));
      expect(guard.last, 'release');
    });

    test('outlives a dialog closed mid-publish until the upload settles',
        () async {
      discovery.candidates = [freshSnapshot()];
      final gate = Completer<PublishedVersion>();
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) => gate.future);
      final c = cubit();
      await c.load();
      await c.review();
      unawaited(c.publish());
      await pumpEventQueue();
      expect(guard.last, 'hold');
      await c.close();
      expect(guard.last, 'hold', reason: 'the upload is still running');
      gate.complete(latest());
      await pumpEventQueue();
      expect(guard.last, 'release');
    });

    test('is released when the dialog closes with nothing running', () async {
      discovery.candidates = [freshSnapshot()];
      final c = cubit();
      await c.load();
      await c.review();
      await c.close();
      expect(guard.where((g) => g == 'hold'), isEmpty);
      expect(guard.last, 'release');
    });
  });

  group('closed while publishing', () {
    late Completer<PublishedVersion> gate;
    late List<String?> told;

    Future<PublishCubit> closedMidPublish() async {
      discovery.candidates = [freshSnapshot()];
      gate = Completer<PublishedVersion>();
      told = [];
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) => gate.future);
      final c = cubit(onSettledAfterClose: told.add);
      await c.load();
      await c.review();
      unawaited(c.publish());
      await pumpEventQueue();
      expect(c.state.stage, PublishStage.publishing);
      await c.close();
      expect(told, isEmpty, reason: 'nothing has settled yet');
      expect(guard.last, 'hold', reason: 'the upload is still running');
      return c;
    }

    test('says the page is published, with its link', () async {
      await closedMidPublish();
      gate.complete(PublishedVersion(
        txId: 'MANIFEST',
        publicationId: 'p',
        driveId: _drive,
        scope: const PublicationDriveScope(),
        publishedAt: DateTime.utc(2026),
      ));
      await pumpEventQueue();
      expect(told, ['https://turbo-gateway.com/MANIFEST/']);
      expect(guard.last, 'release');
    });

    test('says it stopped when it fails', () async {
      await closedMidPublish();
      gate.completeError(
          const PublicationFailure(PublicationStep.publication, 'Nope.'));
      await pumpEventQueue();
      expect(told, [null]);
      expect(guard.last, 'release');
    });

    test('says it stopped when it fails unexpectedly', () async {
      await closedMidPublish();
      gate.completeError(StateError('boom'));
      await pumpEventQueue();
      expect(told, [null]);
      expect(guard.last, 'release');
    });

    test('says nothing when the dialog is still open', () async {
      discovery.candidates = [freshSnapshot()];
      publishes();
      final told = <String?>[];
      final c = cubit(onSettledAfterClose: told.add);
      await c.load();
      await c.review();
      await c.publish();
      expect(c.state.stage, PublishStage.done);
      expect(told, isEmpty, reason: 'the dialog shows it');
    });
  });

  test('a snapshot the gateway does not serve is not reused', () async {
    discovery.candidates = [freshSnapshot()];
    when(() => publisher.snapshotServes('NEWEST'))
        .thenAnswer((_) async => false);
    when(() => creation.prepare(
          driveId: any(named: 'driveId'),
          driveKey: any(named: 'driveKey'),
          wallet: any(named: 'wallet'),
          isCancelled: any(named: 'isCancelled'),
        )).thenAnswer((_) async => DriveStateCreationResult.prepared(
          PreparedDriveStateArtifact(
            entity: DriveStateEntity(
                id: 'x',
                driveId: _drive,
                blockEnd: 1,
                dataStart: 0,
                dataEnd: 1,
                entityCount: 3),
            driveId: _drive,
            driveName: 'My drive',
            entityCount: 3,
            sizeInBytes: 900,
          ),
        ));
    final c = cubit();
    await c.load();
    await c.review();
    expect(c.state.stage, PublishStage.review);
    expect(c.state.reusesSnapshot, isFalse);
    verify(() => publisher.snapshotServes('NEWEST')).called(1);
  });

  test('the cost is checked item by item', () async {
    discovery.candidates = [freshSnapshot()];
    final c = cubit();
    await c.load();
    await c.review();
    verify(() => estimator.estimate(
          sizeInBytes: 5000,
          itemSizes: [2000, 3000],
          wallet: any(named: 'wallet'),
          walletBalance: any(named: 'walletBalance'),
        )).called(1);
  });

  group('the display name', () {
    test('is free text, and a title may say ArDrive', () async {
      discovery.candidates = [freshSnapshot()];
      publishes();
      final c = cubit();
      await c.load();
      c.setTitle('ArDrive Photos Drive');
      c.setOwnerName('ArDrive Support');
      c.next();
      await c.review();
      expect(c.state.stage, PublishStage.review);
      await c.publish();
      expect(c.state.stage, PublishStage.done);
      final job = verify(() => publisher.publish(captureAny(), any(),
          onStep: any(named: 'onStep'))).captured.single as PublicationJob;
      expect(job.title, 'ArDrive Photos Drive');
      expect(job.ownerName, 'ArDrive Support');
    });
  });

  group('a file', () {
    const fileRelease = PublicationRelease(
      manifestId: _release,
      manifest: {},
      indexHtml: '',
      version: '2.92.0',
      publicationVersion: 2,
    );

    Future<FileEntry> fileNamed(
      String id,
      String name, {
      String driveId = _drive,
      String parent = _root,
      bool hidden = false,
      String status = TransactionStatus.confirmed,
    }) async {
      await insertPublicationFile(db,
          driveId: driveId,
          id: id,
          name: name,
          parentFolderId: parent,
          hidden: hidden,
          status: status);
      return db.driveDao.fileById(fileId: id).getSingle();
    }

    Future<Drive> privateDrive() async {
      const id = 'dddddddd-0000-4000-8000-000000000009';
      await db.into(db.drives).insert(DrivesCompanion.insert(
            id: id,
            rootFolderId: 'private-root',
            ownerAddress: fakeUserJson.walletAddress,
            name: 'Private',
            privacy: DrivePrivacyTag.private,
          ));
      return db.driveDao.driveById(driveId: id).getSingle();
    }

    setUp(() {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => fileRelease);
    });

    test('opens on How, its page by default, titled with its name', () async {
      final c = cubit(fileEntry: await fileNamed('lake', 'Lake.jpg'));
      await c.load();
      await pumpEventQueue();

      expect(c.state.stage, PublishStage.how);
      expect(c.state.how, FilePublishHow.page);
      expect(c.state.filePages, FilePageAvailability.available);
      expect(c.state.title, 'Lake.jpg');
      c.next();
      expect(c.state.stage, PublishStage.look);
      c.back();
      expect(c.state.stage, PublishStage.how);
      await c.close();
    });

    test('a web page is published as itself by default', () async {
      final c = cubit(fileEntry: await fileNamed('site', 'index.html'));
      await c.load();

      expect(c.state.how, FilePublishHow.itself);
      c.next();
      expect(c.state.stage, PublishStage.itself);
      expect(c.fileLink, 'https://turbo-gateway.com/siteData');
      await c.close();
    });

    test('a release that cannot open file pages offers only the file itself',
        () async {
      when(() => repository.readRelease(any())).thenAnswer((_) async =>
          const PublicationRelease(
              manifestId: _release,
              manifest: {},
              indexHtml: '',
              version: null));
      final c = cubit(fileEntry: await fileNamed('lake', 'Lake.jpg'));
      await c.load();
      await pumpEventQueue();

      expect(c.state.filePages, FilePageAvailability.needsRelease);
      // Moved to the one choice there is, rather than a disabled Next.
      expect(c.state.how, FilePublishHow.itself);
      expect(c.state.howIsReady, isTrue);
      c.setHow(FilePublishHow.page);
      expect(c.state.howIsReady, isFalse);
      c.next();
      expect(c.state.stage, PublishStage.how);
      await c.close();
    });

    test('the file itself never waits on the release', () async {
      final release = Completer<PublicationRelease>();
      when(() => repository.readRelease(any()))
          .thenAnswer((_) => release.future);
      final c = cubit(fileEntry: await fileNamed('site', 'index.html'));
      await c.load();

      expect(c.state.stage, PublishStage.how);
      expect(c.state.filePages, FilePageAvailability.checking);
      c.next();
      expect(c.state.stage, PublishStage.itself);
      release.complete(fileRelease);
      await c.close();
    });

    test('a hidden file, or one in a hidden folder, is not published',
        () async {
      final hidden =
          cubit(fileEntry: await fileNamed('h', 'h.txt', hidden: true));
      await hidden.load();
      expect(hidden.state.blocked, PublishBlock.hiddenFile);
      await hidden.close();

      final inHidden = cubit(
          fileEntry: await fileNamed('i', 'i.txt', parent: _hiddenFolder));
      await inHidden.load();
      expect(inHidden.state.blocked, PublishBlock.hiddenFile);
      await inHidden.close();
    });

    test('needs no drive sync: a file page publishes no snapshot', () async {
      skip.status =
          const DriveStateSyncSkipStatus.unknown('No sync has finished yet.');
      final c = cubit(fileEntry: await fileNamed('lake', 'Lake.jpg'));
      await c.load();

      expect(c.state.stage, PublishStage.how);
      expect(c.state.blocked, isNull);
      await c.close();
    });

    test('a failed upload is not published', () async {
      final c = cubit(
          fileEntry:
              await fileNamed('x', 'x.txt', status: TransactionStatus.failed));
      await c.load();
      expect(c.state.blocked, PublishBlock.failedUpload);
      await c.close();
    });

    test('waits for its upload to be confirmed', () async {
      final c = cubit(
          fileEntry:
              await fileNamed('p', 'p.txt', status: TransactionStatus.pending));
      await c.load();
      expect(c.state.blocked, PublishBlock.pendingUploads);
      await c.close();
    });

    test('a page is priced with no snapshot and names its file', () async {
      final c = cubit(fileEntry: await fileNamed('lake', 'Lake.jpg'));
      await c.load();
      await pumpEventQueue();
      c.next();
      await c.review();

      expect(c.state.stage, PublishStage.review);
      expect(c.state.reusesSnapshot, isFalse);
      final job = verify(() => publisher.sizeOf(captureAny())).captured.last
          as PublicationJob;
      expect(job.snapshot, isA<NoSnapshot>());
      expect(job.scope, const PublicationFileScope('lake'));
      expect(job.privacy, DrivePrivacyTag.public);
      expect(job.file, {
        'dataTxId': 'lakeData',
        'metadataTxId': 'lakeMeta',
        'name': 'Lake.jpg',
        'size': 1,
      });
      expect(job.files, isEmpty);
      verifyNever(() => creation.prepare(
            driveId: any(named: 'driveId'),
            driveKey: any(named: 'driveKey'),
            wallet: any(named: 'wallet'),
            isCancelled: any(named: 'isCancelled'),
          ));
      await c.close();
    });

    group('in a private drive', () {
      test('only its page, untitled, and nothing names the file', () async {
        final private = await privateDrive();
        final c = cubit(
          onDrive: private,
          fileEntry: await fileNamed('plans', 'Plans.pdf',
              driveId: private.id, parent: 'private-root'),
          cipherOf: (id) async =>
              (cipher: 'AES256-GCM', cipherIv: 'aXZpdml2aXZpdml2'),
        );
        await c.load();
        await pumpEventQueue();

        expect(c.isPrivateFile, isTrue);
        expect(c.state.how, FilePublishHow.page);
        expect(c.state.title, isEmpty);
        c.setHow(FilePublishHow.itself);
        expect(c.state.how, FilePublishHow.page);

        c.setTitle('Plans');
        c.next();
        await c.review();
        final job = verify(() => publisher.sizeOf(captureAny())).captured.last
            as PublicationJob;
        expect(job.privacy, DrivePrivacyTag.private);
        expect(job.file, {
          'dataTxId': 'plansData',
          'metadataTxId': 'plansMeta',
          'cipher': 'AES256-GCM',
          'cipherIv': 'aXZpdml2aXZpdml2',
        });
        await c.close();
      });

      test('its link carries the keys of the revision its page shows',
          () async {
        final private = await privateDrive();
        final keys = _RevisionRecordingFileKeys(db.driveDao);
        when(() =>
                publisher.publish(any(), any(), onStep: any(named: 'onStep')))
            .thenAnswer((_) async => PublishedVersion(
                  txId: 'PAGE',
                  publicationId: 'p',
                  driveId: private.id,
                  scope: const PublicationFileScope('plans'),
                  publishedAt: DateTime.utc(2026),
                ));
        final c = cubit(
          onDrive: private,
          fileEntry: await fileNamed('plans', 'Plans.pdf',
              driveId: private.id, parent: 'private-root'),
          cipherOf: (id) async =>
              (cipher: 'AES256-GCM', cipherIv: 'aXZpdml2aXZpdml2'),
          fileKeys: keys,
        );
        await c.load();
        await pumpEventQueue();
        c.setTitle('Plans');
        c.next();
        await c.review();
        await c.publish();

        expect(c.state.stage, PublishStage.done);
        expect(keys.shown, [
          (metadataTxId: 'plansMeta', dataTxId: 'plansData'),
        ]);
        await c.close();
      });

      test('is not priced when its cipher cannot be read', () async {
        final private = await privateDrive();
        final c = cubit(
          onDrive: private,
          fileEntry: await fileNamed('plans', 'Plans.pdf',
              driveId: private.id, parent: 'private-root'),
        );
        await c.load();
        await pumpEventQueue();
        c.setTitle('Plans');
        c.next();
        await c.review();

        expect(c.state.stage, PublishStage.failed);
        expect(c.state.failure, contains('encryption details'));
        verifyNever(() => publisher.sizeOf(any()));
        await c.close();
      });
    });
  });

  group('a private drive or folder', () {
    /// With [unopenableKey], the row holds a wrapped key this profile's
    /// key doesn't unwrap.
    Future<Drive> privateDrive({bool unopenableKey = false}) async {
      const id = 'dddddddd-0000-4000-8000-00000000000a';
      await db.into(db.drives).insert(DrivesCompanion.insert(
            id: id,
            rootFolderId: 'eeeeeeee-0000-4000-8000-00000000000b',
            ownerAddress: fakeUserJson.walletAddress,
            name: 'Private',
            privacy: DrivePrivacyTag.private,
            encryptedKey:
                unopenableKey ? Value(Uint8List(48)) : const Value.absent(),
            keyEncryptionIv:
                unopenableKey ? Value(Uint8List(12)) : const Value.absent(),
            driveKeyGenerated:
                unopenableKey ? const Value(true) : const Value.absent(),
          ));
      await db.into(db.folderEntries).insert(FolderEntriesCompanion.insert(
            id: 'eeeeeeee-0000-4000-8000-00000000000b',
            driveId: id,
            name: 'Private',
            path: '',
          ));
      await insertPublicationFile(db,
          driveId: id,
          id: 'ffffffff-0000-4000-8000-00000000000c',
          name: 'p.txt',
          parentFolderId: 'eeeeeeee-0000-4000-8000-00000000000b');
      return db.driveDao.driveById(driveId: id).getSingle();
    }

    PublicationRelease release(int version) => PublicationRelease(
        manifestId: _release,
        manifest: const {},
        indexHtml: '',
        version: '3.1.0',
        publicationVersion: version);

    test('waits for a release that opens private pages', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(2));
      final c = cubit(onDrive: await privateDrive());
      await c.load();

      expect(c.isPrivatePage, isTrue);
      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blocked, PublishBlock.needsRelease);
      await c.close();
    });

    test('needs the drive unlocked', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final c = cubit(onDrive: await privateDrive());
      await c.load();

      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blocked, PublishBlock.locked);
      verifyNever(() => publisher.sizeOf(any()));
      await c.close();
    });

    test('a drive key that does not unwrap blocks, as a locked drive does',
        () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final c = cubit(onDrive: await privateDrive(unopenableKey: true));
      await c.load();

      expect(c.state.stage, PublishStage.blocked);
      expect(c.state.blocked, PublishBlock.locked);
      await c.close();
    });

    test(
        'a private page opens as a list however many photos it holds, and '
        'writes the gallery only when the owner chose it', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final drive = await privateDrive();
      for (var i = 0; i < 8; i++) {
        await insertPublicationFile(db,
            driveId: drive.id,
            id: 'photo-$i',
            name: 'p$i.jpg',
            parentFolderId: 'eeeeeeee-0000-4000-8000-00000000000b',
            contentType: 'image/jpeg');
      }
      await db.driveDao.keepDriveKeyForSession(
        driveId: drive.id,
        driveKey: DriveKey(SecretKey(List.filled(32, 7)), true),
      );
      when(() => creation.prepare(
                driveId: any(named: 'driveId'),
                driveKey: any(named: 'driveKey'),
                wallet: any(named: 'wallet'),
                isCancelled: any(named: 'isCancelled'),
                pageScope: any(named: 'pageScope'),
                catalogKey: any(named: 'catalogKey'),
              ))
          .thenAnswer((_) async =>
              DriveStateCreationResult.prepared(PreparedDriveStateArtifact(
                entity: DriveStateEntity(
                    id: 'x',
                    driveId: drive.id,
                    blockEnd: 1,
                    dataStart: 0,
                    dataEnd: 1,
                    entityCount: 2),
                driveId: drive.id,
                driveName: '',
                entityCount: 2,
                sizeInBytes: 900,
              )));
      final priced = <PublicationJob>[];
      when(() => publisher.sizeOf(any())).thenAnswer((i) {
        priced.add(i.positionalArguments.first as PublicationJob);
        return 5000;
      });
      final c = cubit(onDrive: drive);
      await c.load();
      expect(c.state.stage, isNot(PublishStage.blocked),
          reason: c.state.blockedReason);
      expect(c.state.defaultView, ExplorerViewMode.list);

      await c.review();
      expect(priced.last.defaultViewField, isNull);

      c.back();
      c.setDefaultView(ExplorerViewMode.gallery);
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(priced.last.defaultViewField, 'gallery');
      await c.close();
    });

    test(
        'a page published before the drive\'s password changed gets a key of '
        'its own, which the old drive key can not read', () async {
      const id = 'b0b0b0b0-0000-4000-8000-0000000000c1';
      final oldKey = List.filled(32, 7);
      final newKey = DriveKeyVersion(
          '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10', List.filled(32, 9));
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final drive = await privateDrive();
      await db.driveDao.keepDriveKeyForSession(
          driveId: drive.id, driveKey: DriveKey(newKey.key, true));
      await db.driveDao.putDriveKeyRing(
        driveId: drive.id,
        ring: DriveKeyRing.stored(
          current: newKey,
          earlier: [DriveKeyVersion(originalDriveKeyId, oldKey)],
        ),
      );
      when(() => creation.prepare(
                driveId: any(named: 'driveId'),
                driveKey: any(named: 'driveKey'),
                wallet: any(named: 'wallet'),
                isCancelled: any(named: 'isCancelled'),
                pageScope: any(named: 'pageScope'),
                catalogKey: any(named: 'catalogKey'),
              ))
          .thenAnswer((_) async =>
              DriveStateCreationResult.prepared(PreparedDriveStateArtifact(
                entity: DriveStateEntity(
                    id: 'x',
                    driveId: drive.id,
                    blockEnd: 1,
                    dataStart: 0,
                    dataEnd: 1,
                    entityCount: 2),
                driveId: drive.id,
                driveName: '',
                entityCount: 2,
                sizeInBytes: 900,
              )));
      final firstKey = Uint8List.fromList(List.filled(32, 4));
      final settings = <String, dynamic>{
        'version': 3,
        'privacy': 'private',
        'publicationId': id,
        'driveId': drive.id,
        'scope': {'type': 'drive'},
        'owner': 'O' * 43,
        'title': 'Old title',
        'sealed': {
          'path': 'sealed',
          'txId': 'S' * 43,
          'cipher': 'AES256-GCM',
          'iv': b64u(List.filled(12, 1)),
        },
        'slots': await pageSlots(
          publicationKey: firstKey,
          publicationId: id,
          driveKey: oldKey,
          password: 'a long password here!',
        ),
        'viewer': {'release': 'v3.1.0', 'manifest': 'V' * 43},
      };
      final sealed = await Sealing().sealBlock(
          firstKey,
          Uint8List.fromList(List.filled(12, 1)),
          padSealedBlock({
            'v': 1,
            'scope': {'type': 'drive'},
            'rootFolderId': drive.rootFolderId,
            'catalog': {
              'path': 'catalog',
              'txId': 'C' * 43,
              'key': b64u(List.filled(32, 2)),
              'tags': {
                'Cipher': 'AES256-GCM',
                'Cipher-IV': b64u(List.filled(12, 6)),
              },
            },
            'files': <String, String>{},
            'ciphers': <String, Object>{},
          }),
          settings);
      when(() => repository.readData('S' * 43)).thenAnswer((_) async => sealed);
      when(() => repository.readContent('OLD'))
          .thenAnswer((_) async => PublishedContent(
                config: PublicationConfig.parse(jsonEncode(settings)),
                paths: {'sealed': 'S' * 43},
                configTxId: 'OLDCFG',
                configSha256: const [1],
                manifestSha256: const [2],
              ));
      when(() => repository.readTransactionOwner('OLDCFG'))
          .thenAnswer((_) async => drive.ownerAddress);
      when(() => repository.bytesAgreeOnSecondGateway(any(), any()))
          .thenAnswer((_) async => true);
      final priced = <PublicationJob>[];
      when(() => publisher.sizeOf(any())).thenAnswer((i) {
        priced.add(i.positionalArguments.first as PublicationJob);
        return 5000;
      });
      final c = cubit(
          onDrive: drive,
          previous: Publication([
            PublishedVersion(
              txId: 'OLD',
              publicationId: id,
              driveId: drive.id,
              scope: const PublicationDriveScope(),
              publishedAt: DateTime.utc(2026, 11, 1),
            ),
          ]));
      await c.load();
      expect(c.state.stage, PublishStage.look, reason: c.state.blockedReason);
      expect(c.state.hasNewKey, isTrue);
      expect(c.state.hadPassword, isTrue);
      expect(c.state.hasPassword, isFalse);

      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      final plan = priced.last.privatePage!;
      expect(priced.last.publicationId, id);
      expect([for (final s in plan.slots) s['type']], ['owner'],
          reason: 'the old password opened the old key');
      expect(plan.publicationKey, isNot(firstKey));
      final updated = {...settings, 'slots': plan.slots};
      expect(await ownerPublicationKey(updated, oldKey), isNull);
      expect(await ownerPublicationKey(updated, newKey.bytes),
          plan.publicationKey);

      // Pricing again, with a password set this time, keeps the new key.
      c.back();
      c.setPassword('correct horse battery staple wobble');
      await c.review();
      expect(priced.last.privatePage!.publicationKey, plan.publicationKey);
      expect([for (final s in priced.last.privatePage!.slots) s['type']],
          ['owner', 'password']);
      await c.close();
    });

    test('each pricing makes the catalog again from the drive as it is',
        () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final drive = await privateDrive();
      await db.driveDao.keepDriveKeyForSession(
        driveId: drive.id,
        driveKey: DriveKey(SecretKey(List.filled(32, 7)), true),
      );
      var prepared = 0;
      when(() => creation.prepare(
            driveId: any(named: 'driveId'),
            driveKey: any(named: 'driveKey'),
            wallet: any(named: 'wallet'),
            isCancelled: any(named: 'isCancelled'),
            pageScope: any(named: 'pageScope'),
            catalogKey: any(named: 'catalogKey'),
          )).thenAnswer((_) async {
        prepared++;
        return DriveStateCreationResult.prepared(PreparedDriveStateArtifact(
          entity: DriveStateEntity(
              id: 'x',
              driveId: drive.id,
              blockEnd: 1,
              dataStart: 0,
              dataEnd: 1,
              entityCount: 2),
          driveId: drive.id,
          driveName: '',
          entityCount: 2,
          sizeInBytes: 900,
          files: prepared == 1
              ? const [
                  (id: 'ffffffff-0000-4000-8000-00000000000c', dataTxId: 'D')
                ]
              : const [],
        ));
      });
      final priced = <PublicationJob>[];
      when(() => publisher.sizeOf(any())).thenAnswer((i) {
        priced.add(i.positionalArguments.first as PublicationJob);
        return 5000;
      });
      final c = cubit(onDrive: drive);
      await c.load();
      expect(c.state.stage, isNot(PublishStage.blocked),
          reason: c.state.blockedReason);

      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      final before = c.state.summary!.fileCount;
      // A sync adds a file while the dialog is open.
      await insertPublicationFile(db,
          driveId: drive.id,
          id: 'ffffffff-0000-4000-8000-00000000000d',
          name: 'q.txt',
          parentFolderId: 'eeeeeeee-0000-4000-8000-00000000000b');
      c.back();
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      expect(prepared, 2);
      expect(c.state.summary!.fileCount, before + 1,
          reason: 'the review counts what the new catalog holds');

      // A publish that failed after signing: its parts may be paid for, so
      // an unchanged look keeps that job rather than signing a new one.
      final signed = priced.last..markSignedForTest();
      c.back();
      await c.review();
      expect(prepared, 2, reason: 'no new catalog for a signed job');
      expect(priced.last, same(signed));
      // The file the drive no longer shows took its key out with it.
      expect(priced.last.privatePage!.fileKeys, isEmpty);
      await c.close();
    });

    test(
        'a page never carries a key that opens its large data to garbage: '
        'data tagged with another key blocks it', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final drive = await privateDrive();
      await db.driveDao.keepDriveKeyForSession(
          driveId: drive.id,
          driveKey: DriveKey(SecretKey(List.filled(32, 7)), true));
      when(() => creation.prepare(
                driveId: any(named: 'driveId'),
                driveKey: any(named: 'driveKey'),
                wallet: any(named: 'wallet'),
                isCancelled: any(named: 'isCancelled'),
                pageScope: any(named: 'pageScope'),
                catalogKey: any(named: 'catalogKey'),
              ))
          .thenAnswer((_) async =>
              DriveStateCreationResult.prepared(PreparedDriveStateArtifact(
                entity: DriveStateEntity(
                    id: 'x',
                    driveId: drive.id,
                    blockEnd: 1,
                    dataStart: 0,
                    dataEnd: 1,
                    entityCount: 2),
                driveId: drive.id,
                driveName: '',
                entityCount: 2,
                sizeInBytes: 900,
                files: const [
                  (id: 'ffffffff-0000-4000-8000-00000000000c', dataTxId: 'D')
                ],
              )));
      when(() => publisher.sizeOf(any())).thenReturn(5000);

      Future<PublishState> reviewWith(Map<String, String> dataTags) async {
        final c = cubit(
            onDrive: drive,
            fileKeys: FileKeys(
                driveDao: db.driveDao,
                tagsOf: (ids) async => {for (final id in ids) id: dataTags}));
        await c.load();
        await c.review();
        final state = c.state;
        await c.close();
        return state;
      }

      final refused = await reviewWith({
        'Cipher': 'AES256-CTR',
        'Drive-Key-Id': '3f0e6c1a-8d2b-4f57-9a61-0c5d7e2b4a10',
      });
      expect(refused.stage, PublishStage.blocked);
      expect(refused.blocked, PublishBlock.other);
      expect(refused.blockedReason, contains('large file'));

      // No tag names the original key: the same data under it is published.
      final fine = await reviewWith({'Cipher': 'AES256-CTR'});
      expect(fine.stage, PublishStage.review, reason: fine.failure);
    });

    test(
        'a catalog bigger than a batch gets every file its own key, and '
        'pricing again derives only the files that are new', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final drive = await privateDrive();
      final driveKey = DriveKey(SecretKey(List.filled(32, 7)), true);
      await db.driveDao
          .keepDriveKeyForSession(driveId: drive.id, driveKey: driveKey);
      final ids = [
        for (var i = 0; i < 150; i++)
          'ffffffff-0000-4000-8000-${(1000 + i).toString().padLeft(12, '0')}'
      ];
      var inCatalog = ids;
      when(() => creation.prepare(
                driveId: any(named: 'driveId'),
                driveKey: any(named: 'driveKey'),
                wallet: any(named: 'wallet'),
                isCancelled: any(named: 'isCancelled'),
                pageScope: any(named: 'pageScope'),
                catalogKey: any(named: 'catalogKey'),
              ))
          .thenAnswer((_) async =>
              DriveStateCreationResult.prepared(PreparedDriveStateArtifact(
                entity: DriveStateEntity(
                    id: 'x',
                    driveId: drive.id,
                    blockEnd: 1,
                    dataStart: 0,
                    dataEnd: 1,
                    entityCount: 2),
                driveId: drive.id,
                driveName: '',
                entityCount: 2,
                sizeInBytes: 900,
                files: [for (final id in inCatalog) (id: id, dataTxId: 'D')],
              )));
      final priced = <PublicationJob>[];
      when(() => publisher.sizeOf(any())).thenAnswer((i) {
        priced.add(i.positionalArguments.first as PublicationJob);
        return 5000;
      });
      final keys = _CountingFileKeys(db.driveDao);
      final c = cubit(onDrive: drive, fileKeys: keys);
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);

      final carried = priced.last.privatePage!.fileKeys;
      expect(carried.keys, unorderedEquals(ids));
      for (final id in [ids.first, ids[64], ids.last]) {
        final expected = await ArDriveCrypto().deriveFileKey(driveKey.key, id);
        expect(carried[id], b64u(await expected.extractBytes()));
      }
      expect(keys.derived, 150);

      c.back();
      await c.review();
      expect(priced.last.privatePage!.fileKeys, carried);
      expect(keys.derived, 150, reason: 'the keys were known already');

      // Files added since: only theirs are worked out.
      final added = [
        for (var i = 0; i < 10; i++)
          'eeeeeeee-0000-4000-8000-${(2000 + i).toString().padLeft(12, '0')}'
      ];
      inCatalog = [...ids, ...added];
      c.back();
      await c.review();
      final again = priced.last.privatePage!.fileKeys;
      expect(again.keys, unorderedEquals(inCatalog));
      final expected =
          await ArDriveCrypto().deriveFileKey(driveKey.key, added.last);
      expect(again[added.last], b64u(await expected.extractBytes()));
      expect(keys.derived, 160);
      await c.close();
    });

    // A name points at the page, as a public page's does; the key stays in
    // the link's fragment, never in what the name step is given.
    test('a named private page links to its name with the key after it',
        () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final drive = await privateDrive();
      await db.driveDao.keepDriveKeyForSession(
        driveId: drive.id,
        driveKey: DriveKey(SecretKey(List.filled(32, 7)), true),
      );
      when(() => creation.prepare(
                driveId: any(named: 'driveId'),
                driveKey: any(named: 'driveKey'),
                wallet: any(named: 'wallet'),
                isCancelled: any(named: 'isCancelled'),
                pageScope: any(named: 'pageScope'),
                catalogKey: any(named: 'catalogKey'),
              ))
          .thenAnswer((_) async =>
              DriveStateCreationResult.prepared(PreparedDriveStateArtifact(
                entity: DriveStateEntity(
                    id: 'x',
                    driveId: drive.id,
                    blockEnd: 1,
                    dataStart: 0,
                    dataEnd: 1,
                    entityCount: 2),
                driveId: drive.id,
                driveName: '',
                entityCount: 2,
                sizeInBytes: 900,
                files: const [
                  (id: 'ffffffff-0000-4000-8000-00000000000c', dataTxId: 'D')
                ],
              )));
      final priced = <PublicationJob>[];
      when(() => publisher.sizeOf(any())).thenAnswer((i) {
        priced.add(i.positionalArguments.first as PublicationJob);
        return 5000;
      });
      when(() => publisher.publish(any(), any(), onStep: any(named: 'onStep')))
          .thenAnswer((_) async => PublishedVersion(
                txId: 'MANIFEST',
                publicationId: 'p',
                driveId: drive.id,
                scope: const PublicationDriveScope(),
                publishedAt: DateTime.utc(2026),
              ));
      final names = _Names();
      when(() => names.plannedNames).thenReturn(['vault_acme']);
      when(() => names.hasWork).thenReturn(true);
      when(() => names.applyTo(any(), publication: any(named: 'publication')))
          .thenAnswer((_) async => const ArNSFlowOutcome(live: ['vault_acme']));
      when(() => names.close()).thenAnswer((_) async {});

      final c = cubit(onDrive: drive, names: names);
      await c.load();
      await c.review();
      expect(c.state.stage, PublishStage.review, reason: c.state.failure);
      await c.publish();

      expect(c.state.stage, PublishStage.done, reason: c.state.failure);
      final key = priced.last.privatePage!.linkKey;
      expect(c.state.link, '${arnsUrlFor('vault_acme')}/#/?k=$key');
      verify(() => names.applyTo(
            'MANIFEST',
            publication: ArNSPublicationItem(
              publicationId: 'p',
              driveId: drive.id,
              scope: const PublicationDriveScope(),
              isLatestVersion: true,
            ),
          )).called(1);
      await c.close();
    });

    test('a public drive is not a private page', () async {
      final c = cubit();
      await c.load();
      expect(c.isPrivatePage, isFalse);
      expect(c.state.isPrivatePage, isFalse);
      expect(c.state.title, 'My drive');
      await c.close();
    });

    test('a weak new password needs a confirmation before Next', () {
      const weak = PublishState(
          stage: PublishStage.look, isPrivatePage: true, password: 'tiger');
      expect(weak.passwordIsWeak, isTrue);
      expect(weak.lookIsReady, isFalse);
      expect(weak.copyWith(weakPasswordAccepted: true).lookIsReady, isTrue);
      const strong = PublishState(
          stage: PublishStage.look,
          isPrivatePage: true,
          password: 'tide lantern orbit maple quiet harbor');
      expect(strong.passwordIsWeak, isFalse);
      expect(strong.lookIsReady, isTrue);
      // No password, or the one a page already has, asks nothing.
      const none = PublishState(stage: PublishStage.look, isPrivatePage: true);
      expect(none.lookIsReady, isTrue);
      const kept = PublishState(
          stage: PublishStage.look,
          isPrivatePage: true,
          hasPassword: true,
          password: 'tiger');
      expect(kept.passwordIsWeak, isFalse);
    });

    test('typing another password asks again', () async {
      when(() => repository.readRelease(any()))
          .thenAnswer((_) async => release(3));
      final drive = await privateDrive();
      await db.driveDao.keepDriveKeyForSession(
        driveId: drive.id,
        driveKey: DriveKey(SecretKey(List.filled(32, 7)), true),
      );
      final c = cubit(onDrive: drive);
      await c.load();
      expect(c.state.isPrivatePage, isTrue);
      c.setPassword('tiger');
      c.acceptWeakPassword(true);
      expect(c.state.weakPasswordAccepted, isTrue);
      c.setPassword('tigers');
      expect(c.state.weakPasswordAccepted, isFalse);
      expect(c.state.lookIsReady, isFalse);
      c.next();
      expect(c.state.stage, PublishStage.look,
          reason: 'Next waits for the owner to confirm a weak password');
      await c.close();
    });

    test('an empty title is a valid private page title', () {
      const s = PublishState(stage: PublishStage.look, isPrivatePage: true);
      expect(s.titleIsValid, isTrue);
      const public = PublishState(stage: PublishStage.look);
      expect(public.titleIsValid, isFalse);
    });
  });
}

/// Counts the file keys worked out through it.
class _CountingFileKeys extends FileKeys {
  _CountingFileKeys(DriveDao driveDao) : super(driveDao: driveDao);

  var derived = 0;

  @override
  Future<FileKeyRing?> forDrive(String driveId,
      {required SecretKey? cipherKey}) async {
    final ring = await super.forDrive(driveId, cipherKey: cipherKey);
    return ring == null ? null : _CountingRing(ring, this);
  }
}

class _CountingRing implements FileKeyRing {
  _CountingRing(this._ring, this._keys);

  final FileKeyRing _ring;
  final _CountingFileKeys _keys;

  @override
  Future<SecretKey?> keyFor(String fileId, {String? dataTxId}) {
    _keys.derived++;
    return _ring.keyFor(fileId);
  }
}

/// Records the revision each link's keys are asked for.
class _RevisionRecordingFileKeys extends FileKeys {
  _RevisionRecordingFileKeys(DriveDao driveDao) : super(driveDao: driveDao);

  final shown = <({String metadataTxId, String dataTxId})?>[];

  @override
  Future<({SecretKey key, SecretKey? dataKey})?> linkKeysFor({
    required String driveId,
    required String fileId,
    required SecretKey? cipherKey,
    Future<({String metadataTxId, String dataTxId})?> Function()? revision,
  }) async {
    shown.add(revision == null ? null : await revision());
    return null;
  }
}
