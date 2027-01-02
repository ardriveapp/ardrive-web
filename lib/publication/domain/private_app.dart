import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/core/arfs/repository/file_repository.dart';
import 'package:ardrive/core/crypto/file_keys.dart';
import 'package:ardrive/entities/file_entity.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive/publication/domain/private_page.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart';
import 'package:ardrive/publication/domain/sealed/sealing.dart';
import 'package:ardrive/utils/mime_lookup.dart';
import 'package:drift/drift.dart' show Value;

/// A private app: a private folder served as a website, from its own
/// encrypted files (docs/PUBLICATIONS.md, "Private apps"; the sealed block is
/// in docs/ArweaveFS.md). This builds what the publisher seals, and says what
/// stands in its way. Nothing here uploads, and nothing in the report is
/// secret from its owner: it names the owner's own files.

/// The file served at `/`, unless the owner names another.
const defaultAppIndex = 'index.html';

/// Written into the block's entries when a file has no type and its name
/// gives none.
const unknownAppType = 'application/octet-stream';

/// How many files' keys are derived before the plan yields to the UI.
const appKeyBatch = 200;

/// The `Cipher` and `Cipher-IV` tags of a data transaction, as the gateway
/// has them. Either is null when the transaction is indexed without it.
class DataCipherTags {
  const DataCipherTags({
    this.cipher,
    this.iv,
    this.storedSize,
    this.driveKeyId,
  });

  /// The `Drive-Key-Id` tag: which of the drive's keys the data is under,
  /// when not the original (docs/ArweaveFS.md, "Drive key versions").
  final String? driveKeyId;

  /// The length of the transaction's data as the gateway has it, when it
  /// says: for a file, its ciphertext (and tag), which the publisher checks
  /// against the file's size.
  final int? storedSize;

  final String? cipher;
  final String? iv;
}

/// The tags of [txIds]: an ID the gateway has no node for is absent, which
/// is "not indexed yet". Throws when the gateway can't answer.
/// `PublicationRepository.readDataCiphers` is one.
typedef DataCipherLookup = Future<Map<String, DataCipherTags>> Function(
    List<String> txIds);

/// Why a private app can't be published yet.
enum AppBlockerKind {
  /// No file at the index path (`index.html` unless another is named).
  noIndex,

  /// The fallback named is not a file of the app.
  fallbackMissing,

  /// More than [maxAppPaths] files. [AppBlocker.count] says how many.
  tooManyFiles,

  /// Two files are one path once their names are in NFC.
  pathCollision,

  /// A name makes a path the loader can't serve: a `?`, `#`, `\` or control
  /// character, a `.` or `..` or empty name, a `/` in a name, or a path over
  /// [maxAppPathBytes]. The owner renames it.
  unservablePath,

  /// A data transaction the gateway has not indexed yet, so its cipher and IV
  /// can't be read. Try again soon.
  notIndexedYet,

  /// The transaction is indexed, but its `Cipher` is neither AES256-GCM nor
  /// AES256-CTR, or its `Cipher-IV` is not 12 bytes.
  unsupportedCipher,

  /// This device has no key for the file.
  noKey,

  /// A file stored with AES256-CTR (a file over 100 MiB) whose type a CTR
  /// file may not have: CTR has no tag, so only data types come from it
  /// (images, audio, video, fonts, PDF, zip, JSON, plain text). It can't be
  /// served in an app; the owner names the files.
  ctrType,

  /// The index or the fallback is a large file of a type that can't be
  /// checked for changes. The app can't open without it: never soft.
  ctrIndex,

  /// A gzipped file stored with AES256-CTR. It can't be served in an app.
  gzipOnCtr,

  /// A file whose metadata names a data encoding this reader doesn't know.
  /// It would be served as it is, undecoded.
  unknownEncoding,

  /// A gzipped file whose size is over [maxStoredGzipBytes].
  gzipTooLarge,

  /// The gateway says the stored data is not the length the file's details
  /// give (the plaintext plus the 16-byte tag for AES256-GCM, as long as the
  /// plaintext for AES256-CTR; for a gzipped file, at most the cap). Such a
  /// file would be paid for and then refused by the loader.
  storedSizeMismatch,

  /// Files whose latest revision is not confirmed on Arweave yet. A soft
  /// block: the owner may publish without them.
  pendingFiles,

  /// Files whose latest revision is pending but that have a confirmed
  /// earlier one. Soft: the owner may publish that earlier revision.
  newerPending,
}

class AppBlocker {
  const AppBlocker(this.kind,
      {this.paths = const [], this.count, this.soft = false});

  final AppBlockerKind kind;

  /// The owner may choose to leave these files out and publish: a pending
  /// file, or a file of a type that can't be checked for changes. Never the
  /// index or the fallback, which the app can't open without.
  final bool soft;

  /// The files concerned, by path. A collision lists each path that more
  /// than one file has once in NFC.
  final List<String> paths;
  final int? count;
}

/// Files the app leaves out, by path from the app folder, each list sorted.
class AppLeftOut {
  const AppLeftOut({
    this.hidden = const [],
    this.pending = const [],
    this.failed = const [],
    this.ctrType = const [],
  });

  /// Hidden files, and every file under a hidden folder.
  final List<String> hidden;

  /// Files whose latest revision, metadata or data, is still pending.
  final List<String> pending;

  /// Files whose latest revision failed.
  final List<String> failed;

  /// Large files of a type that can't be checked for changes, which the
  /// owner chose to leave out.
  final List<String> ctrType;

  bool get isEmpty =>
      hidden.isEmpty && pending.isEmpty && failed.isEmpty && ctrType.isEmpty;
}

/// What the owner is told before publishing: what blocks it, what is left
/// out, and what will be shadowed.
class PrivateAppReport {
  const PrivateAppReport({
    this.blockers = const [],
    this.leftOut = const AppLeftOut(),
    this.shadowed = const [],
    this.fileCount = 0,
    this.slowLarge = const [],
    this.earlierUsed = const [],
  });

  final List<AppBlocker> blockers;

  /// Files listed at their last confirmed revision, by the owner's choice.
  final List<String> earlierUsed;

  /// Non-media files over [slowAppFileBytes] that the app serves: they load
  /// slowly, which is a warning and no more.
  final List<String> slowLarge;
  final AppLeftOut leftOut;

  /// Paths of files that are not served, because the loader's own files are
  /// at them: `sw.js`, `publication.json` and `sealed` at the root, and anything under
  /// `_pa/`. They stay in the sealed block, as the spec allows.
  final List<String> shadowed;

  /// The files the app lists.
  final int fileCount;

  bool get canPublish => blockers.isEmpty;

  /// Everything that stops the publish is a thing the owner may leave out.
  bool get canLeaveOut => blockers.isNotEmpty && blockers.every((b) => b.soft);

  /// A writer warns above this many files, which the format allows.
  bool get isLarge => fileCount > warnAppPaths;

  AppBlocker? blocker(AppBlockerKind kind) =>
      blockers.where((b) => b.kind == kind).firstOrNull;
}

/// A file of the app that the plan will list.
class AppFile {
  const AppFile(this.path, this.file);

  /// Names from the app folder down, joined with `/`, in NFC.
  final String path;
  final FileEntry file;
}

/// The folder's files as the app lists them, and what was left out.
class AppWalk {
  const AppWalk({
    required this.files,
    required this.leftOut,
    required this.blockers,
    this.earlierUsed = const [],
    this.waiting = const [],
  });

  /// Paths of files waiting on the owner's choice (a pending newer version
  /// with a confirmed earlier one): not missing, so never "no index".
  final List<String> waiting;

  final List<AppFile> files;
  final AppLeftOut leftOut;

  /// Collisions and unservable paths.
  final List<AppBlocker> blockers;

  /// Files whose latest revision is pending and whose last confirmed
  /// revision is listed instead, because the owner chose to.
  final List<String> earlierUsed;
}

/// Walks [root], the app folder, for the files it serves.
///
/// Hidden files, hidden folders and everything under them are left out, and
/// so are files whose latest revision is pending or failed. [statuses] is the
/// [TransactionStatus] of each file's latest revision by file ID; a file
/// with none counts as pending, so a gap never lets an unconfirmed file in.
/// Names are put in NFC, and two files at one path are a collision.
///
/// A file whose latest revision is pending but that has a confirmed earlier
/// one ([earlier], by file ID) is never silently dropped: it is a soft
/// blocker, and only a path in [leaveOut] lists the earlier revision.
AppWalk walkAppFolder(
  FolderNode root,
  Map<String, String> statuses, {
  Map<String, FileEntry> earlier = const {},
  Set<String> leaveOut = const {},
}) {
  final newerPending = <String>[];
  final earlierUsed = <String>[];
  final hidden = <String>[];
  final pending = <String>[];
  final failed = <String>[];
  final unservable = <String>[];
  final included = <AppFile>[];

  String nameOf(String name) => nfcOf(name);
  bool servable(String name) =>
      name.isNotEmpty && name != '.' && name != '..' && !name.contains('/');

  void visit(FolderNode node, List<String> above, {required bool underHidden}) {
    for (final file in node.files.values) {
      final names = [...above, nameOf(file.name)];
      final path = names.join('/');
      if (underHidden || file.isHidden) {
        hidden.add(path);
        continue;
      }
      final status = statuses[file.id] ?? TransactionStatus.pending;
      if (status == TransactionStatus.failed) {
        failed.add(path);
        continue;
      }
      var listed = file;
      if (status != TransactionStatus.confirmed) {
        final before = earlier[file.id];
        if (before == null) {
          pending.add(path);
          continue;
        }
        if (!leaveOut.contains(path)) {
          newerPending.add(path);
          continue;
        }
        listed = before;
        earlierUsed.add(path);
      }
      if (!names.every(servable) || !isAppPath(path)) {
        unservable.add(path);
        continue;
      }
      included.add(AppFile(path, listed));
    }
    for (final folder in node.subfolders) {
      visit(
        folder,
        [...above, nameOf(folder.folder.name)],
        underHidden: underHidden || folder.folder.isHidden,
      );
    }
  }

  visit(root, const [], underHidden: false);

  final byPath = <String, List<AppFile>>{};
  for (final f in included) {
    byPath.putIfAbsent(f.path, () => []).add(f);
  }
  final collisions = [
    for (final group in byPath.values)
      if (group.length > 1) group,
  ];
  // None of a collision's files is listed until the owner renames one.
  final collided = {for (final g in collisions) g.first.path};
  return AppWalk(
    files: [
      for (final f in included)
        if (!collided.contains(f.path)) f,
    ]..sort((a, b) => a.path.compareTo(b.path)),
    leftOut: AppLeftOut(
      hidden: hidden..sort(),
      pending: pending..sort(),
      failed: failed..sort(),
    ),
    blockers: [
      if (collisions.isNotEmpty)
        AppBlocker(
          AppBlockerKind.pathCollision,
          paths: [for (final g in collisions) g.first.path]..sort(),
          count: collisions.length,
        ),
      if (unservable.isNotEmpty)
        AppBlocker(AppBlockerKind.unservablePath, paths: unservable..sort()),
      if (newerPending.isNotEmpty)
        AppBlocker(AppBlockerKind.newerPending,
            paths: newerPending..sort(),
            count: newerPending.length,
            soft: true),
    ],
    earlierUsed: earlierUsed..sort(),
    waiting: [...newerPending],
  );
}

/// The [TransactionStatus] of each file's latest revision under [root], by
/// file ID: the worst of its metadata and data transactions. Hidden folders
/// are not read, since nothing under them is listed.
Future<Map<String, String>> appFileStatuses(
  FolderNode root,
  FileRepository files,
) async {
  final statuses = <String, String>{};
  Future<void> visit(FolderNode node) async {
    final rows = await files.getFilesWithLicenseAndLatestRevisionTransactions(
        node.folder.driveId, node.folder.id);
    for (final row in rows) {
      statuses[row.id] = fileStatusFromTransactions(row.metadataTx, row.dataTx);
    }
    for (final folder in node.subfolders) {
      if (!folder.folder.isHidden) await visit(folder);
    }
  }

  await visit(root);
  return statuses;
}

/// For each file under [root] whose latest revision is pending (by
/// [statuses]), its newest revision whose transactions are both confirmed,
/// as the file entry the app would list, by file ID. Files with none are
/// absent.
Future<Map<String, FileEntry>> appEarlierRevisions(
  FolderNode root,
  Map<String, String> statuses,
  DriveDao driveDao,
) async {
  final found = <String, FileEntry>{};
  for (final file in root.getRecursiveFiles()) {
    if (file.isHidden || statuses[file.id] != TransactionStatus.pending) {
      continue;
    }
    final revisions = await driveDao
        .latestFileRevisionsByFileIdWithLicenseAndTransactions(
            driveId: file.driveId, fileId: file.id)
        .get();
    for (final r in revisions) {
      if (fileStatusFromTransactions(r.metadataTx, r.dataTx) ==
          TransactionStatus.confirmed) {
        found[file.id] = file.copyWith(
          size: r.size,
          dataTxId: r.dataTxId,
          dataContentType: Value(r.dataContentType),
          customJsonMetadata: Value(r.customJsonMetadata),
        );
        break;
      }
    }
  }
  return found;
}

/// The result of [PrivateAppPlan.prepare]: the plan when nothing blocks the
/// publish, and the report always.
class PrivateAppPlanResult {
  const PrivateAppPlanResult(this.report, [this.plan]);

  final PrivateAppReport report;
  final PrivateAppPlan? plan;
}

/// What a private app publishes: the sealed list of its paths, and the keys
/// that open it. Made once per publish dialog; secrets stay in memory.
class PrivateAppPlan {
  PrivateAppPlan._({
    required this.folderId,
    required this.publicationKey,
    required this.slots,
    required this.paths,
    required this.index,
    required this.fallback,
    required this.report,
  });

  /// The app's folder: the page's `scope.folderId`.
  final String folderId;

  /// The same for every version of the app.
  final Uint8List publicationKey;

  /// As written into publication.json: an owner slot, and a password slot
  /// when the app has one.
  final List<Map<String, Object?>> slots;

  /// Path to entry, every file the app lists.
  final Map<String, SealedAppEntry> paths;
  final String index;
  final String? fallback;
  final PrivateAppReport report;

  /// Keys the previous block had that this version does not define.
  Map<String, Object?> carriedKeys = const {};

  bool get hasPassword => slots.any((s) => s['type'] == 'password');

  /// The app link's key: `#/?k=<this>`.
  String get linkKey => b64u(publicationKey);

  /// The sealed block (docs/ArweaveFS.md, "The sealed block of an app"),
  /// padded to a multiple of 4096 bytes so its size gives the file count
  /// away only roughly.
  Map<String, Object?> sealedBlock() => padSealedBlock({
        // Keys of the block this version replaces that this reader does not
        // define, carried forward unchanged.
        ...carriedKeys,
        'v': sealedVersion,
        'scope': {'type': 'app', 'folderId': folderId},
        'index': index,
        if (fallback != null) 'fallback': fallback,
        'paths': {
          for (final MapEntry(:key, :value) in paths.entries)
            key: value.toJson(),
        },
      });

  /// Walks [tree], the app folder, reads each file's cipher and key, and
  /// makes the plan, or says what blocks it.
  ///
  /// Nothing is looked up while the folder itself blocks the publish (too
  /// many files, no index, a collision): those the owner fixes first, and the
  /// next try asks the gateway. [lookup] gets the data transactions in one
  /// call, and a gateway that can't answer throws, since "not indexed yet"
  /// must not be said of what was never asked.
  ///
  /// [index] and [fallback] are paths from the app folder, as the report
  /// shows them; [index] is `index.html` by default and [fallback] absent.
  /// With no blocker, [publicationKey] (an update's, or a fresh one) and the
  /// slots are made: [previousSlots] are carried forward, and [password] is
  /// added when they have none.
  ///
  /// Files not confirmed on Arweave yet, and large files of a type that can't
  /// be checked for changes, are soft blockers: a path in [leaveOut] is one
  /// the owner chose to publish without. A path not in it blocks again.
  static Future<PrivateAppPlanResult> prepare({
    required FolderNode tree,
    required Map<String, String> statuses,
    required DataCipherLookup lookup,
    required FileKeyRing keys,
    required String publicationId,
    required List<int> driveKey,
    String index = defaultAppIndex,
    String? fallback,
    Uint8List? publicationKey,
    List<Map<String, Object?>>? previousSlots,
    String? password,
    Set<String> leaveOut = const {},
    Map<String, FileEntry> earlier = const {},
    Sealing? sealing,
    Argon2Settings argon2 = argon2Defaults,
  }) async {
    // An update's key and slots go together: slots wrapped under another
    // key would be carried into an app they do not open.
    if ((previousSlots == null) != (publicationKey == null)) {
      throw ArgumentError(
          'previousSlots and publicationKey are given together or not at all');
    }
    final walk =
        walkAppFolder(tree, statuses, earlier: earlier, leaveOut: leaveOut);
    final indexPath = nfcOf(index);
    final fallbackPath = fallback == null ? null : nfcOf(fallback);
    final byPath = {for (final f in walk.files) f.path: f};
    final shadowed = [
      for (final f in walk.files)
        if (isReservedAppPath(f.path)) f.path,
    ];

    // [earlierUsed]: the earlier revisions the checks accepted. A block that
    // stops before them lists none.
    PrivateAppPlanResult blocked(List<AppBlocker> blockers,
            [List<String> earlierUsed = const []]) =>
        PrivateAppPlanResult(PrivateAppReport(
          blockers: blockers,
          leftOut: walk.leftOut,
          shadowed: shadowed,
          earlierUsed: earlierUsed,
          fileCount: walk.files.length,
        ));

    final pendingAsked = [
      for (final p in walk.leftOut.pending)
        if (!leaveOut.contains(p)) p,
    ];
    final pendingBlocker = pendingAsked.isNotEmpty
        ? AppBlocker(AppBlockerKind.pendingFiles,
            paths: pendingAsked, count: pendingAsked.length, soft: true)
        : null;
    final structural = [
      ...walk.blockers,
      if (walk.files.length > maxAppPaths)
        AppBlocker(AppBlockerKind.tooManyFiles, count: walk.files.length),
      if (!byPath.containsKey(indexPath) && !walk.waiting.contains(indexPath))
        AppBlocker(AppBlockerKind.noIndex, paths: [indexPath]),
      if (fallbackPath != null &&
          !byPath.containsKey(fallbackPath) &&
          !walk.waiting.contains(fallbackPath))
        AppBlocker(AppBlockerKind.fallbackMissing, paths: [fallbackPath]),
    ];
    if (structural.isNotEmpty) {
      return blocked(
          [...structural, if (pendingBlocker != null) pendingBlocker]);
    }

    final found = await lookup([for (final f in walk.files) f.file.dataTxId]);
    final notIndexed = <String>[];
    final unsupported = <String>[];
    final ctrType = <String>[];
    final ctrLeftOut = <String>[];
    final ctrIndex = <String>[];
    final slowLarge = <String>[];
    final gzipOnCtr = <String>[];
    final unknownEncoding = <String>[];
    final gzipTooLarge = <String>[];
    final storedMismatch = <String>[];
    final noKey = <String>[];
    final entries = <String, SealedAppEntry>{};
    var sinceYield = 0;
    for (final f in walk.files) {
      final file = f.file;
      final tags = found[file.dataTxId];
      if (tags == null) {
        notIndexed.add(f.path);
        continue;
      }
      final iv = _ivOf(tags);
      if (iv == null || !knownDataCiphers.contains(tags.cipher)) {
        unsupported.add(f.path);
        continue;
      }
      final type = _typeOf(file);
      if (_hasUnknownEncoding(file)) {
        unknownEncoding.add(f.path);
        continue;
      }
      final gzip = _encodingOf(file) == 'gzip';
      final ctr = tags.cipher == 'AES256-CTR';
      if (gzip && ctr) {
        gzipOnCtr.add(f.path);
        continue;
      }
      if (gzip && file.size > maxStoredGzipBytes) {
        gzipTooLarge.add(f.path);
        continue;
      }
      if (ctr && !isCtrType(type)) {
        if (f.path == indexPath || f.path == fallbackPath) {
          ctrIndex.add(f.path);
        } else if (leaveOut.contains(f.path)) {
          ctrLeftOut.add(f.path);
        } else {
          ctrType.add(f.path);
        }
        continue;
      }
      if (!_storedSizeFits(tags.storedSize,
          size: file.size, ctr: ctr, gzip: gzip)) {
        storedMismatch.add(f.path);
        continue;
      }
      final key = await keys.keyFor(file.id);
      if (key == null) {
        noKey.add(f.path);
        continue;
      }
      // Large data under another key than the one found would serve
      // garbage: AES256-CTR has nothing to tell.
      try {
        checkDataKeyId(key,
            cipher: tags.cipher,
            dataKeyIdTag: tags.driveKeyId,
            dataTxId: file.dataTxId);
      } on DataKeyMismatchException {
        noKey.add(f.path);
        continue;
      }
      if (!ctr && file.size > slowAppFileBytes && !_isMediaType(type)) {
        slowLarge.add(f.path);
      }
      entries[f.path] = SealedAppEntry(
        dataTxId: file.dataTxId,
        size: file.size,
        type: type,
        cipher: tags.cipher!,
        iv: iv,
        key: Uint8List.fromList(await key.extractBytes()),
        encoding: gzip ? 'gzip' : null,
        fileId: file.id,
      );
      if (++sinceYield >= appKeyBatch) {
        sinceYield = 0;
        await Future<void>.delayed(Duration.zero);
      }
    }
    final blockers = [
      if (notIndexed.isNotEmpty)
        AppBlocker(AppBlockerKind.notIndexedYet,
            paths: notIndexed..sort(), count: notIndexed.length),
      if (unsupported.isNotEmpty)
        AppBlocker(AppBlockerKind.unsupportedCipher,
            paths: unsupported..sort()),
      if (noKey.isNotEmpty)
        AppBlocker(AppBlockerKind.noKey, paths: noKey..sort()),
      if (ctrIndex.isNotEmpty)
        AppBlocker(AppBlockerKind.ctrIndex, paths: ctrIndex..sort()),
      if (ctrType.isNotEmpty)
        AppBlocker(AppBlockerKind.ctrType, paths: ctrType..sort(), soft: true),
      if (unknownEncoding.isNotEmpty)
        AppBlocker(AppBlockerKind.unknownEncoding,
            paths: unknownEncoding..sort()),
      if (gzipOnCtr.isNotEmpty)
        AppBlocker(AppBlockerKind.gzipOnCtr, paths: gzipOnCtr..sort()),
      if (gzipTooLarge.isNotEmpty)
        AppBlocker(AppBlockerKind.gzipTooLarge, paths: gzipTooLarge..sort()),
      if (storedMismatch.isNotEmpty)
        AppBlocker(AppBlockerKind.storedSizeMismatch,
            paths: storedMismatch..sort()),
      if (pendingBlocker != null) pendingBlocker,
    ];
    if (blockers.isNotEmpty) {
      return blocked(blockers, [
        for (final p in walk.earlierUsed)
          if (entries.containsKey(p)) p,
      ]);
    }

    // Only files the plan lists: one the CTR check left out used no revision.
    final earlierUsed = [
      for (final p in walk.earlierUsed)
        if (entries.containsKey(p)) p,
    ];
    final leftOut = AppLeftOut(
      hidden: walk.leftOut.hidden,
      pending: walk.leftOut.pending,
      failed: walk.leftOut.failed,
      ctrType: ctrLeftOut..sort(),
    );
    final key = publicationKey ?? secureRandomBytes(keyBytes);
    return PrivateAppPlanResult(
      PrivateAppReport(
        leftOut: leftOut,
        shadowed: shadowed,
        earlierUsed: earlierUsed,
        fileCount: entries.length,
        slowLarge: slowLarge..sort(),
      ),
      PrivateAppPlan._(
        folderId: tree.folder.id,
        publicationKey: key,
        slots: await pageSlots(
          publicationKey: key,
          publicationId: publicationId,
          driveKey: driveKey,
          previous: previousSlots,
          password: password,
          sealing: sealing,
          settings: argon2,
        ),
        paths: entries,
        index: indexPath,
        fallback: fallbackPath,
        report: PrivateAppReport(
          leftOut: leftOut,
          shadowed: shadowed,
          earlierUsed: earlierUsed,
          fileCount: entries.length,
          slowLarge: slowLarge,
        ),
      ),
    );
  }
}

/// A file over this many bytes that is not media loads slowly in an app: it
/// is read whole and decrypted before the page can use it.
const slowAppFileBytes = 32 * 1024 * 1024;

bool _isMediaType(Object? type) {
  final essence = typeEssence(type);
  return essence != null &&
      (essence.startsWith('image/') ||
          essence.startsWith('audio/') ||
          essence.startsWith('video/'));
}

/// Whether the stored length [stored] fits a file of [size]: the plaintext
/// plus the 16-byte tag for AES256-GCM, the plaintext itself for AES256-CTR,
/// and for a gzipped file (whose [size] is the decoded length) anything up to
/// the cap. A gateway that gives no length can't be checked, and passes.
bool _storedSizeFits(int? stored,
    {required int size, required bool ctr, required bool gzip}) {
  if (stored == null) return true;
  if (gzip) {
    return stored >= tagBytes && stored <= maxStoredGzipBytes + tagBytes;
  }
  return stored == (ctr ? size : size + tagBytes);
}

/// The `Cipher-IV` as 12 bytes, in canonical base64url, or null when it
/// isn't 12 bytes. The tag is written as base64url (ArDrive) or as standard
/// Base64 with `+`, `/` and, when it needs it, `=` (ardrive-core-js, the CLI
/// and Desktop); either is read, and the sealed block gets the canonical
/// spelling (docs/ArweaveFS.md, "The sealed block of an app").
Uint8List? _ivOf(DataCipherTags tags) {
  final text = tags.iv;
  if (text == null || !_ivText.hasMatch(text)) return null;
  // Padding belongs only to a text that is a whole number of quanta.
  final padding = text.length - text.replaceFirst(RegExp(r'=+$'), '').length;
  if (padding > 0 && text.length % 4 != 0) return null;
  final bare = text.substring(0, text.length - padding);
  try {
    final bytes = base64Url.decode(
        base64Url.normalize(bare.replaceAll('+', '-').replaceAll('/', '_')));
    return bytes.length == ivBytes ? Uint8List.fromList(bytes) : null;
  } on FormatException {
    return null;
  }
}

final _ivText = RegExp(r'^[A-Za-z0-9_+/-]+={0,2}$');

String _typeOf(FileEntry file) {
  final declared = file.dataContentType;
  // A type the block's reader would refuse (one that does not parse, or has
  // a control character) is replaced, not written.
  if (declared != null && isServableType(declared)) {
    return declared;
  }
  final named = lookupMimeType(file.name);
  return named != null && isServableType(named) ? named : unknownAppType;
}

/// `gzip` when the file's metadata says its data is stored gzipped; no other
/// value is carried.
/// Whether the file's details name a data encoding other than the ones this
/// reader decodes.
bool _hasUnknownEncoding(FileEntry file) {
  final raw = file.customJsonMetadata;
  if (raw == null || raw.isEmpty) return false;
  try {
    final json = jsonDecode(raw);
    final value = json is Map ? json[FileEntity.dataContentEncodingKey] : null;
    return value is String &&
        value.isNotEmpty &&
        !knownEncodings.contains(value);
  } on FormatException {
    return false;
  }
}

String? _encodingOf(FileEntry file) {
  final raw = file.customJsonMetadata;
  if (raw == null || raw.isEmpty) return null;
  try {
    final json = jsonDecode(raw);
    final value = json is Map ? json[FileEntity.dataContentEncodingKey] : null;
    return value is String && knownEncodings.contains(value) ? value : null;
  } on FormatException {
    return null;
  }
}
