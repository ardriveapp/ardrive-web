import 'dart:convert';
import 'dart:io';

import 'package:ardrive/drive_state/data/drive_export_file.dart';
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/data/drive_state_import.dart';
import 'package:ardrive/drive_state/domain/drive_state_outcome.dart';
import 'package:ardrive/drive_state/domain/drive_state_protection.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/utils.dart' as utils;
import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:sqlite3/sqlite3.dart' as raw;
import 'package:test/test.dart';

import '../../test_utils/utils.dart';

/// Import's file path (`docs/drive-state/ITEM_LOCATIONS.md` §6): what a file is,
/// and what a drive export does to a drive when it is imported.
///
/// The fixtures are the golden ones: the public drive as a plain `0.3` SQLite
/// file (what a public Drive export is) and the private drive sealed under its
/// key (the body a private Drive export wraps).
void main() {
  const fixtures = 'test/fixtures/drive_state';
  const driveId = '6e5f8f5a-2d1b-4c3e-9a7b-0c1d2e3f4a5b';
  const rootFolderId = '0f1e2d3c-4b5a-4968-8776-655443322110';

  Uint8List bytesOf(String name) => File('$fixtures/$name').readAsBytesSync();
  Map<String, dynamic> sidecar(String name) =>
      jsonDecode(File('$fixtures/$name.json').readAsStringSync())
          as Map<String, dynamic>;

  final publicExport = bytesOf('public-raw.bin');
  final privateSidecar = sidecar('private-gzip');
  final privateBody = bytesOf('private-gzip.bin');
  final owner = privateSidecar['reader']['ownerAddress'] as String;
  final driveKey = SecretKey(
    utils.decodeBase64ToBytes(privateSidecar['reader']['driveKey'] as String),
  );

  /// The private Drive export: a SQLite file with the one `sealed` table.
  Uint8List wrapper({
    Uint8List? body,
    Map<String, String>? tags,
    int rows = 1,
    String ddl =
        'CREATE TABLE sealed (owner TEXT NOT NULL, tags TEXT NOT NULL, '
            'body BLOB NOT NULL)',
  }) {
    final tagMap = tags ??
        {
          for (final t in (privateSidecar['transaction']['tags'] as List))
            t['name'] as String: t['value'] as String,
        };
    final dir = Directory.systemTemp.createTempSync('drive-export-wrapper');
    try {
      final path = '${dir.path}/export.sqlite';
      final db = raw.sqlite3.open(path);
      db.execute(ddl);
      for (var i = 0; i < rows; i++) {
        db.execute(
          'INSERT INTO sealed (owner, tags, body) VALUES (?, ?, ?)',
          [owner, jsonEncode(tagMap), body ?? privateBody],
        );
      }
      db.dispose();
      return File(path).readAsBytesSync();
    } finally {
      dir.deleteSync(recursive: true);
    }
  }

  Uint8List sqliteWith(String ddl) {
    final dir = Directory.systemTemp.createTempSync('drive-export-other');
    try {
      final path = '${dir.path}/other.sqlite';
      final db = raw.sqlite3.open(path);
      db.execute(ddl);
      db.dispose();
      return File(path).readAsBytesSync();
    } finally {
      dir.deleteSync(recursive: true);
    }
  }

  late Database db;
  setUp(() => db = getTestDb());
  tearDown(() => db.close());

  Future<ImportFile> detect(Uint8List bytes) =>
      detectImportFile(bytes, driveDao: db.driveDao);

  Future<void> seedDrive({required String privacy}) =>
      db.into(db.drives).insert(
            DrivesCompanion.insert(
              id: driveId,
              rootFolderId: rootFolderId,
              ownerAddress: owner,
              name: 'A drive just attached',
              privacy: privacy,
              encryptedKey: privacy == DrivePrivacyTag.private
                  ? Value(Uint8List.fromList([1, 2, 3, 4]))
                  : const Value(null),
              keyEncryptionIv: privacy == DrivePrivacyTag.private
                  ? Value(Uint8List.fromList([5, 6, 7]))
                  : const Value(null),
              driveKeyGenerated: Value(privacy == DrivePrivacyTag.private),
              lastUpdated: Value(DateTime.utc(2020)),
            ),
          );

  Future<Drive> theDrive() =>
      db.driveDao.driveById(driveId: driveId).getSingle();

  Future<int> fileRows() async =>
      (await db.select(db.fileEntries).get()).length;

  DriveStateProtection publicProtection() => DriveStateProtection.forDrive(
        privacy: DrivePrivacyTag.public,
        driveKey: null,
      ).protection!;

  DriveStateProtection privateProtection([SecretKey? key]) =>
      DriveStateProtection.forDrive(
        privacy: DrivePrivacyTag.private,
        driveKey: key ?? driveKey,
      ).protection!;

  Future<DriveStateImportResult> importFile(
    DriveExportFile file,
    DriveStateProtection protection,
  ) =>
      DriveStateImporter(db.driveDao).import(
        candidate: file.candidate,
        body: file.body,
        protection: protection,
        expectedOwnerAddress: owner,
        advancesWatermark: file.advancesWatermark,
      );

  group('what a file is', () {
    test('a public drive export is the artifact: recognised by `meta`',
        () async {
      final file = await detect(publicExport);

      expect(file, isA<DriveExportFile>());
      file as DriveExportFile;
      expect(file.isPrivate, isFalse);
      expect(file.driveId, driveId);
      expect(file.ownerAddress, owner);
      expect(file.candidate.blockEnd, 1500000);
      expect(file.candidate.blockStart, 0);
      expect(file.candidate.entityCount, 9);
      expect(file.candidate.stateVersion, '0.3');
      expect(file.candidate.entityType, EntityTypeTag.driveState);
      expect(file.candidate.cipher, isNull);
      expect(file.body, publicExport);
    });

    test('a private drive export is the `sealed` wrapper', () async {
      final file = await detect(wrapper());

      expect(file, isA<DriveExportFile>());
      file as DriveExportFile;
      expect(file.isPrivate, isTrue);
      expect(file.driveId, driveId);
      expect(file.ownerAddress, owner);
      expect(file.candidate.cipher, 'AES256-GCM');
      expect(file.candidate.cipherIv, isNotNull);
      expect(file.candidate.blockEnd, 1500000);
      expect(file.body, privateBody);
    });

    test('a file import never has a transaction id', () async {
      final publicFile = await detect(publicExport) as DriveExportFile;
      final privateFile = await detect(wrapper()) as DriveExportFile;

      for (final id in [
        publicFile.candidate.txId,
        privateFile.candidate.txId
      ]) {
        expect(id, fileImportTxId(driveId));
        // A transaction id is 43 base64url characters: no `:`, so this can
        // never be one, and never equal the record of a published artifact.
        expect(id, contains(':'));
        expect(RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(id), isFalse);
      }
    });

    test('a manifest is the JSON a path manifest is', () async {
      final file = await detect(Uint8List.fromList(utf8.encode(jsonEncode({
        'manifest': 'arweave/paths',
        'version': '0.2.0',
        'index': {'path': 'index.html'},
        'paths': {
          'index.html': {'id': 'a' * 43},
          'css/site.css': {'id': 'b' * 43},
        },
      }))));

      expect(file, isA<ManifestImportFile>());
      expect((file as ManifestImportFile).manifest.paths.keys,
          ['index.html', 'css/site.css']);
    });

    group('a CSV', () {
      Uint8List csv(String text) => Uint8List.fromList(utf8.encode(text));
      const header = 'File Id,File Name,Data Transaction ID,Path,Root Offset';

      test('the Export drive CSV is read as the manifest it amounts to',
          () async {
        final file = await detect(csv('$header\r\n'
            'f1,a.txt,${'a' * 43},My Drive/a.txt,96\r\n'
            'f2,"b, c.txt",${'b' * 43},"My Drive/docs/b, c.txt",\r\n'));

        expect(file, isA<ManifestImportFile>());
        final paths = (file as ManifestImportFile).manifest.paths;
        // The drive's own name is the first part of every path; the import
        // goes into the folder that is open.
        expect(paths.keys, ['a.txt', 'docs/b, c.txt']);
        expect(paths['docs/b, c.txt'], {'id': 'b' * 43});
      });

      test('rows without a transaction ID or a path are skipped', () async {
        final file = await detect(csv('$header\n'
            'f1,a.txt,not-an-id,My Drive/a.txt,\n'
            'f2,b.txt,${'b' * 43},b.txt,\n'
            'f3,c.txt,${'c' * 43},My Drive/c.txt,\n'));

        expect((file as ManifestImportFile).manifest.paths.keys, ['c.txt']);
      });

      test('a CSV without those columns is not supported', () async {
        final file = await detect(csv('Name,Id\na.txt,${'a' * 43}\n'));

        expect(file, isA<UnsupportedImportFile>());
      });

      test('a CSV with no usable row is not supported', () async {
        final file = await detect(csv('$header\n'));

        expect(file, isA<UnsupportedImportFile>());
      });
    });

    test('garbage is not supported', () async {
      final file = await detect(Uint8List.fromList(List.filled(64, 7)));

      expect(file, isA<UnsupportedImportFile>());
      expect((file as UnsupportedImportFile).reason,
          UnsupportedImportReason.notSupported);
    });

    test('JSON that is not a manifest is not supported', () async {
      final file = await detect(
          Uint8List.fromList(utf8.encode(jsonEncode({'hello': 'world'}))));

      expect((file as UnsupportedImportFile).reason,
          UnsupportedImportReason.notSupported);
    });

    test('an empty file is empty', () async {
      final file = await detect(Uint8List(0));

      expect((file as UnsupportedImportFile).reason,
          UnsupportedImportReason.empty);
    });

    test('a SQLite file with neither table is not supported', () async {
      final file = await detect(
          sqliteWith('CREATE TABLE notes (id INTEGER, body TEXT)'));

      expect((file as UnsupportedImportFile).reason,
          UnsupportedImportReason.notSupported);
    });

    test('a wrapper with two rows, or another shape, is not trusted', () async {
      expect(
        ((await detect(wrapper(rows: 2))) as UnsupportedImportFile).reason,
        UnsupportedImportReason.corrupt,
      );
      expect(
        ((await detect(wrapper(
          ddl: 'CREATE TABLE sealed (owner TEXT, tags TEXT, body BLOB)',
        ))) as UnsupportedImportFile)
            .reason,
        UnsupportedImportReason.notSupported,
      );
    });

    test('a truncated export is corrupt', () async {
      final file = await detect(Uint8List.sublistView(publicExport, 0, 6000));

      expect(file, isA<UnsupportedImportFile>());
    });
  });

  group('a public drive export', () {
    test(
        'gives only its item locations, unverified, and leaves the rows to '
        'sync', () async {
      await seedDrive(privacy: DrivePrivacyTag.public);
      final file = await detect(publicExport) as DriveExportFile;

      final result = await importFile(file, publicProtection());

      expect(result.isImported, isTrue, reason: '$result');
      // A row only the file had would never be removed by a sync.
      expect(await fileRows(), 0);
      final locations = await db.select(db.itemLocations).get();
      expect(locations, isNotEmpty);
      expect(locations.every((l) => !l.verified), isTrue);
      final drive = await theDrive();
      expect(drive.lastBlockHeight ?? 0, 0);
      expect(drive.importedArtifactTxId, isNull);
    });

    test('so the next sync starts from 0, as for a drive never synced',
        () async {
      await seedDrive(privacy: DrivePrivacyTag.public);
      final file = await detect(publicExport) as DriveExportFile;
      await importFile(file, publicProtection());

      // Sync reads `drive.lastBlockHeight ?? 0` as where to start
      // (`SyncRepository`), and treats 0 as a drive never synced.
      final start = (await theDrive()).lastBlockHeight ?? 0;
      expect(start, 0);
      // Nothing records the file as an artifact the sync could skip.
      final real = DriveStateArtifactCandidate(
        txId: 'a' * 43,
        ownerAddress: owner,
        tags: file.candidate.tags,
      );
      expect(await DriveStateImporter(db.driveDao).hasAlreadyImported(real),
          isFalse);
    });

    test(
        'would advance it were it a published artifact (the guard is what '
        'holds it)', () async {
      await seedDrive(privacy: DrivePrivacyTag.public);
      final file = await detect(publicExport) as DriveExportFile;

      final result = await DriveStateImporter(db.driveDao).import(
        candidate: file.candidate,
        body: file.body,
        protection: publicProtection(),
        expectedOwnerAddress: owner,
      );

      expect(result.isImported, isTrue);
      expect((await theDrive()).lastBlockHeight, 1500000);
    });

    test('is refused for another owner', () async {
      await seedDrive(privacy: DrivePrivacyTag.public);
      final file = await detect(publicExport) as DriveExportFile;

      final result = await DriveStateImporter(db.driveDao).import(
        candidate: file.candidate,
        body: file.body,
        protection: publicProtection(),
        expectedOwnerAddress: 'someone-else',
        advancesWatermark: false,
      );

      expect(result.outcome, DriveStateOutcome.ownerMismatch);
      expect(await fileRows(), 0);
    });
  });

  group('a private drive export', () {
    test('opens with the right key and the sync goes on from its Block-End',
        () async {
      await seedDrive(privacy: DrivePrivacyTag.private);
      final file = await detect(wrapper()) as DriveExportFile;
      expect(file.advancesWatermark, isTrue);

      final result = await importFile(file, privateProtection());

      expect(result.isImported, isTrue, reason: '$result');
      expect(await fileRows(), 5);
      final drive = await theDrive();
      expect(drive.lastBlockHeight, 1500000);
      expect(drive.importedArtifactTxId, fileImportTxId(driveId));
    });

    test('is refused when one byte of the sealed body changed', () async {
      await seedDrive(privacy: DrivePrivacyTag.private);
      final changed = Uint8List.fromList(privateBody);
      changed[changed.length ~/ 2] ^= 0x01;
      final file = await detect(wrapper(body: changed)) as DriveExportFile;

      final result = await importFile(file, privateProtection());

      expect(result.outcome, DriveStateOutcome.decryptFailed);
      expect(await fileRows(), 0);
      expect((await theDrive()).lastBlockHeight ?? 0, 0);
    });

    test('is refused with the wrong key', () async {
      await seedDrive(privacy: DrivePrivacyTag.private);
      final file = await detect(wrapper()) as DriveExportFile;

      final result = await importFile(
        file,
        privateProtection(SecretKey(List.filled(32, 9))),
      );

      expect(result.outcome, DriveStateOutcome.decryptFailed);
      expect(await fileRows(), 0);
    });

    test('is refused when the tags are changed to say the drive is public',
        () async {
      await seedDrive(privacy: DrivePrivacyTag.private);
      final tags = {
        for (final t in (privateSidecar['transaction']['tags'] as List))
          t['name'] as String: t['value'] as String,
      }
        ..remove('Cipher')
        ..remove('Cipher-IV');
      final file = await detect(wrapper(tags: tags));

      // Sealed means a cipher: without one the wrapper is not a drive export.
      expect((file as UnsupportedImportFile).reason,
          UnsupportedImportReason.corrupt);
    });
  });
}
