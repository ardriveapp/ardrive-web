/// Reads a public drive, or a folder of one, the way sync reads any drive,
/// into a database of its own ([SourceDatabase]) that is thrown away after.
library;

import 'dart:async';

import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/data/drive_state_import.dart';
import 'package:ardrive/drive_state/data/drive_state_sync_source.dart';
import 'package:ardrive/pin_tree/data/source_database.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_freshness.dart';
import 'package:ardrive/pin_tree/domain/pin_tree_plan.dart';
import 'package:ardrive/models/models.dart';
import 'package:drift/drift.dart' show Value;
import 'package:ardrive/services/services.dart';
import 'package:ardrive/sync/data/snapshot_validation_service.dart';
import 'package:ardrive/sync/domain/repositories/sync_repository.dart';
import 'package:ardrive/sync/domain/sync_cancellation_token.dart';
import 'package:ardrive/sync/domain/sync_progress.dart';
import 'package:ardrive/sync/domain/sync_run.dart';
import 'package:ardrive/sync/utils/batch_processor.dart';
import 'package:ardrive/user/repositories/user_preferences_repository.dart';
import 'package:ardrive/user/user_preferences.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_ui/ardrive_ui.dart';
import 'package:ardrive_utils/ardrive_utils.dart';

/// Why a source could not be read.
sealed class PinTreeReadException implements Exception {
  const PinTreeReadException();
}

/// No public drive with this ID, or the folder isn't in it. A private drive
/// is reported the same way: its details can't be read without its key.
class PinTreeSourceNotFound extends PinTreeReadException {
  const PinTreeSourceNotFound();
  @override
  String toString() => 'PinTreeSourceNotFound';
}

/// The drive is private: only public drives and folders are pinned.
class PinTreeSourcePrivate extends PinTreeReadException {
  const PinTreeSourcePrivate();
  @override
  String toString() => 'PinTreeSourcePrivate';
}

/// Some of the source's items could not be read after every retry. Nothing
/// is pinned: a copy without them would look complete (D18).
class PinTreeSourceIncomplete extends PinTreeReadException {
  const PinTreeSourceIncomplete(this.unreadCount);
  final int unreadCount;
  @override
  String toString() => 'PinTreeSourceIncomplete($unreadCount unread)';
}

/// Some of the source's items were written so recently they aren't in a
/// block yet, and a read can't see them: a copy now would miss them. They
/// are usually in one within the hour. Only items in the tree being pinned
/// count: the rest of the drive can't make the copy incomplete.
class PinTreeSourcePending extends PinTreeReadException {
  const PinTreeSourcePending(this.pendingCount);
  final int pendingCount;
  @override
  String toString() => 'PinTreeSourcePending($pendingCount)';
}

/// The gateway could not be reached, or the read failed some other way.
class PinTreeSourceUnreachable extends PinTreeReadException {
  const PinTreeSourceUnreachable(this.cause);
  final Object cause;
  @override
  String toString() => 'PinTreeSourceUnreachable($cause)';
}

/// How far a read has got.
class PinTreeReadProgress {
  const PinTreeReadProgress({
    required this.itemsRead,
    required this.itemsTotal,
    required this.attempt,
  });

  /// Items read so far, and about how many there are: 0 until sync knows.
  final int itemsRead;
  final int itemsTotal;

  /// 1 for the first read, more while reading again what was skipped.
  final int attempt;
}

/// Reads a source for a pin.
class PinTreeReader {
  PinTreeReader({
    required ArweaveService arweave,
    required ConfigService configService,
    Future<SourceDatabase> Function() openDatabase = openSourceDatabase,
    this.maxAttempts = 3,
  })  : _arweave = arweave,
        _configService = configService,
        _openDatabase = openDatabase;

  /// The app's: it keeps no database of its own, so it reads into any.
  final ArweaveService _arweave;
  final ConfigService _configService;
  final Future<SourceDatabase> Function() _openDatabase;

  /// Reads in all, the first included: each one after the first reads again
  /// only what was skipped, since sync keeps its place below them.
  final int maxAttempts;

  /// The visible tree of [driveId] under [folderId], or the whole drive when
  /// [folderId] is null.
  ///
  /// Throws a [PinTreeReadException]. [cancel] stops the read; it then
  /// throws nothing and returns null.
  Future<PinTreeSource?> read({
    required String driveId,
    String? folderId,
    void Function(PinTreeReadProgress progress)? onProgress,
    SyncCancellationToken? cancel,
  }) async {
    SourceDatabase? source;
    PinTreeSource? read;
    Object? failure;
    StackTrace? failureStack;
    try {
      source = await _openDatabase();
      read = await _read(source, driveId, folderId, onProgress, cancel);
    } catch (e, s) {
      failure = e;
      failureStack = s;
    }
    try {
      await source?.close();
    } catch (e) {
      logger.w('Could not close the source database of a pin: $e');
    }
    // Decided after closing: a read canceled at any point, its cleanup
    // included, says nothing.
    if (cancel?.isCancelled ?? false) return null;
    if (failure == null) return read;
    if (failure is PinTreeReadException) throw failure;
    logger.e('Could not read the source of a pin', failure, failureStack);
    throw PinTreeSourceUnreachable(failure);
  }

  Future<PinTreeSource?> _read(
    SourceDatabase source,
    String driveId,
    String? folderId,
    void Function(PinTreeReadProgress progress)? onProgress,
    SyncCancellationToken? cancel,
  ) async {
    final driveDao = source.db.driveDao;
    final arweave = _arweave;

    final privacy = await _privacyOf(arweave, driveId);
    if (privacy == DrivePrivacyTag.private) throw const PinTreeSourcePrivate();

    final drive = await arweave.getLatestDriveEntityWithId(driveId);
    if (drive == null || drive.privacy != DrivePrivacyTag.public) {
      throw const PinTreeSourceNotFound();
    }
    await driveDao.writeDriveEntity(name: drive.name!, entity: drive);

    final sync = SyncRepository(
      arweave: arweave,
      driveDao: driveDao,
      configService: _configService,
      batchProcessor: BatchProcessor(),
      snapshotValidationService:
          SnapshotValidationService(configService: _configService),
      userPreferencesRepository: _NoPreferences(),
      repairMisdecodedNames: false,
      driveStateSyncSource: DriveStateSyncSource(
        arweave: arweave,
        discovery:
            GraphQLDriveStateDiscovery(graphQLRetry: arweave.graphQLRetry),
        importer: DriveStateImporter(driveDao, place: source.artifactPlace),
      ),
    );

    final db = source.db;
    final rootFolderId = folderId ?? drive.rootFolderId!;
    // The read's lower edge: an item mined above it may have been pending
    // when sync passed, and so not read.
    var readFrom = await arweave.getCurrentBlockHeight();
    for (var pass = 1;; pass++) {
      final read = await _syncDrive(sync, driveId, onProgress, cancel);
      if (!read) return null;

      // Asked after the read: anything still pending, or mined since the
      // read began, may be missing from it. Only what lands in the tree
      // being pinned matters: the rest of a drive someone is still adding
      // to can't make this copy incomplete.
      final recent = await arweave.recentDriveEntities(
        driveId,
        drive.ownerAddress,
        minedAbove: readFrom,
      );
      final missed = folderId == null
          ? recent
          : await _recentInTree(source, driveId, rootFolderId, recent);
      switch (PinTreeFreshness.of(missed, pass: pass, maxPasses: maxAttempts)) {
        case PinTreeFreshness.complete:
          break;
        case PinTreeFreshness.notYet:
          logger.w('Pin source: ${missed.length} new items in the tree');
          throw PinTreeSourcePending(missed.length);
        case PinTreeFreshness.readAgain:
          logger.i('Pin source: ${missed.length} new items, reading again');
          readFrom = await arweave.getCurrentBlockHeight();
          // From just below the oldest of them: sync would otherwise start
          // where it stopped, past an item indexed late in an older block.
          final from = PinTreeFreshness.readAgainFrom(missed);
          final saved = (await driveDao.driveById(driveId: driveId).getSingle())
              .lastBlockHeight;
          if (from != null && saved != null && from < saved) {
            await driveDao.writeToDrive(DrivesCompanion(
              id: Value(driveId),
              lastBlockHeight: Value(from < 0 ? 0 : from),
            ));
          }
          continue;
      }
      break;
    }

    final allFolders = await (db.select(db.folderEntries)
          ..where((f) => f.driveId.equals(driveId)))
        .get();
    final allFiles = await (db.select(db.fileEntries)
          ..where((f) => f.driveId.equals(driveId)))
        .get();

    final rootFolder =
        allFolders.where((f) => f.id == rootFolderId).firstOrNull;
    if (rootFolder == null || rootFolder.isHidden) {
      throw const PinTreeSourceNotFound();
    }

    final tree = PinTreeSource.collect(
      driveId: driveId,
      ownerAddress: drive.ownerAddress,
      rootFolderId: rootFolderId,
      rootName: folderId == null ? drive.name! : rootFolder.name,
      rootCustomJsonMetadata: rootFolder.customJsonMetadata,
      allFolders: allFolders,
      allFiles: allFiles,
    );
    // A folder whose metadata was never found stands in for itself, named
    // by its ID: copying it would make a wrong folder, for good.
    final ghosts = [rootFolder, ...tree.folders].where((f) => f.isGhost);
    if (ghosts.isNotEmpty) throw PinTreeSourceIncomplete(ghosts.length);
    return tree;
  }

  /// Reads [driveId] with [sync], again for what it skipped, up to
  /// [maxAttempts] reads. False when canceled.
  Future<bool> _syncDrive(
    SyncRepository sync,
    String driveId,
    void Function(PinTreeReadProgress progress)? onProgress,
    SyncCancellationToken? cancel,
  ) async {
    var unread = 0;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      SyncProgress? last;
      await for (final progress in sync.syncSingleDrive(
          driveId: driveId, cancellationToken: cancel)) {
        last = progress;
        onProgress?.call(PinTreeReadProgress(
          itemsRead: progress.entitiesSynced,
          itemsTotal: progress.numberOfEntities,
          attempt: attempt,
        ));
      }
      if (cancel?.isCancelled ?? false) return false;
      if (last != null && last.failedDriveIds.contains(driveId)) {
        throw PinTreeSourceUnreachable(
          last.errorMessages[driveId] ?? 'the drive could not be read',
        );
      }
      unread = last?.skippedEntityCount ?? 0;
      if (unread == 0) break;
      logger.w('Pin source: $unread items unread on read $attempt');
    }
    if (unread > 0) throw PinTreeSourceIncomplete(unread);
    return true;
  }

  /// The items of [recent] that change the tree under [rootFolderId] as read
  /// so far. Its hidden folders and files count too: one unhidden since is
  /// part of the tree again.
  Future<List<RecentDriveEntity>> _recentInTree(
    SourceDatabase source,
    String driveId,
    String rootFolderId,
    List<RecentDriveEntity> recent,
  ) async {
    final db = source.db;
    final folders = await (db.select(db.folderEntries)
          ..where((f) => f.driveId.equals(driveId)))
        .get();
    final files = await (db.select(db.fileEntries)
          ..where((f) => f.driveId.equals(driveId)))
        .get();
    final folderIds = folderTreeIds(
      rootFolderId: rootFolderId,
      folders: [
        for (final f in folders) (id: f.id, parentFolderId: f.parentFolderId)
      ],
    );
    return recentInTree(
      recent: recent,
      folderIds: folderIds,
      fileIds: {
        for (final f in files)
          if (folderIds.contains(f.parentFolderId)) f.id,
      },
    );
  }

  /// The drive's `Drive-Privacy`, readable without its key, or null when no
  /// such drive was found.
  Future<String?> _privacyOf(ArweaveService arweave, String driveId) async {
    final owner = await arweave.getOwnerForDriveEntityWithId(driveId);
    if (owner == null) return null;
    final tx = await arweave.getLatestDriveTx(driveId, owner);
    return tx?.getTag(EntityTag.drivePrivacy);
  }
}

/// Sync records a few things about the user's drives in their preferences.
/// A source drive isn't theirs: nothing is recorded.
class _NoPreferences implements UserPreferencesRepository {
  static const _preferences = UserPreferences(
    currentTheme: ArDriveThemes.light,
    lastSelectedDriveId: null,
  );

  @override
  UserPreferences? get currentPreferences => _preferences;
  @override
  Future<UserPreferences> load() async => _preferences;
  @override
  Stream<UserPreferences> watch() => const Stream.empty();
  @override
  Future<void> saveTheme(ArDriveThemes theme) async {}
  @override
  Future<void> saveLastSelectedDriveId(String driveId) async {}
  @override
  Future<void> saveShowHiddenFiles(bool showHiddenFiles) async {}
  @override
  Future<void> clear() async {}
  @override
  Future<void> saveUserHasHiddenItem(bool userHasHiddenDrive) async {}
  @override
  Future<void> saveSyncAllDrivesOnLogin(bool syncAllDrivesOnLogin) async {}
  @override
  Future<void> saveFoldedNavSections(Set<String> sections) async {}
  @override
  Future<void> saveDrivesLastSynced(Iterable<String> driveIds,
      {DateTime? at}) async {}
  @override
  Future<List<SyncRun>> loadSyncHistory() async => const [];
  @override
  Future<void> recordSyncRun(SyncRun run) async {}
}
