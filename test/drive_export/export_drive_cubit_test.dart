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

  ExportDriveCubit cubitFor(Drive d, {Future<String> Function()? csv}) =>
      ExportDriveCubit(
        drive: d,
        driveDao: db.driveDao,
        database: db,
        profileCubit: profile,
        creationService: _Creation(),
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
