import 'dart:convert';

import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/drive_export/presentation/export_drive_cubit.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/entities/manifest_data.dart';
import 'package:ardrive/item_locations/domain/item_locations_service.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/entities/profile_types.dart';
import 'package:ardrive/user/user.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../test_utils/utils.dart';

class _Profile extends MockCubit<ProfileState> implements ProfileCubit {}

class _Creation extends Mock implements DriveStateCreationService {}

class _Manifest extends Mock implements ManifestDataBuilder {}

class _Locations extends Mock implements ItemLocationsService {}

Drive drive({String privacy = 'public', String owner = 'OWNER'}) => Drive(
      id: 'D',
      rootFolderId: 'R',
      ownerAddress: owner,
      name: 'My: drive',
      privacy: privacy,
      isHidden: false,
      dateCreated: DateTime(2026),
      lastUpdated: DateTime(2026),
    );

ProfileState loggedIn(String address) => ProfileLoggedIn(
      user: User(
        password: 'p',
        wallet: getTestWallet(),
        walletAddress: address,
        walletBalance: BigInt.zero,
        cipherKey: SecretKey([1]),
        profileType: ProfileType.json,
        errorFetchingIOTokens: false,
      ),
      useTurbo: false,
    );

void main() {
  late Database db;
  late _Profile profile;
  late _Locations locations;

  setUp(() {
    db = getTestDb();
    profile = _Profile();
    locations = _Locations();
    when(() => profile.state).thenReturn(loggedIn('OWNER'));
  });
  tearDown(() => db.close());

  ExportDriveCubit cubitFor(
    Drive d, {
    Future<String> Function()? csv,
    DriveStateCreationService? creation,
    Future<bool> Function()? sync,
    bool Function()? canSync,
    ({String id, String name})? folder,
  }) =>
      ExportDriveCubit(
        drive: d,
        driveDao: db.driveDao,
        database: db,
        profileCubit: profile,
        creationService: creation ?? _Creation(),
        sync: sync,
        canSync: canSync,
        folder: folder,
        manifestBuilder: _Manifest(),
        csv: csv ?? () async => 'a,b',
        itemLocations: locations,
      );

  group('formats offered', () {
    test('the owner of a public drive gets all three', () {
      expect(ExportDriveCubit.formatsFor(drive(), loggedIn('OWNER')), [
        DriveExportFormat.driveFile,
        DriveExportFormat.manifest,
        DriveExportFormat.csv,
      ]);
    });

    test('a private drive has no manifest', () {
      expect(
          ExportDriveCubit.formatsFor(
              drive(privacy: 'private'), loggedIn('OWNER')),
          [DriveExportFormat.driveFile, DriveExportFormat.csv]);
    });

    test('someone else gets no drive file', () {
      expect(ExportDriveCubit.formatsFor(drive(), loggedIn('OTHER')),
          [DriveExportFormat.manifest, DriveExportFormat.csv]);
    });
  });

  group('a folder', () {
    const folder = (id: 'F', name: 'Trip');

    test('has no drive file, which is of a whole drive', () {
      expect(
        ExportDriveCubit.formatsFor(drive(), loggedIn('OWNER'), folder: folder),
        [DriveExportFormat.manifest, DriveExportFormat.csv],
      );
    });

    blocTest<ExportDriveCubit, ExportDriveState>(
      'names the file, and says nothing of the rest of the drive',
      build: () {
        when(() => locations.locateDrive('D',
                onProgress: any(named: 'onProgress'),
                isCanceled: any(named: 'isCanceled')))
            .thenAnswer((_) async => const ItemLocationsProgress(
                located: 0, missing: 8, recentMissing: 8));
        return cubitFor(drive(), folder: folder);
      },
      act: (c) => c.export(DriveExportFormat.csv),
      verify: (c) {
        final ready = c.state as ExportDriveReady;
        expect(ready.fileName, 'Trip.csv');
        expect(ready.itemsNotLocated, 0);
      },
    );
  });

  group('a drive file the drive must be synced for', () {
    late _Creation creation;
    late int syncs;

    setUp(() async {
      registerFallbackValue(getTestWallet());
      await db.into(db.drives).insert(drive());
      creation = _Creation();
      syncs = 0;
      when(() => locations.locateDrive('D',
              onProgress: any(named: 'onProgress'),
              isCanceled: any(named: 'isCanceled')))
          .thenAnswer(
              (_) async => const ItemLocationsProgress(located: 0, missing: 0));
      when(() => creation.prepare(
            driveId: any(named: 'driveId'),
            driveKey: any(named: 'driveKey'),
            driveKeyId: any(named: 'driveKeyId'),
            rowKeys: any(named: 'rowKeys'),
            wallet: any(named: 'wallet'),
            isCancelled: any(named: 'isCancelled'),
          )).thenAnswer((_) async => const DriveStateCreationResult.refused(
            DriveStateCreationRefusal.skipStateUnknown,
            'Sync this drive first.',
          ));
    });

    blocTest<ExportDriveCubit, ExportDriveState>(
      'offers the sync, and makes the drive file after it',
      build: () => cubitFor(drive(), creation: creation, sync: () async {
        syncs++;
        return true;
      }),
      act: (c) async {
        await c.export(DriveExportFormat.driveFile);
        expect(
            c.state, const ExportDriveFailed('Sync this drive first.', true));
        await c.syncAndExport();
      },
      verify: (_) {
        expect(syncs, 1);
        verify(() => creation.prepare(
              driveId: any(named: 'driveId'),
              driveKey: any(named: 'driveKey'),
              driveKeyId: any(named: 'driveKeyId'),
              rowKeys: any(named: 'rowKeys'),
              wallet: any(named: 'wallet'),
              isCancelled: any(named: 'isCancelled'),
            )).called(2);
      },
    );

    blocTest<ExportDriveCubit, ExportDriveState>(
      'says why, and offers no sync, while another sync runs',
      build: () => cubitFor(
        drive(),
        creation: creation,
        sync: () async => false,
        canSync: () => false,
      ),
      act: (c) => c.syncAndExport(),
      verify: (c) => expect(
        c.state,
        const ExportDriveFailed('Sync this drive first.'),
      ),
    );
  });

  blocTest<ExportDriveCubit, ExportDriveState>(
    'locates first, then makes the CSV, counting the new items not located '
    'yet, not the older ones',
    build: () {
      when(() => locations.locateDrive('D',
              onProgress: any(named: 'onProgress'),
              isCanceled: any(named: 'isCanceled')))
          .thenAnswer((_) async => const ItemLocationsProgress(
              located: 4, missing: 5, recentMissing: 2));
      return cubitFor(drive());
    },
    act: (c) => c.export(DriveExportFormat.csv),
    expect: () => [
      isA<ExportDriveLocating>(),
      isA<ExportDriveBuilding>(),
      isA<ExportDriveReady>()
          .having((s) => utf8.decode(s.bytes), 'bytes', 'a,b')
          .having((s) => s.fileName, 'fileName', 'My_ drive.csv')
          .having((s) => s.itemsNotLocated, 'itemsNotLocated', 2),
    ],
  );

  blocTest<ExportDriveCubit, ExportDriveState>(
    'a locating failure never stops the export',
    build: () {
      when(() => locations.locateDrive('D',
              onProgress: any(named: 'onProgress'),
              isCanceled: any(named: 'isCanceled')))
          .thenThrow(Exception('gateway down'));
      return cubitFor(drive());
    },
    act: (c) => c.export(DriveExportFormat.csv),
    expect: () => [
      isA<ExportDriveLocating>(),
      isA<ExportDriveBuilding>(),
      isA<ExportDriveReady>(),
    ],
  );

  blocTest<ExportDriveCubit, ExportDriveState>(
    'a failure offers the formats again',
    build: () {
      when(() => locations.locateDrive('D',
              onProgress: any(named: 'onProgress'),
              isCanceled: any(named: 'isCanceled')))
          .thenAnswer(
              (_) async => const ItemLocationsProgress(located: 0, missing: 0));
      return cubitFor(drive(), csv: () async => throw Exception('db gone'));
    },
    act: (c) async {
      await c.export(DriveExportFormat.csv);
      c.retry();
    },
    expect: () => [
      isA<ExportDriveLocating>(),
      isA<ExportDriveBuilding>(),
      isA<ExportDriveFailed>(),
      isA<ExportDriveChoosing>(),
    ],
  );
}
