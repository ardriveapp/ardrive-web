import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:ardrive/blocs/upload/upload_cubit.dart' show UploadMethod;
import 'package:ardrive/drive_state/domain/drive_state_creation_service.dart';
import 'package:ardrive/drive_state/domain/drive_state_uploader.dart';
import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/publication/data/publication_uploader.dart';
import 'package:ardrive/publication/domain/private_app.dart';
import 'package:ardrive/publication/domain/private_page.dart';
import 'package:ardrive/publication/domain/publication_files.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:ardrive/turbo/services/upload_service.dart'
    show isTurboPaymentError;
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show DrivePrivacyTag;
import 'package:ardrive_crypto/ardrive_crypto.dart' show cipherBufferImpl;
import 'package:arweave/arweave.dart';
import 'package:ardrive/core/crypto/stored_encoding.dart'
    show StoredEncodingException, decodeStoredData;
import 'package:cryptography/cryptography.dart' show Mac, SecretBox, SecretKey;
import 'package:http/http.dart' as http;

/// An image a publication has: new bytes to upload, or files an earlier
/// version already uploaded, by manifest path.
sealed class PublicationImage {
  const PublicationImage();
}

class NewPublicationImage extends PublicationImage {
  const NewPublicationImage(this.files);

  /// Manifest path to bytes: `icon-32.png`, `cover.jpg`...
  final Map<String, Uint8List> files;
}

class ExistingPublicationImage extends PublicationImage {
  const ExistingPublicationImage(this.files);

  /// Manifest path to transaction ID.
  final Map<String, String> files;
}

/// The snapshot a publication shows: one already published, with its tags,
/// or one to publish first.
sealed class PublicationSnapshotPlan {
  const PublicationSnapshotPlan();
}

class ReusedSnapshot extends PublicationSnapshotPlan {
  const ReusedSnapshot({required this.txId, required this.tags});

  final String txId;
  final Map<String, String> tags;
}

class NewSnapshot extends PublicationSnapshotPlan {
  const NewSnapshot(this.artifact);

  final PreparedDriveStateArtifact artifact;
}

/// A file page: it shows one file, read from its own transactions, and has no
/// drive state to publish.
class NoSnapshot extends PublicationSnapshotPlan {
  const NoSnapshot();
}

/// Everything one publish writes, and how far it got: a failed publish is
/// tried again with the same job, which reuses what was already signed and
/// posted rather than paying for it twice.
class PublicationJob {
  PublicationJob({
    required this.publicationId,
    required this.driveId,
    required this.rootFolderId,
    required this.scope,
    this.privacy = DrivePrivacyTag.public,
    this.file,
    required this.owner,
    required this.ownerName,
    required this.title,
    required this.description,
    required this.keywords,
    required this.license,
    required this.icon,
    required this.cover,
    required this.social,
    this.privatePage,
    this.privateApp,
    required this.snapshot,
    required this.release,
    required this.files,
    required this.fileCount,
    this.generatedCard = false,
    this.defaultView = ExplorerViewMode.list,
    required this.labels,
    required this.method,
  })  : assert(
            privateApp == null || privatePage == null, 'an app is not a page'),
        assert(
            privateApp == null || scope.folderIdOrNull == privateApp.folderId,
            "an app's scope is its folder");

  final String publicationId;
  final String driveId;
  final String rootFolderId;

  /// The whole drive, one folder or one file.
  final PublicationScope scope;

  /// `public`, or `private` for a private file's page.
  final String privacy;

  /// A file page's `file` block (`buildFilePageBlock`); null otherwise.
  final Map<String, Object>? file;
  final String owner;
  final String? ownerName;
  final String title;
  final String description;
  final List<String> keywords;
  final Map<String, Object>? license;
  final PublicationImage? icon;
  final PublicationImage? cover;

  /// The owner's card or the generated one. Null on a private page whose
  /// owner set none: a private page never gets a generated card.
  final PublicationImage? social;

  /// A private drive or folder page's catalog, keys and slots; null for
  /// every other page.
  final PrivatePagePlan? privatePage;

  bool get isPrivatePage => privatePage != null;

  /// A private app's sealed list of paths, keys and slots; null for every
  /// other publication. Its [scope] is the app's folder.
  final PrivateAppPlan? privateApp;

  bool get isPrivateApp => privateApp != null;

  /// What reading the app's index back found once it was published: set by
  /// [PublicationPublisher.publish] for an app. [AppIndexCheck.failed] means
  /// the link was made but this app, as published, may not open.
  AppIndexCheck indexCheck = AppIndexCheck.notRun;

  /// Whether its parts are signed: from then on it is frozen, and a retry
  /// posts what is left of it rather than signing anew.
  bool get isSigned => _signed != null;

  /// For tests that stand in for the publisher: marks the job as signed.
  @visibleForTesting
  void markSignedForTest() => _signed ??= [];
  final PublicationSnapshotPlan snapshot;
  final PublicationRelease release;

  /// What `files.html` lists.
  final List<PublicationListedFile> files;

  /// How many files the publication lists, for publication.json.
  final int fileCount;

  /// Whether [social] is the card ArDrive drew, which an update redraws
  /// when what it shows changes; an owner's own card is kept.
  final bool generatedCard;

  /// How visitors first see the page. Written to `publication.json` only for
  /// the gallery: absent reads as the list.
  final ExplorerViewMode defaultView;

  /// `publication.json`'s `defaultView`: set for the gallery and columns, null
  /// for the list.
  String? get defaultViewField =>
      defaultView == ExplorerViewMode.list ? null : defaultView.name;
  final PublicationLabels labels;
  final UploadMethod method;

  // Progress, kept for a retry.
  String? _snapshotTxId;
  Map<String, String>? _snapshotTags;

  /// Set when the snapshot's transaction was accepted and its data did not
  /// finish: Try again sends the rest of the same transaction.
  Future<DriveStateUploadResult> Function()? _resumeSnapshot;
  List<_Signed>? _signed;
  final _posted = <String>{};
  Transaction? _bundle;
  bool _bundlePosted = false;

  /// The wallet's bundle is on chain and paid for. Only finishing it, with
  /// the bytes it was signed with, saves that payment.
  bool get bundlePosted => _bundlePosted;

  @visibleForTesting
  set bundlePosted(bool posted) => _bundlePosted = posted;
  bool _bundleDone = false;
  String? _publishedAt;

  /// The literal names that will point at this version, written into
  /// `publication.json` (docs/NAMES.md, Q25). Set before publishing.
  List<String> names = const [];

  /// This job paid with [method] instead, keeping everything already done:
  /// the snapshot, the signed files, what was posted. Signed items are the
  /// same for either transport.
  PublicationJob withMethod(UploadMethod method) {
    final job = PublicationJob(
      publicationId: publicationId,
      driveId: driveId,
      rootFolderId: rootFolderId,
      scope: scope,
      privacy: privacy,
      file: file,
      owner: owner,
      ownerName: ownerName,
      title: title,
      description: description,
      keywords: keywords,
      license: license,
      icon: icon,
      cover: cover,
      social: social,
      privatePage: privatePage,
      privateApp: privateApp,
      snapshot: snapshot,
      release: release,
      files: files,
      fileCount: fileCount,
      generatedCard: generatedCard,
      defaultView: defaultView,
      labels: labels,
      method: method,
    )
      .._snapshotTxId = _snapshotTxId
      .._snapshotTags = _snapshotTags
      .._resumeSnapshot = _resumeSnapshot
      .._signed = _signed
      .._publishedAt = _publishedAt
      ..names = names
      ..indexCheck = indexCheck;
    job._posted.addAll(_posted);
    // A bundle already sent stands; what remains goes by the new transport.
    if (_bundleDone) job._posted.addAll(_signed?.map((s) => s.name) ?? []);
    return job;
  }

  /// [earlier]'s snapshot, once it has one or has paid for one, carried into
  /// this job. A snapshot does not depend on the look, so a job priced again
  /// after a failure keeps the snapshot that attempt sent, or the way to
  /// finish one it paid for, rather than buying another.
  PublicationJob carrySnapshotFrom(PublicationJob? earlier) {
    if (earlier == null || !identical(earlier.snapshot, snapshot)) return this;
    _snapshotTxId ??= earlier._snapshotTxId;
    _snapshotTags ??= earlier._snapshotTags;
    _resumeSnapshot ??= earlier._resumeSnapshot;
    return this;
  }

  /// The manifest's ID once it is signed: the publication's link.
  String? get manifestTxId =>
      _signed?.where((s) => s.name == 'manifest').firstOrNull?.item.id;

  bool get snapshotIsNew => snapshot is NewSnapshot;
}

/// Whether the app's index file could be fetched and decrypted with the key
/// the sealed block holds for it, once the app was published.
enum AppIndexCheck { notRun, ok, failed }

/// The words a publication's own files carry.
class PublicationLabels {
  const PublicationLabels({
    required this.filesPage,
    required this.openPage,
    required this.moreFiles,
    this.privatePage = 'Private page',
    this.privateApp = 'Private app',
  });

  final String filesPage;
  final String openPage;

  /// A private page's window title when its owner left the title empty.
  final String privatePage;

  /// A private app's window title when its owner left the title empty.
  final String privateApp;

  /// Holds `{count}`.
  final String moreFiles;
}

class _Signed {
  _Signed(this.name, this.item);

  final String name;
  final DataItem item;
}

enum PublicationStep { snapshot, files, publication, warmUp }

class PublicationFailure implements Exception {
  const PublicationFailure(
    this.step,
    this.message, {
    this.paidTxId,
    this.canRetry = true,
    this.paymentDeclined = false,
  });

  final PublicationStep step;
  final String message;

  /// Set when a transaction reached the network before the failure, so it is
  /// paid for whatever happened to its data.
  final String? paidTxId;

  /// Whether Try again can finish the job without paying twice.
  final bool canRetry;

  /// Turbo declined the payment: the owner can add credits or pay with AR.
  final bool paymentDeclined;

  @override
  String toString() => 'PublicationFailure($step): $message';
}

/// Publishes a drive or folder to the web (docs/PUBLICATIONS.md): the
/// snapshot when it is new, then the publication's files, then the manifest
/// that is its link.
class PublicationPublisher {
  PublicationPublisher({
    required PublicationUploader uploader,
    required DriveStateUploader driveStateUploader,
    required PublicationRepository repository,
    required String Function() gatewayUrl,
    http.Client? client,
    DateTime Function()? now,
  })  : _uploader = uploader,
        _driveStateUploader = driveStateUploader,
        _repository = repository,
        _gatewayUrl = gatewayUrl,
        _client = client ?? http.Client(),
        _now = now ?? DateTime.now;

  final PublicationUploader _uploader;
  final DriveStateUploader _driveStateUploader;
  final PublicationRepository _repository;
  final String Function() _gatewayUrl;
  final http.Client _client;
  final DateTime Function() _now;

  /// The gateway a publication's link and card are on: the app's setting.
  String get gatewayUrl => _gatewayUrl();

  /// The size in bytes of everything [job] would upload, its snapshot
  /// included when new: for the cost, before anything is signed.
  int sizeOf(PublicationJob job) =>
      itemSizesOf(job).fold(0, (sum, size) => sum + size);

  /// The size in bytes of each data item [job] would upload, header
  /// included, its snapshot among them when new. Turbo's free allowance
  /// applies item by item, so the cost checks each against it rather than
  /// the total.
  List<int> itemSizesOf(PublicationJob job) {
    const placeholderId = 'PLACEHOLDER_TRANSACTION_ID_0000000000000000';
    final hasSnapshot = job.snapshot is! NoSnapshot;
    final items = job.isPrivateApp
        ? _appItemsForSize(job, placeholderId)
        : job.isPrivatePage
            ? _privateItemsForSize(job, placeholderId)
            : _items(
                job,
                snapshotTxId: hasSnapshot ? placeholderId : null,
                snapshotTags: job._snapshotTags ??
                    switch (job.snapshot) {
                      ReusedSnapshot(:final tags) => tags,
                      NewSnapshot() || NoSnapshot() => const {},
                    },
                idOf: (_) => placeholderId,
                publishedAt: publicationTimestamp(_now()),
              );
    // Each data item's header: its signature, owner and tags.
    const header = 1100;
    return [
      for (final item in items) item.data.length + header,
      // A snapshot an earlier attempt sent is already paid for.
      if (job.snapshot case NewSnapshot(:final artifact)
          when job._snapshotTxId == null && job._resumeSnapshot == null)
        artifact.sizeInBytes + header,
    ];
  }

  /// Whether the gateway publications are on serves snapshot [txId]: a
  /// mined snapshot it cannot hand over would leave a page that never opens.
  Future<bool> snapshotServes(String txId) async {
    final uri = Uri.parse('${_gatewayUrl()}/raw/$txId');
    try {
      final response =
          await _client.head(uri).timeout(const Duration(seconds: 20));
      final length = int.tryParse(response.headers['content-length'] ?? '');
      return response.statusCode == 200 && (length == null || length > 0);
    } catch (e) {
      logger.w('[publication] could not check snapshot $txId: $e');
      return false;
    }
  }

  /// Runs [job], or resumes it, telling [onStep] what is under way.
  /// Throws [PublicationFailure].
  Future<PublishedVersion> publish(
    PublicationJob job,
    Wallet wallet, {
    void Function(PublicationStep step)? onStep,
  }) async {
    // 1. The snapshot, when it is new.
    if (job._snapshotTxId == null) {
      switch (job.snapshot) {
        case NoSnapshot():
          break;
        case ReusedSnapshot(:final txId, :final tags):
          job._snapshotTxId = txId;
          job._snapshotTags = tags;
        case NewSnapshot(:final artifact):
          onStep?.call(PublicationStep.snapshot);
          final resume = job._resumeSnapshot;
          final result = resume != null
              ? await resume()
              : await _driveStateUploader.publish(artifact, method: job.method);
          if (result.isUncertain) {
            // Paid for, data incomplete: the next try finishes this one
            // transaction rather than paying for another.
            job._resumeSnapshot = result.resume;
            throw PublicationFailure(
              PublicationStep.snapshot,
              result.resume != null
                  ? 'The snapshot is paid for, but its upload stopped '
                      'partway. Try again to finish it. You won\'t be charged '
                      'again.'
                  : result.reason ?? 'The snapshot did not finish uploading.',
              paidTxId: result.txId,
              canRetry: result.resume != null,
            );
          }
          if (!result.isPublished) {
            throw PublicationFailure(
              PublicationStep.snapshot,
              result.reason ?? 'The snapshot could not be published.',
            );
          }
          job._resumeSnapshot = null;
          job._snapshotTxId = result.txId;
          job._snapshotTags = result.tags;
      }
    }

    if (job.isPrivateApp && job._signed == null) {
      final problem = job.release.loaderProblem ?? job.release.viewerProblem;
      if (problem != null) {
        throw PublicationFailure(PublicationStep.files, _closeAndRetry(problem),
            canRetry: false);
      }
    }

    // 2. Sign every file, which fixes their IDs, then post them.
    onStep?.call(PublicationStep.files);
    try {
      job._signed ??= await _sign(job, wallet);
    } on PublicationFailure {
      // A page that would never open (too long, too many files): the
      // wallet had nothing to do with it, and trying again won't help.
      rethrow;
    } catch (e) {
      logger.e('[publication] signing failed', e);
      throw const PublicationFailure(
        PublicationStep.files,
        'Your wallet did not sign the publication. Nothing was uploaded for '
        'it.',
      );
    }
    final signed = job._signed!;
    onStep?.call(PublicationStep.publication);
    try {
      if (job.method == UploadMethod.turbo) {
        for (final s in signed) {
          if (job._posted.contains(s.name)) continue;
          await _uploader.postToTurbo(s.item, wallet);
          job._posted.add(s.name);
        }
      } else if (!job._bundleDone) {
        job._bundle ??= await _uploader.prepareBundle(
          [
            for (final s in signed)
              if (!job._posted.contains(s.name)) s.item,
          ],
          wallet,
        );
        await _uploader.uploadBundle(
          job._bundle!,
          onPosted: () => job._bundlePosted = true,
        );
        job._bundleDone = true;
      }
    } on PublicationFailure {
      rethrow;
    } catch (e) {
      logger.e('[publication] posting failed', e);
      throw PublicationFailure(
        PublicationStep.publication,
        _postFailureMessage(e, job.method),
        paidTxId: job._bundlePosted ? job._bundle?.id : null,
        paymentDeclined: _isTurboPaymentDeclined(e, job.method),
      );
    }

    // The app's index, read back with the key the block holds: the one thing
    // a visitor needs first, and the owner is told if it doesn't open.
    if (job.isPrivateApp && job.indexCheck != AppIndexCheck.ok) {
      job.indexCheck = await _checkIndex(job.privateApp!)
          ? AppIndexCheck.ok
          : AppIndexCheck.failed;
    }

    final version = PublishedVersion(
      txId: job.manifestTxId!,
      publicationId: job.publicationId,
      driveId: job.driveId,
      scope: job.scope,
      publishedAt: DateTime.parse(job._publishedAt!),
      isApp: job.isPrivateApp,
      indexFailed: job.indexCheck == AppIndexCheck.failed,
    );
    _repository.remember(version, owner: job.owner);

    // 3. Ask the gateway for the page once, so the first visitor does not
    // wait for it to fetch everything. A failure here changes nothing.
    if (job.method == UploadMethod.turbo) {
      onStep?.call(PublicationStep.warmUp);
      await _warmUp(version.txId, parts: [
        if (job.isPrivateApp) 'sealed',
        if (job.isPrivatePage) ...['sealed', 'catalog'],
        if (!job.isPrivatePage &&
            !job.isPrivateApp &&
            job.scope is! PublicationFileScope)
          'snapshot',
      ]);
    }
    return version;
  }

  /// Turbo refusing the payment, by the typed exception, and only for a
  /// Turbo upload: an AR error is never a declined Turbo payment, whatever
  /// its text says.
  bool _isTurboPaymentDeclined(Object e, UploadMethod method) =>
      method == UploadMethod.turbo && isTurboPaymentError(e);

  String _postFailureMessage(Object e, UploadMethod method) {
    if (_isTurboPaymentDeclined(e, method)) {
      return 'Turbo declined the payment. Go back to add credits or pay with '
          'AR. What was already sent is kept.';
    }
    return 'The upload stopped partway. Try again to finish it. Nothing '
        'already sent is sent or charged again.';
  }

  Future<List<_Signed>> _sign(PublicationJob job, Wallet wallet) async {
    if (job.isPrivateApp) return _signApp(job, wallet);
    if (job.isPrivatePage) return _signPrivate(job, wallet);
    job._publishedAt ??= publicationTimestamp(_now());
    final signed = <_Signed>[];
    final ids = <String, String>{
      if (job._snapshotTxId case final snapshot?) 'snapshot': snapshot,
      for (final image in [job.icon, job.cover, job.social])
        if (image is ExistingPublicationImage) ...image.files,
    };
    // Images first: index.html names the social card by its own ID.
    for (final item in _imageItems(job)) {
      final dataItem = await _uploader.sign(item, wallet);
      signed.add(_Signed(item.name, dataItem));
      ids[item.name] = dataItem.id;
    }
    for (final item in _pageItems(
      job,
      snapshotTxId: job._snapshotTxId,
      snapshotTags: job._snapshotTags,
      socialId: ids['social.jpg']!,
      publishedAt: job._publishedAt!,
    )) {
      final dataItem = await _uploader.sign(item, wallet);
      signed.add(_Signed(item.name, dataItem));
      ids[item.name] = dataItem.id;
    }
    final manifest = _manifestItem(job, ids);
    signed.add(_Signed('manifest', await _uploader.sign(manifest, wallet)));
    return signed;
  }

  // A private drive or folder page (docs/ArweaveFS.md, "Manifest of a
  // version 3 page"): the catalog, the sealed block naming it, then
  // publication.json naming that, signed in turn since each needs the one
  // before's ID. No snapshot, files.html, sitemap or generated card.

  Future<List<_Signed>> _signPrivate(PublicationJob job, Wallet wallet) async {
    job._publishedAt ??= publicationTimestamp(_now());
    // A new IV every time the sealed block is encrypted, never kept on the
    // job: signing that stops partway is signed again from the start, the
    // catalog gets a new ID, and the block is then a new plaintext under the
    // same publication key. Reusing the IV for it would break AES-GCM.
    // Signing that finished is kept whole (`PublicationJob._signed`), so a
    // retry after it encrypts nothing.
    final sealedIv = secureRandomBytes(ivBytes);
    final plan = job.privatePage!;
    final signed = <_Signed>[];
    final ids = <String, String>{
      for (final image in [job.icon, job.cover, job.social])
        if (image is ExistingPublicationImage) ...image.files,
    };
    Future<String> sign(PublicationItem item) async {
      final dataItem = await _uploader.sign(item, wallet);
      signed.add(_Signed(item.name, dataItem));
      return ids[item.name] = dataItem.id;
    }

    for (final item in _imageItems(job)) {
      await sign(item);
    }
    final catalogTxId = await sign(_catalogItem(job));
    // The sealed block is bound to what publication.json says about the
    // page, which doesn't include the sealed part's own ID.
    final draft = jsonDecode(_privatePublicationJson(
      job,
      sealedTxId: catalogTxId,
      sealedIv: sealedIv,
      publishedAt: job._publishedAt!,
    )) as Map;
    final sealed = await Sealing().sealBlock(
      plan.publicationKey,
      sealedIv,
      plan.sealedBlock(scope: _scopeJson(job), catalogTxId: catalogTxId),
      draft,
    );
    _refuseOversizedSealed(sealed.length);
    final sealedTxId = await sign(_part(job, 'sealed', sealed));
    for (final item in _privatePageItems(
      job,
      sealedTxId: sealedTxId,
      sealedIv: sealedIv,
      socialId: ids['social.jpg'],
      publishedAt: job._publishedAt!,
    )) {
      await sign(item);
    }
    signed.add(_Signed(
        'manifest', await _uploader.sign(_manifestItem(job, ids), wallet)));
    return signed;
  }

  // A private app (docs/ArweaveFS.md, "The sealed block of an app"): the
  // sealed list of its paths, then publication.json naming that, then the
  // unlock page, then the manifest. The app's files are not uploaded, nor are
  // the loader's: the manifest names the release's by transaction ID.

  /// Stands for the sealed block's own ID while it is sealed: the block is
  /// bound to publication.json's identity and text, not to that ID.
  static const _unknownTxId = 'PLACEHOLDER_TRANSACTION_ID_0000000000000000';

  /// Fetches the data of the app's index entry, decrypts it with the key and
  /// IV the sealed block holds, and checks its length. False on any failure:
  /// the gateway doesn't serve it, it doesn't decrypt, or it is not the size
  /// the entry says.
  Future<bool> _checkIndex(PrivateAppPlan plan) async {
    final entry = plan.paths[plan.index];
    if (entry == null) return false;
    try {
      final response = await _client
          .get(Uri.parse('${_gatewayUrl()}/raw/${entry.dataTxId}'))
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) return false;
      var data = response.bodyBytes;
      final Uint8List plain;
      if (entry.cipher == 'AES256-GCM') {
        if (data.length <= tagBytes) return false;
        final box = SecretBox(
          data.sublist(0, data.length - tagBytes),
          nonce: entry.iv,
          mac: Mac(data.sublist(data.length - tagBytes)),
        );
        plain = Uint8List.fromList(await cipherBufferImpl('AES256-GCM')
            .decrypt(box, secretKey: SecretKey(entry.key)));
      } else {
        final box = SecretBox(data, nonce: entry.iv, mac: Mac.empty);
        plain = Uint8List.fromList(await cipherBufferImpl('AES256-CTR')
            .decrypt(box, secretKey: SecretKey(entry.key)));
      }
      return _decodedLength(plain, entry) == entry.size;
    } catch (e) {
      logger.w('[publication] the app index did not read back: $e');
      return false;
    }
  }

  /// The length a reader gets back, by the decoder readers use; -1 when
  /// that decoder refuses the stored bytes.
  int _decodedLength(Uint8List plain, SealedAppEntry entry) {
    try {
      return decodeStoredData(plain, declared: entry.encoding, size: entry.size)
          .length;
    } on StoredEncodingException {
      return -1;
    }
  }

  /// The block as a reader will read it, checked before anything is signed:
  /// a block this reader refuses would be paid for and never open.
  void _checkSealedReads(
      PrivateAppPlan plan, Map<String, Object?> block, Map config) {
    try {
      readSealedAppBlock(jsonDecode(canonicalJson(block)), config);
    } on SealError catch (e) {
      logger.e('[publication] the app block does not read back: $e');
      throw const PublicationFailure(
        PublicationStep.publication,
        "ArDrive couldn't make a file list for this app that it can read "
        'back. Nothing was uploaded.',
        canRetry: false,
      );
    }
  }

  static const _badRelease = PublicationFailure(
    PublicationStep.publication,
    'The ArDrive release this app would run from has a private app loader '
    'ArDrive could not use. Nothing was uploaded.',
    canRetry: false,
  );

  Future<List<_Signed>> _signApp(PublicationJob job, Wallet wallet) async {
    job._publishedAt ??= publicationTimestamp(_now());
    // A new IV every time the block is encrypted, as for a private page: a
    // signing that stopped partway is signed again from the start, and the
    // block is then a new plaintext under the same key.
    final sealedIv = secureRandomBytes(ivBytes);
    final plan = job.privateApp!;
    final signed = <_Signed>[];
    final ids = <String, String>{
      for (final image in [job.icon, job.cover, job.social])
        if (image is ExistingPublicationImage) ...image.files,
    };
    Future<String> sign(PublicationItem item) async {
      final dataItem = await _uploader.sign(item, wallet);
      signed.add(_Signed(item.name, dataItem));
      return ids[item.name] = dataItem.id;
    }

    for (final item in _imageItems(job)) {
      await sign(item);
    }
    final draft = jsonDecode(_privatePublicationJson(
      job,
      sealedTxId: _unknownTxId,
      sealedIv: sealedIv,
      publishedAt: job._publishedAt!,
    )) as Map;
    _checkSealedReads(plan, plan.sealedBlock(), draft);
    final sealed = await Sealing()
        .sealBlock(plan.publicationKey, sealedIv, plan.sealedBlock(), draft);
    _refuseOversizedSealed(sealed.length, app: true);
    final sealedTxId = await sign(_part(job, 'sealed', sealed));
    for (final item in _appPageItems(
      job,
      sealedTxId: sealedTxId,
      sealedIv: sealedIv,
      socialId: ids['social.jpg'],
      publishedAt: job._publishedAt!,
    )) {
      await sign(item);
    }
    signed.add(_Signed(
        'manifest', await _uploader.sign(_manifestItem(job, ids), wallet)));
    return signed;
  }

  /// [_signApp]'s items with placeholder IDs, for the cost: images, the
  /// sealed block (measured, not encrypted: AES-GCM adds its tag),
  /// publication.json, the unlock page and the manifest. Nothing of the
  /// app's own files, so the cost does not depend on its size.
  List<PublicationItem> _appItemsForSize(
      PublicationJob job, String placeholderId) {
    final plan = job.privateApp!;
    final problem = job.release.loaderProblem ?? job.release.viewerProblem;
    if (problem != null) {
      throw PublicationFailure(PublicationStep.files, _closeAndRetry(problem),
          canRetry: false);
    }
    _checkSealedReads(
        plan,
        plan.sealedBlock(),
        jsonDecode(_privatePublicationJson(
          job,
          sealedTxId: placeholderId,
          sealedIv: Uint8List(ivBytes),
          publishedAt: publicationTimestamp(_now()),
        )) as Map);
    final sealedSize =
        utf8.encode(canonicalJson(plan.sealedBlock())).length + tagBytes;
    _refuseOversizedSealed(sealedSize, app: true);
    final ids = <String, String>{
      for (final image in [job.icon, job.cover, job.social])
        if (image is ExistingPublicationImage) ...image.files,
      for (final item in _imageItems(job)) item.name: placeholderId,
      'sealed': placeholderId,
    };
    final pages = _appPageItems(
      job,
      sealedTxId: placeholderId,
      sealedIv: Uint8List(ivBytes),
      socialId: ids['social.jpg'],
      publishedAt: publicationTimestamp(_now()),
    );
    for (final item in pages) {
      ids[item.name] = placeholderId;
    }
    return [
      ..._imageItems(job),
      _part(job, 'sealed', Uint8List(sealedSize)),
      ...pages,
      _manifestItem(job, ids),
    ];
  }

  /// `publication.json` and the unlock page, which is the app's
  /// `index.html`: the release's `unlock.html` with the title, description
  /// and card the owner gave, so a link preview works. Nothing from the
  /// drive: no name, no count.
  List<PublicationItem> _appPageItems(
    PublicationJob job, {
    required String sealedTxId,
    required Uint8List sealedIv,
    required String? socialId,
    required String publishedAt,
  }) {
    final unlock = job.release.unlockHtml;
    if (unlock == null) {
      throw const PublicationFailure(
        PublicationStep.publication,
        'The ArDrive release this app would run from has no private app '
        'loader. Nothing was uploaded.',
        canRetry: false,
      );
    }
    final part = publicationPartTags(job.publicationId);
    final settings = _privatePublicationJson(job,
        sealedTxId: sealedTxId, sealedIv: sealedIv, publishedAt: publishedAt);
    if (utf8.encode(settings).length > maxPublicationJsonBytes) {
      throw const PublicationFailure(
        PublicationStep.publication,
        "This app's title, description or keywords are too long. Nothing was "
        'uploaded. Shorten them and try again.',
        canRetry: false,
      );
    }
    PublicationItem text(String name, String content, String type) =>
        PublicationItem(
          name: name,
          data: Uint8List.fromList(utf8.encode(content)),
          contentType: type,
          tags: part,
        );
    final String indexHtml;
    try {
      indexHtml = buildPublicationIndexHtml(
        unlock,
        title: job.title.isEmpty ? job.labels.privateApp : job.title,
        description: job.description,
        icons: job.icon != null
            ? (small: 'icon-32.png', touch: 'icon-180.png')
            : null,
        socialImageUrl: socialId == null ? null : '${_gatewayUrl()}/$socialId',
        noindex: true,
      );
    } on FormatException {
      throw _badRelease;
    }
    return [
      text('publication.json', settings, 'application/json'),
      text('index.html', indexHtml, 'text/html'),
    ];
  }

  /// A reader refuses a sealed part over [maxSealedBytes], so a page whose
  /// file list is that long would be paid for and never open. Thrown when
  /// pricing, before anything is uploaded.
  void _refuseOversizedSealed(int bytes, {bool app = false}) {
    if (bytes <= maxSealedBytes) return;
    throw PublicationFailure(
      PublicationStep.publication,
      app
          ? 'This app has too many files to publish. Nothing was uploaded.'
          : 'This page has too many files to publish as one page. Nothing '
              'was uploaded. Publish a folder of it instead.',
      canRetry: false,
    );
  }

  /// [_signPrivate]'s items with placeholder IDs, for the cost. The sealed
  /// block is measured, not encrypted: AES-GCM adds its 16-byte tag.
  List<PublicationItem> _privateItemsForSize(
      PublicationJob job, String placeholderId) {
    final plan = job.privatePage!;
    final block =
        plan.sealedBlock(scope: _scopeJson(job), catalogTxId: placeholderId);
    final sealedSize = utf8.encode(canonicalJson(block)).length + tagBytes;
    _refuseOversizedSealed(sealedSize);
    final ids = <String, String>{
      for (final image in [job.icon, job.cover, job.social])
        if (image is ExistingPublicationImage) ...image.files,
      for (final item in _imageItems(job)) item.name: placeholderId,
      'catalog': placeholderId,
      'sealed': placeholderId,
    };
    final pages = _privatePageItems(
      job,
      sealedTxId: placeholderId,
      sealedIv: Uint8List(ivBytes),
      socialId: ids['social.jpg'],
      publishedAt: publicationTimestamp(_now()),
    );
    for (final item in pages) {
      ids[item.name] = placeholderId;
    }
    return [
      ..._imageItems(job),
      _catalogItem(job),
      _part(job, 'sealed', Uint8List(sealedSize)),
      ...pages,
      _manifestItem(job, ids),
    ];
  }

  /// A release problem is read once, when the dialog opens, so trying again
  /// inside it changes nothing: the owner closes it and starts again.
  String _closeAndRetry(String problem) =>
      '$problem Close this and open Publish to web again.';

  PublicationItem _part(PublicationJob job, String name, Uint8List data) =>
      PublicationItem(
        name: name,
        data: data,
        contentType: 'application/octet-stream',
        tags: publicationPartTags(job.publicationId),
      );

  PublicationItem _catalogItem(PublicationJob job) =>
      _part(job, 'catalog', job.privatePage!.catalog.entity.data!);

  Map<String, Object?> _scopeJson(PublicationJob job) =>
      switch (job.scope.folderIdOrNull) {
        final folderId? => {'type': 'folder', 'folderId': folderId},
        null => {'type': 'drive'},
      };

  String _privatePublicationJson(
    PublicationJob job, {
    required String sealedTxId,
    required Uint8List sealedIv,
    required String publishedAt,
  }) =>
      buildPrivatePublicationJson(
        publicationId: job.publicationId,
        driveId: job.driveId,
        folderId: job.isPrivateApp ? null : job.scope.folderIdOrNull,
        appFolderId: job.isPrivateApp ? job.privateApp!.folderId : null,
        owner: job.owner,
        sealedTxId: sealedTxId,
        sealedIv: b64u(sealedIv),
        slots: job.privateApp?.slots ?? job.privatePage!.slots,
        title: job.title,
        description: job.description,
        ownerName: job.ownerName,
        keywords: job.keywords,
        license: job.license,
        images: {
          if (job.icon != null) 'icon': 'icon-512.png',
          if (job.social != null) 'social': 'social.jpg',
          if (job.cover != null) 'cover': 'cover.jpg',
        },
        publishedAt: publishedAt,
        names: job.names,
        defaultView: job.defaultViewField,
        viewer: (
          release: job.release.version ?? '',
          manifest: job.release.manifestId,
        ),
      );

  List<PublicationItem> _privatePageItems(
    PublicationJob job, {
    required String sealedTxId,
    required Uint8List sealedIv,
    required String? socialId,
    required String publishedAt,
  }) {
    final part = publicationPartTags(job.publicationId);
    PublicationItem text(String name, String content, String type) =>
        PublicationItem(
          name: name,
          data: Uint8List.fromList(utf8.encode(content)),
          contentType: type,
          tags: part,
        );
    final settings = _privatePublicationJson(job,
        sealedTxId: sealedTxId, sealedIv: sealedIv, publishedAt: publishedAt);
    // A viewer refuses a longer one (docs/ArweaveFS.md), so a page with it
    // would be paid for and never open. Only text the owner typed can make
    // it this long: a title or description whose characters are each many
    // bytes. Thrown when pricing, so nothing is uploaded.
    if (utf8.encode(settings).length > maxPublicationJsonBytes) {
      throw const PublicationFailure(
        PublicationStep.publication,
        "This page's title, description or keywords are too long. Nothing "
        'was uploaded. Shorten them and try again.',
        canRetry: false,
      );
    }
    return [
      text('publication.json', settings, 'application/json'),
      text(
        'index.html',
        buildPublicationIndexHtml(
          job.release.indexHtml,
          title: job.title.isEmpty ? job.labels.privatePage : job.title,
          description: job.description,
          icons: job.icon != null
              ? (small: 'icon-32.png', touch: 'icon-180.png')
              : null,
          socialImageUrl:
              socialId == null ? null : '${_gatewayUrl()}/$socialId',
          noindex: true,
        ),
        'text/html',
      ),
    ];
  }

  List<PublicationItem> _items(
    PublicationJob job, {
    required String? snapshotTxId,
    required Map<String, String>? snapshotTags,
    required String Function(String name) idOf,
    required String publishedAt,
  }) {
    final images = _imageItems(job);
    final ids = <String, String>{
      if (snapshotTxId != null) 'snapshot': snapshotTxId,
      for (final image in [job.icon, job.cover, job.social])
        if (image is ExistingPublicationImage) ...image.files,
      for (final item in images) item.name: idOf(item.name),
    };
    final pages = _pageItems(
      job,
      snapshotTxId: snapshotTxId,
      snapshotTags: snapshotTags,
      socialId: ids['social.jpg']!,
      publishedAt: publishedAt,
    );
    for (final item in pages) {
      ids[item.name] = idOf(item.name);
    }
    return [...images, ...pages, _manifestItem(job, ids)];
  }

  List<PublicationItem> _imageItems(PublicationJob job) {
    final part = publicationPartTags(job.publicationId);
    return [
      for (final image in [job.icon, job.cover, job.social])
        if (image is NewPublicationImage)
          for (final MapEntry(key: name, value: bytes) in image.files.entries)
            PublicationItem(
              name: name,
              data: bytes,
              contentType: name.endsWith('.png') ? 'image/png' : 'image/jpeg',
              tags: part,
            ),
    ];
  }

  List<PublicationItem> _pageItems(
    PublicationJob job, {
    required String? snapshotTxId,
    required Map<String, String>? snapshotTags,
    required String socialId,
    required String publishedAt,
  }) {
    final part = publicationPartTags(job.publicationId);
    final gateway = _gatewayUrl();
    final hasIcon = job.icon != null;
    final isFilePage = job.scope is PublicationFileScope;
    final publicationJson = buildPublicationJson(
      driveId: job.driveId,
      rootFolderId: job.rootFolderId,
      folderId: job.scope.folderIdOrNull,
      fileId: job.scope.fileIdOrNull,
      file: job.file,
      privacy: job.privacy,
      owner: job.owner,
      ownerName: job.ownerName,
      snapshotTxId: snapshotTxId,
      snapshotTags: snapshotTags,
      title: job.title,
      description: job.description,
      // A file page lists no files.
      fileCount: isFilePage ? null : job.fileCount,
      generatedCard: job.generatedCard,
      keywords: job.keywords,
      license: job.license,
      images: {
        if (hasIcon) 'icon': 'icon-512.png',
        'social': 'social.jpg',
        if (job.cover != null) 'cover': 'cover.jpg',
      },
      publishedAt: publishedAt,
      names: job.names,
      defaultView: job.defaultViewField,
      viewer: (
        release: job.release.version ?? '',
        manifest: job.release.manifestId,
      ),
    );
    final indexHtml = buildPublicationIndexHtml(
      job.release.indexHtml,
      title: job.title,
      description: job.description,
      icons: hasIcon ? (small: 'icon-32.png', touch: 'icon-180.png') : null,
      socialImageUrl: '$gateway/$socialId',
      filesPageLabel: isFilePage ? null : job.labels.filesPage,
    );
    final files = job.files;
    PublicationItem text(String name, String content, String type) =>
        PublicationItem(
          name: name,
          data: Uint8List.fromList(utf8.encode(content)),
          contentType: type,
          tags: part,
        );
    return [
      text('publication.json', publicationJson, 'application/json'),
      text('index.html', indexHtml, 'text/html'),
      // A file page is its one file; there is nothing to list or map.
      if (!isFilePage) ...[
        text(
          'files.html',
          buildPublicationFilesHtml(
            title: job.title,
            files: files,
            gateway: gateway,
            openLabel: job.labels.openPage,
            moreLabel: job.labels.moreFiles,
          ),
          'text/html',
        ),
        text(
          'sitemap.xml',
          buildPublicationSitemap(files: files, gateway: gateway),
          'application/xml',
        ),
      ],
    ];
  }

  String _appManifest(PublicationJob job, Map<String, String> ids) {
    try {
      return buildPrivateAppManifest(job.release.manifest, ids);
    } on FormatException {
      throw _badRelease;
    }
  }

  PublicationItem _manifestItem(PublicationJob job, Map<String, String> ids) =>
      PublicationItem(
        name: 'manifest',
        data: Uint8List.fromList(
          utf8.encode(job.isPrivateApp
              ? _appManifest(job, ids)
              : buildPublicationManifest(job.release.manifest, ids)),
        ),
        contentType: 'application/x.arweave-manifest+json',
        tags: [
          ...publicationEntityTags(
            driveId: job.driveId,
            publicationId: job.publicationId,
            folderId: job.scope.folderIdOrNull,
            fileId: job.scope.fileIdOrNull,
            version: job.isPrivatePage || job.isPrivateApp
                ? PublicationConfig.privatePageVersion
                : null,
            kind: job.isPrivateApp ? 'app' : null,
          ),
          for (final keyword in job.keywords) (name: 'Keyword', value: keyword),
        ],
      );

  Future<void> _warmUp(String manifestTxId,
      {List<String> parts = const ['snapshot']}) async {
    final base = _gatewayUrl();
    // The snapshot (or a private page's parts) too: the largest files a
    // first visitor waits for. Side by side, so a slow gateway costs the
    // owner one wait, not three.
    await Future.wait([
      for (final path in ['', 'publication.json', ...parts])
        _client
            .get(Uri.parse('$base/$manifestTxId/$path'))
            .timeout(const Duration(seconds: 20))
            .then<void>((_) {}, onError: (Object e) {
          logger.w('[publication] warming $path failed: $e');
        }),
    ]);
  }
}
