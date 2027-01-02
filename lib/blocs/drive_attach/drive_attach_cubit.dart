import 'package:ardrive/blocs/activity/activity_cubit.dart';
import 'dart:async';
import 'dart:convert';

import 'package:ardrive/blocs/blocs.dart';
import 'package:ardrive/core/crypto/crypto.dart';
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/drive_state/data/drive_export_file.dart';
import 'package:ardrive/drive_state/data/drive_state_import.dart';
import 'package:ardrive/drive_state/domain/drive_state_outcome.dart';
import 'package:ardrive/drive_state/domain/drive_state_protection.dart';
import 'package:ardrive/entities/drive_entity.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/domain/cubit/sync_cubit.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/utils.dart';
import 'package:cryptography/cryptography.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

part 'drive_attach_state.dart';

/// [DriveAttachCubit] includes logic for attaching drives to the user's profile.
class DriveAttachCubit extends Cubit<DriveAttachState> {
  final ArweaveService _arweave;
  final DriveDao _driveDao;
  final SyncCubit _syncBloc;
  final DrivesCubit _drivesBloc;
  final ActivityCubit _activityCubit;
  final SecretKey? _profileKey;

  /// Every key of the drive, when the link that opened this carried them
  /// (after a password change). Kept only when the key attached with is its
  /// newest.
  final DriveKeyRing? _linkRing;

  /// A drive export file Import opened this with. The drive is attached as
  /// ever, then opens with the file's rows instead of waiting for its first
  /// sync to bring them. See [_importExportFile].
  final DriveExportFile? _exportFile;

  final driveNameController = TextEditingController();
  final driveKeyController = TextEditingController();
  final driveIdController = TextEditingController();

  late DriveKey? _driveKey;
  DriveEntity? _cachedEntity;
  String? _cachedForId;

  /// The drive looked up for the ID in the field, reused by [submit] so it
  /// isn't fetched twice. Null once the ID changes: after a failed attach, a
  /// different ID must not write the drive looked up for the last one.
  DriveEntity? get cachedDriveEntity =>
      _cachedForId == driveIdController.text ? _cachedEntity : null;

  set cachedDriveEntity(DriveEntity? entity) {
    _cachedEntity = entity;
    _cachedForId = driveIdController.text;
  }

  final ValueNotifier<bool> _lookupNotifier = ValueNotifier(false);

  ValueNotifier<bool> get lookupNotifier => _lookupNotifier;

  DriveAttachCubit({
    DriveID? initialDriveId,
    String? initialDriveName,
    DriveKey? initialDriveKey,
    DriveKeyRing? initialDriveKeyRing,
    DriveExportFile? exportFile,
    SecretKey? profileKey,
    required ArweaveService arweave,
    required DriveDao driveDao,
    required SyncCubit syncBloc,
    required DrivesCubit drivesBloc,
    required ActivityCubit activityCubit,
  })  : _arweave = arweave,
        _driveDao = driveDao,
        _syncBloc = syncBloc,
        _drivesBloc = drivesBloc,
        _activityCubit = activityCubit,
        _profileKey = profileKey,
        _linkRing = initialDriveKeyRing,
        _exportFile = exportFile,
        super(DriveAttachInitial()) {
    initializeForm(
      driveId: initialDriveId,
      driveName: initialDriveName,
      driveKey: initialDriveKey,
    );
  }

  Future<void> initializeForm({
    String? driveId,
    String? driveName,
    DriveKey? driveKey,
  }) async {
    _driveKey = driveKey;

    // Add the initial drive id in a microtask to properly trigger the drive name loader.
    await Future.microtask(() async {
      if (driveId != null) {
        // With the cursor at the start. Setting `.text` leaves no cursor, and
        // the field has focus, so the browser selected the whole ID - in the
        // brand red Material draws selections with, which read as an error to
        // someone who had only opened a link. At the start rather than the
        // end because the field is narrower than an ID, and the cursor
        // decides which end of it shows.
        driveIdController.value = TextEditingValue(
          text: driveId,
          selection: const TextSelection.collapsed(offset: 0),
        );

        await drivePrivacyLoader();

        if (state is! DriveAttachPrivate) {
          // Public drives: drivePrivacyLoader already fetched the entity
          if (isClosed) return;

          if (driveNameController.text.isNotEmpty) {
            submit();
          }
        } else {
          if (driveName != null) {
            driveNameController.text = driveName;
          }
          if (driveKey != null) {
            driveKeyController.text = base64Encode(
              await driveKey.key.extractBytes(),
            );
          }

          // The key is the whole precondition. A private share link no longer
          // carries the drive's name - it is a secret, and `submit()` resolves
          // the real one from the drive's own record on its way through.
          //
          // Gating this on the name as well used to mean that a link whose key
          // was wrong, or whose drive could not be found, simply sat there:
          // auto-attach was skipped and nothing said why. Letting `submit()`
          // run surfaces those through the states it already emits -
          // `DriveAttachInvalidDriveKey` and `DriveAttachDriveNotFound`.
          if (driveKeyController.text.isNotEmpty) {
            submit();
          }
        }
      }
    });

    if (driveName != null && driveName.isNotEmpty) {
      driveNameController.text = driveName;
    }
  }

  /// Whether [submit] is running: a second press, before the first has shown
  /// its progress, must not attach twice.
  bool _submitting = false;

  Future<void> submit() async {
    if (_submitting) return;
    _submitting = true;
    try {
      await _submit();
    } finally {
      _submitting = false;
    }
  }

  Future<void> _submit() async {
    final driveId = driveIdController.text;

    // Read before the loaders below overwrite the field with the drive's own
    // name. A name typed by hand is the one the drive is attached under; an
    // empty one is not a preference, so it falls back to whatever the chain
    // says once the loaders have run.
    final typedDriveName = driveNameController.text;

    // What the form was before the attempt, so a failure or a drive that
    // wasn't found leaves it as it was (a private drive keeps its key field).
    // Only a state the form can rest in comes back: restoring a not-found or
    // a failure would say it again right after the dialog said what is new.
    final previousState =
        state is DriveAttachPrivate ? state : DriveAttachInitial();

    try {
      if (state is DriveAttachPrivate) {
        if (await driveKeyValidator() != null) {
          if (isClosed) {
            logger.i(
                'Drive attach cubit closed. Not emitting invalid drive key.');
            return;
          }

          final key = _driveKey;
          final isOld = key != null &&
              await _arweave.driveKeyPredatesChange(
                  driveIdController.text, key.key);
          if (isClosed) return;

          emit(isOld
              ? DriveAttachKeyFromBeforeChange()
              : DriveAttachInvalidDriveKey());
          emit(previousState);
          return;
        }
      }

      if (!await driveNameLoader()) {
        if (isClosed) {
          logger.i('Drive attach cubit closed. Not emitting drive not found.');
          return;
        }

        emit(DriveAttachDriveNotFound());
        emit(previousState);
        return;
      }

      emit(DriveAttachInProgress());

      // The keys already held, so a link from before a later password change
      // can't replace a ring that already holds all of its keys.
      DriveKeyRing? heldRing;
      if (_linkRing != null) {
        try {
          heldRing = await _driveDao.getDriveKeyRing(
            driveId,
            profileKey: _profileKey,
          );
        } catch (e) {
          logger.w('Could not read the keys held for drive $driveId: $e');
        }
      }

      // Reuse cached entity from driveNameLoader to avoid redundant GraphQL call
      final driveEntity = cachedDriveEntity ??
          await _arweave.getLatestDriveEntityWithId(
            driveId,
            driveKey: _driveKey?.key,
          );

      if (driveEntity == null) {
        emit(DriveAttachDriveNotFound());
        emit(previousState);
        return;
      }

      final driveName =
          typedDriveName.isNotEmpty ? typedDriveName : driveNameController.text;

      // A file for another drive, or one the chain says is not the owner's,
      // is refused before anything is written.
      final exportFile = _exportFile;
      if (exportFile != null &&
          (exportFile.driveId != driveId ||
              exportFile.ownerAddress != driveEntity.ownerAddress)) {
        emit(DriveAttachExportRefused(DriveAttachExportProblem.unusable));
        emit(previousState);
        return;
      }

      // Only an import can need to undo the attach, so only it looks.
      final existedBefore = exportFile != null &&
          await _driveDao.driveById(driveId: driveId).getSingleOrNull() != null;

      await _driveDao.writeDriveEntity(
        name: driveName,
        entity: driveEntity,
        driveKey: _driveKey,
        profileKey: _profileKey,
      );

      final ring = _linkRing;
      final attachedKey = _driveKey;
      if (ring != null &&
          attachedKey != null &&
          ring.holdsAsCurrent(await attachedKey.key.extractBytes()) &&
          !(heldRing?.holdsAll(ring) ?? false)) {
        await _driveDao.putDriveKeyRing(
          driveId: driveId,
          ring: ring,
          profileKey: _profileKey,
        );
      }

      if (exportFile != null) {
        final problem = await _importExportFile(
          exportFile,
          ownerAddress: driveEntity.ownerAddress,
        );
        if (problem != null) {
          // Nothing half done: a drive this attempt attached is detached
          // again, so the person is back at the form with a way forward.
          if (!existedBefore) await _driveDao.detachDrive(driveId);
          if (isClosed) return;
          emit(DriveAttachExportRefused(problem));
          emit(previousState);
          return;
        }
      }

      emit(DriveAttachSuccess());

      /// Wait for the sync to finish before syncing the newly attached drive.
      await _syncBloc.waitCurrentSync();

      /// Then, sync only the newly attached drive and select it.
      ///
      /// `startSyncForDrive` refuses rather than queues now, and returns
      /// whether it actually ran. Between `waitCurrentSync` returning and this
      /// call another sync can take the slot - or the tab can lose focus, or
      /// an upload can be in progress - and the drive would be selected having
      /// never been read, with nothing anywhere saying so.
      ///
      /// The attach dialog itself is the reason this needs more than one try.
      /// It runs through `performUninterruptableActivity`, which holds
      /// `ActivityInProgress` until the dialog *route* finishes closing - 200ms
      /// of transition after `Navigator.pop`. `startSyncForDrive` refuses
      /// outright while that flag is up, and both attempts used to land inside
      /// that window, so attaching a drive reliably synced nothing at all.
      /// Waiting for the activity to end first is what makes the retry mean
      /// something.
      unawaited(() async {
        try {
          var didSync = await _syncBloc.startSyncForDrive(driveId: driveId);

          if (!didSync) {
            await _waitForActivityToFinish();
            await _syncBloc.waitCurrentSync();
            didSync = await _syncBloc.startSyncForDrive(driveId: driveId);
          }

          if (!didSync) {
            logger.w(
              'Attached drive $driveId was not synced; the explorer will '
              'offer to sync it.',
            );
          }

          _drivesBloc.selectDrive(driveId);
        } catch (e) {
          logger.e('Error syncing attached drive $driveId', e);
          _drivesBloc.selectDrive(driveId);
        }
      }());
    } catch (err, stacktrace) {
      _handleError(err, stacktrace, previousState);
      // The lookups put the drive's own name in the field; the person's own
      // name is the one they typed, and stays for the next try.
      if (typedDriveName.isNotEmpty && !isClosed) {
        driveNameController.text = typedDriveName;
      }
    }
  }

  /// Merges the drive export file into the drive just written, before its
  /// first sync. Null when it landed (or the drive already held everything in
  /// it), or why it didn't.
  ///
  /// A sealed (private) export is authenticated by the drive key, so the
  /// drive's sync goes on from its `Block-End`. An open (public) one is not,
  /// so the importer leaves the watermark alone and the first sync reads the
  /// whole history from Arweave.
  Future<DriveAttachExportProblem?> _importExportFile(
    DriveExportFile file, {
    required String ownerAddress,
  }) async {
    final DriveStateProtection protection;
    if (file.isPrivate) {
      final key = _driveKey;
      if (key == null) return DriveAttachExportProblem.cannotOpen;
      DriveKeyRing? ring;
      try {
        ring = await _driveDao.getDriveKeyRing(
          file.driveId,
          profileKey: _profileKey,
        );
      } catch (e) {
        logger.w('Could not read the keys held for ${file.driveId}: $e');
      }
      final resolved = DriveStateProtection.forDrive(
        privacy: DrivePrivacyTag.private,
        driveKey: key.key,
        ring: ring,
      );
      if (!resolved.isResolved) return DriveAttachExportProblem.unusable;
      protection = resolved.protection!;
    } else {
      protection = DriveStateProtection.forDrive(
        privacy: DrivePrivacyTag.public,
        driveKey: null,
      ).protection!;
    }

    final result = await DriveStateImporter(_driveDao).import(
      candidate: file.candidate,
      body: file.body,
      protection: protection,
      expectedOwnerAddress: ownerAddress,
      advancesWatermark: file.advancesWatermark,
    );

    switch (result.outcome) {
      case DriveStateOutcome.used:
      // The drive already holds everything the file covers.
      case DriveStateOutcome.rangeAlreadyCovered:
        return null;
      case DriveStateOutcome.decryptFailed:
        logger.w('Drive export file refused: $result');
        return DriveAttachExportProblem.cannotOpen;
      default:
        logger.w('Drive export file refused: $result');
        return DriveAttachExportProblem.unusable;
    }
  }

  Future<DriveKey?> getDriveKey(
    String? promptedDriveKey,
  ) async {
    if (promptedDriveKey == null || promptedDriveKey.isEmpty) {
      return null;
    }

    SecretKey? driveKey;

    try {
      driveKey = SecretKey(decodeBase64ToBytes(promptedDriveKey));
    } catch (e) {
      return null;
    }

    return DriveKey(driveKey, true);
  }

  Future<bool> driveNameLoader() async {
    final driveId = driveIdController.text;
    final promptedDriveKey = driveKeyController.text;

    if (driveId.isEmpty) {
      return false;
    }

    // Already have the entity cached from drivePrivacyLoader
    if (cachedDriveEntity != null) {
      driveNameController.text = cachedDriveEntity!.name!;
      return true;
    }

    if (state is DriveAttachPrivate) {
      _driveKey = await getDriveKey(promptedDriveKey);

      if (_driveKey == null) {
        return false;
      }
    }

    _lookupNotifier.value = true;

    try {
      final drive = await _arweave.getLatestDriveEntityWithId(driveId,
          driveKey: _driveKey?.key);

      if (drive == null) {
        return false;
      }

      cachedDriveEntity = drive;
      driveNameController.text = drive.name!;
      return true;
    } finally {
      _lookupNotifier.value = false;
    }
  }

  Future<String?> driveKeyValidator() async {
    final driveId = driveIdController.text;
    final promptedDriveKey = driveKeyController.text;

    if (driveId.isEmpty) {
      return 'Invalid drive key';
    }

    _driveKey = await getDriveKey(promptedDriveKey);

    final drive = await _arweave.getLatestDriveEntityWithId(driveId,
        driveKey: _driveKey?.key);

    if (drive == null) {
      return 'Invalid drive key';
    }

    cachedDriveEntity = drive;
    driveNameController.text = drive.name!;

    return null;
  }

  /// Checks drive privacy and, for public drives, fetches the entity in one flow.
  /// For private drives, emits DriveAttachPrivate so the key field appears.
  Future drivePrivacyLoader() async {
    final driveId = driveIdController.text;

    // UUID = 36 chars, but also accept base64url IDs (43 chars)
    if (driveId.isEmpty || driveId.length < 32) {
      return null;
    }

    _lookupNotifier.value = true;

    try {
      final result = await _arweave.getDrivePrivacyForId(driveId);

      if (result == null) {
        emit(DriveAttachDriveNotFound());
        return null;
      }

      switch (result.privacy) {
        case DrivePrivacyTag.private:
          emit(DriveAttachPrivate());
          break;
        case null:
          emit(DriveAttachDriveNotFound());
          break;
        default:
          // Public drive — fetch and cache entity so driveNameLoader can skip
          final drive = await _arweave.getLatestDriveEntityWithId(
            driveId,
            driveOwner: result.ownerAddress,
          );

          if (drive == null) {
            emit(DriveAttachDriveNotFound());
            return null;
          }

          cachedDriveEntity = drive;
          driveNameController.text = drive.name!;
          break;
      }
    } catch (e) {
      logger.e('Error looking up drive $driveId', e);
      emit(DriveAttachDriveNotFound());
    } finally {
      _lookupNotifier.value = false;
    }

    return null;
  }

  void _handleError(
    Object error,
    StackTrace stackTrace,
    DriveAttachState previousState,
  ) {
    logger.e('Failed to attach drive. Emitting error', error, stackTrace);

    if (isClosed) return;

    // The dialog says so and stays open to try again, so the form it goes
    // back to is the one it had.
    emit(DriveAttachFailure());
    emit(previousState);
  }

  /// Parks until nothing uninterruptible is running.
  ///
  /// Bounded, because a flag that never clears must not strand an attach: the
  /// worst outcome of giving up is the "Drive Not Synced" card the explorer
  /// already shows, with its own Sync button.
  Future<void> _waitForActivityToFinish() async {
    if (_activityCubit.state is! ActivityInProgress) return;

    try {
      await _activityCubit.stream
          .firstWhere((state) => state is! ActivityInProgress)
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      // Timed out or the cubit closed. Fall through and try anyway.
    }
  }
}
