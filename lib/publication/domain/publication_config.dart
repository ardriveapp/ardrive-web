import 'dart:convert';

import 'package:ardrive/gallery/explorer/explorer_view_mode.dart';
import 'package:ardrive/publication/domain/publication_mode.dart';
import 'package:ardrive/publication/domain/sealed/seal_codec.dart'
    show SealError, maxPublicationJsonBytes, readPrivatePublication;
import 'package:ardrive_utils/ardrive_utils.dart'
    show DrivePrivacyTag, EntityTag;
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';

/// A publication's settings, from its `publication.json` (docs/PUBLICATIONS.md,
/// "`publication.json`").
///
/// The file is as trustworthy as the page that serves it, and no more. The
/// parser therefore refuses anything that would send the app somewhere other
/// than the page's own manifest and gateway, or open a drive other than the
/// one it names: ids must be ids, paths must be plain relative paths, and a
/// private publication must carry the cipher tags its snapshot is sealed with.
///
/// Text the owner typed (title, description) is kept exactly as written. It
/// is only ever shown as plain text, so markup in it stays markup.
///
/// A private drive or folder page (version 3) names no snapshot and no root
/// folder: they are in its sealed block, which opens with the page's key.
/// Its [sealed] is set, [rootFolderId] is empty until [opened] fills it in,
/// and its [title] may be empty.
@immutable
class PublicationConfig extends Equatable {
  const PublicationConfig({
    required this.version,
    required this.driveId,
    required this.rootFolderId,
    required this.scope,
    required this.privacy,
    required this.owner,
    this.ownerName,
    this.snapshot,
    this.file,
    this.sealed,
    required this.title,
    required this.description,
    this.fileCount,
    this.license,
    required this.images,
    required this.publishedAt,
    required this.viewer,
    this.names = const [],
    this.defaultView = ExplorerViewMode.list,
  });

  /// The newest `publication.json` version this build reads. A page written for a
  /// newer one shows "This page needs a newer ArDrive".
  static const supportedVersion = 3;

  /// The version a private drive or folder page is written as
  /// (`docs/ArweaveFS.md`, "Private publications").
  static const privatePageVersion = 3;

  /// The version a file page is written as. Drive and folder pages stay at 1,
  /// so the viewers already published can still open new ones; a file page
  /// needs a viewer that knows the file scope, and version 2 says so.
  static const fileScopeVersion = 2;

  final int version;
  final String driveId;
  final String rootFolderId;
  final PublicationScope scope;

  /// `public` or `private` ([DrivePrivacyTag]).
  final String privacy;

  /// The address the drive and its snapshot belong to. The importer refuses a
  /// snapshot uploaded by anyone else.
  final String owner;

  /// The name the owner chose to be shown by, if any. Typed, like the title,
  /// so it is a claim and not a proof: the page shows [owner] beside it.
  final String? ownerName;

  /// The drive state the page is built from. A drive or folder page always
  /// has one; a file page never does.
  final PublicationSnapshot? snapshot;

  /// The one file a file page shows; null for a drive or folder page.
  final PublicationFile? file;

  /// A private drive or folder page's sealed part; null for every other page.
  final PublicationSealed? sealed;

  /// What the owner chose to show. Never empty, except on a private page,
  /// which shows "Private page" for an empty one.
  final String title;
  final String description;

  /// How many files it lists, as its publisher counted them; absent from
  /// publications written by hand.
  final int? fileCount;

  /// A licence the owner set for everything in it, shown in its byline.
  final PublicationLicense? license;
  final PublicationImages images;
  final DateTime? publishedAt;
  final PublicationViewer? viewer;

  /// The literal names pointing at this version when it was published
  /// (`blog_acme`): a hint, checked before it is shown (docs/NAMES.md).
  final List<String> names;

  /// How visitors first see the page: the gallery when the owner chose it,
  /// the list otherwise, which includes every page published before the
  /// choice existed. A visitor's own choice on their device wins.
  final ExplorerViewMode defaultView;

  bool get isPrivate => privacy == DrivePrivacyTag.private;

  /// Whether this is a private drive or folder page, which opens with its
  /// own key (version 3).
  bool get isSealed => sealed != null;

  /// This private page once its sealed block has opened, which names the
  /// drive's root folder.
  PublicationConfig opened({required String rootFolderId}) => PublicationConfig(
        version: version,
        driveId: driveId,
        rootFolderId: rootFolderId,
        scope: scope,
        privacy: privacy,
        owner: owner,
        ownerName: ownerName,
        snapshot: snapshot,
        file: file,
        sealed: sealed,
        title: title,
        description: description,
        fileCount: fileCount,
        license: license,
        images: images,
        publishedAt: publishedAt,
        viewer: viewer,
        names: names,
        defaultView: defaultView,
      );

  /// The folder the publication opens at: the drive's root, or the published
  /// folder.
  String get scopeRootFolderId => switch (scope) {
        PublicationDriveScope() => rootFolderId,
        PublicationFolderScope(:final folderId) => folderId,
        PublicationFileScope() => rootFolderId,
      };

  /// Parses `publication.json`'s text. Throws [PublicationConfigException].
  static PublicationConfig parse(String source) {
    final Object? decoded;
    try {
      decoded = json.decode(source);
    } on FormatException catch (e) {
      throw PublicationConfigException.invalid('not JSON: ${e.message}');
    } catch (e) {
      throw PublicationConfigException.invalid('unreadable: ${e.runtimeType}');
    }
    if (decoded is! Map<String, dynamic>) {
      throw PublicationConfigException.invalid('not a JSON object');
    }
    if (decoded['version'] == privatePageVersion &&
        utf8.encode(source).length > maxPublicationJsonBytes) {
      throw PublicationConfigException.invalid(
          'a version 3 publication.json is at most 64 KiB');
    }
    try {
      return PublicationConfig.fromJson(decoded);
    } on PublicationConfigException {
      rethrow;
    } catch (e) {
      // On the web, a JSON array is converted when it is first read, and
      // recursively: one nested deep enough overflows the stack here. Any
      // such failure is a page that can't be opened, never a page left
      // loading.
      throw PublicationConfigException.invalid('unreadable: ${e.runtimeType}');
    }
  }

  /// Throws [PublicationConfigException].
  factory PublicationConfig.fromJson(Map<String, dynamic> json) {
    // The version first: a newer page may have changed any other field, and
    // "needs a newer ArDrive" is the true answer even when the rest would not
    // parse here.
    final version = json['version'];
    if (version is! int || version < 1) {
      throw PublicationConfigException.invalid(
          'version must be a positive integer');
    }
    if (version > supportedVersion) {
      throw PublicationConfigException.unsupportedVersion(version);
    }

    final privacy = _string(json, 'privacy');
    if (privacy != DrivePrivacyTag.public &&
        privacy != DrivePrivacyTag.private) {
      throw PublicationConfigException.invalid(
          'privacy must be "public" or "private"');
    }

    if (version == privatePageVersion) {
      return PublicationConfig._privatePage(json);
    }

    final scope = PublicationScope._fromJson(_map(json, 'scope'));
    PublicationSnapshot? snapshot;
    PublicationFile? file;
    if (scope is PublicationFileScope) {
      // A file page shows one file, read from its own transactions: there is
      // no drive state to import, so a snapshot here is a page built wrong.
      if (version < fileScopeVersion) {
        throw PublicationConfigException.invalid(
            'a file page is version $fileScopeVersion or later');
      }
      if (json['snapshot'] != null) {
        throw PublicationConfigException.invalid('a file page has no snapshot');
      }
      file = PublicationFile._fromJson(_map(json, 'file'), privacy: privacy);
    } else {
      snapshot = PublicationSnapshot._fromJson(_map(json, 'snapshot'));
      final sealed = snapshot.tags.containsKey(EntityTag.cipher) &&
          snapshot.tags.containsKey(EntityTag.cipherIv);
      final anyCipherTag = snapshot.tags.containsKey(EntityTag.cipher) ||
          snapshot.tags.containsKey(EntityTag.cipherIv);
      if (privacy == DrivePrivacyTag.private && !sealed) {
        throw PublicationConfigException.invalid(
            'a private publication needs the snapshot\'s Cipher and Cipher-IV tags');
      }
      if (privacy == DrivePrivacyTag.public && anyCipherTag) {
        throw PublicationConfigException.invalid(
            'a public publication\'s snapshot cannot carry cipher tags');
      }
    }

    final title = _string(json, 'title').trim();
    if (title.isEmpty) {
      throw PublicationConfigException.invalid('title is empty');
    }

    return PublicationConfig(
      version: version,
      driveId: _id(json, 'driveId'),
      rootFolderId: _id(json, 'rootFolderId'),
      scope: scope,
      privacy: privacy,
      owner: _address(json, 'owner'),
      ownerName: _nonEmpty(_optionalString(json, 'ownerName')),
      snapshot: snapshot,
      file: file,
      title: title,
      description: _optionalString(json, 'description') ?? '',
      fileCount: switch (json['fileCount']) {
        null => null,
        final int count when count >= 0 => count,
        _ => throw PublicationConfigException.invalid(
            'fileCount must be a non-negative integer'),
      },
      license: PublicationLicense._fromJson(json['license']),
      images: PublicationImages._fromJson(json['images']),
      publishedAt: _optionalDate(json, 'publishedAt'),
      viewer: PublicationViewer._fromJson(json['viewer']),
      names: [
        if (json['names'] is List)
          for (final name in json['names'] as List)
            if (name is String && name.isNotEmpty) name,
      ],
      defaultView: _defaultView(json),
    );
  }

  /// A private drive or folder page: the spec's checks (`readPrivatePublication`)
  /// and then the fields every page shares, read as for version 1.
  factory PublicationConfig._privatePage(Map<String, dynamic> json) {
    try {
      readPrivatePublication(json);
    } on SealError catch (e) {
      throw PublicationConfigException.invalid(e.message);
    }
    final scope = PublicationScope._fromJson(_map(json, 'scope'));
    if (scope is PublicationFileScope) {
      throw PublicationConfigException.invalid(
          'a version 3 page is a drive or folder page');
    }
    final sealed = _map(json, 'sealed');
    return PublicationConfig(
      version: privatePageVersion,
      driveId: _id(json, 'driveId'),
      rootFolderId: '',
      scope: scope,
      privacy: DrivePrivacyTag.private,
      owner: _address(json, 'owner'),
      ownerName: _nonEmpty(_optionalString(json, 'ownerName')),
      sealed: PublicationSealed(
        publicationId: _id(json, 'publicationId'),
        path: _relativePath(sealed, 'path', where: 'sealed'),
        txId: _address(sealed, 'txId', where: 'sealed'),
        settings: json,
      ),
      title: _string(json, 'title').trim(),
      description: _optionalString(json, 'description') ?? '',
      license: PublicationLicense._fromJson(json['license']),
      images: PublicationImages._fromJson(json['images']),
      publishedAt: _optionalDate(json, 'publishedAt'),
      viewer: PublicationViewer._fromJson(json['viewer']),
      names: [
        if (json['names'] is List)
          for (final name in json['names'] as List)
            if (name is String && name.isNotEmpty) name,
      ],
      defaultView: _defaultView(json),
    );
  }

  @override
  List<Object?> get props => [
        version,
        driveId,
        rootFolderId,
        scope,
        privacy,
        owner,
        ownerName,
        snapshot,
        file,
        sealed,
        title,
        description,
        fileCount,
        license,
        images,
        publishedAt,
        viewer,
        names,
        defaultView,
      ];
}

/// What a publication shows: a whole drive, one folder and what is under it,
/// or one file.
@immutable
sealed class PublicationScope extends Equatable {
  const PublicationScope();

  /// The folder a folder page shows; null for the others.
  String? get folderIdOrNull => switch (this) {
        PublicationFolderScope(:final folderId) => folderId,
        _ => null,
      };

  /// The file a file page shows; null for the others.
  String? get fileIdOrNull => switch (this) {
        PublicationFileScope(:final fileId) => fileId,
        _ => null,
      };

  static PublicationScope _fromJson(Map<String, dynamic> json) {
    switch (json['type']) {
      case 'drive':
        return const PublicationDriveScope();
      case 'folder':
        return PublicationFolderScope(_id(json, 'folderId', where: 'scope'));
      case 'file':
        return PublicationFileScope(_id(json, 'fileId', where: 'scope'));
      default:
        throw PublicationConfigException.invalid(
            'scope.type must be "drive", "folder" or "file"');
    }
  }
}

class PublicationDriveScope extends PublicationScope {
  const PublicationDriveScope();

  @override
  List<Object?> get props => const [];
}

class PublicationFolderScope extends PublicationScope {
  const PublicationFolderScope(this.folderId);

  final String folderId;

  @override
  List<Object?> get props => [folderId];
}

/// One file, shown as its share page shows it.
class PublicationFileScope extends PublicationScope {
  const PublicationFileScope(this.fileId);

  final String fileId;

  @override
  List<Object?> get props => [fileId];
}

/// A private page's sealed part: where it is, and the settings it is bound
/// to, which `Sealing.openPage` reads again with the key.
@immutable
class PublicationSealed extends Equatable {
  const PublicationSealed({
    required this.publicationId,
    required this.path,
    required this.txId,
    required this.settings,
  });

  /// The `Publication-Id`: the slots and the sealed block are bound to it.
  final String publicationId;

  /// Where the sealed block is in the page's manifest.
  final String path;

  /// The sealed block's own transaction, whose signer must be the owner.
  final String txId;

  /// `publication.json` as it was read.
  final Map<String, dynamic> settings;

  @override
  List<Object?> get props => [publicationId, path, txId];
}

/// The file a file page shows, at the version it was published with.
///
/// Only what is already public goes here. Its transactions and owner are tags
/// anyone can read. A public file's name, size and type are in its metadata in
/// the clear; a private file's are encrypted there, and are never written
/// here: the page reads them by decrypting the metadata with the key in its
/// link. A private file carries the cipher of its data instead, which is not
/// secret.
@immutable
class PublicationFile extends Equatable {
  const PublicationFile({
    required this.dataTxId,
    required this.metadataTxId,
    this.name,
    this.size,
    this.contentType,
    this.cipher,
    this.cipherIv,
  });

  final String dataTxId;
  final String metadataTxId;
  final String? name;
  final int? size;
  final String? contentType;
  final String? cipher;
  final String? cipherIv;

  factory PublicationFile._fromJson(
    Map<String, dynamic> json, {
    required String privacy,
  }) {
    final file = PublicationFile(
      dataTxId: _address(json, 'dataTxId', where: 'file'),
      metadataTxId: _address(json, 'metadataTxId', where: 'file'),
      name: _optionalString(json, 'name'),
      size: switch (json['size']) {
        null => null,
        final int size when size >= 0 => size,
        _ => throw PublicationConfigException.invalid(
            'file.size must be a non-negative integer'),
      },
      contentType: _optionalString(json, 'contentType'),
      cipher: _optionalString(json, 'cipher'),
      cipherIv: _optionalString(json, 'cipherIv'),
    );
    if (privacy == DrivePrivacyTag.private) {
      if (file.cipher == null || file.cipherIv == null) {
        throw PublicationConfigException.invalid(
            'a private file page needs the file\'s cipher and cipherIv');
      }
      if (file.name != null || file.size != null || file.contentType != null) {
        throw PublicationConfigException.invalid(
            'a private file page cannot carry the file\'s name, size or type');
      }
    } else if (file.cipher != null || file.cipherIv != null) {
      throw PublicationConfigException.invalid(
          'a public file page cannot carry cipher fields');
    }
    return file;
  }

  @override
  List<Object?> get props =>
      [dataTxId, metadataTxId, name, size, contentType, cipher, cipherIv];
}

/// The drive state artifact a publication is built from, and the tags the
/// importer would otherwise read from GraphQL.
@immutable
class PublicationSnapshot extends Equatable {
  const PublicationSnapshot({
    required this.path,
    required this.txId,
    required this.tags,
  });

  /// Where the artifact is in the page's manifest.
  final String path;

  /// The artifact's own transaction, which its tags and owner belong to.
  final String txId;
  final Map<String, String> tags;

  factory PublicationSnapshot._fromJson(Map<String, dynamic> json) {
    final rawTags = json['tags'];
    if (rawTags is! Map<String, dynamic>) {
      throw PublicationConfigException.invalid(
          'snapshot.tags must be an object');
    }
    final tags = <String, String>{};
    for (final entry in rawTags.entries) {
      final value = entry.value;
      if (value is! String) {
        throw PublicationConfigException.invalid(
            'snapshot.tags.${entry.key} must be a string');
      }
      tags[entry.key] = value;
    }
    return PublicationSnapshot(
      path: _relativePath(json, 'path', where: 'snapshot'),
      txId: _address(json, 'txId', where: 'snapshot'),
      tags: Map.unmodifiable(tags),
    );
  }

  @override
  List<Object?> get props => [path, txId, tags];
}

/// The page's images, each a path in the page's manifest, or null when the
/// owner did not set one.
@immutable
class PublicationImages extends Equatable {
  const PublicationImages({this.icon, this.social, this.cover});

  final String? icon;
  final String? social;
  final String? cover;

  factory PublicationImages._fromJson(Object? json) {
    if (json == null) return const PublicationImages();
    if (json is! Map<String, dynamic>) {
      throw PublicationConfigException.invalid('images must be an object');
    }
    String? image(String key) =>
        json[key] == null ? null : _relativePath(json, key, where: 'images');
    return PublicationImages(
      icon: image('icon'),
      social: image('social'),
      cover: image('cover'),
    );
  }

  @override
  List<Object?> get props => [icon, social, cover];
}

/// The ArDrive release the page was published to run, for the record.
/// A licence for a whole publication: what to call it and the transaction
/// that defines it.
@immutable
class PublicationLicense extends Equatable {
  const PublicationLicense({
    required this.name,
    required this.shortName,
    required this.definitionTxId,
    this.params = const {},
  });

  final String name;
  final String shortName;
  final String definitionTxId;

  /// A UDL's terms, by tag name (`License-Fee`, `Commercial-Use`...).
  final Map<String, String> params;

  static PublicationLicense? _fromJson(Object? json) {
    if (json == null) return null;
    if (json is! Map<String, dynamic>) {
      throw PublicationConfigException.invalid('license must be an object');
    }
    return PublicationLicense(
      name: _string(json, 'name', where: 'license'),
      shortName: _string(json, 'shortName', where: 'license'),
      definitionTxId: _address(json, 'definitionTxId', where: 'license'),
      params: switch (json['params']) {
        null => const {},
        final Map<String, dynamic> params
            when params.values.every((v) => v is String) =>
          params.cast<String, String>(),
        _ => throw PublicationConfigException.invalid(
            'license.params must map names to strings'),
      },
    );
  }

  @override
  List<Object?> get props => [name, shortName, definitionTxId, params];
}

@immutable
class PublicationViewer extends Equatable {
  const PublicationViewer({required this.release, required this.manifest});

  final String release;
  final String manifest;

  static PublicationViewer? _fromJson(Object? json) {
    if (json == null) return null;
    if (json is! Map<String, dynamic>) {
      throw PublicationConfigException.invalid('viewer must be an object');
    }
    return PublicationViewer(
      release: _string(json, 'release', where: 'viewer'),
      manifest: _address(json, 'manifest', where: 'viewer'),
    );
  }

  @override
  List<Object?> get props => [release, manifest];
}

enum PublicationConfigError {
  /// Missing, malformed or unsafe: "This page can't be opened".
  invalid,

  /// Written for a newer viewer: "This page needs a newer ArDrive".
  unsupportedVersion,
}

class PublicationConfigException implements Exception {
  const PublicationConfigException._(this.error, this.message);

  PublicationConfigException.invalid(String message)
      : this._(PublicationConfigError.invalid, message);

  PublicationConfigException.unsupportedVersion(int version)
      : this._(
          PublicationConfigError.unsupportedVersion,
          'publication.json version $version is newer than the '
          '${PublicationConfig.supportedVersion} this viewer reads',
        );

  final PublicationConfigError error;
  final String message;

  @override
  String toString() => 'PublicationConfigException($error): $message';
}

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// A transaction id or an Arweave address: 43 base64url characters.
final _base64Url43 = RegExp(r'^[A-Za-z0-9_-]{43}$');

String _field(String key, String? where) => where == null ? key : '$where.$key';

Map<String, dynamic> _map(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! Map<String, dynamic>) {
    throw PublicationConfigException.invalid('$key must be an object');
  }
  return value;
}

String _string(Map<String, dynamic> json, String key, {String? where}) {
  final value = json[key];
  if (value is! String) {
    throw PublicationConfigException.invalid(
        '${_field(key, where)} must be a string');
  }
  return value;
}

String? _optionalString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value == null) return null;
  if (value is! String) {
    throw PublicationConfigException.invalid('$key must be a string');
  }
  return value;
}

String _id(Map<String, dynamic> json, String key, {String? where}) {
  final value = _string(json, key, where: where);
  if (!_uuid.hasMatch(value)) {
    throw PublicationConfigException.invalid(
        '${_field(key, where)} is not an ArFS id');
  }
  return value;
}

String _address(Map<String, dynamic> json, String key, {String? where}) {
  final value = _string(json, key, where: where);
  if (!_base64Url43.hasMatch(value)) {
    throw PublicationConfigException.invalid(
        '${_field(key, where)} is not a 43-character Arweave id');
  }
  return value;
}

String _relativePath(Map<String, dynamic> json, String key, {String? where}) {
  final value = _string(json, key, where: where);
  if (!isPlainRelativePath(value)) {
    throw PublicationConfigException.invalid(
        '${_field(key, where)} must be a path inside the page');
  }
  return value;
}

/// `defaultView`: the gallery or columns only for the exact values `gallery`
/// and `columns`. Absent, `list` and anything a newer writer might put there
/// read as the list, so a page is never refused for it.
ExplorerViewMode _defaultView(Map<String, dynamic> json) =>
    switch (json['defaultView']) {
      'gallery' => ExplorerViewMode.gallery,
      'columns' => ExplorerViewMode.columns,
      _ => ExplorerViewMode.list,
    };

DateTime? _optionalDate(Map<String, dynamic> json, String key) {
  final value = _optionalString(json, key);
  if (value == null) return null;
  final date = DateTime.tryParse(value);
  if (date == null) {
    throw PublicationConfigException.invalid('$key is not an ISO 8601 date');
  }
  return date.toUtc();
}

String? _nonEmpty(String? text) {
  final trimmed = text?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}
