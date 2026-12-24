import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/blocs/activity/activity_cubit.dart';
import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/drive_state/data/drive_export_file.dart';
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:mocktail/mocktail.dart';
import 'package:sqlite3/sqlite3.dart' as raw;
import 'package:test/test.dart';

import '../test_utils/fakes.dart';
import '../test_utils/utils.dart';

/// Attach drive, opened by Import with a drive export file: the drive attaches
/// as ever and then holds the file's rows before its first sync.
void main() {
  const fixtures = 'test/fixtures/drive_state';
  const driveId = '6e5f8f5a-2d1b-4c3e-9a7b-0c1d2e3f4a5b';
  const rootFolderId = '0f1e2d3c-4b5a-4968-8776-655443322110';

  final privateSidecar = jsonDecode(
    File('$fixtures/private-gzip.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final owner = privateSidecar['reader']['ownerAddress'] as String;
  final driveKeyBase64 = privateSidecar['reader']['driveKey'] as String;
  final privateBody = File('$fixtures/private-gzip.bin').readAsBytesSync();
  final publicExport = File('$fixtures/public-raw.bin').readAsBytesSync();

  Uint8List wrapper(Uint8List body) {
    final dir = Directory.systemTemp.createTempSync('attach-export-wrapper');
    try {
      final path = '${dir.path}/export.sqlite';
      final db = raw.sqlite3.open(path);
      db.execute('CREATE TABLE sealed (owner TEXT NOT NULL, '
          'tags TEXT NOT NULL, body BLOB NOT NULL)');
      db.execute('INSERT INTO sealed VALUES (?, ?, ?)', [
        owner,
        jsonEncode({
          for (final t in (privateSidecar['transaction']['tags'] as List))
            t['name'] as String: t['value'] as String,
        }),
        body,
      ]);
      db.dispose();
      return File(path).readAsBytesSync();
    } finally {
      dir.deleteSync(recursive: true);
    }
  }

  late Database db;
  late MockArweaveService arweave;
  late MockSyncBloc syncBloc;
  late MockDrivesCubit drivesBloc;

  setUp(() {
    registerFallbackValue(SyncStateFake());
    registerFallbackValue(DrivesStateFake());
    registerFallbackValue(SecretKey(List.filled(32, 0)));
    db = getTestDb();
    arweave = MockArweaveService();
    syncBloc = MockSyncBloc();
    drivesBloc = MockDrivesCubit();
    when(() => syncBloc.waitCurrentSync()).thenAnswer((_) async {});
    when(() => syncBloc.startSyncForDrive(driveId: any(named: 'driveId')))
        .thenAnswer((_) async => true);
  });
  tearDown(() => db.close());

  DriveEntity entity({required String privacy, String? ownedBy}) => DriveEntity(
        id: driveId,
        name: 'Fixture drive',
        privacy: privacy,
        rootFolderId: rootFolderId,
        authMode: privacy == DrivePrivacyTag.private
            ? DriveAuthModeTag.password
            : DriveAuthModeTag.none,
      )
        ..ownerAddress = ownedBy ?? owner
        ..createdAt = DateTime.utc(2023, 11, 14);

  DriveAttachCubit cubitFor(DriveExportFile file) => DriveAttachCubit(
        exportFile: file,
        arweave: arweave,
        driveDao: db.driveDao,
        syncBloc: syncBloc,
        activityCubit: ActivityCubit(),
        drivesBloc: drivesBloc,
        profileKey: SecretKey(List.filled(32, 3)),
      );

  Future<int> fileRows() async =>
      (await db.select(db.fileEntries).get()).length;

  Future<Drive?> theDrive() =>
      db.driveDao.driveById(driveId: driveId).getSingleOrNull();

  /// Submits and waits for the states the form would see.
  Future<List<DriveAttachState>> submit(
    DriveAttachCubit cubit, {
    String? key,
  }) async {
    final states = <DriveAttachState>[];
    final sub = cubit.stream.listen(states.add);
    cubit.driveIdController.text = driveId;
    cubit.driveNameController.text = 'Fixture drive';
    if (key != null) {
      await cubit.drivePrivacyLoader();
      cubit.driveKeyController.text = key;
    }
    await cubit.submit();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();
    return states;
  }

  group('a public drive export', () {
    setUp(() {
      when(() => arweave.getLatestDriveEntityWithId(driveId))
          .thenAnswer((_) async => entity(privacy: DrivePrivacyTag.public));
    });

    test(
        'attaches the drive with its locations only; its first sync reads '
        'every row from 0', () async {
      final file = await detectImportFile(
        publicExport,
        driveDao: db.driveDao,
      ) as DriveExportFile;

      final states = await submit(cubitFor(file));

      expect(states, [isA<DriveAttachInProgress>(), isA<DriveAttachSuccess>()]);
      expect(await fileRows(), 0);
      expect(await db.select(db.itemLocations).get(), isNotEmpty);
      final drive = (await theDrive())!;
      expect(drive.lastBlockHeight ?? 0, 0);
      expect(drive.importedArtifactTxId, isNull);
    });

    test(
        'is refused before anything is written when the chain says the owner '
        'is someone else', () async {
      final file = await detectImportFile(
        publicExport,
        driveDao: db.driveDao,
      ) as DriveExportFile;
      when(() => arweave.getLatestDriveEntityWithId(driveId)).thenAnswer(
          (_) async => entity(privacy: DrivePrivacyTag.public, ownedBy: 'x'));

      final states = await submit(cubitFor(file));

      expect(states, [
        isA<DriveAttachInProgress>(),
        isA<DriveAttachExportRefused>(),
        isA<DriveAttachInitial>(),
      ]);
      expect(await theDrive(), isNull);
      expect(await fileRows(), 0);
    });

    test('a file of another owner never reaches the database', () async {
      final file = await detectImportFile(
        publicExport,
        driveDao: db.driveDao,
      ) as DriveExportFile;
      when(() => arweave.getLatestDriveEntityWithId(driveId)).thenAnswer(
          (_) async => entity(privacy: DrivePrivacyTag.public, ownedBy: 'x'));
      // A database that fails the test on any call: the refusal comes first.
      final untouched = MockDriveDao();
      final cubit = DriveAttachCubit(
        exportFile: file,
        arweave: arweave,
        driveDao: untouched,
        syncBloc: syncBloc,
        activityCubit: ActivityCubit(),
        drivesBloc: drivesBloc,
        profileKey: SecretKey(List.filled(32, 3)),
      );

      final states = await submit(cubit);

      expect(states, [
        isA<DriveAttachInProgress>(),
        isA<DriveAttachExportRefused>(),
        isA<DriveAttachInitial>(),
      ]);
      verifyZeroInteractions(untouched);
    });

    test(
        'is detached again when the importer refuses it, leaving the form '
        'with a way forward', () async {
      final file = await detectImportFile(
        publicExport,
        driveDao: db.driveDao,
      ) as DriveExportFile;
      // The tags promise a count the payload does not hold.
      final lying = DriveExportFile(
        driveId: file.driveId,
        ownerAddress: file.ownerAddress,
        isPrivate: false,
        candidate: DriveStateArtifactCandidate(
          txId: file.candidate.txId,
          ownerAddress: file.ownerAddress,
          tags: {...file.candidate.tags, 'Entity-Count': '2'},
        ),
        body: file.body,
      );

      final states = await submit(cubitFor(lying));

      expect(states.whereType<DriveAttachExportRefused>(), hasLength(1));
      expect(states.whereType<DriveAttachSuccess>(), isEmpty);
      expect(states.last, isA<DriveAttachInitial>());
      expect(await theDrive(), isNull);
      expect(await fileRows(), 0);
    });
  });

  group('a private drive export', () {
    setUp(() {
      when(() => arweave.getDrivePrivacyForId(driveId)).thenAnswer(
        (_) async => DrivePrivacyResult(
          privacy: DrivePrivacyTag.private,
          ownerAddress: owner,
          driveTx: MockTransactionCommonMixin(),
        ),
      );
      when(() => arweave.getLatestDriveEntityWithId(
            driveId,
            driveKey: any(named: 'driveKey'),
          )).thenAnswer((_) async => entity(privacy: DrivePrivacyTag.private));
      when(() => arweave.driveKeyPredatesChange(any(), any()))
          .thenAnswer((_) async => false);
    });

    test('opens with the drive key and the sync goes on from its Block-End',
        () async {
      final file = await detectImportFile(
        wrapper(privateBody),
        driveDao: db.driveDao,
      ) as DriveExportFile;

      final states = await submit(cubitFor(file), key: driveKeyBase64);

      expect(states.last, isA<DriveAttachSuccess>(), reason: '$states');
      expect(await fileRows(), 5);
      expect((await theDrive())!.lastBlockHeight, 1500000);
    });

    test(
        'a changed file is refused as one this key cannot open, and the '
        'drive is not attached', () async {
      final changed = Uint8List.fromList(privateBody);
      changed[changed.length ~/ 2] ^= 0x01;
      final file = await detectImportFile(
        wrapper(changed),
        driveDao: db.driveDao,
      ) as DriveExportFile;

      final states = await submit(cubitFor(file), key: driveKeyBase64);

      final refused = states.whereType<DriveAttachExportRefused>().single;
      expect(refused.problem, DriveAttachExportProblem.cannotOpen);
      expect(states.whereType<DriveAttachSuccess>(), isEmpty);
      expect(await theDrive(), isNull);
      expect(await fileRows(), 0);
    });
  });
}
