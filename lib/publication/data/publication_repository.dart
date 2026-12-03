import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:ardrive/core/crypto/stored_encoding.dart' show decodeStoredData;
import 'package:ardrive/services/arweave/gateway_http_client.dart';
import 'package:ardrive/publication/domain/private_app.dart'
    show DataCipherTags;
import 'package:ardrive/publication/domain/publication_config.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show SealError, parsePublicationText, readPrivatePublication;
import 'package:ardrive/publication/domain/publication_files.dart'
    show buildPublicationIndexHtml, privateAppLoaderPaths, privateAppUnlockPath;
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive/utils/graphql_retry.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart' show EntityTag, EntityTypeTag;
import 'package:equatable/equatable.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// How long a title kept on the device is trusted before it is read again.
const titleTtl = Duration(days: 7);

/// The most one read takes in, as it arrives and decoded: above the largest
/// thing read (a sealed part, [maxSealedBytes] at 32 MiB), well below what a
/// hostile gateway could stream. Over it is a failed read.
const maxReadBytes = 48 * 1024 * 1024;

/// The whole time one cross-check may take, however many witnesses and files:
/// a healthy check is a few seconds (each witness answers in about a second),
/// and 60 s is three stalled reads of [releaseReadTimeout], long enough that
/// one slow witness doesn't fail the check and short enough that a publish or
/// an update never waits minutes (seven files by four witnesses by 20 s is
/// about nine). When it runs out the answer is "can't check", which says "try
/// again". An update makes two checks (the manifest and the settings), each
/// with its own budget.
const crossCheckTimeBudget = Duration(seconds: 60);

/// How long one read of the release (or of a gateway) may take.
const releaseReadTimeout = Duration(seconds: 20);

/// The witnesses a release and an update's settings are cross-checked
/// against: ArDrive's own two gateways, turbo-gateway.com and ardrive.net (an
/// alias of it), whichever is not the publication gateway. A host is never
/// its own witness. This guards against one gateway or cache serving wrong
/// bytes; it does not guard against ArDrive's infrastructure as a whole being
/// compromised, and the user's own data gateway is never added, so a setting
/// cannot add a vote. The ArNS check through ar.io is the independent part;
/// ar.io serves names only (not a full gateway), so it is never a witness.
/// (Community gateways were tried on 2026-12-03 and left out: a witness is
/// only as good as its availability, and the registry's gateways varied from
/// 0.4 s to 25 s.)
const defaultCrossCheckGatewayUrls = [
  'https://turbo-gateway.com',
  'https://ardrive.net',
];

/// IDs in one `transactions(ids:)` query of a data cipher lookup. Gateways
/// take more (turbo-gateway 250), but 100 is what the app already asks for.
const dataCipherChunkSize = 100;

/// One version of a publication: a Publication entity (docs/ArweaveFS.md,
/// "Publication"), which is the manifest a link opens.
class PublishedVersion extends Equatable {
  const PublishedVersion({
    required this.txId,
    required this.publicationId,
    required this.driveId,
    required this.scope,
    required this.publishedAt,
    this.minedAtHeight,
    this.isApp = false,
    this.indexFailed = false,
  });

  final String txId;
  final String publicationId;
  final String driveId;

  /// What it shows: the whole drive, one folder or one file. Never read as
  /// "no folder means the drive": a file page has no folder either.
  final PublicationScope scope;

  /// Its `Unix-Time`.
  final DateTime publishedAt;

  /// Null while it is not in a block yet.
  final int? minedAtHeight;

  /// Whether it carries `Publication-Kind: app`: a private app, whose scope
  /// is its folder. The tag is optional, so false means "not known to be".
  final bool isApp;

  /// Known only to the session that published it: an app whose first page
  /// did not open when the publisher read it back with its own key.
  final bool indexFailed;

  @override
  List<Object?> get props => [
        txId,
        publicationId,
        driveId,
        scope,
        publishedAt,
        minedAtHeight,
        isApp,
        indexFailed,
      ];
}

/// A publication and its versions, newest first.
class Publication extends Equatable {
  const Publication(this.versions);

  final List<PublishedVersion> versions;

  PublishedVersion get latest => versions.first;
  String get id => latest.publicationId;
  PublicationScope get scope => latest.scope;
  List<PublishedVersion> get earlier => versions.sublist(1);

  @override
  List<Object?> get props => [versions];
}

/// What a version holds: its settings and the transaction behind each of its
/// own paths (images, snapshot), read back to publish an update.
class PublishedContent {
  const PublishedContent({
    required this.config,
    required this.paths,
    this.keywords = const [],
    this.generatedCard = false,
    this.configTxId,
    this.configSha256,
    this.manifestSha256,
  });

  /// The SHA-256 of the exact bytes of `publication.json` that were parsed,
  /// for checking a second gateway against what was read, not a re-read.
  final List<int>? configSha256;

  /// The SHA-256 of the exact bytes of the manifest that named it.
  final List<int>? manifestSha256;

  /// The transaction its `publication.json` was read from.
  final String? configTxId;

  final PublicationConfig config;

  /// Its `keywords`, which the viewer does not read.
  final List<String> keywords;

  /// Whether its social card is the one ArDrive drew.
  final bool generatedCard;

  /// The publication's own paths (not the release's), by transaction ID.
  final Map<String, String> paths;
}

/// The ArDrive release a publication runs: its manifest, `index.html` and
/// version.
/// Where a release says which publications it opens.
const publicationCapabilitiesPath = 'publication-capabilities.json';

/// The `privateApps` this build writes apps for, and the one a release's
/// `publication-capabilities.json` must list for the option to be offered.
const privateAppsCapability = 1;

class PublicationRelease {
  const PublicationRelease({
    required this.manifestId,
    required this.manifest,
    required this.indexHtml,
    required this.version,
    this.publicationVersion = 1,
    this.privateApps = 0,
    this.unlockHtml,
    this.loaderProblem,
  });

  final String manifestId;
  final Map<String, dynamic> manifest;
  final String indexHtml;
  final String? version;

  /// The newest `publication.json` version the release opens, from its
  /// `publication-capabilities.json`; 1 for a release built before it.
  final int publicationVersion;

  /// The private app loader's version, from `privateApps` in the same file;
  /// 0 for a release without the loader.
  final int privateApps;

  /// The release's `private-app/unlock.html`, which an app's `index.html` is
  /// made from. Read only when the release declares the loader.
  final String? unlockHtml;

  /// Why the release's loader can't be trusted for an app, or null when each
  /// of its files is the one this build of ArDrive carries (`web/private-app/*`
  /// and the Argon2 file, read from the app's own origin) or the check was
  /// not asked for. A release whose files differ, or that this build can't
  /// compare, is not one to pin a loader from: the publisher refuses it.
  final String? loaderProblem;

  /// Why an app can't name this release as its viewer: an app writes the
  /// release's version and manifest ID into its settings, and a release
  /// without either has nothing to write. Null when it has both.
  String? get viewerProblem => (version == null ||
          version!.isEmpty ||
          !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(manifestId))
      ? "ArDrive couldn't read which release of the app loader this is, so "
          'it will not publish an app yet. Try again in a minute.'
      : null;

  /// Whether the release carries the private app loader, so that an app
  /// published against it opens. Without it the option is not offered.
  bool get opensPrivateApps =>
      privateApps >= privateAppsCapability && unlockHtml != null;

  /// Whether the release opens file pages.
  bool get opensFilePages =>
      publicationVersion >= PublicationConfig.fileScopeVersion;

  /// Whether the release opens private drive and folder pages.
  bool get opensPrivatePages =>
      publicationVersion >= PublicationConfig.privatePageVersion;
}

/// What a private app's version holds, read back to publish an update.
class PublishedApp {
  const PublishedApp({
    required this.settings,
    required this.folderId,
    required this.title,
    required this.description,
    this.keywords = const [],
    this.paths = const {},
    this.configTxId,
    this.configSha256,
    this.manifestSha256,
  });

  /// The transaction its `publication.json` was read from.
  final String? configTxId;

  /// The SHA-256 of the exact bytes of `publication.json` that were parsed.
  final List<int>? configSha256;

  /// The SHA-256 of the exact bytes of the manifest that named it.
  final List<int>? manifestSha256;

  /// Its `publication.json` as it was read: [slotsOf] and
  /// [ownerPublicationKey] (with `allowApp`) take the slots and the key from
  /// it.
  final Map<String, dynamic> settings;

  /// The app's folder.
  final String folderId;
  final String title;
  final String description;
  final List<String> keywords;

  /// The version's own paths by transaction ID: `sealed` and any images.
  final Map<String, String> paths;
}

enum _Vote { agree, differ, failed }

/// The time left for one cross-check. Only the time spent reading witnesses
/// counts ([run]): the primary's own reads, which a slow primary can make
/// long, are not the witnesses' to pay for.
class _Budget {
  _Budget(this._total);

  final Duration _total;
  final _watch = Stopwatch();

  Duration get remaining => _total - _watch.elapsed;
  bool get spent => remaining <= Duration.zero;

  /// [read], with its time counted against the budget.
  Future<T> run<T>(Future<T> Function() read) async {
    _watch.start();
    try {
      return await read();
    } finally {
      _watch.stop();
    }
  }
}

class _Answer {
  const _Answer(this.bytes, this.type);

  final Uint8List bytes;

  /// The `Content-Type` essence, lower case, or null when it had none.
  final String? type;
}

/// The viewer's ArNS name resolves to different releases on two gateways.
class PublicationNameMismatch extends PublicationReadException {
  const PublicationNameMismatch(super.message);
}

class PublicationReadException implements Exception {
  const PublicationReadException(this.message);

  final String message;

  @override
  String toString() => 'PublicationReadException: $message';
}

/// Finds a drive's publications and reads them back, through the gateway the
/// app's settings name.
///
/// Publications are found by GraphQL, as drive states are, which can lag a
/// fresh upload by minutes. A version this session published is remembered
/// here and counted at once, so the owner sees it the moment it is done.
class PublicationRepository {
  PublicationRepository({
    required GraphQLRetry graphQLRetry,
    required String Function() gatewayUrl,
    http.Client? client,
    Future<Uint8List?> Function(String path)? ownFile,
    List<String> Function()? crossCheckGatewayUrls,
    Duration readTimeout = releaseReadTimeout,
    Duration crossCheckBudget = crossCheckTimeBudget,
    @visibleForTesting http.Client Function(bool witness)? readClientFactory,
  })  : _graphQLRetry = graphQLRetry,
        _gatewayUrl = gatewayUrl,
        _crossCheckGatewayUrls =
            crossCheckGatewayUrls ?? (() => defaultCrossCheckGatewayUrls),
        _readTimeout = readTimeout,
        _crossCheckBudget = crossCheckBudget,
        _readClientFactory = readClientFactory,
        _injectedClient = client,
        _ownFile = ownFile;

  final GraphQLRetry _graphQLRetry;
  final String Function() _gatewayUrl;

  /// Set only where a test stands in for the network. Otherwise every read
  /// of a gateway has a client of its own, closed when the read ends or runs
  /// out of time: closing it aborts the request in flight, in the browser as
  /// well (a fetch-based client there; `package:http`'s XMLHttpRequest one
  /// hands over nothing until the whole body is in and can't be bounded).
  final http.Client? _injectedClient;
  // `http.Client()`, never the fetch-based client: on Firefox a fetch `HEAD`
  // has no body and the fetch client throws on it, and `_resolveName` is a
  // `HEAD`. Bounded reads make their own clients in [_download].
  late final http.Client _client = _injectedClient ?? http.Client();
  final Duration _readTimeout;
  final Duration _crossCheckBudget;

  /// A stand-in for the client each read makes (tests count its closes).
  final http.Client Function(bool witness)? _readClientFactory;

  /// A file of this build of the web app, by its path in the build (such as
  /// `private-app/sw.js`), or null when it can't be had. Where it is not
  /// given, the web app fetches it from its own origin and any other build
  /// has none.
  final Future<Uint8List?> Function(String path)? _ownFile;

  /// Gateways other than the publication gateway, to check the release's
  /// loader against. Tried in order until one answers.
  final List<String> Function() _crossCheckGatewayUrls;

  /// Releases read this session, by manifest ID: a manifest is immutable, so
  /// the next dialog doesn't read it again. Only releases with no loader
  /// problem are kept, so a gateway that failed once is asked again.
  final _releases = <String, PublicationRelease>{};

  /// What this session published, by the wallet that published it: one tab
  /// can sign out and in as someone else.
  final _justPublished = <({String owner, PublishedVersion version})>[];
  final _changes = StreamController<String>.broadcast();

  /// The drive ID of every drive whose publications changed this session.
  Stream<String> get changes => _changes.stream;

  void remember(PublishedVersion version, {required String owner}) {
    _justPublished.add((owner: owner, version: version));
    _changes.add(version.driveId);
  }

  /// Every publication [ownerAddress] made, by drive ID, each list newest
  /// first. Throws [PublicationReadException] when GraphQL cannot answer:
  /// "none" must not be claimed on a failure.
  Future<Map<String, List<Publication>>> publicationsOfOwner(
    String ownerAddress,
  ) async {
    final found = <String, PublishedVersion>{};
    var cursor = '';
    var exhausted = false;
    for (var page = 0; page < 20; page++) {
      final OwnerPublications$Query$TransactionConnection transactions;
      try {
        final response = await _graphQLRetry.execute(
          OwnerPublicationsQuery(
            variables: OwnerPublicationsArguments(
              after: cursor,
              ownerAddress: ownerAddress,
            ),
          ),
        );
        final data = response.data;
        if (data == null) {
          throw const PublicationReadException('GraphQL returned no data');
        }
        transactions = data.transactions;
      } on PublicationReadException {
        rethrow;
      } catch (e) {
        throw PublicationReadException('GraphQL failed: $e');
      }
      for (final edge in transactions.edges) {
        final version = _toVersion(edge.node, ownerAddress);
        if (version != null) found[version.txId] = version;
      }
      if (transactions.edges.isEmpty || !transactions.pageInfo.hasNextPage) {
        exhausted = true;
        break;
      }
      cursor = transactions.edges.last.cursor;
    }
    // A list cut off at the page cap could leave a publication out, and the
    // app would then offer to publish it again: say it could not check.
    if (!exhausted) {
      throw const PublicationReadException(
          'more publications than can be listed');
    }
    for (final (:owner, :version) in _justPublished) {
      if (owner == ownerAddress) found.putIfAbsent(version.txId, () => version);
    }
    final byDrive = <String, List<PublishedVersion>>{};
    for (final version in found.values) {
      byDrive.putIfAbsent(version.driveId, () => []).add(version);
    }
    return {
      for (final MapEntry(:key, :value) in byDrive.entries)
        key: groupPublications(value),
    };
  }

  PublishedVersion? _toVersion(
    TransactionCommonMixin node,
    String ownerAddress,
  ) {
    final tags = <String, String>{};
    for (final tag in node.tags) {
      tags.putIfAbsent(tag.name, () => tag.value);
    }
    // The query asked for these; the indexer is not trusted to have obeyed.
    final driveId = tags[EntityTag.driveId];
    if (node.owner.address != ownerAddress ||
        tags[EntityTag.entityType] != EntityTypeTag.publication ||
        driveId == null) {
      return null;
    }
    final publicationId = tags[EntityTag.publicationId];
    final scopeTag = tags[EntityTag.publicationScope];
    final unixTime = int.tryParse(tags[EntityTag.unixTime] ?? '');
    if (publicationId == null || scopeTag == null || unixTime == null) {
      return null;
    }
    final PublicationScope scope;
    switch (scopeTag) {
      case 'drive':
        scope = const PublicationDriveScope();
      case 'file':
        final fileId = tags[EntityTag.publicationFileId];
        if (fileId == null) return null;
        scope = PublicationFileScope(fileId);
      default:
        scope = PublicationFolderScope(scopeTag);
    }
    return PublishedVersion(
      txId: node.id,
      publicationId: publicationId,
      driveId: driveId,
      scope: scope,
      publishedAt: DateTime.fromMillisecondsSinceEpoch(unixTime * 1000),
      minedAtHeight: node.block?.height,
      isApp: tags[EntityTag.publicationKind] == 'app',
    );
  }

  /// Reads back what [version] holds. Throws [PublicationReadException].
  Future<PublishedContent> readContent(String manifestTxId) async {
    final (manifest, manifestHash) = await _readJsonHashed(manifestTxId);
    final paths = (manifest['paths'] as Map?)?.cast<String, dynamic>() ?? {};
    String? idOf(String path) => (paths[path] as Map?)?['id'] as String?;
    final configId = idOf('publication.json');
    if (configId == null) {
      throw const PublicationReadException('no publication.json');
    }
    final PublicationConfig config;
    final String text;
    final List<int> configHash;
    try {
      final bytes = await _read(configId);
      configHash = await _sha256(bytes);
      text = utf8.decode(bytes);
      config = PublicationConfig.parse(text);
    } on PublicationConfigException catch (e) {
      throw PublicationReadException('publication.json: $e');
    } on FormatException catch (e) {
      throw PublicationReadException('publication.json: ${e.message}');
    }
    final raw = json.decode(text) as Map;
    final keywords = raw['keywords'];
    return PublishedContent(
      configTxId: configId,
      configSha256: configHash,
      manifestSha256: manifestHash,
      config: config,
      generatedCard: raw['generatedSocialCard'] == true,
      keywords: keywords is List ? [...keywords.whereType<String>()] : const [],
      paths: {
        for (final path in _ownPaths)
          if (idOf(path) case final id?) path: id,
      },
    );
  }

  /// Reads back a private app's version: its `publication.json` as it is, and
  /// the transactions of its own paths. An update needs the settings for the
  /// slots, which give back the publication key. Not [readContent]: that
  /// parses a page, and a page's reader refuses an app.
  /// Throws [PublicationReadException].
  Future<PublishedApp> readAppContent(String manifestTxId) async {
    final (manifest, manifestHash) = await _readJsonHashed(manifestTxId);
    final paths = (manifest['paths'] as Map?)?.cast<String, dynamic>() ?? {};
    String? idOf(String path) => (paths[path] as Map?)?['id'] as String?;
    final configId = idOf('publication.json');
    if (configId == null) {
      throw const PublicationReadException('no publication.json');
    }
    final String text;
    final Map<String, dynamic> settings;
    final List<int> configHash;
    try {
      final bytes = await _read(configId);
      configHash = await _sha256(bytes);
      text = utf8.decode(bytes);
      final decoded = parsePublicationText(text);
      if (decoded is! Map<String, dynamic>) {
        throw const PublicationReadException('publication.json: not an object');
      }
      settings = decoded;
      // The spec's checks, app scope allowed: a page that is not an app, or a
      // slot out of bounds, is not one to update here.
      readPrivatePublication(settings, allowApp: true);
    } on SealError catch (e) {
      throw PublicationReadException('publication.json: ${e.message}');
    } on FormatException catch (e) {
      throw PublicationReadException('publication.json: ${e.message}');
    }
    final scope = settings['scope'];
    if (scope is! Map || scope['type'] != 'app') {
      throw const PublicationReadException('not a private app');
    }
    final keywords = settings['keywords'];
    return PublishedApp(
      configTxId: configId,
      configSha256: configHash,
      manifestSha256: manifestHash,
      settings: settings,
      folderId: scope['folderId'] as String,
      title: settings['title'] as String,
      description: settings['description'] as String? ?? '',
      keywords: keywords is List ? [...keywords.whereType<String>()] : const [],
      paths: {
        for (final path in _appOwnPaths)
          if (idOf(path) case final id?) path: id,
      },
    );
  }

  static const _appOwnPaths = [
    'sealed',
    'icon-32.png',
    'icon-180.png',
    'icon-512.png',
    'cover.jpg',
    'social.jpg',
  ];

  static const _ownPaths = [
    'snapshot',
    'sealed',
    'catalog',
    'icon-32.png',
    'icon-180.png',
    'icon-512.png',
    'cover.jpg',
    'social.jpg',
  ];

  /// The release [viewer] names: a manifest ID as it is, or an ArNS name
  /// read through the gateway for the release it points at.
  Future<PublicationRelease> readRelease(String viewer) async {
    final String manifestId;
    if (_isTxId(viewer)) {
      manifestId = viewer;
    } else {
      manifestId = await _resolveName(viewer);
      await _confirmNameOnArIo(viewer, manifestId);
    }
    final cached = _releases[manifestId];
    if (cached != null) return cached;
    final manifest = await _readJson(manifestId);
    if (manifest['manifest'] != 'arweave/paths') {
      throw PublicationReadException('$manifestId is not a path manifest');
    }
    final paths = (manifest['paths'] as Map?)?.cast<String, dynamic>() ?? {};
    final indexId = (paths['index.html'] as Map?)?['id'] as String?;
    if (indexId == null) {
      throw PublicationReadException('$manifestId has no index.html');
    }
    final versionId = (paths['version.json'] as Map?)?['id'] as String?;
    String? version;
    var incomplete = false;
    if (versionId != null) {
      try {
        version = (await _readJson(versionId))['version'] as String?;
      } catch (e) {
        // Any failure, a type error included: a gateway may serve it right
        // next time. A release that doesn't list one stays cacheable.
        incomplete = true;
        logger.w('[publication] the release has an unreadable version.json');
      }
    }
    var publicationVersion = 1;
    var privateApps = 0;
    // A read that failed (a 503, a timeout) says nothing about what the
    // release supports: such a release is not remembered.
    final capabilitiesId =
        (paths[publicationCapabilitiesPath] as Map?)?['id'] as String?;
    if (capabilitiesId != null) {
      try {
        final capabilities = await _readJson(capabilitiesId);
        final declared = capabilities['publicationVersion'];
        if (declared is int && declared > 1) publicationVersion = declared;
        final apps = capabilities['privateApps'];
        if (apps is int && apps >= privateAppsCapability) privateApps = apps;
      } catch (e) {
        if (e is PublicationReadException) incomplete = true;
        logger.w('[publication] the release has unreadable capabilities');
      }
    }
    // A release that says it has the loader but lacks a file of it, or its
    // unlock page, is not one an app can open from: it counts as having none.
    String? unlockHtml;
    // The unlock page's bytes as read once: the page the publisher will use
    // is the page that is hashed, never a second read of the same ID.
    Uint8List? unlockBytes;
    if (privateApps > 0) {
      final listed = privateAppLoaderPaths.values
              .every((path) => (paths[path] as Map?)?['id'] is String) &&
          (paths[privateAppUnlockPath] as Map?)?['id'] is String;
      if (!listed) {
        logger.w('[publication] the release declares private apps but lacks '
            'a loader file');
        privateApps = 0;
      } else {
        try {
          final bytes =
              await _read((paths[privateAppUnlockPath] as Map)['id'] as String);
          final html = utf8.decode(bytes);
          // The same step the publisher takes: a page it can't write the
          // head into is a release no app can be made from.
          buildPublicationIndexHtml(html, title: '', description: '');
          unlockHtml = html;
          unlockBytes = bytes;
        } catch (e) {
          // A body that doesn't decode or validate may be the gateway's slip.
          incomplete = true;
          logger.w('[publication] the release has an unreadable unlock page');
          privateApps = 0;
        }
      }
    }
    final release = PublicationRelease(
      manifestId: manifestId,
      manifest: manifest,
      indexHtml: utf8.decode(await _read(indexId)),
      version: version,
      publicationVersion: publicationVersion,
      privateApps: privateApps,
      unlockHtml: unlockHtml,
      loaderProblem: privateApps > 0
          ? (_viewerProblemOf(manifestId, version) ??
              await _loaderProblem(manifestId, paths, unlockBytes))
          : null,
    );
    if (release.loaderProblem == null && !incomplete) {
      _releases[manifestId] = release;
    }
    return release;
  }

  /// Compares each loader file of the release [paths] with the same file in
  /// this build of the web app, by SHA-256, and with the same release read
  /// from a second gateway: the same transaction IDs and the same bytes. An
  /// app pins the release's loader for ever, and the gateway that handed
  /// over its transaction IDs is not trusted to have named the right ones.
  /// Null when they all match; else a sentence that says so plainly.
  Future<String?> _loaderProblem(String manifestId, Map<String, dynamic> paths,
      [Uint8List? unlockBytes]) async {
    final files = [
      ...privateAppLoaderPaths.values,
      privateAppUnlockPath,
    ];
    final differing = <String>[];
    try {
      // A witness's manifest is read only when a file still needs one to
      // decide it, so a stalled witness costs nothing once another agrees.
      final candidates = _secondCandidates();
      final budget = _Budget(_crossCheckBudget);
      final manifests = <int, Map<String, dynamic>?>{};
      Future<Map<String, dynamic>?> manifestAt(int i) async =>
          manifests.containsKey(i)
              ? manifests[i]
              : manifests[i] = await budget.run(
                  () => _secondManifest(candidates[i], manifestId, budget));
      int? preferred;
      var cannotCheck = false;
      for (final path in files) {
        final mine = await (_ownFile ?? _fetchOwnFile)(path);
        if (mine == null) {
          return "ArDrive couldn't read its own copy of the app loader to "
              'check the release against it, so it will not publish an app. '
              'Reload ArDrive and try again.';
        }
        final id = (paths[path] as Map)['id'] as String;
        final hash = await _sha256(mine);
        final theirs = path == privateAppUnlockPath && unlockBytes != null
            ? unlockBytes
            : await _read(id);
        if (!_sameBytes(hash, await _sha256(theirs))) {
          differing.add(path);
          continue;
        }
        // The witnesses decide by the agreement rule (docs/ArweaveFS.md):
        // one that serves the same bytes under the same ID is agreement; a
        // difference counts only when two plausible witnesses differ and
        // none agreed. The one that agreed last goes first, so a witness
        // that stalls costs its timeout once, not for every file.
        final order = [
          if (preferred != null) preferred,
          for (var i = 0; i < candidates.length; i++)
            if (i != preferred) i,
        ];
        var differs = 0;
        var agreed = false;
        for (final i in order) {
          // Out of time: no more reads. What is not confirmed is "try again".
          if (budget.spent) break;
          final secondPaths = await manifestAt(i);
          if (secondPaths == null) continue;
          final entry = secondPaths[path];
          if (entry is! Map || entry['id'] != id) {
            differs++;
            continue;
          }
          final vote = await budget.run(
              () => _vote(candidates[i], id, hash, _primaryTypes[id], budget));
          if (vote == _Vote.agree) {
            preferred = i;
            agreed = true;
            break;
          }
          if (vote == _Vote.differ) differs++;
        }
        if (agreed) continue;
        if (differs >= 2) {
          differing.add(path);
        } else {
          cannotCheck = true;
        }
      }
      if (differing.isEmpty && cannotCheck) {
        return "ArDrive couldn't check the app loader against a second "
            'gateway, so it will not publish an app yet. Try again in a '
            'minute.';
      }
    } on PublicationReadException catch (e) {
      logger.w('[publication] could not read a loader file: $e');
      return "ArDrive couldn't read the release's app loader from the "
          'gateways. Try again in a minute.';
    }
    if (differing.isEmpty) return null;
    logger.w('[publication] the release loader differs from this build or '
        'from the second gateway: ${differing.join(', ')}');
    return 'The release\'s app loader is not the one in this version of '
        'ArDrive, so ArDrive will not publish an app from it. Update ArDrive '
        'or try again later.';
  }

  /// The cross-check gateways, in order, other than the publication gateway.
  List<String> _secondCandidates() {
    // A host is never its own witness; ardrive.net and turbo-gateway.com
    // are separate hosts (separate edges and caches), so each may witness
    // the other.
    final same = {Uri.parse(_gatewayUrl()).host.toLowerCase()};
    // One vote per operator: a host is one witness however it is spelled
    // (case, scheme, port, a trailing slash): http://frostor.xyz and
    // https://frostor.xyz are one operator.
    final seen = <String>{};
    return [
      for (final url in _crossCheckGatewayUrls())
        if (!same.contains(Uri.parse(url).host.toLowerCase()) &&
            seen.add(Uri.parse(url).host.toLowerCase()))
          url,
    ];
  }

  /// `scheme://host[:port]`, lower case, with a default port dropped.
  static String _originOf(String url) {
    final u = Uri.parse(url);
    final scheme = u.scheme.toLowerCase();
    final defaultPort = scheme == 'https' ? 443 : (scheme == 'http' ? 80 : -1);
    final port = u.hasPort && u.port != defaultPort ? ':${u.port}' : '';
    return '$scheme://${u.host.toLowerCase()}$port';
  }

  /// The release manifest's `paths` as [gateway] serves it, or null when it
  /// can't be read.
  Future<Map<String, dynamic>?> _secondManifest(
      String gateway, String manifestId, _Budget budget) async {
    try {
      final answer = await _fetch(gateway, manifestId, budget: budget);
      // Plausible like any witness answer: the primary's type, no envelope.
      if (answer.type != _primaryTypes[manifestId] ||
          _looksLikeEnvelope(answer.bytes)) {
        logger.w('[publication] second gateway $gateway served an implausible '
            'manifest');
        return null;
      }
      final value = json.decode(utf8.decode(answer.bytes));
      if (value is Map<String, dynamic> && value['paths'] is Map) {
        return (value['paths'] as Map).cast<String, dynamic>();
      }
    } catch (e) {
      logger.w('[publication] second gateway $gateway failed: $e');
    }
    return null;
  }

  /// A file served beside this web app, by its path. Null off the web, and
  /// when the app's own origin doesn't have it.
  Future<Uint8List?> _fetchOwnFile(String path) async {
    if (!kIsWeb) return null;
    try {
      final response = await _client.get(Uri.base.resolve(path));
      return response.statusCode == 200 ? response.bodyBytes : null;
    } catch (e) {
      logger.w('[publication] could not read own file $path: $e');
      return null;
    }
  }

  static Future<List<int>> _sha256(List<int> bytes) async =>
      (await Sha256().hash(bytes)).bytes;

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// The `Cipher` and `Cipher-IV` tags of each of [txIds] (data
  /// transactions), for a private app's sealed list, which the loader cannot
  /// look up. By transaction ID; an ID the gateway has no node for is absent,
  /// which is a transaction not indexed yet (a Turbo upload of the last hour
  /// can be one), not a failure. A node that is there without the tags is
  /// present with null fields.
  ///
  /// [chunkSize] IDs go in each `transactions(ids:)` query. A query that
  /// fails fails the call, since "not indexed yet" must not be claimed of
  /// IDs that were never asked about. Throws [PublicationReadException].
  Future<Map<String, DataCipherTags>> readDataCiphers(
    Iterable<String> txIds, {
    int chunkSize = dataCipherChunkSize,
  }) async {
    assert(chunkSize > 0);
    final wanted = txIds.toSet().toList();
    final found = <String, DataCipherTags>{};
    for (var i = 0; i < wanted.length; i += chunkSize) {
      final chunk = wanted.sublist(
          i, i + chunkSize > wanted.length ? wanted.length : i + chunkSize);
      final DataCiphersByIds$Query$TransactionConnection transactions;
      try {
        final response = await _graphQLRetry.execute(
          DataCiphersByIdsQuery(
            variables: DataCiphersByIdsArguments(
              ids: chunk,
              first: chunk.length,
            ),
          ),
        );
        final data = response.data;
        if (data == null) {
          throw const PublicationReadException('GraphQL returned no data');
        }
        transactions = data.transactions;
      } on PublicationReadException {
        rethrow;
      } catch (e) {
        throw PublicationReadException('GraphQL failed: $e');
      }
      final asked = chunk.toSet();
      for (final edge in transactions.edges) {
        // The query asked for these; the indexer is not trusted to have
        // obeyed, and the first node for an ID is the one used.
        final id = edge.node.id;
        if (!asked.contains(id) || found.containsKey(id)) continue;
        final tags = <String, String>{};
        for (final tag in edge.node.tags) {
          tags.putIfAbsent(tag.name, () => tag.value);
        }
        found[id] = DataCipherTags(
          cipher: tags[EntityTag.cipher],
          iv: tags[EntityTag.cipherIv],
          storedSize: int.tryParse(edge.node.data.size),
        );
      }
    }
    return found;
  }

  /// The title a version's `publication.json` carries: public for any
  /// publication, a private one's too. Null when it can't be read or is
  /// empty. Remembered by manifest ID; a failed read is not.
  Future<String?> titleOf(String manifestTxId) async {
    if (_titles.containsKey(manifestTxId)) return _titles[manifestTxId];
    // The read isn't verified against a second gateway, so a kept title
    // lives for [titleTtl] and is read again after that, "none" included
    // (kept as `<ms>|`), so a row costs at most one read a week.
    final key = 'publicationTitle_$manifestTxId';
    try {
      final stored = (await SharedPreferences.getInstance()).getString(key);
      final split = stored?.indexOf('|') ?? -1;
      if (stored != null && split > 0) {
        final at = int.tryParse(stored.substring(0, split));
        final title = stored.substring(split + 1);
        if (at != null &&
            DateTime.now().millisecondsSinceEpoch - at <
                titleTtl.inMilliseconds) {
          return _titles[manifestTxId] = title.isEmpty ? null : title;
        }
      }
    } catch (e) {
      logger.w('[publication] a stored title could not be read: $e');
    }
    try {
      final manifest = await _readJson(manifestTxId);
      final paths = (manifest['paths'] as Map?)?.cast<String, dynamic>() ?? {};
      final id = (paths['publication.json'] as Map?)?['id'] as String?;
      if (id == null) return null;
      final settings = parsePublicationText(utf8.decode(await _read(id)));
      final title = settings is Map ? settings['title'] : null;
      final text = title is String && title.trim().isNotEmpty ? title : null;
      try {
        await (await SharedPreferences.getInstance()).setString(
            key, '${DateTime.now().millisecondsSinceEpoch}|${text ?? ''}');
      } catch (e) {
        logger.w('[publication] a title could not be stored: $e');
      }
      return _titles[manifestTxId] = text;
    } catch (e) {
      logger.w('[publication] a title could not be read: $e');
      return null;
    }
  }

  final _titles = <String, String?>{};

  /// Whether [txId]'s bytes on the witnesses hash to [readSha256], the hash
  /// of the bytes the caller already read from the publication gateway (no
  /// second read of it), by the agreement rule: true as soon as one witness
  /// serves identical bytes; false only when at least two witnesses served
  /// plausible, different bytes and none agreed; null (can't check) when
  /// neither. A transaction's ID is signed over its bytes, so what a
  /// witness agrees on is what was signed.
  Future<bool?> bytesAgreeOnSecondGateway(
      String txId, List<int> readSha256) async {
    var differs = 0;
    final budget = _Budget(_crossCheckBudget);
    for (final url in _secondCandidates()) {
      if (budget.spent) break;
      final vote = await budget
          .run(() => _vote(url, txId, readSha256, _primaryTypes[txId], budget));
      if (vote == _Vote.agree) return true;
      if (vote == _Vote.differ) differs++;
    }
    return differs >= 2 ? false : null;
  }

  /// What a witness says of [txId]: [_Vote.agree] for the bytes that hash to
  /// [expected], [_Vote.differ] for plausible other bytes, and
  /// [_Vote.failed] for anything that is not an answer about the data: an
  /// error, a timeout, a status other than 200, a JSON body where the
  /// primary served another type (a gateway that wraps data in an envelope),
  /// or a JSON envelope shaped like one. A broken witness is never a
  /// difference. Content-Type is a signed tag of the transaction, so an
  /// honest gateway serves the primary's type.
  Future<_Vote> _vote(String gateway, String txId, List<int> expected,
      String? primaryType, _Budget budget) async {
    final _Answer answer;
    try {
      answer = await _fetch(gateway, txId,
          budget: budget, decodeGzip: _primaryDecoded[txId] ?? true);
    } on PublicationReadException catch (e) {
      logger.w('[publication] witness $gateway failed: $e');
      return _Vote.failed;
    }
    final type = answer.type;
    // Plausible first: only an answer of the primary's own media type, and
    // not an envelope around the body, can agree or differ. A JSON body where
    // the primary served another type is the envelope case.
    if (type != primaryType || _looksLikeEnvelope(answer.bytes)) {
      logger.w('[publication] witness $gateway served an implausible answer '
          'for $txId');
      return _Vote.failed;
    }
    return _sameBytes(expected, await _sha256(answer.bytes))
        ? _Vote.agree
        : _Vote.differ;
  }

  /// A JSON object that wraps a body: the shape of a gateway that returns
  /// `{"accept-ranges": ..., "body": "..."}` instead of the data.
  static bool _looksLikeEnvelope(Uint8List bytes) {
    // JSON allows whitespace before the object.
    var start = 0;
    while (start < bytes.length &&
        (bytes[start] == 0x20 ||
            bytes[start] == 0x09 ||
            bytes[start] == 0x0a ||
            bytes[start] == 0x0d)) {
      start++;
    }
    if (start >= bytes.length || bytes[start] != 0x7b) return false;
    try {
      final value = json.decode(utf8.decode(bytes));
      // `{"body": "..."}` alone is an envelope too; a publication.json or
      // a manifest never has a top-level `body` as its only key.
      return value is Map &&
          value['body'] is String &&
          (value.length == 1 ||
              value.containsKey('accept-ranges') ||
              value.containsKey('content-type') ||
              value.containsKey('headers'));
    } catch (_) {
      return false;
    }
  }

  /// The media type each transaction had on the publication gateway.
  final _primaryTypes = <String, String?>{};

  /// Whether the primary's read of each transaction was gzip-decoded: a
  /// witness is read the same way, or identical bytes would not hash alike
  /// (ciphertext that begins `1f 8b` is not gzip).
  final _primaryDecoded = <String, bool>{};

  /// The address that signed [txId], or null when the gateway has no node
  /// for it. Throws [PublicationReadException] when it can't be asked.
  Future<String?> readTransactionOwner(String txId) async {
    try {
      final response = await _graphQLRetry.execute(
        TransactionOwnersQuery(
          variables: TransactionOwnersArguments(ids: [txId], first: 1),
        ),
      );
      final data = response.data;
      if (data == null) {
        throw const PublicationReadException('GraphQL returned no data');
      }
      for (final edge in data.transactions.edges) {
        if (edge.node.id == txId) return edge.node.owner.address;
      }
      return null;
    } on PublicationReadException {
      rethrow;
    } catch (e) {
      throw PublicationReadException('GraphQL failed: $e');
    }
  }

  /// Bytes of a file in [driveId] or anywhere else, by its data transaction:
  /// an image the owner chooses from their drive.
  Future<Uint8List> readData(String txId) async =>
      (await _fetch(_gatewayUrl(), txId, decodeGzip: false)).bytes;

  /// Names confirmed through ar.io this session, by name.
  final _confirmedNames = <String, String>{};

  /// The independent part of the cross-check: the viewer's ArNS name is also
  /// resolved through ar.io (`https://<name>.ar.io/`, which answers
  /// `x-arns-resolved-id`) and must name the same transaction as the
  /// publication gateway did. Unreachable, a redirect, another status or no
  /// header is "try again" ([PublicationReadException]); a different ID is a
  /// refusal ([PublicationNameMismatch]). ar.io serves ArNS names only, it is
  /// not a full gateway: it is used for this one `HEAD` of `<name>.ar.io`,
  /// never for `/raw` or data reads, and never in a witness or data-gateway
  /// list. A plain HEAD with no redirect and
  /// one deadline, as the other reads, and the plain client (a fetch HEAD
  /// has no body on Firefox).
  Future<void> _confirmNameOnArIo(String name, String resolvedId) async {
    if (_confirmedNames[name] == resolvedId) return;
    final uri = Uri.https('$name.ar.io', '/');
    final String? other;
    try {
      final request = http.Request('HEAD', uri)..followRedirects = false;
      final response =
          await _client.send(request).timeout(_readTimeout).then((r) async {
        await r.stream.listen(null).cancel();
        return r;
      });
      other = response.statusCode == 200
          ? response.headers['x-arns-resolved-id']
          : null;
    } catch (e) {
      logger.w('[publication] ar.io did not resolve $name: $e');
      throw const PublicationReadException(
          "ArDrive couldn't confirm the viewer's name on ar.io. Try again in "
          'a minute.');
    }
    if (other == null || !_isTxId(other)) {
      throw const PublicationReadException(
          "ArDrive couldn't confirm the viewer's name on ar.io. Try again in "
          'a minute.');
    }
    if (other != resolvedId) {
      throw const PublicationNameMismatch(
          'The viewer name points at a different release on ar.io than on '
          'the publication gateway, so ArDrive will not publish from it.');
    }
    _confirmedNames[name] = resolvedId;
  }

  Future<String> _resolveName(String name) async {
    final gateway = Uri.parse(_gatewayUrl());
    final uri = gateway.replace(host: '$name.${gateway.host}', path: '/');
    final http.Response response;
    try {
      response = await _client.head(uri).timeout(releaseReadTimeout);
    } catch (e) {
      throw PublicationReadException('could not resolve $name: $e');
    }
    final id = response.headers['x-arns-resolved-id'];
    if (id == null || !_isTxId(id)) {
      throw PublicationReadException(
          '$name did not resolve on ${gateway.host}');
    }
    return id;
  }

  /// A JSON object and the SHA-256 of the exact bytes it was parsed from.
  Future<(Map<String, dynamic>, List<int>)> _readJsonHashed(String txId) async {
    final bytes = await _read(txId);
    final Object? value;
    try {
      value = json.decode(utf8.decode(bytes));
    } on FormatException catch (e) {
      throw PublicationReadException('$txId is not JSON: ${e.message}');
    }
    if (value is! Map<String, dynamic>) {
      throw PublicationReadException('$txId is not a JSON object');
    }
    return (value, await _sha256(bytes));
  }

  Future<Map<String, dynamic>> _readJson(String txId) async {
    final Object? value;
    try {
      value = json.decode(utf8.decode(await _read(txId)));
    } on FormatException catch (e) {
      throw PublicationReadException('$txId is not JSON: ${e.message}');
    }
    if (value is! Map<String, dynamic>) {
      throw PublicationReadException('$txId is not a JSON object');
    }
    return value;
  }

  Future<Uint8List> _read(String txId) => _readFrom(_gatewayUrl(), txId);

  Future<Uint8List> _readFrom(String gateway, String txId) async =>
      (await _fetch(gateway, txId)).bytes;

  /// One deadline over the headers and the body, and a cap on the body as it
  /// arrives. At the deadline, or over the cap, the body subscription is
  /// cancelled and, where this read has a client of its own, the client is
  /// closed, which aborts the request: a stalled or hostile gateway does not
  /// keep reading or holding bytes after the vote has moved on. A read of a
  /// witness does not follow redirects. In the browser the client is
  /// fetch-based, so the cap and the deadline hold as they do elsewhere; with
  /// an injected client (tests) only the subscription is cancelled.
  Future<(http.StreamedResponse, Uint8List)> _download(
    Uri uri,
    String txId, {
    required bool witness,
    Duration? limit,
  }) async {
    final done = Completer<(http.StreamedResponse, Uint8List)>();
    StreamSubscription<List<int>>? subscription;
    var expired = false;
    final own = _injectedClient == null;
    final client = _injectedClient ??
        _readClientFactory?.call(witness) ??
        (witness ? witnessHttpClient() : gatewayHttpClient());
    void fail(Object error) {
      if (!done.isCompleted) done.completeError(error);
    }

    final allowed =
        limit == null || limit > _readTimeout ? _readTimeout : limit;
    final timer = Timer(allowed, () {
      expired = true;
      subscription?.cancel();
      if (own) client.close();
      fail(TimeoutException('reading $txId', allowed));
    });
    () async {
      try {
        final request = http.Request('GET', uri)..followRedirects = !witness;
        final r = await client.send(request);
        if (expired) {
          // The headers came after the deadline: drop the body unread.
          await r.stream.listen(null).cancel();
          return;
        }
        if (r.statusCode != 200) {
          // Not an answer about the data: its body is never read.
          await r.stream.listen(null).cancel();
          if (!done.isCompleted) done.complete((r, Uint8List(0)));
          return;
        }
        if ((r.contentLength ?? 0) > maxReadBytes) {
          await r.stream.listen(null).cancel();
          fail(PublicationReadException('$txId is over $maxReadBytes bytes'));
          return;
        }
        final out = BytesBuilder(copy: false);
        final finished = Completer<void>();
        subscription = r.stream.listen(
          (chunk) {
            out.add(chunk);
            if (out.length > maxReadBytes) {
              subscription?.cancel();
              if (!finished.isCompleted) {
                finished.completeError(PublicationReadException(
                    '$txId is over $maxReadBytes bytes'));
              }
            }
          },
          onDone: () {
            if (!finished.isCompleted) finished.complete();
          },
          onError: (Object e) {
            if (!finished.isCompleted) finished.completeError(e);
          },
          cancelOnError: true,
        );
        await finished.future;
        if (!done.isCompleted) done.complete((r, out.takeBytes()));
      } catch (e) {
        fail(e);
      } finally {
        timer.cancel();
        if (own) client.close();
      }
    }();
    return done.future;
  }

  /// [decodeGzip] false is for data that may be ciphertext (a sealed part,
  /// a file), which can begin `1f 8b` without being gzip.
  Future<_Answer> _fetch(
    String gateway,
    String txId, {
    _Budget? budget,
    bool decodeGzip = true,
  }) async {
    final uri = Uri.parse('$gateway/raw/$txId');
    final witness = _originOf(gateway) != _originOf(_gatewayUrl());
    if (budget != null && budget.spent) {
      throw const PublicationReadException('the cross-check ran out of time');
    }
    final http.StreamedResponse response;
    final Uint8List body;
    try {
      (response, body) = await _download(uri, txId,
          witness: witness, limit: budget?.remaining);
    } on PublicationReadException {
      rethrow;
    } catch (e) {
      throw PublicationReadException('could not fetch $txId: $e');
    }
    if (response.statusCode != 200) {
      // A 3xx from a witness included: its redirect is not followed, and
      // another gateway's answer is never taken for its own.
      throw PublicationReadException(
          'fetching $txId: HTTP ${response.statusCode}');
    }
    final type =
        response.headers['content-type']?.split(';').first.trim().toLowerCase();
    var bytes = body;
    // Releases are uploaded gzipped with a Content-Encoding tag; a gateway
    // that drops the header hands over the compressed bytes. They are
    // decoded by the reader's own decoder, which bounds the output by the
    // stream's stated size (at most [maxStoredGzipBytes]) and checks the
    // CRC: a truncated, corrupt or bomb stream is a failed read.
    if (decodeGzip &&
        bytes.length > 2 &&
        bytes[0] == 0x1f &&
        bytes[1] == 0x8b) {
      try {
        if (bytes.length < 18) throw const FormatException('too short');
        final isize = ByteData.sublistView(bytes, bytes.length - 4)
            .getUint32(0, Endian.little);
        bytes = decodeStoredData(bytes, declared: 'gzip', size: isize);
      } catch (e) {
        throw PublicationReadException('$txId is not valid gzip: $e');
      }
    }
    if (!witness) {
      _primaryTypes[txId] = type;
      _primaryDecoded[txId] = decodeGzip;
    }
    return _Answer(bytes, type);
  }

  static String? _viewerProblemOf(String manifestId, String? version) =>
      PublicationRelease(
        manifestId: manifestId,
        manifest: const {},
        indexHtml: '',
        version: version,
      ).viewerProblem;

  static bool _isTxId(String value) =>
      RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(value);
}

/// [versions] grouped by publication, each newest first, the publications
/// by their latest version, newest first. Newest is the highest block, with
/// versions not in a block yet above all, and `Unix-Time` breaking a tie.
List<Publication> groupPublications(Iterable<PublishedVersion> versions) {
  int newestFirst(PublishedVersion a, PublishedVersion b) {
    final ah = a.minedAtHeight, bh = b.minedAtHeight;
    if (ah != bh) {
      if (ah == null) return -1;
      if (bh == null) return 1;
      return bh.compareTo(ah);
    }
    return b.publishedAt.compareTo(a.publishedAt);
  }

  final byId = <String, List<PublishedVersion>>{};
  for (final version in versions) {
    byId.putIfAbsent(version.publicationId, () => []).add(version);
  }
  final publications = [
    for (final list in byId.values)
      // Every version keeps the first version's scope (docs/ArweaveFS.md):
      // one that does not is not a version of this publication.
      Publication(_sameScope(list..sort(newestFirst))),
  ]..sort((a, b) => newestFirst(a.latest, b.latest));
  return publications;
}

List<PublishedVersion> _sameScope(List<PublishedVersion> newestFirst) {
  final first = newestFirst.last;
  return [
    for (final v in newestFirst)
      // The kind too: an app version of a page's chain, or the other way
      // round (a tag that is absent differs from `app`), is not a version.
      if (v.scope == first.scope && v.isApp == first.isApp) v,
  ];
}
