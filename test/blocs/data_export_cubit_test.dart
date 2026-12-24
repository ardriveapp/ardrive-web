import 'package:ardrive/blocs/data_export/data_export_cubit.dart';
import 'package:ardrive/item_locations/data/item_locations_store.dart';
import 'package:csv/csv.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_io/ardrive_io.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../snapshots/data_export_snapshot.dart';
import '../test_utils/utils.dart';

void main() {
  late Database db;
  late DriveDao driveDao;
  late MockFolderRepository folderRepository;

  group('DataExport', () {
    const driveId = 'drive-id';
    const rootFolderId = 'root-folder-id';
    const rootFolderFileCount = 5;

    const nestedFolderId = 'nested-folder-id';
    const nestedFolderFileCount = 5;

    const emptyNestedFolderIdPrefix = 'empty-nested-folder-id';
    const emptyNestedFolderCount = 5;

    const folderName = 'folder-name';

    const testGatewayURL = 'https://turbo-gateway.com';
    setUp(() async {
      db = getTestDb();
      driveDao = db.driveDao;
      folderRepository = MockFolderRepository();
      // Setup mock drive.
      await addTestFilesToDb(
        db,
        driveId: driveId,
        emptyNestedFolderCount: emptyNestedFolderCount,
        emptyNestedFolderIdPrefix: emptyNestedFolderIdPrefix,
        rootFolderId: rootFolderId,
        rootFolderFileCount: rootFolderFileCount,
        nestedFolderId: nestedFolderId,
        nestedFolderFileCount: nestedFolderFileCount,
      );
      when(() => folderRepository.getLatestFolderRevisionInfo(
            any(),
            any(),
          )).thenAnswer((_) async => FolderRevision(
            folderId: '',
            name: folderName,
            driveId: driveId,
            dateCreated: DateTime.now(),
            action: 'create',
            isHidden: false,
            metadataTxId: '',
            parentFolderId: '',
          ));
      when(() => folderRepository.getFolderPath(any(), any()))
          .thenAnswer((_) async => 'Drive/$folderName');
    });
    tearDown(() async {
      await db.close();
    });

    blocTest<DataExportCubit, DataExportState>(
        'export drive contents as csv file exports the correct number of files',
        build: () => DataExportCubit(
              gatewayURL: testGatewayURL,
              folderRepository: folderRepository,
              driveDao: driveDao,
              driveId: driveId,
            ),
        act: (cubit) async => await cubit.exportData(),
        expect: () => [
              const TypeMatcher<DataExportInProgress>(),
              const TypeMatcher<DataExportSuccess>()
            ],
        verify: (cubit) async {
          final state = cubit.state as DataExportSuccess;
          final exportedDrive = await IOFile.fromData(state.bytes,
              name: state.fileName, lastModifiedDate: state.lastModified);
          expect(
            await exportedDrive.readAsString(),
            equals(dataExportSnapshot),
          );
        });

    test('each file has its full path and, once located, where it is stored',
        () async {
      final file = (await driveDao
              .filesInDriveWithRevisionTransactions(driveId: driveId)
              .get())
          .first;
      final store = ItemLocationsStore(db);
      await store.save([
        ItemLocation(
          id: file.dataTx.id,
          bundledIn: 'BUNDLE',
          rootTxId: 'ROOT',
          rootOffset: 1234,
          size: 99,
          weaveOffset: 5678,
          verified: true,
        )
      ]);
      final cubit = DataExportCubit(
        gatewayURL: testGatewayURL,
        folderRepository: folderRepository,
        driveDao: driveDao,
        driveId: driveId,
        locations: store,
      );

      final rows = const CsvToListConverter(shouldParseNumbers: false)
          .convert(await cubit.getFilesInDriveAsCSV(driveId));

      expect(rows.first.sublist(11), [
        'Path',
        'Bundled In',
        'Root Transaction ID',
        'Root Offset',
        'Item Size',
        'Weave Offset',
      ]);
      final row = rows.firstWhere((r) => r[0] == file.id);
      expect(row.sublist(11), [
        'Drive/$folderName/${file.name}',
        'BUNDLE',
        'ROOT',
        '1234',
        '99',
        '5678',
      ]);
      final other = rows.skip(1).firstWhere((r) => r[0] != file.id);
      expect(other.sublist(12), ['', '', '', '', '']);
      await cubit.close();
    });

    // A failure used to escape the cubit as an unhandled error and leave the
    // dialog waiting forever.
    blocTest<DataExportCubit, DataExportState>(
        'a read that fails reports a failure',
        setUp: () => when(() => folderRepository.getLatestFolderRevisionInfo(
              any(),
              any(),
            )).thenThrow(Exception('database gone')),
        build: () => DataExportCubit(
              gatewayURL: testGatewayURL,
              folderRepository: folderRepository,
              driveId: driveId,
              driveDao: driveDao,
            ),
        act: (cubit) async => await cubit.exportData(),
        expect: () => [
              const TypeMatcher<DataExportInProgress>(),
              const TypeMatcher<DataExportFailure>(),
            ]);

    blocTest<DataExportCubit, DataExportState>(
        'an export cancelled while it reads is not delivered',
        build: () => DataExportCubit(
              gatewayURL: testGatewayURL,
              folderRepository: folderRepository,
              driveDao: driveDao,
              driveId: driveId,
            ),
        act: (cubit) async {
          final export = cubit.exportData();
          cubit.abort();
          await export;
        },
        expect: () => [
              const TypeMatcher<DataExportInProgress>(),
              const TypeMatcher<DataExportAborted>(),
            ]);

    // A large drive went on reading every remaining file's folder after a
    // cancel, only to throw the rows away.
    test('a folder exports its own files, their paths starting at its name',
        () async {
      when(() => folderRepository.getFolderPath(any(), rootFolderId))
          .thenAnswer((_) async => 'Drive');
      when(() => folderRepository.getFolderPath(any(), nestedFolderId))
          .thenAnswer((_) async => 'Drive/Trip');
      final cubit = DataExportCubit(
        gatewayURL: testGatewayURL,
        folderRepository: folderRepository,
        driveDao: driveDao,
        driveId: driveId,
      );

      final rows = const CsvToListConverter(shouldParseNumbers: false).convert(
        await cubit.getFilesInDriveAsCSV(driveId, folderId: nestedFolderId),
      );

      expect(rows, hasLength(nestedFolderFileCount + 1));
      for (final row in rows.skip(1)) {
        expect(row[2], nestedFolderId);
        expect(row[11], 'Trip/${row[1]}');
      }
      await cubit.close();
    });

    test('stops looking up folders once cancelled', () async {
      final cubit = DataExportCubit(
        gatewayURL: testGatewayURL,
        folderRepository: folderRepository,
        driveDao: driveDao,
        driveId: driveId,
      );
      var lookups = 0;
      when(() => folderRepository.getLatestFolderRevisionInfo(any(), any()))
          .thenAnswer((_) async {
        if (++lookups == 2) cubit.abort();
        return null;
      });

      await cubit.exportData();

      expect(lookups, 2);
      expect(cubit.state, isA<DataExportAborted>());
      await cubit.close();
    });
  });
}
