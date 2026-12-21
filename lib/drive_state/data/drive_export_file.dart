import 'dart:convert';
import 'dart:typed_data';
import 'dart:math' show max;

import 'package:ardrive/drive_state/data/drive_state_discovery.dart';
import 'package:ardrive/drive_state/domain/drive_state_format_version.dart';
import 'package:ardrive/drive_state_sqlite/artifact_sink.dart';
import 'package:ardrive/manifests/domain/entities/manifest.dart';
import 'package:ardrive/models/models.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:csv/csv.dart';

/// What a file handed to Import is, worked out from its bytes alone
/// (`docs/drive-state/ITEM_LOCATIONS.md` §6).
///
/// Three things are supported, and nothing about the file name or a question
/// to the person decides between them:
///
///  * a **drive export**, a SQLite file: the public one is the drive state
///    artifact itself and has a `meta` table; the private one is a wrapper
///    with a single `sealed` table;
///  * an Arweave path **manifest**, a JSON file;
///  * anything else is [UnsupportedImportFile], with the reason.
sealed class ImportFile {
  const ImportFile();
}

/// A drive export, ready for `DriveStateImporter.import`.
final class DriveExportFile extends ImportFile {
  const DriveExportFile({
    required this.driveId,
    required this.ownerAddress,
    required this.isPrivate,
    required this.candidate,
    required this.body,
  });

  final String driveId;

  /// The address the file says owns the drive. A claim: the importer checks
  /// it against the owner the chain gives the drive.
  final String ownerAddress;

  /// A private export is sealed under the drive key and authenticated by it;
  /// a public one carries no proof of anything.
  final bool isPrivate;

  /// What the importer reads the tags from. [DriveStateArtifactCandidate.txId]
  /// is [fileImportTxId], never a transaction.
  final DriveStateArtifactCandidate candidate;

  /// The body the importer expects: the sealed bytes for a private export, the
  /// SQLite file itself for a public one (the envelope reads a plain SQLite
  /// body as well as a gzip stream).
  final Uint8List body;

  /// A public export can't be checked, so it must not move the drive's sync
  /// watermark. A private one is authenticated by GCM and may.
  bool get advancesWatermark => isPrivate;
}

final class ManifestImportFile extends ImportFile {
  const ManifestImportFile(this.manifest);

  final Manifest manifest;
}

enum UnsupportedImportReason {
  /// No bytes at all.
  empty,

  /// Not one of the file types Import reads.
  notSupported,

  /// Looks like a drive export, but can't be read.
  corrupt,

  /// A drive export from a newer version of ArDrive.
  newerVersion,
}

final class UnsupportedImportFile extends ImportFile {
  const UnsupportedImportFile(this.reason);

  final UnsupportedImportReason reason;
}

/// The id a file import gives its candidate.
///
/// A transaction id is 43 characters of base64url, which has no `:`, so this
/// can never equal a real artifact's id. That keeps the record of an import
/// (`drives.importedArtifactTxId`, written only for a private export) from
/// ever matching, and so from ever suppressing, a published artifact in
/// `DriveStateImporter.hasAlreadyImported`.
String fileImportTxId(String driveId) => 'file-import:$driveId';

const _sealedSql =
    'CREATE TABLE sealed (owner TEXT NOT NULL, tags TEXT NOT NULL, '
    'body BLOB NOT NULL)';

int _readCounter = 0;

/// Works out what [bytes] is. Never throws.
///
/// A SQLite file is attached to [driveDao]'s database under a name of its own
/// to read its table list and, for a drive export, its one `meta` or `sealed`
/// row: the way the importer opens an artifact. Nothing is written.
Future<ImportFile> detectImportFile(
  Uint8List bytes, {
  required DriveDao driveDao,
  ArtifactPlace place = const ArtifactPlace.appDatabase(),
}) async {
  if (bytes.isEmpty) {
    return const UnsupportedImportFile(UnsupportedImportReason.empty);
  }

  try {
    if (_isSqlite(bytes)) {
      return await _readSqlite(bytes, driveDao: driveDao, place: place);
    }
    final manifest = _readManifest(bytes);
    if (manifest is ManifestImportFile) return manifest;
    return _readCsv(bytes) ?? manifest;
  } catch (_) {
    return const UnsupportedImportFile(UnsupportedImportReason.corrupt);
  }
}

bool _isSqlite(Uint8List bytes) {
  final header = ascii.encode('SQLite format 3');
  if (bytes.length < header.length + 1) return false;
  for (var i = 0; i < header.length; i++) {
    if (bytes[i] != header[i]) return false;
  }
  return bytes[header.length] == 0;
}

/// The spreadsheet Export drive writes, read as the manifest it amounts to:
/// each row's `Path`, less its first part (the drive's own name), points at
/// its `Data Transaction ID`. Null for anything else, including a CSV without
/// those two columns or without a row.
ManifestImportFile? _readCsv(Uint8List bytes) {
  final String text;
  try {
    text = utf8.decode(bytes);
  } catch (_) {
    return null;
  }
  final rows = const CsvToListConverter(shouldParseNumbers: false, eol: '\n')
      .convert(text.replaceAll('\r\n', '\n'));
  if (rows.length < 2) return null;
  final header = [for (final cell in rows.first) '$cell'.trim()];
  final pathAt = header.indexOf('Path');
  final idAt = header.indexOf('Data Transaction ID');
  if (pathAt < 0 || idAt < 0) return null;

  final paths = <String, Map<String, dynamic>>{};
  for (final row in rows.skip(1)) {
    if (row.length <= max(pathAt, idAt)) continue;
    final id = '${row[idAt]}'.trim();
    final parts = '${row[pathAt]}'.split('/');
    if (!_txIdPattern.hasMatch(id) || parts.length < 2) continue;
    final path = parts.skip(1).join('/');
    if (path.isEmpty) continue;
    paths.putIfAbsent(path, () => {'id': id});
  }
  if (paths.isEmpty) return null;
  try {
    return ManifestImportFile(Manifest.fromJson({
      'manifest': 'arweave/paths',
      'version': '0.2.0',
      'paths': paths,
    }));
  } catch (_) {
    return null;
  }
}

final _txIdPattern = RegExp(r'^[A-Za-z0-9_-]{43}$');

ImportFile _readManifest(Uint8List bytes) {
  const unsupported =
      UnsupportedImportFile(UnsupportedImportReason.notSupported);
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(bytes));
  } catch (_) {
    return unsupported;
  }
  if (json is! Map<String, dynamic> ||
      json['manifest'] is! String ||
      json['version'] is! String ||
      json['paths'] is! Map<String, dynamic>) {
    return unsupported;
  }
  final paths = json['paths'] as Map<String, dynamic>;
  // Every path is an object with a transaction id, as the import reads them.
  for (final entry in paths.values) {
    if (entry is! Map<String, dynamic> || entry['id'] is! String) {
      return unsupported;
    }
  }
  try {
    return ManifestImportFile(Manifest.fromJson(json));
  } catch (_) {
    return unsupported;
  }
}

Future<ImportFile> _readSqlite(
  Uint8List bytes, {
  required DriveDao driveDao,
  required ArtifactPlace place,
}) async {
  const corrupt = UnsupportedImportFile(UnsupportedImportReason.corrupt);
  if (!place.supported) {
    return const UnsupportedImportFile(UnsupportedImportReason.notSupported);
  }

  final alias = 'import_probe_${_readCounter++}';
  final source = await place.createSource(alias, bytes);
  try {
    try {
      await driveDao
          .customStatement('ATTACH DATABASE ? AS $alias', [source.path]);
    } catch (_) {
      return corrupt;
    }
    try {
      final master = await driveDao
          .customSelect(
            "SELECT name, sql FROM $alias.sqlite_master WHERE type = 'table' "
            "AND name NOT LIKE 'sqlite_%'",
          )
          .get();
      final tables = {
        for (final row in master)
          row.read<String>('name'): row.read<String?>('sql') ?? '',
      };

      if (tables.containsKey('meta')) {
        return await _readPublic(bytes, driveDao, alias);
      }
      if (tables.length == 1 &&
          tables.containsKey('sealed') &&
          _squash(tables['sealed']!) == _sealedSql) {
        return await _readPrivate(driveDao, alias);
      }
      return const UnsupportedImportFile(UnsupportedImportReason.notSupported);
    } catch (_) {
      // A file with the SQLite header whose pages can't be read.
      return corrupt;
    } finally {
      await driveDao.customSelect('DETACH DATABASE $alias').get();
    }
  } finally {
    await source.dispose();
  }
}

String _squash(String sql) => sql.replaceAll(RegExp(r'\s+'), ' ').trim();

Future<ImportFile> _readPublic(
  Uint8List bytes,
  DriveDao driveDao,
  String alias,
) async {
  const corrupt = UnsupportedImportFile(UnsupportedImportReason.corrupt);
  final rows = await driveDao
      .customSelect(
        'SELECT version, driveId, ownerAddress, privacy, blockStart, '
        'blockEnd, entityCount FROM $alias.meta',
      )
      .get();
  if (rows.length != 1) return corrupt;

  final meta = rows.single.data;
  final version = meta['version'];
  final driveId = meta['driveId'];
  final owner = meta['ownerAddress'];
  final privacy = meta['privacy'];
  final blockStart = meta['blockStart'];
  final blockEnd = meta['blockEnd'];
  final entityCount = meta['entityCount'];

  if (version is! String ||
      driveId is! String ||
      owner is! String ||
      privacy is! String ||
      blockStart is! int ||
      blockEnd is! int ||
      entityCount is! int ||
      driveId.isEmpty ||
      owner.isEmpty) {
    return corrupt;
  }

  final parsed = DriveStateFormatVersion.tryParse(version);
  if (parsed == null) return corrupt;
  if (parsed.isNewerThanThisBuild) {
    return const UnsupportedImportFile(UnsupportedImportReason.newerVersion);
  }

  // A private drive's export is always sealed: an open one saying otherwise
  // is not something this app makes.
  if (privacy != DrivePrivacyTag.public) return corrupt;

  // The tags a published artifact carries, with the same names.
  return DriveExportFile(
    driveId: driveId,
    ownerAddress: owner,
    isPrivate: false,
    candidate: DriveStateArtifactCandidate(
      txId: fileImportTxId(driveId),
      ownerAddress: owner,
      tags: {
        EntityTag.entityType: EntityTypeTag.driveState,
        EntityTag.driveId: driveId,
        EntityTag.stateVersion: version,
        EntityTag.blockStart: '$blockStart',
        EntityTag.blockEnd: '$blockEnd',
        EntityTag.entityCount: '$entityCount',
      },
    ),
    body: bytes,
  );
}

Future<ImportFile> _readPrivate(DriveDao driveDao, String alias) async {
  const corrupt = UnsupportedImportFile(UnsupportedImportReason.corrupt);
  final rows = await driveDao
      .customSelect('SELECT owner, tags, body FROM $alias.sealed')
      .get();
  if (rows.length != 1) return corrupt;

  final data = rows.single.data;
  final owner = data['owner'];
  final tagsJson = data['tags'];
  final body = data['body'];
  if (owner is! String || owner.isEmpty || tagsJson is! String) return corrupt;
  if (body is! Uint8List || body.isEmpty) return corrupt;

  final decoded = jsonDecode(tagsJson);
  if (decoded is! Map<String, dynamic>) return corrupt;
  final tags = <String, String>{
    for (final entry in decoded.entries)
      if (entry.value != null) entry.key: '${entry.value}',
  };

  final driveId = tags[EntityTag.driveId];
  if (driveId == null || driveId.isEmpty) return corrupt;
  // Sealed means a cipher: both tags, or the file is not what it says.
  if (tags[EntityTag.cipher] == null || tags[EntityTag.cipherIv] == null) {
    return corrupt;
  }

  final version = DriveStateFormatVersion.tryParse(
    tags[EntityTag.stateVersion],
  );
  if (version == null) return corrupt;
  if (version.isNewerThanThisBuild) {
    return const UnsupportedImportFile(UnsupportedImportReason.newerVersion);
  }

  return DriveExportFile(
    driveId: driveId,
    ownerAddress: owner,
    isPrivate: true,
    candidate: DriveStateArtifactCandidate(
      txId: fileImportTxId(driveId),
      ownerAddress: owner,
      tags: tags,
    ),
    body: body,
  );
}
