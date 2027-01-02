import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/drive_export/data/drive_export_file.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/entities/manifest_data.dart';
import 'package:ardrive/item_locations/domain/item_locations_service.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// The formats Export drive offers (docs/drive-state/ITEM_LOCATIONS.md §6).
enum DriveExportFormat { driveFile, manifest, csv }

sealed class ExportDriveState extends Equatable {
  const ExportDriveState();
  @override
  List<Object?> get props => [];
}

/// Choosing a format. [formats] are the ones this drive and person can have.
class ExportDriveChoosing extends ExportDriveState {
  const ExportDriveChoosing(this.formats, this.selected);
  final List<DriveExportFormat> formats;
  final DriveExportFormat selected;
  @override
  List<Object?> get props => [formats, selected];
}

/// Finding where the drive's items are stored. [total] is 0 until the first
/// bundle is asked for.
class ExportDriveLocating extends ExportDriveState {
  const ExportDriveLocating({this.done = 0, this.total = 0});
  final int done;
  final int total;
  @override
  List<Object?> get props => [done, total];
}

class ExportDriveBuilding extends ExportDriveState {
  const ExportDriveBuilding();
}

/// Syncing the drive, which the drive file needed first.
class ExportDriveSyncing extends ExportDriveState {
  const ExportDriveSyncing();
}

/// The file, made and ready to save.
class ExportDriveReady extends ExportDriveState {
  const ExportDriveReady({
    required this.bytes,
    required this.fileName,
    required this.mimeType,
    this.itemsNotLocated = 0,
  });
  final Uint8List bytes;
  final String fileName;
  final String mimeType;
  final int itemsNotLocated;
  @override
  List<Object?> get props =>
      [fileName, mimeType, bytes.length, itemsNotLocated];
}

/// Couldn't make it. [reason] is a sentence for the person, when there is
/// one more useful than "try again".
class ExportDriveFailed extends ExportDriveState {
  const ExportDriveFailed([this.reason, this.canSync = false]);
  final String? reason;

  /// Syncing the drive is what the export needs: the dialog offers it.
  final bool canSync;
  @override
  List<Object?> get props => [reason, canSync];
}

/// Makes the file Export drive downloads, after locating the drive's items.
/// The CSV rows come from [DataExportCubit].
class ExportDriveCubit extends Cubit<ExportDriveState> {
  ExportDriveCubit({
    required this.drive,
    required DriveDao driveDao,
    required Database database,
    required ProfileCubit profileCubit,
    required DriveStateCreationService creationService,
    required ManifestDataBuilder manifestBuilder,
    required Future<String> Function() csv,
    ItemLocationsService? itemLocations,
    Future<bool> Function()? sync,
    bool Function()? canSync,
    this.folder,
  })  : _csv = csv,
        _sync = sync,
        _canSync = canSync,
        _driveDao = driveDao,
        _db = database,
        _profileCubit = profileCubit,
        _creation = creationService,
        _manifestBuilder = manifestBuilder,
        _itemLocations = itemLocations,
        super(ExportDriveChoosing(
          formatsFor(drive, profileCubit.state, folder: folder),
          formatsFor(drive, profileCubit.state, folder: folder).first,
        ));

  final Drive drive;

  /// The folder to export, with what is in it; null for the whole drive.
  final ({String id, String name})? folder;
  final DriveDao _driveDao;
  final Database _db;
  final ProfileCubit _profileCubit;
  final DriveStateCreationService _creation;
  final ManifestDataBuilder _manifestBuilder;
  final ItemLocationsService? _itemLocations;

  /// The files as CSV rows ([DataExportCubit.getFilesInDriveAsCSV]).
  final Future<String> Function() _csv;

  /// Syncs the drive; false when no sync ran.
  final Future<bool> Function()? _sync;

  /// Whether a sync could start now: one can't while another runs.
  final bool Function()? _canSync;

  String get _fileName => _safeName(folder?.name ?? drive.name);

  /// The drive file needs the owner's wallet; a manifest needs the files to
  /// be readable by anyone. The CSV is always offered. The drive file is of a
  /// whole drive, so a [folder] has none.
  static List<DriveExportFormat> formatsFor(
    Drive drive,
    ProfileState profile, {
    ({String id, String name})? folder,
  }) {
    final isOwner = profile is ProfileLoggedIn &&
        profile.user.walletAddress == drive.ownerAddress;
    return [
      if (isOwner && folder == null) DriveExportFormat.driveFile,
      if (drive.isPublic) DriveExportFormat.manifest,
      DriveExportFormat.csv,
    ];
  }

  /// The file was made but could not be saved, such as a refused download.
  void reportSaveFailure() {
    if (!isClosed) emit(const ExportDriveFailed());
  }

  /// Back to choosing, after a failure.
  void retry() {
    final formats = formatsFor(drive, _profileCubit.state, folder: folder);
    if (!isClosed) emit(ExportDriveChoosing(formats, formats.first));
  }

  void select(DriveExportFormat format) {
    final current = state;
    if (current is ExportDriveChoosing && current.formats.contains(format)) {
      emit(ExportDriveChoosing(current.formats, format));
    }
  }

  /// Makes the chosen file, after locating the drive's items.
  Future<void> export(DriveExportFormat format) async {
    try {
      final notLocated = await _locate();
      if (isClosed) return;
      emit(const ExportDriveBuilding());
      final ready = switch (format) {
        DriveExportFormat.driveFile => await _driveFile(notLocated),
        DriveExportFormat.manifest => await _manifest(),
        DriveExportFormat.csv => ExportDriveReady(
            bytes: utf8.encode(await _csv()),
            fileName: '$_fileName.csv',
            mimeType: 'text/csv',
            itemsNotLocated: notLocated,
          ),
      };
      if (isClosed || ready == null) return;
      emit(ready);
    } catch (e, stackTrace) {
      logger.e('[export] exporting $format failed', e, stackTrace);
      if (!isClosed) emit(const ExportDriveFailed());
    }
  }

  /// Syncs the drive, then makes the drive file that needed it.
  Future<void> syncAndExport() async {
    final sync = _sync;
    if (sync == null) return;
    emit(const ExportDriveSyncing());
    try {
      await sync();
    } catch (e, stackTrace) {
      logger.e('[export] syncing first failed', e, stackTrace);
    }
    if (isClosed) return;
    // Whether or not it synced: if it didn't, the export says why, such as
    // another sync running.
    await export(DriveExportFormat.driveFile);
  }

  Future<int> _locate() async {
    final service = _itemLocations;
    if (service == null) return 0;
    emit(const ExportDriveLocating());
    try {
      final result = await service.locateDrive(
        drive.id,
        onProgress: (done, total) {
          if (!isClosed) emit(ExportDriveLocating(done: done, total: total));
        },
        isCanceled: () => isClosed,
      );
      // Only items new enough to be waiting to be indexed are worth a word:
      // an older one with no location still opens and is still exported.
      // Not said of a folder: the count is the whole drive's.
      return folder == null ? result.recentMissing : 0;
    } catch (e, stackTrace) {
      // Never a dead end: the export goes on with what is known.
      logger.e('[export] locating items failed', e, stackTrace);
      return 0;
    }
  }

  Future<ExportDriveReady?> _driveFile(int notLocated) async {
    final profile = _profileCubit.state;
    if (profile is! ProfileLoggedIn) {
      emit(const ExportDriveFailed());
      return null;
    }
    final writeKey = await DriveWriteKeys(driveDao: _driveDao).forDrive(
      drive.id,
      profileKey: profile.user.cipherKey,
    );
    var result = await _creation.prepare(
      driveId: drive.id,
      driveKey: writeKey?.key,
      driveKeyId: writeKey?.keyId,
      rowKeys: writeKey,
      wallet: profile.user.wallet,
      isCancelled: () => isClosed,
    );
    // A file on this device, not a publication: it goes without items the
    // last sync couldn't read, as Create snapshot lets the person choose to.
    if (result.refusal == DriveStateCreationRefusal.syncSkippedEntities) {
      result = await _creation.prepare(
        driveId: drive.id,
        driveKey: writeKey?.key,
        driveKeyId: writeKey?.keyId,
        rowKeys: writeKey,
        wallet: profile.user.wallet,
        isCancelled: () => isClosed,
        acceptedSkippedEntityCount: result.skippedEntityCount,
      );
    }
    if (isClosed) return null;
    if (result.isRefused) {
      emit(ExportDriveFailed(
        result.reason,
        _sync != null &&
            (_canSync?.call() ?? true) &&
            result.refusal == DriveStateCreationRefusal.skipStateUnknown,
      ));
      return null;
    }
    final bytes = await driveExportFile(
      db: _db,
      artifact: result.artifact!,
      ownerAddress: profile.user.walletAddress,
    );
    return ExportDriveReady(
      bytes: bytes,
      fileName: '$_fileName.sqlite',
      mimeType: 'application/vnd.sqlite3',
      itemsNotLocated: notLocated,
    );
  }

  Future<ExportDriveReady?> _manifest() async {
    final tree = await _driveDao.getFolderTree(
      drive.id,
      folder?.id ?? drive.rootFolderId,
    );
    try {
      final manifest = await _manifestBuilder.build(folderNode: tree);
      return ExportDriveReady(
        bytes: manifest.jsonData,
        fileName: '$_fileName.manifest.json',
        mimeType: 'application/x.arweave-manifest+json',
      );
    } on ManifestHasNoFilesException {
      emit(const ExportDriveFailed());
      return null;
    }
  }

  /// A drive name, safe as a file name everywhere.
  static String _safeName(String name) {
    final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return cleaned.isEmpty ? 'drive' : cleaned;
  }
}
