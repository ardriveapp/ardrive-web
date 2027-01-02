import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ardrive/core/crypto/drive_write_keys.dart';
import 'package:ardrive/authentication/password/new_password.dart'
    show PasswordStrength, assessNewPassword;
import 'package:ardrive/core/crypto/drive_key_versions.dart';
import 'package:ardrive/core/arfs/repository/file_repository.dart';
import 'package:ardrive/core/arfs/repository/folder_repository.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:http/http.dart' as http;
import 'package:ardrive/arns/domain/arns_nameable_item.dart';
import 'package:ardrive/arns/domain/arns_names.dart';
import 'package:ardrive/arns/presentation/name_dialog/arns_name_dialog_cubit.dart';
import 'package:ardrive/blocs/profile/profile_cubit.dart';
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_format_version.dart';
import 'package:ardrive/drive_state/domain/drive_state_publish_cost.dart';
import 'package:ardrive/drive_state/domain/drive_state_sync_skip_status.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/domain/password_charset.dart';
import 'package:ardrive/entities/constants.dart' show ContentType;
import 'package:ardrive/publication/domain/file_page.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/drive_state_sqlite/drive_state_artifact_export.dart'
    show ArtifactScope;
import 'package:ardrive/publication/domain/private_app.dart';
import 'package:ardrive/publication/domain/private_app_review.dart';
import 'package:ardrive/publication/domain/private_page.dart';
import 'package:ardrive/publication/domain/publication_images.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show SealError, b64u, keyBytes, maxSlots, unknownBlockKeys;
import 'package:ardrive/publication/domain/sealed/sealing.dart' show Sealing;
import 'package:ardrive/publication/domain/publication_publisher.dart';
import 'package:ardrive/publication/domain/publication_scope.dart';
import 'package:ardrive/publication/domain/publication_social_card.dart';
import 'package:ardrive/services/arconnect/arconnect_prompt.dart';
import 'package:ardrive/services/license/license.dart';
import 'package:ardrive/utils/leave_page_guard/leave_page_guard.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:drift/drift.dart' show Variable;
import 'package:equatable/equatable.dart';
import 'package:flutter/painting.dart' show Color;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cryptography/cryptography.dart' show SecretKey;
import 'package:uuid/uuid.dart';

part 'publish_state.dart';

/// The most keywords a publication carries.
const publicationMaxKeywords = 5;
const publicationTitleMax = 60;
const publicationDescriptionMax = 160;
const publicationOwnerNameMax = 40;

/// What a publish needs from outside the dialog, so tests can stand it in.
class PublishDependencies {
  const PublishDependencies({
    required this.driveDao,
    required this.fileKeys,
    required this.profileCubit,
    required this.syncSkipSource,
    required this.repository,
    required this.publisher,
    required this.creationService,
    required this.discovery,
    required this.costEstimator,
    required this.viewer,
    required this.labels,
    required this.cardMark,
    required this.fileCountLabel,
    this.syncDrive,
    this.cipherOf = _noCipher,
    this.files,
  });

  /// Where a private app reads its files' transaction statuses; the app's own
  /// database repository when null.
  final FileRepository? files;

  final DriveDao driveDao;
  final FileKeys fileKeys;
  final ProfileCubit profileCubit;
  final DriveStateSyncSkipSource syncSkipSource;
  final PublicationRepository repository;
  final PublicationPublisher publisher;
  final DriveStateCreationService creationService;
  final DriveStateDiscovery discovery;
  final DriveStatePublishCostEstimator costEstimator;

  /// The release new publications run (`AppConfig.publicationViewer`).
  final String viewer;
  final PublicationLabels labels;

  /// ArDrive's mark for the generated card.
  final Future<ui.Image> Function() cardMark;

  /// "N files", worded.
  final String Function(int count) fileCountLabel;

  /// Syncs a drive, waiting first for a sync already running, for the Sync
  /// drive button of a dialog blocked by sync; false when no sync could start.
  /// [deep] re-reads the drive from its first block: only that reads again
  /// what an earlier sync skipped, since a plain sync starts where the last
  /// one stopped and would only clear the record of the gap. [isCancelled]
  /// says the dialog has closed, so a sync not yet started never starts.
  /// Null hides the button.
  ///
  /// [cipherOf] reads a private file's data cipher and IV from its data
  /// transaction's tags, for its page; null when they cannot be read.
  final Future<({String cipher, String cipherIv})?> Function(String dataTxId)
      cipherOf;

  static Future<({String cipher, String cipherIv})?> _noCipher(
          String _) async =>
      null;

  final Future<bool> Function(
    String driveId, {
    required bool deep,
    required bool Function() isCancelled,
  })? syncDrive;
}

/// The publish dialog (docs/PUBLICATIONS.md, "The publish dialog"): the
/// look, review and publish, done.
class PublishCubit extends Cubit<PublishState> {
  PublishCubit({
    required this.drive,
    required this.folder,
    this.file,
    required PublishDependencies dependencies,
    this.previous,
    this.names,
    this.asApp = false,
    this.onSettledAfterClose,
    @visibleForTesting void Function(Object holder)? holdGuard,
    @visibleForTesting void Function(Object holder)? releaseGuard,
  })  : _deps = dependencies,
        _holdGuard = holdGuard ?? holdLeavePageGuard,
        _releaseGuard = releaseGuard ?? releaseLeavePageGuard,
        super(const PublishState(stage: PublishStage.loading));

  final void Function(Object holder) _holdGuard;
  final void Function(Object holder) _releaseGuard;

  final Drive drive;

  /// The folder being published; null for the whole drive.
  final FolderEntry? folder;

  /// The file being published, instead of a folder or the drive.
  final FileEntry? file;

  bool get isFile => file != null;

  /// A file in a private drive: only its page can be published, and it
  /// opens with the file's key in its link.
  bool get isPrivateFile => isFile && drive.isPrivate;

  /// A private drive or folder: its page opens with a key of its own, in its
  /// link, or with a password (publication.json version 3).
  bool get isPrivatePage => !isFile && drive.isPrivate;

  /// Publish the private [folder] as an app, a website served from its own
  /// encrypted files, rather than as a page. An update follows what it
  /// updates.
  final bool asApp;

  /// A private app (docs/PUBLICATIONS.md, "Private apps"). A private page
  /// too: its look, key and password are a page's.
  bool get isApp =>
      isPrivatePage &&
      folder != null &&
      (asApp || previous?.latest.isApp == true);

  /// The file's link: its own data, on the gateway publications are on.
  String get fileLink => '${_deps.publisher.gatewayUrl}/${file!.dataTxId}';

  /// The publication this updates, if any.
  final Publication? previous;

  /// The name step (docs/NAMES.md): null while names are off. Its names go
  /// into publication.json, and point at the new version once it exists.
  final ArNSFlowNameCubit? names;

  /// Told how a publish ended when the dialog was closed while it ran: the
  /// page's link, or null when it stopped. Closing hides the dialog but not
  /// the upload, and a closed cubit shows nothing, so this is how the owner
  /// hears of it.
  final void Function(String? link)? onSettledAfterClose;

  final PublishDependencies _deps;

  PublicationContents? _contents;
  PublicationRelease? _release;
  PublicationSnapshotPlan? _snapshotPlan;

  /// The job the review priced, ready to publish; null while it is being
  /// priced, so a failed pricing can never publish an older look.
  PublicationJob? _job;

  /// The last job priced or run, with what it sent, and the look it was
  /// built from. Pricing again keeps it when the look is the same, and
  /// otherwise carries its snapshot over, so nothing sent is sent again.
  PublicationJob? _lastJob;
  String? _lastJobKey;

  /// A first publish's ID, fixed for this dialog: an attempt that got as far
  /// as the manifest and is then priced again stays the same publication.
  String? _publicationId;
  ui.Image? _mark;

  String get _scopeRootFolderId => folder?.id ?? drive.rootFolderId;

  String get scopeName => file?.name ?? folder?.name ?? drive.name;

  Future<void> load() async {
    _leaveOut = const {};
    emit(const PublishState(stage: PublishStage.loading));
    if (isFile) return _loadFile();
    try {
      final block = await (isApp ? _checkAppBlocks() : _checkBlocks());
      if (isClosed) return;
      if (block != null && _syncsFirst(block.$1)) {
        _syncedFirst = true;
        return _syncAndLoad();
      }
      if (block != null) {
        emit(PublishState(
          stage: PublishStage.blocked,
          blocked: block.$1,
          blockedReason: block.$2,
          pendingChanges: _pendingChanges,
          summary: _contents?.summarize(),
        ));
        return;
      }
      _release ??= await _deps.repository.readRelease(_deps.viewer);
      if (isClosed) return;
      // An app lists files by path, not by the page's catalog.
      final summary = isApp ? null : _contents!.summarize();
      // A page is pinned to the release it is published against: one that
      // can't open pages, or can't read the snapshot this build writes,
      // would make a page that never opens. An app has no snapshot.
      if (!_release!.opensPages || (!isApp && !_release!.opensSnapshots)) {
        emit(PublishState(
          stage: PublishStage.blocked,
          blocked: PublishBlock.needsRelease,
          summary: summary,
        ));
        return;
      }
      if (isPrivatePage) {
        final block = await _checkPrivatePage();
        if (isClosed) return;
        if (block != null) {
          emit(PublishState(
            stage: PublishStage.blocked,
            blocked: block.$1,
            blockedReason: block.$2,
            summary: summary,
          ));
          return;
        }
      }

      var next = PublishState(
        stage: PublishStage.look,
        summary: summary,
        // A private page's title is visible to everyone: it starts empty,
        // never filled in from the drive's or folder's name.
        title: isPrivatePage ? '' : _clip(scopeName, publicationTitleMax),
        ownerName: await _rememberedOwnerName() ?? '',
        // Photos open as a gallery; anything else as the list. The owner
        // changes it in the first step. A private page's settings are in
        // the clear, so what is inside never picks its default: the owner
        // chooses the gallery, knowing it shows.
        defaultView: !isPrivatePage && _contents!.opensMostlyMedia()
            ? ExplorerViewMode.gallery
            : ExplorerViewMode.list,
        isUpdate: previous != null,
        isPrivatePage: isPrivatePage,
        isApp: isApp,
        appProblem: isApp ? _release!.loaderProblem : null,
      );
      if (previous != null) next = await _prefillFrom(previous!, next);
      if (isPrivatePage && previous != null) {
        final block = await _recoverPublicationKey();
        if (isClosed) return;
        if (block != null) {
          emit(PublishState(
            stage: PublishStage.blocked,
            blocked: block.$1,
            blockedReason: block.$2,
            summary: summary,
          ));
          return;
        }
        final hadPassword = _previousHadPassword;
        next = next.copyWith(
          hasPassword: hadPassword && !_replacesKey,
          hasNewKey: _replacesKey,
          hadPassword: hadPassword && _replacesKey,
          // A password can be added once and never taken away. With a new
          // key it has to be set again: Password stays chosen and asks.
          appOpens: isApp && hadPassword ? AppOpensWith.password : null,
        );
      }
      if (isClosed) return;
      // The look, whose Next is the review. An update opens on it too, filled
      // in from the published page: Next keeps it, and anything to change is
      // changed on the way.
      emit(next);
    } on PublicationReadException catch (e) {
      logger.e('[publication] preparing failed', e);
      if (isClosed) return;
      emit(PublishState(
        stage: PublishStage.blocked,
        blocked: PublishBlock.other,
        blockedReason: previous != null
            ? 'The published page could not be read back from the gateway. '
                'Try again in a minute.'
            : 'ArDrive could not read the release a page runs from the '
                'gateway. Try again in a minute.',
      ));
    }
  }

  // A file (docs/PUBLICATIONS.md, "File pages").

  /// The file's revision a page is made from, read when the dialog opens.
  FileRevision? _revision;

  /// The revision the page being published shows: its link carries that
  /// revision's keys, though a newer one may have synced since.
  FileRevision? _pageRevision;

  Future<void> _loadFile() async {
    final block = await _checkFileBlocks();
    if (isClosed) return;
    if (block != null) {
      emit(PublishState(
        stage: PublishStage.blocked,
        blocked: block.$1,
        blockedReason: block.$2,
        pendingChanges: _pendingChanges,
      ));
      return;
    }
    final f = file!;
    // A page is the only choice for a private file; the file itself is the
    // natural one for a web page or an app.
    final opensItself = !isPrivateFile &&
        (f.dataContentType == ContentType.manifest ||
            f.dataContentType == 'text/html' ||
            f.name.toLowerCase().endsWith('.html'));
    var next = PublishState(
      stage: PublishStage.how,
      how: opensItself ? FilePublishHow.itself : FilePublishHow.page,
      // A private file's name is not written into its page, so it is not
      // offered as the page's title either.
      title: isPrivateFile ? '' : _clip(f.name, publicationTitleMax),
      ownerName: await _rememberedOwnerName() ?? '',
      isUpdate: previous != null,
    );
    if (previous != null) {
      try {
        next = await _prefillFrom(previous!, next);
      } on PublicationReadException catch (e) {
        logger.e('[publication] reading the file page failed', e);
        if (isClosed) return;
        emit(const PublishState(
          stage: PublishStage.blocked,
          blocked: PublishBlock.other,
          blockedReason: 'The published page could not be read back from the '
              'gateway. Try again in a minute.',
        ));
        return;
      }
    }
    if (isClosed) return;
    emit(next);
    // The file itself never waits on the release: only a page runs it.
    unawaited(_checkFilePages());
  }

  /// Whether the release new pages run opens file pages. An update goes
  /// straight to the look once it does.
  Future<void> _checkFilePages() async {
    FilePageAvailability availability;
    try {
      _release ??= await _deps.repository.readRelease(_deps.viewer);
      availability = _release!.opensFilePages
          ? FilePageAvailability.available
          : FilePageAvailability.needsRelease;
    } catch (e) {
      logger.w('[publication] the release could not be read: $e');
      availability = FilePageAvailability.unknown;
    }
    if (isClosed) return;
    // A page the release can't open yet is no choice: a public file goes
    // to the file itself rather than sitting on a disabled Next.
    final moveToItself = availability == FilePageAvailability.needsRelease &&
        !isPrivateFile &&
        state.stage == PublishStage.how &&
        state.how == FilePublishHow.page;
    emit(state.copyWith(
      filePages: availability,
      how: moveToItself ? FilePublishHow.itself : null,
    ));
    if (previous != null &&
        state.stage == PublishStage.how &&
        availability == FilePageAvailability.available) {
      emit(state.copyWith(stage: PublishStage.look, how: FilePublishHow.page));
    }
  }

  /// Reads the release again after it could not be read.
  Future<void> retryFilePages() async {
    if (state.filePages != FilePageAvailability.unknown) return;
    emit(state.copyWith(filePages: FilePageAvailability.checking));
    await _checkFilePages();
  }

  void setHow(FilePublishHow how) {
    if (state.stage != PublishStage.how) return;
    if (how == FilePublishHow.itself && isPrivateFile) return;
    emit(state.copyWith(how: how));
  }

  /// What stops a file being published: the file hidden or under a hidden
  /// folder, or its upload not confirmed yet. No drive-wide sync check: a
  /// file page publishes no snapshot, only the one revision of its file that
  /// this device holds, so the rest of the drive doesn't matter.
  Future<(PublishBlock, String)?> _checkFileBlocks() async {
    final f = file!;
    if (f.isHidden) return (PublishBlock.hiddenFile, '');
    final parent = await _deps.driveDao
        .folderById(folderId: f.parentFolderId)
        .getSingleOrNull();
    if (parent != null && await _isHiddenOrUnderHidden(parent)) {
      return (PublishBlock.hiddenFile, '');
    }

    _revision = await _deps.driveDao
        .latestFileRevisionByFileId(driveId: drive.id, fileId: f.id)
        .getSingleOrNull();
    final revision = _revision;
    if (revision == null) {
      return (
        PublishBlock.other,
        "This file's details aren't on this device yet. Sync the drive and "
            'try again.',
      );
    }
    final rows = await _deps.driveDao.attachedDatabase.customSelect(
      'SELECT status FROM network_transactions WHERE id IN (?1, ?2)',
      variables: [
        Variable.withString(revision.metadataTxId),
        Variable.withString(revision.dataTxId),
      ],
    ).get();
    final statuses = {for (final row in rows) row.read<String>('status')};
    // A page or a link to data that never landed would show nothing.
    if (statuses.contains(TransactionStatus.failed)) {
      return (PublishBlock.failedUpload, '');
    }
    _pendingChanges = statuses.contains(TransactionStatus.pending) ? 1 : 0;
    if (_pendingChanges > 0) return (PublishBlock.pendingUploads, '');
    return null;
  }

  Future<PublicationJob> _buildFileJob(ProfileLoggedIn profile) async {
    final revision = _revision!;
    _pageRevision = revision;
    final keepCard = state.social == null &&
        _previousCard != null &&
        _cardKey(state) == _previousCardKey;
    final social = state.social?.image ??
        (keepCard
            ? _previousCard!
            : NewPublicationImage({
                'social.jpg': await PublicationSocialCard(
                  title: state.title.trim(),
                  description: state.description.trim(),
                  // A file page lists no files.
                  fileCount: '',
                  cover: state.cover?.preview,
                  icon: state.icon?.preview,
                  iconTint: state.iconTint,
                  mark: await mark(),
                ).render(),
              }));
    final ({String cipher, String cipherIv})? cipher;
    if (isPrivateFile) {
      cipher = await _deps.cipherOf(revision.dataTxId);
      if (cipher == null) throw const _CipherUnknown();
    } else {
      cipher = null;
    }
    return PublicationJob(
      publicationId: previous?.id ?? (_publicationId ??= const Uuid().v4()),
      driveId: drive.id,
      rootFolderId: drive.rootFolderId,
      scope: PublicationFileScope(file!.id),
      privacy: drive.privacy,
      file: buildFilePageBlock(revision: revision, cipher: cipher),
      owner: profile.user.walletAddress,
      ownerName: _nonEmpty(state.ownerName.trim()),
      title: state.title.trim(),
      description: state.description.trim(),
      keywords: state.keywords,
      license: state.licence?.toJson(),
      icon: state.icon?.image,
      cover: state.cover?.image,
      social: social,
      snapshot: const NoSnapshot(),
      release: _release!,
      files: const [],
      fileCount: 0,
      generatedCard: state.social == null,
      labels: _deps.labels,
      method: state.method,
    );
  }

  /// [page] with a private file's key after it, for the owner's copy of the
  /// link: the key stays in the fragment, which never leaves the browser.
  Future<String> _withFileKey(String page) async {
    if (!isPrivateFile) return page;
    final shown = _pageRevision;
    final keys = await fileKeyForLink(
      _deps.fileKeys,
      _deps.profileCubit.state,
      driveId: drive.id,
      fileId: file!.id,
      revision: shown == null
          ? null
          : () async =>
              (metadataTxId: shown.metadataTxId, dataTxId: shown.dataTxId),
    );
    return withFileKey(page, keys?.key, dataKey: keys?.dataKey);
  }

  /// Whether a dialog blocked by sync can sync the drive itself.
  bool get canSyncDrive =>
      _deps.syncDrive != null && state.blocked == PublishBlock.sync;

  /// Set only by [continueWithSkipped]: how many unread items the owner was
  /// told about and chose to go on without. A later sync that skipped a
  /// different number blocks again.
  int? _acceptedSkippedCount;

  /// How many items the last sync could not read, while the dialog is
  /// blocked on exactly that; otherwise null.
  int? get skippedItemCount {
    if (state.blocked != PublishBlock.sync) return null;
    final sync = _deps.syncSkipSource.statusFor(drive.id);
    return sync.state == DriveStateSyncSkipState.skipped
        ? sync.skippedEntityCount
        : null;
  }

  /// Whether the dialog offers to go on without the items the last sync could
  /// not read. Only for that case: any other sync block stays a block.
  bool get canContinueWithSkipped => skippedItemCount != null;

  /// Publishes as a clean drive would, leaving out what the last sync could
  /// not read. Checks again, with the skipped-items block waived.
  Future<void> continueWithSkipped() async {
    final count = skippedItemCount;
    if (count == null) return;
    _acceptedSkippedCount = count;
    _syncDidNotStart = false;
    await load();
  }

  /// Whether [sync] blocks publishing: anything but clean, except skipped
  /// items the owner chose to go on without.
  bool _blocksPublishing(DriveStateSyncSkipStatus sync) =>
      !sync.isClean &&
      !(sync.state == DriveStateSyncSkipState.skipped &&
          sync.skippedEntityCount == _acceptedSkippedCount);

  /// Whether the last [syncDrive] could not start, so the dialog says so
  /// beside the skipped-items warning rather than hiding one behind the other.
  bool get syncDidNotStart => _syncDidNotStart;
  bool _syncDidNotStart = false;

  /// Whether the dialog syncs the drive before saying it can't publish: once,
  /// for a drive this device hasn't read yet (a new device, or after signing
  /// in again), as the person would have to anyway. Not for skipped items,
  /// which ask the owner what to do.
  bool _syncsFirst(PublishBlock block) =>
      !_syncedFirst &&
      _deps.syncDrive != null &&
      block == PublishBlock.sync &&
      _deps.syncSkipSource.statusFor(drive.id).state ==
          DriveStateSyncSkipState.unknown;
  bool _syncedFirst = false;

  /// Syncs the drive and checks it again, for a dialog blocked by sync.
  Future<void> syncDrive() async {
    if (_deps.syncDrive == null || !canSyncDrive) return;
    await _syncAndLoad();
  }

  Future<void> _syncAndLoad() async {
    final sync = _deps.syncDrive!;
    // A new sync starts the question over.
    _acceptedSkippedCount = null;
    _syncDidNotStart = false;
    final deep = _deps.syncSkipSource.statusFor(drive.id).state ==
        DriveStateSyncSkipState.skipped;
    emit(const PublishState(stage: PublishStage.syncing));
    var started = true;
    try {
      started = await sync(drive.id, deep: deep, isCancelled: () => isClosed);
    } catch (e, stackTrace) {
      // The check that follows says what the sync left.
      logger.e('[publication] syncing the drive failed', e, stackTrace);
    }
    if (isClosed) return;
    await load();
    // A sync that never started leaves the same sentence, which would read
    // as the button doing nothing.
    if (!started && !isClosed && state.blocked == PublishBlock.sync) {
      _syncDidNotStart = true;
      emit(state.copyWith(
        blockedReason: "A sync couldn't start. Wait for any upload in "
            'progress to finish, then try again.',
      ));
    }
  }

  /// What stops publishing right now, with the sentence that says so.
  Future<(PublishBlock, String)?> _checkBlocks() async {
    final sync = _deps.syncSkipSource.statusFor(drive.id);
    if (_blocksPublishing(sync)) return (PublishBlock.sync, sync.reason);

    if (folder != null && await _isHiddenOrUnderHidden(folder!)) {
      return (PublishBlock.hiddenFolder, '');
    }

    _contents = await PublicationContents.loadScope(
      _deps.driveDao,
      driveId: drive.id,
      rootFolderId: drive.rootFolderId,
      scopeRootFolderId: _scopeRootFolderId,
    );
    final summary = _contents!.summarize();
    _pendingChanges = await _countPendingChanges();
    if (_pendingChanges > 0) return (PublishBlock.pendingUploads, '');
    if (summary.isEmpty) return (PublishBlock.empty, '');
    return null;
  }

  /// Whether [start] is hidden, or inside a hidden folder: with "Show
  /// hidden" on, a folder inside a hidden one looks like any other.
  Future<bool> _isHiddenOrUnderHidden(FolderEntry start) async {
    FolderEntry? current = start;
    for (var depth = 0; current != null && depth < 256; depth++) {
      if (current.isHidden) return true;
      final parent = current.parentFolderId;
      if (parent == null) return false;
      current =
          await _deps.driveDao.folderById(folderId: parent).getSingleOrNull();
    }
    return false;
  }

  /// What the last check found waiting on Arweave, for the blocked dialog.
  int _pendingChanges = 0;

  /// How many items wait on Arweave before this can be published: the drive,
  /// its folders and its files, each counted once however many of its
  /// transactions wait.
  ///
  /// An item waits while a change to it anywhere in the drive (an upload, a
  /// rename, a hide) has metadata the app still holds as pending, which a new
  /// snapshot refuses (`unconfirmedMetadataCountSql`), or, for a file this
  /// would show, while its latest upload is pending. Pending lasts until
  /// `kRequiredTxConfirmationCount` (15) confirmations, so the wait is closer to an
  /// hour than to minutes.
  Future<int> _countPendingChanges() async {
    final db = _deps.driveDao.attachedDatabase;
    String pendingIn(String table, String idColumn) =>
        'SELECT r.$idColumn AS id FROM $table r '
        'JOIN network_transactions n ON n.id = r.metadataTxId '
        "WHERE r.driveId = ?1 AND n.status = 'pending'";
    final rows = await db.customSelect(
      '${pendingIn('drive_revisions', 'driveId')} '
      'UNION ${pendingIn('folder_revisions', 'folderId')} '
      'UNION ${pendingIn('file_revisions', 'fileId')}',
      variables: [Variable.withString(drive.id)],
    ).get();
    return {
      for (final row in rows) row.read<String>('id'),
      ..._contents!.pendingFileIds,
    }.length;
  }

  Future<PublishState> _prefillFrom(Publication p, PublishState s) async {
    // `readContent` throws on an app: it reads a page.
    if (p.latest.isApp) return _prefillFromApp(p, s);
    final content = await _deps.repository.readContent(p.latest.txId);
    // The scope the file itself names decides how the page opens, not the
    // tag: one of another kind than the oldest version is not a version.
    if (content.config.scope.runtimeType != p.versions.last.scope.runtimeType) {
      throw const PublicationReadException(
          'publication.json is not of the scope this publication began with');
    }
    _previousContent = content;
    final config = content.config;

    /// The earlier version's files for [paths], kept by transaction ID; its
    /// preview is best effort, and an image whose preview cannot be read is
    /// still published as it was.
    Future<PickedImage?> existing(List<String> paths, String preview) async {
      final ids = {
        for (final path in paths)
          if (content.paths[path] case final id?) path: id,
      };
      if (ids.length != paths.length) return null;
      ui.Image? image;
      try {
        image = (await PublicationPicture.decode(
                await _deps.repository.readData(ids[preview]!)))
            .image;
      } catch (e) {
        logger.w('[publication] an earlier image could not be previewed: $e');
      }
      return PickedImage(preview: image, image: ExistingPublicationImage(ids));
    }

    final icon = config.images.icon != null
        ? await existing(
            ['icon-32.png', 'icon-180.png', 'icon-512.png'], 'icon-512.png')
        : null;
    final cover = config.images.cover != null
        ? await existing(['cover.jpg'], 'cover.jpg')
        : null;
    final socialId = content.paths['social.jpg'];
    PickedImage? ownCard;
    if (socialId != null && !content.generatedCard) {
      ownCard = await existing(['social.jpg'], 'social.jpg');
    }
    final iconPreview = icon?.preview;
    final tint = iconPreview == null ? null : await averageColor(iconPreview);
    final license = config.license;
    final prefilled = s.copyWith(
      title: config.title,
      description: config.description,
      ownerName: config.ownerName ?? s.ownerName,
      // The page as it was published, so an update keeps its view.
      defaultView: config.defaultView,
      keywords: content.keywords,
      licence: () => license == null
          ? null
          : _licenceFor(license.definitionTxId, license.params),
      icon: () => icon,
      cover: () => cover,
      social: () => ownCard,
      iconTint: () => tint,
    );
    if (socialId != null && content.generatedCard) {
      // Kept as it is unless something the card shows changes.
      _previousCard = ExistingPublicationImage({'social.jpg': socialId});
      _previousCardKey = _cardKey(prefilled);
    }
    return prefilled;
  }

  ExistingPublicationImage? _previousCard;
  String? _previousCardKey;

  /// The app version an update starts from, as read back.
  PublishedApp? _previousApp;

  /// The look of an earlier version of an app. Its index and fallback are in
  /// its sealed list and are chosen again.
  Future<PublishState> _prefillFromApp(Publication p, PublishState s) async {
    final app = await _deps.repository.readAppContent(p.latest.txId);
    _previousApp = app;
    final settings = app.settings;

    Future<PickedImage?> existing(List<String> paths, String preview) async {
      final ids = {
        for (final path in paths)
          if (app.paths[path] case final id?) path: id,
      };
      if (ids.length != paths.length) return null;
      ui.Image? image;
      try {
        image = (await PublicationPicture.decode(
                await _deps.repository.readData(ids[preview]!)))
            .image;
      } catch (e) {
        logger.w('[publication] an earlier image could not be previewed: $e');
      }
      return PickedImage(preview: image, image: ExistingPublicationImage(ids));
    }

    final images = settings['images'];
    final hasImage = images is Map ? (String key) => images[key] != null : null;
    final icon = hasImage != null && hasImage('icon')
        ? await existing(
            ['icon-32.png', 'icon-180.png', 'icon-512.png'], 'icon-512.png')
        : null;
    final cover = hasImage != null && hasImage('cover')
        ? await existing(['cover.jpg'], 'cover.jpg')
        : null;
    // An app never has a generated card: any card it has is the owner's.
    final social = await existing(['social.jpg'], 'social.jpg');
    final iconPreview = icon?.preview;
    final tint = iconPreview == null ? null : await averageColor(iconPreview);
    // The index and the fallback are in the sealed list, which its owner can
    // open: an update starts from them, not from the defaults.
    var index = s.appIndex;
    var singlePage = s.appSinglePage;
    final sealedId = app.paths['sealed'];
    if (sealedId != null && _ring != null) {
      try {
        await _ownerPublicationKey(settings, allowApp: true);
        final opened = await Sealing().openApp(
          config: settings,
          sealedBytes: await _deps.repository.readData(sealedId),
          driveKey: _ownerDriveKey,
        );
        index = opened.block.index;
        singlePage = opened.block.fallback != null;
      } catch (e) {
        logger.w('[publication] the earlier app list could not be read: $e');
      }
    }
    final license = settings['license'];
    final definition = license is Map ? license['definitionTxId'] : null;
    final params = license is Map ? license['params'] : null;
    final ownerName = settings['ownerName'];
    return s.copyWith(
      appIndex: index,
      appSinglePage: singlePage,
      title: app.title,
      description: app.description,
      ownerName: ownerName is String ? ownerName : s.ownerName,
      keywords: app.keywords,
      licence: () => definition is String
          ? _licenceFor(
              definition,
              params is Map
                  ? {
                      for (final e in params.entries)
                        if (e.value is String) '${e.key}': e.value as String,
                    }
                  : const {})
          : null,
      icon: () => icon,
      cover: () => cover,
      social: () => social,
      iconTint: () => tint,
    );
  }

  // A private page (docs/ArweaveFS.md, "Private publications").

  /// The version an update starts from, as read back.
  PublishedContent? _previousContent;

  /// The drive's newest key, read when the dialog opens: a new owner slot
  /// is made from it.
  List<int>? _driveKey;

  /// Every key of the drive this device holds, read with [_driveKey].
  DriveKeyRing? _ring;

  /// The drive key that opens the previous version's owner slot, and so its
  /// sealed block: an earlier one for a version published before the drive's
  /// password changed (docs/ArweaveFS.md, "Drive key versions").
  List<int>? _ownerDriveKey;

  /// The previous version's publication key, from its owner slot opened with
  /// any key on [_ring]. Sets [_ownerDriveKey].
  Future<Uint8List?> _ownerPublicationKey(
    Map<String, dynamic> settings, {
    required bool allowApp,
  }) async {
    _ownerDriveKey = null;
    final ring = _ring;
    if (ring == null) return null;
    final found =
        await ownerPublicationKeyOnRing(settings, ring, allowApp: allowApp);
    if (found != null) _ownerDriveKey = found.driveKey;
    return found?.key;
  }

  /// The page's key: new for a first version, the owner slot's for an update.
  Uint8List? _publicationKey;

  /// An update's slots, carried forward as they were. Null for a first
  /// version, and for an update that replaces the page's key.
  List<Map<String, Object?>>? _previousSlots;

  /// Whether the version an update starts from has a password slot.
  bool _previousHadPassword = false;

  /// An update of a page whose owner slot only an earlier drive key opens:
  /// the drive's password changed since. Whoever has that drive key can take
  /// the page's key from the slot, and with it every version under that key,
  /// so this version gets a key and slots of its own (docs/ArweaveFS.md,
  /// "Private publications", Keys).
  bool _replacesKey = false;

  /// The catalog, its key and the files' keys, made again each time the page
  /// is priced, so a publish carries what the drive holds then.
  PreparedDriveStateArtifact? _catalog;
  Uint8List? _catalogKey;
  Map<String, String>? _fileKeysOfCatalog;

  /// Every file key worked out while this dialog is open, by File ID. A key
  /// depends only on the drive key and the File ID, so pricing again needs
  /// only the keys of files new to the catalog.
  final _derivedFileKeys = <String, String>{};

  /// The slots for the password they were made with: a password slot runs
  /// Argon2id, which takes a second, so it is made once per password.
  (String, List<Map<String, Object?>>)? _slots;

  /// What stops a private drive or folder page: a release that can't open
  /// one, or a drive this session can't open.
  Future<(PublishBlock, String)?> _checkPrivatePage() async {
    final opens =
        isApp ? _release!.opensPrivateApps : _release!.opensPrivatePages;
    if (!opens) return (PublishBlock.needsRelease, '');
    final profile = _deps.profileCubit.state;
    if (profile is! ProfileLoggedIn) return (PublishBlock.locked, '');
    final DriveKeyRing? ring;
    try {
      // The owner slot is made from the drive key: an old one would open
      // the new version to anyone who still has it.
      await DriveWriteKeys.refuseOldKey(drive.id,
          profileKey: profile.user.cipherKey);
      ring = await _deps.driveDao
          .getDriveKeyRing(drive.id, profileKey: profile.user.cipherKey);
    } catch (e) {
      // A stored key this profile can't unwrap: the same as no key.
      logger.w('[publication] the drive key could not be read: $e');
      return (PublishBlock.locked, '');
    }
    if (ring == null) return (PublishBlock.locked, '');
    _ring = ring;
    _driveKey = ring.current.bytes;
    return null;
  }

  /// An update keeps the page's key, which its owner slot gives back to the
  /// drive key, and its slots, unless the drive's password changed since
  /// ([_replacesKey]).
  Future<(PublishBlock, String)?> _recoverPublicationKey() async {
    final sealed = _previousContent?.config.sealed;
    final app = _previousApp;
    final Map<String, dynamic>? settings = app?.settings ?? sealed?.settings;
    final allowApp = app != null;
    final refused = settings == null
        ? null
        : await _refuseUnsoundPrevious(
            settings,
            app?.configTxId ?? _previousContent?.configTxId,
            app?.configSha256 ?? _previousContent?.configSha256,
            app?.manifestSha256 ?? _previousContent?.manifestSha256);
    if (refused != null) return (PublishBlock.other, refused);
    final key = settings == null
        ? null
        : await _ownerPublicationKey(settings, allowApp: allowApp);
    if (key == null) {
      return (
        PublishBlock.other,
        "This ${isApp ? 'app' : 'page'}'s key couldn't be read back with this "
            "drive's key, so it can't be updated here.",
      );
    }
    final List<Map<String, Object?>> slots;
    try {
      slots = slotsOf(settings!, allowApp: allowApp);
    } on SealError catch (e) {
      // A password slot a gateway made up: never carried into a new version.
      logger.w('[publication] the previous slots were refused: $e');
      return (
        PublishBlock.other,
        "This ${isApp ? 'app' : 'page'}'s settings couldn't be read back, so it "
            "can't be updated here.",
      );
    }
    final (carried, retry) =
        await _readCarriedKeys(settings, allowApp: allowApp);
    if (retry) {
      return (
        PublishBlock.other,
        "This ${isApp ? 'app' : 'page'}'s list of files couldn't be read from "
            'the gateway. Try again in a minute.',
      );
    }
    if (carried == null) {
      return (
        PublishBlock.other,
        "This ${isApp ? 'app' : 'page'}'s list of files couldn't be read by "
            "this version of ArDrive, so it can't be updated here.",
      );
    }
    _carriedKeys = carried;
    _previousHadPassword = slots.any((s) => s['type'] == 'password');
    _replacesKey = !listEquals(_ownerDriveKey, _driveKey);
    _previousSlots = _replacesKey ? null : slots;
    _publicationKey = _replacesKey ? secureRandomBytes(keyBytes) : key;
    return null;
  }

  /// The keys of the previous sealed block this version does not define,
  /// written forward so an update loses nothing. Null when the block can't
  /// be read (an unknown `v` or `scope.type`, or no way to open it): an
  /// update never guesses at what it would drop.
  Future<(Map<String, Object?>?, bool)> _readCarriedKeys(
    Map<String, dynamic> settings, {
    required bool allowApp,
  }) async {
    final sealedId = allowApp
        ? _previousApp?.paths['sealed']
        : _previousContent?.paths['sealed'];
    if (sealedId == null || _ownerDriveKey == null) return (null, false);
    try {
      final bytes = await _deps.repository.readData(sealedId);
      final Map<String, dynamic> json;
      if (allowApp) {
        json = (await Sealing().openApp(
                config: settings, sealedBytes: bytes, driveKey: _ownerDriveKey))
            .block
            .json;
      } else {
        json = (await Sealing().openPage(
                config: settings, sealedBytes: bytes, driveKey: _ownerDriveKey))
            .block
            .json;
      }
      return (unknownBlockKeys(json, settings), false);
    } on PublicationReadException catch (e) {
      logger.w('[publication] the previous sealed block was not read: $e');
      return (null, true);
    } on TimeoutException catch (e) {
      logger.w('[publication] the previous sealed block timed out: $e');
      return (null, true);
    } on http.ClientException catch (e) {
      logger.w('[publication] the previous sealed block was not read: $e');
      return (null, true);
    } catch (e) {
      logger.w('[publication] the previous sealed block was refused: $e');
      return (null, false);
    }
  }

  /// What the previous version's sealed block had that this one does not
  /// define.
  Map<String, Object?> _carriedKeys = const {};

  /// Why the previous version's settings can't be built on, or null. The
  /// slots of an update come from a file a gateway served, and a gateway
  /// that lies could add or drop one: the file must be signed by the drive's
  /// owner, and be the kind of thing the publication began as.
  Future<String?> _refuseUnsoundPrevious(
      Map<String, dynamic> settings,
      String? configTxId,
      List<int>? configSha256,
      List<int>? manifestSha256) async {
    final what = isApp ? 'app' : 'page';
    final publication = previous;
    if (publication == null) return null;
    if (configTxId == null) {
      return "This $what's settings couldn't be checked, so it can't be updated here.";
    }
    // The settings must be those of this publication, before any key or slot
    // is read from them.
    if (settings['publicationId'] != publication.id) {
      logger.w('[publication] the previous settings are of another '
          'publication');
      return "This $what's settings aren't those of this $what, so it can't "
          'be updated here.';
    }
    final String? signer;
    try {
      signer = await _deps.repository.readTransactionOwner(configTxId);
    } on PublicationReadException catch (e) {
      logger.w('[publication] the previous settings owner was not read: $e');
      return "This $what's settings couldn't be checked against the "
          'gateway. Try again in a minute.';
    }
    if (signer == null) {
      // Not indexed yet, such as a version just published: not a stranger's.
      return "This $what's last version isn't confirmed yet. Try again in a "
          'minute.';
    }
    if (signer != drive.ownerAddress) {
      logger.w('[publication] the previous settings were signed by $signer');
      return "This $what's settings weren't signed by this drive's owner, "
          "so it can't be updated here.";
    }
    // Who signed it is not enough: a gateway could still hand back other
    // bytes than were signed. A second gateway must serve the same ones.
    final bool? agree;
    try {
      if (configSha256 == null) {
        return "This $what's settings couldn't be checked, so it can't be "
            'updated here.';
      }
      // The manifest that names the settings is checked too: a gateway that
      // served an older manifest would point at older, still owner-signed
      // settings.
      if (manifestSha256 == null) {
        return "This $what's settings couldn't be checked, so it can't be "
            'updated here.';
      }
      final manifestAgrees = await _deps.repository
          .bytesAgreeOnSecondGateway(publication.latest.txId, manifestSha256);
      if (manifestAgrees == false) {
        logger.w('[publication] the previous manifest differs between '
            'gateways');
        return "This $what's settings differ between gateways, so it can't "
            'be updated here.';
      }
      agree = manifestAgrees == null
          ? null
          : await _deps.repository
              .bytesAgreeOnSecondGateway(configTxId, configSha256);
    } on PublicationReadException catch (e) {
      logger.w('[publication] the previous settings were not re-read: $e');
      return "This $what's settings couldn't be checked against the "
          'gateway. Try again in a minute.';
    }
    if (agree == null) {
      return "This $what's settings couldn't be checked against a second "
          'gateway. Try again in a minute.';
    }
    if (!agree) {
      logger.w('[publication] the previous settings differ between gateways');
      return "This $what's settings differ between gateways, so it can't be "
          'updated here.';
    }
    final oldest = publication.versions.last;
    final scope = settings['scope'];
    final scopeType = scope is Map ? scope['type'] : null;
    final expected = oldest.isApp
        ? 'app'
        : switch (oldest.scope) {
            PublicationDriveScope() => 'drive',
            PublicationFolderScope() => 'folder',
            PublicationFileScope() => 'file',
          };
    // The scope's own ID is the publication's (`Publication-Scope` or
    // `Publication-File-Id`): a file that names another folder or file is
    // another publication's.
    final expectedId = switch (oldest.scope) {
      PublicationDriveScope() => null,
      PublicationFolderScope(:final folderId) => folderId,
      PublicationFileScope(:final fileId) => fileId,
    };
    final namedId =
        scope is Map ? (scope['folderId'] ?? scope['fileId']) : null;
    final sameId = expectedId == null ? namedId == null : namedId == expectedId;
    if (publication.latest.isApp != oldest.isApp ||
        scopeType != expected ||
        !sameId) {
      logger.w('[publication] the previous settings are of another kind: '
          '$scopeType, not $expected');
      return "This $what's settings aren't those of the $what it began as, "
          "so it can't be updated here.";
    }
    return null;
  }

  void setPassword(String value) {
    if (!isPrivatePage || state.hasPassword) return;
    if (value == state.password) return;
    emit(state.copyWith(password: value, weakPasswordAccepted: false));
  }

  void setAppIndex(String value) {
    if (!isApp || value == state.appIndex) return;
    emit(state.copyWith(appIndex: value));
  }

  void setAppSinglePage(bool value) {
    if (!isApp || value == state.appSinglePage) return;
    emit(state.copyWith(appSinglePage: value));
  }

  /// Link or password. A password can't be taken away from an app that has
  /// one, and no password is kept when the link opens it.
  void setAppOpens(AppOpensWith value) {
    if (!isApp || state.hasPassword || value == state.appOpens) return;
    emit(state.copyWith(
      appOpens: value,
      password: value == AppOpensWith.link ? '' : null,
      weakPasswordAccepted: false,
    ));
  }

  /// The owner's answer to "use this weak password anyway?".
  void acceptWeakPassword(bool accepted) {
    if (!state.passwordIsWeak) return;
    emit(state.copyWith(weakPasswordAccepted: accepted));
  }

  Future<PrivatePagePlan?> _privatePlan(ProfileLoggedIn profile) async {
    final publicationId =
        previous?.id ?? (_publicationId ??= const Uuid().v4());
    _publicationKey ??= secureRandomBytes(32);
    if (_catalog == null) {
      _catalogKey ??= secureRandomBytes(32);
      final prepared = await _deps.creationService.prepare(
        driveId: drive.id,
        driveKey: null,
        wallet: profile.user.wallet,
        isCancelled: () => isClosed,
        acceptedSkippedEntityCount: _acceptedSkippedCount,
        pageScope: ArtifactScope(_scopeRootFolderId),
        catalogKey: SecretKey(_catalogKey!),
      );
      if (prepared.isRefused) {
        emit(state.copyWith(
          stage: PublishStage.blocked,
          blocked: PublishBlock.other,
          blockedReason: prepared.reason,
        ));
        return null;
      }
      final catalog = prepared.artifact!;
      final ring = await _deps.fileKeys
          .forDrive(drive.id, cipherKey: profile.user.cipherKey);
      if (ring == null) throw const _DriveLocked();
      // Each key is a WebCrypto call. One after another, each waits for the
      // page's next turn, which a busy tab makes slow: they are asked for side
      // by side, a batch at a time.
      final missing = [
        for (final file in catalog.files)
          if (!_derivedFileKeys.containsKey(file.id)) file.id
      ];
      final dataTxIdOf = {
        for (final file in catalog.files) file.id: file.dataTxId,
      };
      for (var i = 0; i < missing.length; i += _fileKeyBatch) {
        final batch =
            missing.sublist(i, math.min(i + _fileKeyBatch, missing.length));
        final keys = await Future.wait(batch.map((id) async {
          final key = await ring.keyFor(id);
          if (key == null) throw const _DriveLocked();
          return key;
        }));
        // A page must not hand out a key that opens large data to garbage.
        try {
          await _deps.fileKeys.checkHandedOut({
            for (var j = 0; j < batch.length; j++)
              dataTxIdOf[batch[j]]!: keys[j],
          });
        } on DataKeyMismatchException {
          emit(state.copyWith(
            stage: PublishStage.blocked,
            blocked: PublishBlock.other,
            blockedReason: "A large file here can't be opened with the keys "
                'this device has. Sync the drive and try again.',
          ));
          return null;
        }
        final derived = await Future.wait(
            keys.map((key) async => b64u(await key.extractBytes())));
        if (isClosed) return null;
        for (var j = 0; j < batch.length; j++) {
          _derivedFileKeys[batch[j]] = derived[j];
        }
      }
      _fileKeysOfCatalog = {
        for (final file in catalog.files) file.id: _derivedFileKeys[file.id]!,
      };
      _catalog = catalog;
    }
    final password = state.hasPassword ? '' : state.password;
    if (_slots?.$1 != password) {
      _slots = (
        password,
        await pageSlots(
          publicationKey: _publicationKey!,
          publicationId: publicationId,
          driveKey: _driveKey!,
          previous: _previousSlots,
          password: password.isEmpty ? null : password,
        ),
      );
    }
    return PrivatePagePlan(
      catalog: _catalog!,
      catalogKey: _catalogKey!,
      publicationKey: _publicationKey!,
      slots: _slots!.$2,
      fileKeys: _fileKeysOfCatalog!,
      rootFolderId: drive.rootFolderId,
    );
  }

  /// The `Cipher` and `Cipher-IV` of every data transaction the gateway has
  /// answered for, for the life of the dialog: pricing again asks only for the
  /// ones it has not, or that were not indexed yet.
  final _ciphers = <String, DataCipherTags>{};

  Future<Map<String, DataCipherTags>> _knownCiphers(List<String> ids) async {
    final missing = [
      for (final id in ids.toSet())
        if (!_ciphers.containsKey(id)) id,
    ];
    if (missing.isNotEmpty) {
      _ciphers.addAll(await _deps.repository.readDataCiphers(missing));
    }
    return {
      for (final id in ids)
        if (_ciphers[id] case final tags?) id: tags,
    };
  }

  /// A new app's key and owner slot, from its first plan: pricing again for
  /// the same dialog keeps the key instead of making another.
  Uint8List? _newAppKey;
  List<Map<String, Object?>>? _newAppOwnerSlots;

  /// What stops a private app before its files are read: the drive not read
  /// completely, a hidden folder, or nothing in it. Files not confirmed yet
  /// are not a block: the plan leaves them out and says so.
  Future<(PublishBlock, String)?> _checkAppBlocks() async {
    final sync = _deps.syncSkipSource.statusFor(drive.id);
    if (_blocksPublishing(sync)) return (PublishBlock.sync, sync.reason);
    if (await _isHiddenOrUnderHidden(folder!)) {
      return (PublishBlock.hiddenFolder, '');
    }
    try {
      final tree = await _deps.driveDao.getFolderTree(drive.id, folder!.id);
      if (tree.getRecursiveFileCount() == 0) return (PublishBlock.empty, '');
    } catch (e) {
      logger.w('[publication] the app folder could not be read: $e');
      return (
        PublishBlock.other,
        "This folder couldn't be read. Sync the drive and try again.",
      );
    }
    return null;
  }

  /// The app's files, read from the drive as it is now, with their keys and
  /// ciphers. Null after emitting what blocks it.
  Future<PublicationJob?> _buildAppJob(ProfileLoggedIn profile) async {
    final publicationId =
        previous?.id ?? (_publicationId ??= const Uuid().v4());
    final ring = await _deps.fileKeys
        .forDrive(drive.id, cipherKey: profile.user.cipherKey);
    if (ring == null) throw const _DriveLocked();
    final tree = await _deps.driveDao.getFolderTree(drive.id, folder!.id);
    final files = _deps.files ??
        FileRepository(_deps.driveDao, FolderRepository(_deps.driveDao));
    final statuses = await appFileStatuses(tree, files);
    final earlier = await appEarlierRevisions(tree, statuses, _deps.driveDao);
    final index = state.appIndex.trim().replaceFirst(RegExp(r'^/+'), '');
    final password = state.hasPassword || state.appOpens == AppOpensWith.link
        ? ''
        : state.password;
    final PrivateAppPlanResult result;
    try {
      result = await PrivateAppPlan.prepare(
        tree: tree,
        statuses: statuses,
        lookup: _knownCiphers,
        keys: ring,
        publicationId: publicationId,
        driveKey: _driveKey!,
        index: index,
        fallback: state.appSinglePage ? index : null,
        // An update keeps its key and slots, both or neither: a new app, and
        // one that replaces its key, gets a key of its own.
        publicationKey: _previousSlots == null ? _newAppKey : _publicationKey,
        previousSlots: _previousSlots ?? _newAppOwnerSlots,
        password: password.isEmpty ? null : password,
        leaveOut: _leaveOut,
        earlier: earlier,
      );
    } on PublicationReadException catch (e) {
      logger.w('[publication] the files\' ciphers could not be read: $e');
      throw const _CipherUnknown();
    }
    final plan = result.plan;
    if (plan == null) {
      emit(state.copyWith(
        stage: PublishStage.blocked,
        blocked: PublishBlock.appFiles,
        appReview: () => PrivateAppReview(report: result.report, index: index),
      ));
      return null;
    }
    if (_previousSlots == null) {
      // The owner slot only: a password typed since is made again each time.
      _newAppKey = plan.publicationKey;
      _newAppOwnerSlots = [
        for (final slot in plan.slots)
          if (slot['type'] == 'owner') slot,
      ];
    }
    emit(state.copyWith(appReview: () => PrivateAppReview.of(plan)));
    return PublicationJob(
      publicationId: publicationId,
      driveId: drive.id,
      rootFolderId: drive.rootFolderId,
      scope: PublicationFolderScope(folder!.id),
      privacy: drive.privacy,
      owner: profile.user.walletAddress,
      ownerName: _nonEmpty(state.ownerName.trim()),
      title: state.title.trim(),
      description: state.description.trim(),
      keywords: state.keywords,
      license: state.licence?.toJson(),
      icon: state.icon?.image,
      cover: state.cover?.image,
      // Only the owner's own card: an app never gets a generated one.
      social: state.social?.image,
      privateApp: plan..carriedKeys = _carriedKeys,
      snapshot: const NoSnapshot(),
      release: _release!,
      files: const [],
      fileCount: 0,
      labels: _deps.labels,
      method: state.method,
    );
  }

  Future<PublicationJob?> _buildPrivateJob(ProfileLoggedIn profile) async {
    final plan = await _privatePlan(profile);
    if (plan == null) return null;
    return PublicationJob(
      publicationId: previous?.id ?? _publicationId!,
      driveId: drive.id,
      rootFolderId: drive.rootFolderId,
      scope: folder == null
          ? const PublicationDriveScope()
          : PublicationFolderScope(folder!.id),
      privacy: drive.privacy,
      owner: profile.user.walletAddress,
      ownerName: _nonEmpty(state.ownerName.trim()),
      title: state.title.trim(),
      description: state.description.trim(),
      keywords: state.keywords,
      license: state.licence?.toJson(),
      icon: state.icon?.image,
      cover: state.cover?.image,
      // Only the owner's own card: a private page never gets a generated
      // one.
      social: state.social?.image,
      privatePage: plan..carriedKeys = _carriedKeys,
      defaultView: state.defaultView,
      snapshot: const NoSnapshot(),
      release: _release!,
      files: const [],
      fileCount: 0,
      labels: _deps.labels,
      method: state.method,
    );
  }

  /// What the generated card shows, as one comparable value.
  String _cardKey(PublishState s) => [
        s.title.trim(),
        s.description.trim(),
        _imageKey(s.icon),
        _imageKey(s.cover),
        _contents?.summarize().fileCount,
      ].join('\u0000');

  /// Everything the look puts into a job's files: two jobs with the same key
  /// would sign the same page.
  String _jobKey(PublishState s) => [
        s.title.trim(),
        s.description.trim(),
        s.ownerName.trim(),
        s.defaultView.name,
        s.keywords.join('\u0001'),
        s.licence?.toJson().toString(),
        _imageKey(s.icon),
        _imageKey(s.cover),
        s.social == null ? 'generated:${_cardKey(s)}' : _imageKey(s.social),
        s.password,
        s.appIndex.trim(),
        s.appSinglePage,
        s.appOpens.name,
      ].join('\u0000');

  static String _imageKey(PickedImage? picked) => switch (picked?.image) {
        ExistingPublicationImage(:final files) => files.toString(),
        final NewPublicationImage image => 'new:${identityHashCode(image)}',
        _ => '',
      };

  PublicationLicence? _licenceFor(
    String definitionTxId,
    Map<String, String> params,
  ) {
    for (final meta in licenseMetaMap.values) {
      if (meta.licenseDefinitionTxId == definitionTxId) {
        return PublicationLicence(meta, params);
      }
    }
    return null;
  }

  // The look.

  void next() {
    switch (state.stage) {
      case PublishStage.how:
        if (!state.howIsReady) return;
        emit(state.copyWith(
          stage: state.how == FilePublishHow.page
              ? PublishStage.look
              : PublishStage.itself,
        ));
      case PublishStage.look:
        if (state.lookIsReady &&
            state.choosingSlot == null &&
            !state.imageProcessing) {
          review();
        }
      default:
    }
  }

  void back() {
    // What the owner agreed to leave out was for the files as they were.
    _leaveOut = const {};
    switch (state.stage) {
      case PublishStage.itself:
        emit(state.copyWith(stage: PublishStage.how));
      case PublishStage.look:
        if (state.choosingSlot != null) {
          closeImageChooser();
          return;
        }
        if (isFile) emit(state.copyWith(stage: PublishStage.how));
      case PublishStage.review:
        emit(state.copyWith(stage: PublishStage.look));
      case PublishStage.blocked:
        // An app's files that can't be published go back to the look, where
        // its index is chosen; any other block has nowhere to go back to.
        if (state.blocked == PublishBlock.appFiles) {
          emit(state.copyWith(stage: PublishStage.look));
        }
      case PublishStage.failed:
        // Back to the review with what was done kept, to add credits or
        // switch to AR; without a priced job, back to the look.
        emit(state.copyWith(
          stage: _job != null && state.cost != null
              ? PublishStage.review
              : PublishStage.look,
        ));
      default:
    }
  }

  void setTitle(String value) =>
      emit(state.copyWith(title: _clip(value, publicationTitleMax)));

  void setDescription(String value) => emit(
      state.copyWith(description: _clip(value, publicationDescriptionMax)));

  void setDefaultView(ExplorerViewMode value) =>
      emit(state.copyWith(defaultView: value));

  void setOwnerName(String value) =>
      emit(state.copyWith(ownerName: _clip(value, publicationOwnerNameMax)));

  void addKeyword(String value) {
    final keyword = value.trim();
    if (keyword.isEmpty ||
        state.keywords.length >= publicationMaxKeywords ||
        state.keywords.contains(keyword)) {
      return;
    }
    emit(state.copyWith(keywords: [...state.keywords, _clip(keyword, 32)]));
  }

  void removeKeyword(String keyword) => emit(
      state.copyWith(keywords: [...state.keywords.where((k) => k != keyword)]));

  void setLicence(PublicationLicence? licence) =>
      emit(state.copyWith(licence: () => licence));

  /// Shows the drive's images in place of the look, for [slot].
  void openImageChooser(PublicationImageSlot slot) {
    if (state.stage != PublishStage.look) return;
    emit(state.copyWith(choosingSlot: () => slot));
  }

  /// Back to the look from the image chooser.
  void closeImageChooser() => emit(state.copyWith(choosingSlot: () => null));

  /// Uses [bytes] for [slot]: decoded by the browser and cropped to the
  /// slot's size. A picture that is not one, or too big, is refused with
  /// [PublishState.imageError].
  Future<void> pickImage(PublicationImageSlot slot, Uint8List bytes) async {
    _imagesProcessing++;
    emit(state.copyWith(imageError: () => null, imageProcessing: true));
    try {
      await _pickImage(slot, bytes);
    } finally {
      _imagesProcessing--;
      if (!isClosed) {
        emit(state.copyWith(imageProcessing: _imagesProcessing > 0));
      }
    }
  }

  int _imagesProcessing = 0;

  Future<void> _pickImage(PublicationImageSlot slot, Uint8List bytes) async {
    final PublicationPicture picture;
    try {
      picture = await PublicationPicture.decode(bytes);
    } on PublicationImageException catch (e) {
      if (!isClosed) {
        emit(state.copyWith(imageError: () => (slot: slot, problem: e.reason)));
      }
      return;
    }
    final kind = switch (slot) {
      PublicationImageSlot.icon => PublicationImageKind.icon,
      PublicationImageSlot.cover => PublicationImageKind.cover,
      PublicationImageSlot.social => PublicationImageKind.social,
    };
    final files = slot == PublicationImageSlot.icon
        ? await publicationIconFiles(picture.image)
        : {
            slot == PublicationImageSlot.cover ? 'cover.jpg' : 'social.jpg':
                await publicationBannerFile(picture.image, kind),
          };
    final preview =
        await publicationCrop(picture.image, kind.width, kind.height);
    // Left the look while it was cropped: what is priced is what was shown.
    if (isClosed || state.stage != PublishStage.look) return;
    final picked = PickedImage(
      preview: preview,
      image: NewPublicationImage(files),
      isSmall: picture.isSmallFor(kind),
    );
    switch (slot) {
      case PublicationImageSlot.icon:
        emit(state.copyWith(
          icon: () => picked,
          iconTint: () => null,
        ));
        final tint = await averageColor(preview);
        if (!isClosed && state.icon == picked) {
          emit(state.copyWith(iconTint: () => tint));
        }
      case PublicationImageSlot.cover:
        emit(state.copyWith(cover: () => picked));
      case PublicationImageSlot.social:
        emit(state.copyWith(social: () => picked));
    }
  }

  void removeImage(PublicationImageSlot slot) => emit(switch (slot) {
        PublicationImageSlot.icon =>
          state.copyWith(icon: () => null, iconTint: () => null),
        PublicationImageSlot.cover => state.copyWith(cover: () => null),
        PublicationImageSlot.social => state.copyWith(social: () => null),
      });

  /// ArDrive's mark, for the card preview.
  Future<ui.Image> mark() async => _mark ??= await _deps.cardMark();

  // Review.

  /// The owner chose to publish an app without the files that are not
  /// confirmed yet, or can't be checked for changes. Never the default: it
  /// is set only by [publishWithoutThem].
  Set<String> _leaveOut = const {};

  /// Publish the app without the files its soft blockers name, which the
  /// review then lists under Left out.
  Future<void> publishWithoutThem() async {
    // A second press while the first review runs would start another.
    if (!isApp || state.stage != PublishStage.blocked) return;
    final asked = state.appReview?.report.blockers ?? const <AppBlocker>[];
    _leaveOut = {
      ..._leaveOut,
      for (final b in asked)
        if (b.soft) ...b.paths,
    };
    return review();
  }

  Future<void> review() async {
    if (!state.lookIsReady) {
      emit(state.copyWith(stage: PublishStage.look));
      return;
    }
    // A password slot after the first [maxSlots] could never be read, and an
    // update never drops a slot to make room.
    final addsPassword = isPrivatePage &&
        state.isUpdate &&
        !state.hasPassword &&
        state.password.isNotEmpty &&
        (!isApp || state.appOpens == AppOpensWith.password);
    if (addsPassword && (_previousSlots?.length ?? 0) >= maxSlots) {
      // Nothing priced before may be published after this: the look it was
      // priced for asked for a password that can't be added.
      _job = null;
      emit(state.copyWith(
        clearCost: true,
        stage: PublishStage.failed,
        failure: 'This ${isApp ? 'app' : 'page'} has too many access entries '
            'to add a password.',
        canRetry: false,
      ));
      return;
    }
    // Whatever was priced before may not match what the owner sees.
    _job = null;
    // A job already signed (a publish that failed partway) is kept while the
    // look is the same: its parts may be paid for, and a retry posts the
    // rest of them.
    final keepsSigned =
        _lastJob != null && _lastJob!.isSigned && _jobKey(state) == _lastJobKey;
    if (isApp && !keepsSigned) {
      // The app's files are read again for each pricing.
      _lastJob = null;
    } else if (isPrivatePage && !keepsSigned) {
      // The drive may have synced since it was last priced: a file moved
      // out of the page, or hidden, must take its key out with it. The
      // catalog is made again from what the drive holds now (under a fresh
      // nonce: the catalog key stays).
      _catalog = null;
      _fileKeysOfCatalog = null;
      _lastJob = null;
    }
    final refreshesContents = isPrivatePage && !isApp && !keepsSigned;
    emit(state.copyWith(stage: PublishStage.pricing));
    final profile = _deps.profileCubit.state;
    if (profile is! ProfileLoggedIn) return;
    try {
      if (refreshesContents) {
        // The summary the review shows comes from the same moment as the
        // catalog it prices.
        _contents = await PublicationContents.loadScope(
          _deps.driveDao,
          driveId: drive.id,
          rootFolderId: drive.rootFolderId,
          scopeRootFolderId: _scopeRootFolderId,
        );
      }
      _snapshotPlan ??= isFile || isPrivatePage
          ? const NoSnapshot()
          : await _planSnapshot(profile);
      final plan = _snapshotPlan;
      if (plan == null) return;
      final key = _jobKey(state);
      final PublicationJob job;
      if (_lastJob != null && key == _lastJobKey) {
        job = _lastJob!;
      } else {
        final built = await _buildJob(profile);
        if (built == null) return;
        job = built.carrySnapshotFrom(_lastJob);
      }
      final cost = await _deps.costEstimator
          .estimate(
            sizeInBytes: _deps.publisher.sizeOf(job),
            itemSizes: _deps.publisher.itemSizesOf(job),
            wallet: profile.user.wallet,
            walletBalance: profile.user.walletBalance,
          )
          .timeout(const Duration(seconds: 45));
      if (isClosed) return;
      _job = _lastJob = job;
      _lastJobKey = key;
      emit(state.copyWith(
        stage: PublishStage.review,
        reusesSnapshot: plan is ReusedSnapshot,
        cost: cost,
        method: cost.defaultMethod,
        summary: refreshesContents ? _contents?.summarize() : null,
      ));
    } catch (e, stackTrace) {
      logger.e('[publication] pricing failed', e, stackTrace);
      if (isClosed) return;
      emit(state.copyWith(
        stage: PublishStage.failed,
        failure: switch (e) {
          PublicationFailure(:final message) => message,
          _CipherUnknown() =>
            "ArDrive couldn't read ${isApp ? "these files'" : "this file's"} "
                'encryption details from the gateway. Nothing was uploaded. '
                'Try again in a moment.',
          _DriveLocked() =>
            "ArDrive couldn't read the keys of this drive's files. Nothing "
                'was uploaded. Unlock the drive and try again.',
          _ => 'The cost of publishing could not be worked out. Nothing '
              'was uploaded. Try again in a moment.',
        },
        // Too long a page goes back to its look, not round again.
        canRetry: e is! PublicationFailure || e.canRetry,
        paidTxId: () => null,
      ));
    }
  }

  /// The newest snapshot of the drive when nothing changed since it was
  /// made, else a new one. Null after emitting why a new one was refused.
  Future<PublicationSnapshotPlan?> _planSnapshot(
      ProfileLoggedIn profile) async {
    final discovered = await _deps.discovery.findCandidates(
      driveId: drive.id,
      ownerAddress: profile.user.walletAddress,
    );
    final newest = discovered.candidates
        .where((c) =>
            c.cipher == null &&
            c.unixTime != null &&
            // In a block: one still pending may be an upload whose data
            // never arrived.
            c.minedAtHeight != null &&
            DriveStateFormatVersion.tryParse(c.stateVersion) ==
                DriveStateFormatVersion.current)
        .fold<DriveStateArtifactCandidate?>(
            null,
            (best, c) =>
                best == null || c.unixTime! > best.unixTime! ? c : best);
    if (newest != null &&
        newest.entityCount == await _localEntityCount() &&
        await _unchangedSince(newest.unixTime!)) {
      // Mined is not the same as served: a page whose snapshot the gateway
      // cannot hand over never opens. One that does not serve is replaced.
      if (await _deps.publisher.snapshotServes(newest.txId)) {
        return ReusedSnapshot(txId: newest.txId, tags: newest.tags);
      }
      logger.w('[publication] snapshot ${newest.txId} does not serve; '
          'making a new one');
    }

    final prepared = await _deps.creationService.prepare(
      driveId: drive.id,
      driveKey: null,
      wallet: profile.user.wallet,
      isCancelled: () => isClosed,
      acceptedSkippedEntityCount: _acceptedSkippedCount,
    );
    if (prepared.isRefused) {
      emit(state.copyWith(
        stage: PublishStage.blocked,
        blocked: PublishBlock.other,
        blockedReason: prepared.reason,
      ));
      return null;
    }
    return NewSnapshot(prepared.artifact!);
  }

  /// What a new snapshot of the drive would count: the drive, and every
  /// folder and file with a revision (the export's own rule), so a snapshot
  /// made before something reached this device does not match.
  Future<int> _localEntityCount() async {
    final db = _deps.driveDao.attachedDatabase;
    final row = await db.customSelect(
      'SELECT (SELECT count(*) FROM folder_entries t WHERE t.driveId = ?1 '
      'AND EXISTS (SELECT 1 FROM folder_revisions r '
      'WHERE r.folderId = t.id AND r.driveId = t.driveId)) + '
      '(SELECT count(*) FROM file_entries t WHERE t.driveId = ?1 '
      'AND EXISTS (SELECT 1 FROM file_revisions r '
      'WHERE r.fileId = t.id AND r.driveId = t.driveId)) + 1 AS c',
      variables: [Variable.withString(drive.id)],
    ).getSingle();
    return row.read<int>('c');
  }

  /// Whether nothing in the drive changed after [unixTime]: no revision of
  /// the drive, a folder or a file is newer.
  Future<bool> _unchangedSince(int unixTime) async {
    final db = _deps.driveDao.attachedDatabase;
    final row = await db.customSelect(
      'SELECT max(d) AS latest FROM ('
      'SELECT max(dateCreated) AS d FROM drive_revisions WHERE driveId = ?1 '
      'UNION ALL SELECT max(dateCreated) FROM folder_revisions WHERE driveId = ?1 '
      'UNION ALL SELECT max(dateCreated) FROM file_revisions WHERE driveId = ?1)',
      variables: [Variable.withString(drive.id)],
    ).getSingle();
    final latest = row.readNullable<int>('latest');
    return latest != null && latest <= unixTime;
  }

  Future<PublicationJob?> _buildJob(ProfileLoggedIn profile) async {
    if (isFile) return _buildFileJob(profile);
    if (isApp) return _buildAppJob(profile);
    if (isPrivatePage) return _buildPrivateJob(profile);
    final summary = _contents!.summarize();
    final keepCard = state.social == null &&
        _previousCard != null &&
        _cardKey(state) == _previousCardKey;
    final social = state.social?.image ??
        (keepCard
            ? _previousCard!
            : NewPublicationImage({
                'social.jpg': await PublicationSocialCard(
                  title: state.title.trim(),
                  description: state.description.trim(),
                  fileCount: _deps.fileCountLabel(summary.fileCount),
                  cover: state.cover?.preview,
                  icon: state.icon?.preview,
                  iconTint: state.iconTint,
                  mark: await mark(),
                ).render(),
              }));
    return PublicationJob(
      publicationId: previous?.id ?? (_publicationId ??= const Uuid().v4()),
      driveId: drive.id,
      rootFolderId: drive.rootFolderId,
      scope: folder == null
          ? const PublicationDriveScope()
          : PublicationFolderScope(folder!.id),
      owner: profile.user.walletAddress,
      ownerName: _nonEmpty(state.ownerName.trim()),
      title: state.title.trim(),
      description: state.description.trim(),
      keywords: state.keywords,
      license: state.licence?.toJson(),
      icon: state.icon?.image,
      cover: state.cover?.image,
      social: social,
      snapshot: _snapshotPlan!,
      release: _release!,
      files: [
        for (final file in _contents!.listedFiles())
          (path: file.path, id: file.dataTxId),
      ],
      fileCount: summary.fileCount,
      generatedCard: state.social == null,
      defaultView: state.defaultView,
      labels: _deps.labels,
      method: state.method,
    );
  }

  /// What publishing uploads, in bytes: the page and its snapshot, not the
  /// files, which are on Arweave already. Zero before it is priced.
  int get uploadSize {
    final job = _job;
    return job == null ? 0 : _deps.publisher.sizeOf(job);
  }

  void setUploadMethod(UploadMethod method) {
    if (state.stage != PublishStage.review) return;
    // Publish was pressed: it pays the way the review showed then. The
    // review stays on screen while the wallet is checked.
    if (_checkingWallet) return;
    emit(state.copyWith(method: method));
  }

  /// Re-reads the balances after a Turbo top-up.
  Future<void> refreshBalance() async {
    final job = _job;
    final profile = _deps.profileCubit.state;
    if (job == null || profile is! ProfileLoggedIn) return;
    await Future<void>.delayed(const Duration(seconds: 2));
    try {
      final cost = await _deps.costEstimator.estimate(
        sizeInBytes: _deps.publisher.sizeOf(job),
        itemSizes: _deps.publisher.itemSizesOf(job),
        wallet: profile.user.wallet,
        walletBalance: profile.user.walletBalance,
      );
      if (!isClosed) emit(state.copyWith(cost: cost));
    } catch (e) {
      logger.w('[publication] could not refresh the balance: $e');
    }
  }

  // Publish.

  Future<void> publish() async {
    final job = _job;
    final profile = _deps.profileCubit.state;
    if (job == null || profile is! ProfileLoggedIn || !state.canPublish) return;
    // The Publish button stays enabled while the wallet is checked, so a
    // second tap (or Try again) lands here before the first has left the
    // review: it would publish, and pay, twice.
    if (_checkingWallet || _publishing || state.stage != PublishStage.review) {
      return;
    }
    _checkingWallet = true;
    emit(state.copyWith(checkingWallet: true));
    try {
      if (await _deps.profileCubit.logoutIfWalletMismatch()) return;
      // Again, as the review may have been open a while. Not for a bundle
      // the wallet has paid for: it is on chain under its key already, and
      // is finished rather than lost.
      final paidFor = job.bundlePosted && job.method == state.method;
      if (isPrivatePage && !paidFor) {
        await DriveWriteKeys.refuseOldKey(drive.id,
            profileKey: profile.user.cipherKey);
        // Changed and unlocked here meanwhile: the slots hold the old key.
        final ring = await _deps.driveDao
            .getDriveKeyRing(drive.id, profileKey: profile.user.cipherKey);
        if (!listEquals(ring?.current.bytes, _driveKey)) {
          throw const DriveWriteKeyException(
            'the drive password changed while the review was open',
            passwordChanged: true,
          );
        }
      }
    } on DriveWriteKeyException catch (e) {
      logger.w('[publication] not published: $e');
      if (!isClosed) {
        emit(const PublishState(
          stage: PublishStage.blocked,
          blocked: PublishBlock.locked,
        ));
      }
      return;
    } on ArConnectUnavailableException catch (e) {
      // Wander couldn't be reached and the person chose Cancel. Nothing was
      // published: the review stays, to try again or close.
      logger.w('[publication] could not check the wallet: $e');
      return;
    } finally {
      _checkingWallet = false;
      if (!isClosed) emit(state.copyWith(checkingWallet: false));
    }
    // The dialog stays live while the wallet is checked: closed, or Back to
    // an earlier step, means the owner left the review and nothing is sent.
    if (isClosed || state.stage != PublishStage.review) return;
    // The job keeps the method it was priced with unless the owner switched.
    final run = job.method == state.method
        ? job
        : (_job = job.withMethod(state.method));
    _lastJob = run;
    run.names = names?.plannedNames ?? const [];
    _publishing = true;
    emit(state.copyWith(
      stage: PublishStage.publishing,
      failure: '',
      naming: names?.hasWork == true ? run.names : const [],
      namingStarted: false,
    ));
    try {
      final version = await _deps.publisher.publish(
        run,
        profile.user.wallet,
        onStep: (step) {
          if (!isClosed) emit(state.copyWith(step: step));
        },
      );
      await _rememberOwnerName(state.ownerName.trim());
      // The page stands whatever happens to its names.
      final named = names;
      ArNSFlowOutcome? outcome;
      if (named != null && named.hasWork) {
        if (!isClosed) emit(state.copyWith(namingStarted: true));
        _namedTxId = version.txId;
        outcome = await named.applyTo(
          version.txId,
          // GraphQL lags a new version: its names read as a publication now.
          publication: ArNSPublicationItem(
            publicationId: version.publicationId,
            driveId: version.driveId,
            scope: version.scope,
            isLatestVersion: true,
          ),
        );
      }
      final live = outcome?.live ?? const <String>[];
      // The page and its link use the name when there is one.
      final page = live.isNotEmpty
          ? arnsUrlFor(live.last)
          : '${_deps.publisher.gatewayUrl}/${version.txId}/';
      // A private page's link carries its key in the fragment, for the
      // owner to share; the page opens with a password too when it has one.
      final app = run.privateApp;
      // An app that opens with a password has a link that is safe to post:
      // the key is only in the owner's own.
      final ownerLink = app == null ? null : withFileKey(page, app.linkKey);
      final link = app != null
          ? (app.hasPassword ? page : ownerLink!)
          : run.privatePage != null
              ? withFileKey(page, run.privatePage!.linkKey)
              : await _withFileKey(page);
      if (isClosed) {
        // The owner's link opens an app with a password; the one to share
        // would show its unlock screen.
        onSettledAfterClose?.call(ownerLink ?? link);
        return;
      }
      emit(state.copyWith(
          stage: PublishStage.done,
          link: link,
          ownerLink: ownerLink,
          indexFailed: run.indexCheck == AppIndexCheck.failed,
          names: outcome));
    } on PublicationFailure catch (e) {
      if (isClosed) {
        onSettledAfterClose?.call(null);
        return;
      }
      emit(state.copyWith(
        stage: PublishStage.failed,
        failure: e.message,
        paidTxId: () => e.paidTxId,
        canRetry: e.canRetry,
      ));
    } catch (e, stackTrace) {
      // Never leave the owner on a progress screen with no way out.
      logger.e('[publication] publishing failed', e, stackTrace);
      if (isClosed) {
        onSettledAfterClose?.call(null);
        return;
      }
      emit(state.copyWith(
        stage: PublishStage.failed,
        failure: 'Publishing stopped unexpectedly. Try again to finish it. '
            'Nothing already sent is sent or charged again.',
        paidTxId: () => null,
        canRetry: true,
      ));
    } finally {
      _publishing = false;
      // A dialog closed mid-publish left the guard and the name step held
      // for this upload.
      if (isClosed) {
        _releaseGuard(this);
        await names?.close();
      }
    }
  }

  /// The version the name step pointed names at, for [retryNames].
  String? _namedTxId;

  /// Tries again the names the publish couldn't change. The page stands
  /// either way.
  Future<ArNSFlowOutcome> retryNames(ArNSFlowOutcome previous) async {
    final named = names;
    final txId = _namedTxId;
    if (named == null || txId == null) return previous;
    final next = await named.retry(txId, previous);
    if (!isClosed) emit(state.copyWith(names: next));
    return next;
  }

  /// Whether [publish] is still running, which can outlast the dialog: a
  /// route pop closes the cubit but not the upload.
  bool _publishing = false;

  /// Whether [publish] is checking the wallet, before [_publishing].
  bool _checkingWallet = false;

  /// Keeps the browser asking before the tab is closed while a publish runs:
  /// closing it midway leaves what was paid for half sent, and only this tab
  /// holds the signed files that finish it.
  @override
  void onChange(Change<PublishState> change) {
    super.onChange(change);
    if (change.nextState.stage == PublishStage.publishing) {
      _holdGuard(this);
    } else {
      _releaseGuard(this);
    }
  }

  @override
  Future<void> close() async {
    // While an upload runs, the guard and the name step are its to release
    // (see [publish]): the names are applied after the page is up.
    if (!_publishing) {
      _releaseGuard(this);
      await names?.close();
    }
    return super.close();
  }

  /// Tries a failed publish again, reusing what it already sent.
  Future<void> retry() async {
    if (_job == null) {
      await review();
      return;
    }
    emit(state.copyWith(stage: PublishStage.review));
    await publish();
  }

  // The owner's display name, remembered from their last publication.

  String get _ownerNameKey {
    final profile = _deps.profileCubit.state;
    return profile is ProfileLoggedIn
        ? 'publicationOwnerName_${profile.user.walletAddress}'
        : 'publicationOwnerName';
  }

  Future<String?> _rememberedOwnerName() async {
    try {
      return (await SharedPreferences.getInstance()).getString(_ownerNameKey);
    } catch (_) {
      return null;
    }
  }

  Future<void> _rememberOwnerName(String name) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (name.isEmpty) {
        await prefs.remove(_ownerNameKey);
      } else {
        await prefs.setString(_ownerNameKey, name);
      }
    } catch (_) {}
  }
}

/// A private file's data cipher could not be read, so its page cannot say
/// how to decrypt it.
class _CipherUnknown implements Exception {
  const _CipherUnknown();
}

/// A private page's file keys could not be read: the drive is locked.
class _DriveLocked implements Exception {
  const _DriveLocked();
}

String _clip(String text, int max) =>
    text.characters.length <= max ? text : text.characters.take(max).toString();

String? _nonEmpty(String text) => text.isEmpty ? null : text;

/// How many file keys a private page asks WebCrypto for at once.
const _fileKeyBatch = 64;
