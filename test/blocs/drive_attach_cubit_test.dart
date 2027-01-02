import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/blocs/activity/activity_cubit.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/utils.dart';
import 'package:bloc_test/bloc_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/helpers.dart';
import 'package:flutter/widgets.dart' show TextSelection;
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../test_utils/fakes.dart';
import '../test_utils/mocks.dart';
import '../test_utils/utils.dart';

void main() {
  group('DriveAttachCubit', () {
    late ArweaveService arweave;
    late DriveDao driveDao;
    late SyncCubit syncBloc;
    late DrivesCubit drivesBloc;
    late DriveAttachCubit driveAttachCubit;

    const validPrivateDriveId = '00000000-0000-0000-0000-000000000002';
    const validPrivateDriveKeyBase64 =
        'a6U1qYiJNNNfX6RqhCUGpwOfRN3ZdAiQl7LHywqIJTk';
    final validPrivateDriveKey = DriveKey(
        SecretKey(decodeBase64ToBytes(validPrivateDriveKeyBase64)), true);

    final keyBytes = Uint8List(32);
    fillBytesWithSecureRandom(keyBytes);
    final profileKey = SecretKey(keyBytes);

    const validDriveId = '00000000-0000-0000-0000-000000000001';
    const validDriveName = 'valid-drive-name';
    const ownerAddress = 'owner-address';
    const validRootFolderId = 'valid-root-folder-id';
    const notFoundDriveId = '00000000-0000-0000-0000-000000000003';

    setUp(() {
      registerFallbackValue(SyncStateFake());
      registerFallbackValue(ProfileStateFake());
      registerFallbackValue(DrivesStateFake());
      registerFallbackValue(DriveEntity());

      driveDao = MockDriveDao();

      arweave = MockArweaveService();
      syncBloc = MockSyncBloc();
      drivesBloc = MockDrivesCubit();
      when(() => arweave.getLatestDriveEntityWithId(validDriveId)).thenAnswer(
        (_) => Future.value(
          DriveEntity(
            id: validDriveId,
            name: validDriveName,
            privacy: DrivePrivacyTag.public,
            rootFolderId: validRootFolderId,
            authMode: DriveAuthModeTag.none,
          )..ownerAddress = ownerAddress,
        ),
      );

      when(() => arweave.getLatestDriveEntityWithId(
            validPrivateDriveId,
            driveKey: validPrivateDriveKey.key,
          )).thenAnswer(
        (_) => Future.value(
          DriveEntity(
            id: validPrivateDriveId,
            name: validDriveName,
            privacy: DrivePrivacyTag.private,
            rootFolderId: validRootFolderId,
            authMode: DriveAuthModeTag.password,
          )..ownerAddress = ownerAddress,
        ),
      );

      when(() => arweave.getLatestDriveEntityWithId(validPrivateDriveId))
          .thenAnswer((_) => Future.value(null));

      when(() => arweave.getLatestDriveEntityWithId(notFoundDriveId))
          .thenAnswer((_) => Future.value(null));
      when(() => arweave.getDrivePrivacyForId(validDriveId))
          .thenAnswer((_) => Future.value(DrivePrivacyResult(
                privacy: DrivePrivacyTag.public,
                ownerAddress: 'test-owner',
                driveTx: MockTransactionCommonMixin(),
              )));
      when(() => arweave.getDrivePrivacyForId(validPrivateDriveId))
          .thenAnswer((_) => Future.value(DrivePrivacyResult(
                privacy: DrivePrivacyTag.private,
                ownerAddress: 'test-owner',
                driveTx: MockTransactionCommonMixin(),
              )));

      when(() => driveDao.writeDriveEntity(
            name: any(named: 'name'),
            entity: any(named: 'entity'),
            driveKey: any(named: 'driveKey'),
            profileKey: any(named: 'profileKey'),
          )).thenAnswer((_) => Future.value());

      when(() => syncBloc.startSyncForDrive(driveId: any(named: 'driveId')))
          .thenAnswer((_) => Future.value(true));

      when(() => syncBloc.waitCurrentSync())
          .thenAnswer((_) => Future.value(null));

      driveAttachCubit = DriveAttachCubit(
        arweave: arweave,
        driveDao: driveDao,
        syncBloc: syncBloc,
        activityCubit: ActivityCubit(),
        drivesBloc: drivesBloc,
        profileKey: profileKey,
      );
    });

    blocTest<DriveAttachCubit, DriveAttachState>(
      'attach drive should start sync and should select the drive when given valid public drive details',
      build: () => driveAttachCubit,
      setUp: () {},
      act: (bloc) {
        bloc.driveIdController.text = validDriveId;
        bloc.driveNameController.text = validDriveName;

        bloc.submit();
      },
      expect: () => [
        DriveAttachInProgress(),
        DriveAttachSuccess(),
      ],
      verify: (_) {
        verify(() => syncBloc.startSyncForDrive(driveId: validDriveId))
            .called(1);
        verify(() => drivesBloc.selectDrive(validDriveId)).called(1);
      },
    );

    // The field has focus when a link fills it. With no cursor, the browser
    // selected the whole ID in the brand red, which read as an error.
    test('a drive id from a link is filled in with the cursor at its start',
        () async {
      await driveAttachCubit.initializeForm(driveId: validPrivateDriveId);

      expect(
        driveAttachCubit.driveIdController.selection,
        const TextSelection.collapsed(offset: 0),
      );
    });

    blocTest<DriveAttachCubit, DriveAttachState>(
      'driveKey field is added to form when private drive id is used',
      build: () => driveAttachCubit,
      setUp: () {},
      act: (bloc) {
        bloc.driveIdController.text = validPrivateDriveId;
        bloc.drivePrivacyLoader();
      },
      expect: () => [
        DriveAttachPrivate(),
      ],
      wait: const Duration(milliseconds: 1000),
    );

    group('attach private drive while logged in', () {
      final invalidDriveKeyBase64 = base64Encode(Uint8List(32));
      final invalidDriveKey = SecretKey(
        decodeBase64ToBytes(invalidDriveKeyBase64),
      );

      setUp(() async {
        when(() => arweave.getLatestDriveEntityWithId(
              validPrivateDriveId,
              driveKey: invalidDriveKey,
            )).thenAnswer((_) => Future.value(null));
        when(() => arweave.driveKeyPredatesChange(
              validPrivateDriveId,
              invalidDriveKey,
            )).thenAnswer((_) async => false);
      });

      blocTest<DriveAttachCubit, DriveAttachState>(
        "says when the key is from before the drive's password changed",
        build: () => driveAttachCubit,
        setUp: () => when(() => arweave.driveKeyPredatesChange(
              validPrivateDriveId,
              invalidDriveKey,
            )).thenAnswer((_) async => true),
        act: (bloc) async {
          await Future.microtask(() {
            bloc.driveIdController.text = validPrivateDriveId;
          });
          await Future.delayed(const Duration(milliseconds: 1000));
          bloc.driveKeyController.text = invalidDriveKeyBase64;
          await bloc.drivePrivacyLoader();
          await Future.delayed(const Duration(milliseconds: 1000));
          bloc.submit();
        },
        expect: () => [
          DriveAttachPrivate(),
          DriveAttachKeyFromBeforeChange(),
          DriveAttachPrivate()
        ],
        wait: const Duration(milliseconds: 1200),
      );

      blocTest<DriveAttachCubit, DriveAttachState>(
        'emits invalid key state and the previous state when given invalid private drive details',
        build: () => driveAttachCubit,
        act: (bloc) async {
          await Future.microtask(() {
            bloc.driveIdController.text = validPrivateDriveId;
          });

          await Future.delayed(const Duration(milliseconds: 1000));

          bloc.driveKeyController.text = invalidDriveKeyBase64;

          await bloc.drivePrivacyLoader();

          await Future.delayed(const Duration(milliseconds: 1000));

          bloc.submit();
        },
        expect: () => [
          DriveAttachPrivate(),
          DriveAttachInvalidDriveKey(),
          DriveAttachPrivate()
        ],
        wait: const Duration(milliseconds: 1200),
        verify: (_) async {
          verifyZeroInteractions(syncBloc);
          verifyZeroInteractions(drivesBloc);
        },
      );

      blocTest<DriveAttachCubit, DriveAttachState>(
        'attach drive should start sync and should select the drive when given valid private drive details',
        build: () => DriveAttachCubit(
          arweave: arweave,
          driveDao: driveDao,
          syncBloc: syncBloc,
          activityCubit: ActivityCubit(),
          drivesBloc: drivesBloc,
          profileKey: profileKey,
          initialDriveId: validPrivateDriveId,
          initialDriveName: validDriveName,
          initialDriveKey: validPrivateDriveKey,
        ),
        expect: () => [
          DriveAttachPrivate(),
          DriveAttachInProgress(),
          DriveAttachSuccess(),
        ],
        wait: const Duration(milliseconds: 1200),
        verify: (_) async {
          verify(() => syncBloc.startSyncForDrive(driveId: validPrivateDriveId))
              .called(1);
          verify(() => drivesBloc.selectDrive(validPrivateDriveId)).called(1);
        },
      );
    });

    group('a link made after the drive password changed', () {
      const keyId = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
      final original = List<int>.filled(32, 9);

      Future<DriveKeyRing> ringWithNewest(List<int> newest) async =>
          DriveKeyRing.stored(
            current: DriveKeyVersion(keyId, newest),
            earlier: [DriveKeyVersion(originalDriveKeyId, original)],
          );

      DriveAttachCubit withRing(DriveKeyRing ring) => DriveAttachCubit(
            arweave: arweave,
            driveDao: driveDao,
            syncBloc: syncBloc,
            activityCubit: ActivityCubit(),
            drivesBloc: drivesBloc,
            profileKey: profileKey,
            initialDriveId: validPrivateDriveId,
            initialDriveName: validDriveName,
            initialDriveKey: validPrivateDriveKey,
            initialDriveKeyRing: ring,
          );

      setUp(() {
        registerFallbackValue(DriveKeyRing.original(original));
        when(() => driveDao.putDriveKeyRing(
              driveId: any(named: 'driveId'),
              ring: any(named: 'ring'),
              profileKey: any(named: 'profileKey'),
            )).thenAnswer((_) async {});
      });

      test('attaching keeps every key it carried', () async {
        final ring =
            await ringWithNewest(await validPrivateDriveKey.key.extractBytes());
        final cubit = withRing(ring);
        await cubit.stream.firstWhere((s) => s is DriveAttachSuccess);

        verify(() => driveDao.putDriveKeyRing(
              driveId: validPrivateDriveId,
              ring: ring,
              profileKey: profileKey,
            )).called(1);
      });

      test('an older link never replaces keys already held', () async {
        final linkRing =
            await ringWithNewest(await validPrivateDriveKey.key.extractBytes());
        // Held from a later change: every key of the link's, and one more.
        final held = DriveKeyRing.stored(
          current: DriveKeyVersion(
              '7c1d2e3f-4a5b-4c6d-8e7f-901234567890', List.filled(32, 6)),
          earlier: linkRing.keys,
        );
        when(() => driveDao.getDriveKeyRing(validPrivateDriveId,
            profileKey: profileKey)).thenAnswer((_) async => held);

        final cubit = withRing(linkRing);
        await cubit.stream.firstWhere((s) => s is DriveAttachSuccess);

        verifyNever(() => driveDao.putDriveKeyRing(
              driveId: any(named: 'driveId'),
              ring: any(named: 'ring'),
              profileKey: any(named: 'profileKey'),
            ));
      });

      test('a ring whose newest key is not the one attached with is dropped',
          () async {
        final cubit = withRing(await ringWithNewest(List.filled(32, 8)));
        await cubit.stream.firstWhere((s) => s is DriveAttachSuccess);

        verifyNever(() => driveDao.putDriveKeyRing(
              driveId: any(named: 'driveId'),
              ring: any(named: 'ring'),
              profileKey: any(named: 'profileKey'),
            ));
      });
    });

    // The dialog says it failed and stays open to try again, with the key
    // field it had: it must go back to the private state, not to a public one.
    blocTest<DriveAttachCubit, DriveAttachState>(
      'a failed attach is reported and the form goes back to what it was',
      build: () => driveAttachCubit,
      setUp: () {
        when(() => driveDao.writeDriveEntity(
              name: any(named: 'name'),
              entity: any(named: 'entity'),
              driveKey: any(named: 'driveKey'),
              profileKey: any(named: 'profileKey'),
            )).thenThrow(Exception('disk full'));
      },
      act: (bloc) async {
        bloc.driveIdController.text = validPrivateDriveId;
        await bloc.drivePrivacyLoader();
        bloc.driveKeyController.text = validPrivateDriveKeyBase64;
        bloc.submit();
      },
      wait: const Duration(milliseconds: 1200),
      expect: () => [
        DriveAttachPrivate(),
        DriveAttachInProgress(),
        DriveAttachFailure(),
        DriveAttachPrivate(),
      ],
    );

    // The dialog showed "not found" for the ID, then the attach failed: going
    // back to not found would paint over the failure and its Try again.
    blocTest<DriveAttachCubit, DriveAttachState>(
      'a failed attach does not go back to a not-found state',
      build: () => driveAttachCubit,
      seed: () => DriveAttachDriveNotFound(),
      setUp: () {
        when(() => driveDao.writeDriveEntity(
              name: any(named: 'name'),
              entity: any(named: 'entity'),
              driveKey: any(named: 'driveKey'),
              profileKey: any(named: 'profileKey'),
            )).thenThrow(Exception('disk full'));
      },
      act: (bloc) {
        bloc.driveIdController.text = validDriveId;
        bloc.driveNameController.text = validDriveName;
        bloc.submit();
      },
      wait: const Duration(milliseconds: 500),
      expect: () => [
        DriveAttachInProgress(),
        DriveAttachFailure(),
        DriveAttachInitial(),
      ],
    );

    // After one drive's attach fails the dialog stays open: a different ID
    // must not attach the drive looked up for the last one.
    test('the drive looked up belongs to the ID it was looked up for',
        () async {
      driveAttachCubit.driveIdController.text = validDriveId;
      expect(await driveAttachCubit.driveNameLoader(), isTrue);
      expect(driveAttachCubit.cachedDriveEntity, isNotNull);

      driveAttachCubit.driveIdController.text = notFoundDriveId;
      expect(driveAttachCubit.cachedDriveEntity, isNull);

      driveAttachCubit.driveIdController.text = validDriveId;
      expect(driveAttachCubit.cachedDriveEntity, isNotNull,
          reason: 'a retry with the same ID reuses the lookup');
    });

    // The lookups put the drive's own name in the field.
    blocTest<DriveAttachCubit, DriveAttachState>(
      'a failed attach keeps the name the person typed',
      build: () => driveAttachCubit,
      setUp: () {
        when(() => driveDao.writeDriveEntity(
              name: any(named: 'name'),
              entity: any(named: 'entity'),
              driveKey: any(named: 'driveKey'),
              profileKey: any(named: 'profileKey'),
            )).thenThrow(Exception('disk full'));
      },
      act: (bloc) {
        bloc.driveIdController.text = validDriveId;
        bloc.driveNameController.text = 'my own name';
        bloc.submit();
      },
      wait: const Duration(milliseconds: 500),
      verify: (bloc) {
        expect(bloc.driveNameController.text, 'my own name');
      },
    );

    blocTest<DriveAttachCubit, DriveAttachState>(
      'does nothing when submitted without valid form',
      build: () => driveAttachCubit,
      act: (bloc) => bloc.submit(),
      expect: () => [DriveAttachDriveNotFound(), DriveAttachInitial()],
      verify: (_) {
        verifyZeroInteractions(arweave);
        verifyZeroInteractions(syncBloc);
        verifyZeroInteractions(drivesBloc);
      },
    );
  });
}
