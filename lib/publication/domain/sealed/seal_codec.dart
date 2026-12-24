import 'dart:convert';
import 'dart:typed_data';

import 'sealing_platform_vm.dart'
    if (dart.library.html) 'sealing_platform_web.dart' as platform;

/// The formats of a private drive or folder page (publication.json version
/// 3): what is checked, bound and spelled, with no cryptography. The
/// encryption is in `sealing.dart`.
///
/// This is a port of `tool/publication/seal.mjs`, the reference, and is held
/// to it by `test/publication/fixtures/sealed/vectors.json`. Spec:
/// docs/ArweaveFS.md, "Private publications".

/// The publication.json version of a private drive or folder page.
const privatePublicationVersion = 3;

/// The version of the sealed block's JSON, inside the encryption.
const sealedVersion = 1;

const sealCipher = 'AES256-GCM';

/// Argon2id settings: memory [m] in KiB, passes [t], lanes [p].
class Argon2Settings {
  const Argon2Settings({required this.m, required this.t, required this.p});

  final int m;
  final int t;
  final int p;
}

/// What a writer uses until the speed test says otherwise.
const argon2Defaults = Argon2Settings(m: 65536, t: 3, p: 1);

/// A reader never runs a password slot outside these bounds: a page could
/// otherwise ask a visitor's browser for gigabytes. Inclusive.
const argon2MemoryBounds = (8192, 131072);
const argon2PassesBounds = (1, 6);
const argon2LanesBounds = (1, 4);
const argon2SaltBytesBounds = (16, 64);

/// The sealed block is padded to a multiple of this many bytes, so the
/// sealed part's size does not give the file count away.
const sealedPadUnit = 4096;

/// A reader refuses a version 3 publication.json larger than this.
const maxPublicationJsonBytes = 65536;

/// A reader refuses a sealed part larger than this, before decrypting it.
const maxSealedBytes = 32 * 1024 * 1024;

/// The ciphers whose IV a reader checks; any other is ignored and looked up
/// as usual.
const knownDataCiphers = ['AES256-GCM', 'AES256-CTR'];

/// A reader looks at this many entries of `slots`, and no more.
const maxSlots = 8;

const keyBytes = 32;
const ivBytes = 12;
const tagBytes = 16;

const slotAadPrefix = 'ArDrive publication slot v1|';
String sealedAadPrefix(Object version) =>
    'ArDrive publication sealed v$version|';
const ownerInfoPrefix = 'ArDrive publication owner v1|';

enum SealErrorCode {
  /// Malformed: the page or block breaks the format.
  invalid,

  /// Well formed, but what was given doesn't open it.
  noMatch,

  /// A password slot asks for work outside the bounds.
  outOfBounds,
}

class SealError implements Exception {
  const SealError(this.code, this.message);

  final SealErrorCode code;
  final String message;

  @override
  String toString() => 'SealError(${code.name}): $message';
}

Never _invalid(String message) =>
    throw SealError(SealErrorCode.invalid, message);

void _need(bool condition, String message) {
  if (!condition) _invalid(message);
}

/// base64url without padding, as ArFS writes keys and IVs.
String b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

final _b64uText = RegExp(r'^[A-Za-z0-9_-]*$');

/// [text] as bytes, refusing anything but the one canonical spelling, and
/// any length but [bytes] when given.
Uint8List fromB64u(Object? text, {int? bytes, required String what}) {
  if (text is! String || !_b64uText.hasMatch(text)) {
    _invalid('$what is not base64url');
  }
  final Uint8List out;
  try {
    out = base64Url.decode(base64Url.normalize(text));
  } on FormatException {
    _invalid('$what is not base64url');
  }
  if (bytes != null && out.length != bytes) {
    _invalid('$what must be $bytes bytes');
  }
  if (b64u(out) != text) _invalid('$what is not canonical base64url');
  return out;
}

/// Sorted keys at every depth, no whitespace: one byte string per value.
/// Numbers must be whole; this format has no others.
String canonicalJson(Object? value) {
  if (value is List) return '[${value.map(canonicalJson).join(',')}]';
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(value[k])}').join(',')}}';
  }
  if (value is double) {
    final whole = _wholeNumber(value);
    if (whole == null) {
      throw ArgumentError.value(
          value, 'value', 'canonical JSON has no fractions');
    }
    return '$whole';
  }
  return jsonEncode(value);
}

/// A JSON number that is a whole number, as JavaScript's Number.isInteger
/// sees it: 3 and 3.0 are both 3.
int? _wholeNumber(Object? value) {
  if (value is int) return value;
  if (value is double && value.isFinite && value == value.truncateToDouble()) {
    return value.toInt();
  }
  return null;
}

void checkArgon2Settings(Object? m, Object? t, Object? p) {
  for (final (name, value, (lo, hi)) in [
    ('m', m, argon2MemoryBounds),
    ('t', t, argon2PassesBounds),
    ('p', p, argon2LanesBounds),
  ]) {
    final n = _wholeNumber(value);
    if (n == null || n < lo || n > hi) {
      throw SealError(
        SealErrorCode.outOfBounds,
        'argon2id $name=$value is outside $lo..$hi',
      );
    }
  }
}

final _uuid =
    RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
final _txId = RegExp(r'^[A-Za-z0-9_-]{43}$');
final _plainPath = RegExp(r'^[A-Za-z0-9._/-]+$');

bool _isUuid(Object? v) => v is String && _uuid.hasMatch(v);
bool _isTxId(Object? v) => v is String && _txId.hasMatch(v);

/// Letters, digits, '.', '_', '-' and '/'; no leading '/', and no empty,
/// '.' or '..' segment.
bool _isPlainPath(Object? path) =>
    path is String &&
    _plainPath.hasMatch(path) &&
    path.split('/').every((s) => s.isNotEmpty && s != '.' && s != '..');

/// publication.json for a private drive or folder page. Nothing in it is
/// secret: no names, no file count, no keys except wrapped ones.
String buildPrivatePublicationJson({
  required String publicationId,
  required String driveId,
  String? folderId,

  /// Makes the page a private app's (scope `app`), for this folder. Not with
  /// [folderId].
  String? appFolderId,
  required String owner,
  required String sealedTxId,
  required String sealedIv,
  required List<Map<String, Object?>> slots,
  String title = '',
  String? description,
  String? ownerName,
  List<String>? keywords,
  Object? license,
  Map<String, Object?>? images,
  String? publishedAt,
  List<Object?>? names,
  String? defaultView,
  ({String release, String manifest})? viewer,
}) {
  assert(appFolderId == null || folderId == null);
  // An app is opened by a loader of a release of the web app, which it must
  // name.
  if (appFolderId != null && appFolderId.isNotEmpty) {
    _need(
        viewer != null && viewer.release.isNotEmpty && _isTxId(viewer.manifest),
        'an app must name its viewer release and manifest');
  }
  final config = <String, Object?>{
    'version': privatePublicationVersion,
    'publicationId': publicationId,
    'driveId': driveId,
    'scope': appFolderId != null && appFolderId.isNotEmpty
        ? {'type': 'app', 'folderId': appFolderId}
        : folderId != null && folderId.isNotEmpty
            ? {'type': 'folder', 'folderId': folderId}
            : {'type': 'drive'},
    'privacy': 'private',
    'owner': owner,
    if (ownerName != null && ownerName.isNotEmpty) 'ownerName': ownerName,
    'sealed': {
      'path': 'sealed',
      'txId': sealedTxId,
      'cipher': sealCipher,
      'iv': sealedIv,
      'v': sealedVersion,
    },
    'slots': slots,
    'title': title,
    if (description != null && description.isNotEmpty)
      'description': description,
    if (keywords != null && keywords.isNotEmpty) 'keywords': keywords,
    if (license != null) 'license': license,
    if (images != null && images.isNotEmpty) 'images': images,
    if (publishedAt != null && publishedAt.isNotEmpty)
      'publishedAt': publishedAt,
    if (names != null && names.isNotEmpty) 'names': names,
    if (defaultView != null) 'defaultView': defaultView,
    if (viewer != null)
      'viewer': {'release': viewer.release, 'manifest': viewer.manifest},
  };
  return '${const JsonEncoder.withIndent('  ').convert(config)}\n';
}

/// publication.json's text, size-checked and parsed.
Object? parsePublicationText(String text) {
  _need(
    utf8.encode(text).length <= maxPublicationJsonBytes,
    'publication.json is too large',
  );
  try {
    return jsonDecode(text);
  } on FormatException {
    _invalid('publication.json is not JSON');
  }
}

/// The page's scope with only the keys the spec defines.
Map<String, Object?> _scopeOf(Map scope) =>
    scope['type'] == 'folder' || scope['type'] == 'app'
        ? {'type': scope['type'], 'folderId': scope['folderId']}
        : {'type': 'drive'};

/// What the sealed block is bound to, as its associated data: the page's
/// identity and the text everyone sees. A sealed part reused under another
/// drive, owner, scope, title or description does not open.
String sealedAad(Map config) =>
    sealedAadPrefix(_sealedVersionOf(config)) +
    canonicalJson({
      'description': config['description'] ?? '',
      'driveId': config['driveId'],
      'owner': config['owner'],
      'publicationId': config['publicationId'],
      'scope': _scopeOf(config['scope'] as Map),
      'title': config['title'],
    });

/// `sealed.v` of a publication.json: absent is 1.
Object _sealedVersionOf(Map config) {
  final sealed = config['sealed'];
  if (sealed is Map && sealed.containsKey('v')) {
    return _wholeNumber(sealed['v']) ?? sealed['v'] ?? 'null';
  }
  return sealedVersion;
}

class PasswordSlot {
  const PasswordSlot({
    required this.salt,
    required this.settings,
    required this.iv,
    required this.wrapped,
  });

  final Uint8List salt;
  final Argon2Settings settings;
  final Uint8List iv;
  final Uint8List wrapped;
}

class OwnerSlot {
  const OwnerSlot({required this.iv, required this.wrapped});

  final Uint8List iv;
  final Uint8List wrapped;
}

/// A version 3 publication.json a reader has checked.
class PrivatePublication {
  const PrivatePublication({
    required this.config,
    required this.publicationId,
    required this.sealedIv,
    required this.passwordSlots,
    required this.ownerSlots,
  });

  final Map<String, dynamic> config;
  final String publicationId;
  final Uint8List sealedIv;

  /// Every password slot this reader supports, in order, among the first
  /// [maxSlots] entries of `slots`. A slot of an unknown kdf or cipher, or
  /// malformed, or outside the bounds, is skipped and never run. Such a page
  /// still opens by key or by another slot.
  final List<PasswordSlot> passwordSlots;

  /// Every owner slot this reader supports, in order, as for [passwordSlots].
  final List<OwnerSlot> ownerSlots;

  /// The first of [passwordSlots], or null.
  PasswordSlot? get passwordSlot => passwordSlots.firstOrNull;

  /// The first of [ownerSlots], or null.
  OwnerSlot? get ownerSlot => ownerSlots.firstOrNull;
}

/// The reader's checks on a version 3 publication.json, beyond JSON
/// parsing. The first [maxSlots] entries of `slots` are looked at and every
/// slot of a supported type, kdf and cipher is kept, in order; any other, and
/// a password slot that is malformed or outside the bounds, is skipped and
/// never run.
///
/// A page is a drive or folder page, or, with [allowApp], also a private
/// app's. The viewer, which has no loader, never allows one, so it never
/// takes an app for a page.
PrivatePublication readPrivatePublication(
  Object? config, {
  bool allowApp = false,
}) {
  _need(config is Map<String, dynamic>, 'publication.json must be an object');
  config as Map<String, dynamic>;
  _need(config['version'] == privatePublicationVersion, 'version must be 3');
  _need(config['privacy'] == 'private', 'a version 3 page is private');
  _need(_isUuid(config['publicationId']),
      'publicationId must be a lowercase UUID');
  _need(_isUuid(config['driveId']), 'driveId must be a lowercase UUID');
  final scope = config['scope'];
  _need(scope is Map, 'scope must be an object');
  scope as Map;
  if (scope['type'] == 'folder' || (allowApp && scope['type'] == 'app')) {
    _need(
        _isUuid(scope['folderId']), 'scope.folderId must be a lowercase UUID');
  } else {
    _need(
      scope['type'] == 'drive',
      allowApp
          ? 'scope.type must be drive, folder or app'
          : 'scope.type must be drive or folder',
    );
  }
  _need(_isTxId(config['owner']), 'owner must be an Arweave address');
  _need(config['title'] is String, 'title must be a string, and may be empty');
  _need(
    !config.containsKey('description') || config['description'] is String,
    'description must be a string',
  );
  for (final key in ['rootFolderId', 'snapshot', 'file', 'fileCount']) {
    _need(!config.containsKey(key), 'a private page has no $key');
  }

  if (scope['type'] == 'app') {
    final viewer = config['viewer'];
    _need(
      viewer is Map &&
          viewer['release'] is String &&
          (viewer['release'] as String).isNotEmpty &&
          _isTxId(viewer['manifest']),
      'an app must name its viewer release and manifest',
    );
  }

  final sealed = config['sealed'];
  _need(sealed is Map, 'sealed must be an object');
  sealed as Map;
  _need(_isPlainPath(sealed['path']),
      'sealed.path must be a plain relative path');
  _need(_isTxId(sealed['txId']), 'sealed.txId must be a transaction ID');
  _need(sealed['cipher'] == sealCipher, 'sealed.cipher must be $sealCipher');
  final sealedIv = fromB64u(sealed['iv'], bytes: ivBytes, what: 'sealed.iv');
  // The sealed block's format version: absent is 1. A version this reader
  // does not know is refused.
  _need(
    !sealed.containsKey('v') || _wholeNumber(sealed['v']) == sealedVersion,
    'sealed.v must be $sealedVersion',
  );

  final slotList = config['slots'];
  _need(slotList is List, 'slots must be an array');
  final passwordSlots = <PasswordSlot>[];
  final ownerSlots = <OwnerSlot>[];
  for (final slot in (slotList as List).take(maxSlots)) {
    if (slot is! Map) continue;
    try {
      if (slot['type'] == 'password') {
        passwordSlots.add(_readPasswordSlot(slot));
      } else if (slot['type'] == 'owner') {
        ownerSlots.add(_readOwnerSlot(slot));
      }
    } on SealError {
      // Unknown, malformed or out of bounds: skipped, never run.
    }
  }

  return PrivatePublication(
    config: config,
    publicationId: config['publicationId'] as String,
    sealedIv: sealedIv,
    passwordSlots: passwordSlots,
    ownerSlots: ownerSlots,
  );
}

PasswordSlot _readPasswordSlot(Map p) {
  _need(p['kdf'] == 'argon2id' && p['cipher'] == sealCipher,
      'unknown password slot');
  checkArgon2Settings(p['m'], p['t'], p['p']);
  final salt = fromB64u(p['salt'], what: 'slot salt');
  if (salt.length < argon2SaltBytesBounds.$1 ||
      salt.length > argon2SaltBytesBounds.$2) {
    throw const SealError(
        SealErrorCode.outOfBounds, 'a slot salt is 16 to 64 bytes');
  }
  return PasswordSlot(
    salt: salt,
    settings: Argon2Settings(
      m: _wholeNumber(p['m'])!,
      t: _wholeNumber(p['t'])!,
      p: _wholeNumber(p['p'])!,
    ),
    iv: fromB64u(p['iv'], bytes: ivBytes, what: 'slot iv'),
    wrapped: fromB64u(p['wrapped'],
        bytes: keyBytes + tagBytes, what: 'slot wrapped'),
  );
}

OwnerSlot _readOwnerSlot(Map o) {
  _need(o['kdf'] == 'hkdf-sha256' && o['cipher'] == sealCipher,
      'unknown owner slot');
  return OwnerSlot(
    iv: fromB64u(o['iv'], bytes: ivBytes, what: 'slot iv'),
    wrapped: fromB64u(o['wrapped'],
        bytes: keyBytes + tagBytes, what: 'slot wrapped'),
  );
}

/// The catalog: the Drive State artifact of the page's scope, encrypted
/// under its own [key].
class SealedCatalog {
  const SealedCatalog({
    required this.path,
    required this.txId,
    required this.key,
    required this.tags,
  });

  final String path;
  final String txId;
  final Uint8List key;
  final Map<String, String> tags;
}

/// How one data transaction is encrypted.
class SealedCipher {
  const SealedCipher({required this.cipher, this.iv});

  final String cipher;
  final String? iv;
}

/// The decrypted sealed block, checked against its page.
class SealedBlock {
  const SealedBlock({
    required this.json,
    required this.rootFolderId,
    required this.catalog,
    required this.files,
    required this.ciphers,
  });

  final Map<String, dynamic> json;
  final String rootFolderId;
  final SealedCatalog catalog;

  /// File ID to file key. Its length is the page's file count.
  final Map<String, Uint8List> files;

  /// Data or thumbnail transaction ID to its cipher.
  final Map<String, SealedCipher> ciphers;
}

/// Whether two scopes name the same thing. Compared field by field, never
/// by serialising: a hostile block's folderId may be any JSON, a fraction
/// [canonicalJson] refuses or nesting deep enough to overflow it. Each must
/// say its type: a missing or unknown one is no scope at all.
bool _sameScope(Map a, Map b) {
  final type = a['type'];
  if ((type != 'drive' && type != 'folder' && type != 'app') ||
      type != b['type']) {
    return false;
  }
  return type == 'drive' ||
      (_isUuid(a['folderId']) && a['folderId'] == b['folderId']);
}

/// [block] with a `pad` field: ASCII spaces, as many as bring its canonical
/// JSON's UTF-8 length up to the next multiple of [sealedPadUnit] (none when
/// it already is one). A reader ignores `pad`, and a block without one is
/// valid, as older writers wrote.
Map<String, Object?> padSealedBlock(Map<String, Object?> block) {
  final base = utf8.encode(canonicalJson({...block, 'pad': ''})).length;
  final pad = ' ' * ((sealedPadUnit - base % sealedPadUnit) % sealedPadUnit);
  return {...block, 'pad': pad};
}

/// The checks on the decrypted sealed block. It must describe the page it
/// came with.
SealedBlock readSealedBlock(Object? block, Map config) {
  final checked = _checkedBlock(block, config);
  _need((config['scope'] as Map)['type'] != 'app',
      "an app's sealed block is read with readSealedAppBlock");
  return _readDriveBlock(checked, config);
}

/// The block as an object of version 1, for the page's own scope.
Map<String, dynamic> _checkedBlock(Object? block, Map config) {
  _need(block is Map<String, dynamic>, 'the sealed block must be an object');
  block as Map<String, dynamic>;
  _need(block['v'] == sealedVersion, 'sealed v must be 1');
  final scope = block['scope'];
  _need(
    scope is Map && _sameScope(scope, config['scope'] as Map),
    "the sealed scope must be the page's scope",
  );
  return block;
}

SealedBlock _readDriveBlock(Map<String, dynamic> block, Map config) {
  _need(
      _isUuid(block['rootFolderId']), 'rootFolderId must be a lowercase UUID');

  final c = block['catalog'];
  _need(c is Map, 'catalog must be an object');
  c as Map;
  _need(_isPlainPath(c['path']), 'catalog.path must be a plain relative path');
  _need(_isTxId(c['txId']), 'catalog.txId must be a transaction ID');
  final catalogKey = fromB64u(c['key'], bytes: keyBytes, what: 'catalog.key');
  final tags = c['tags'];
  _need(tags is Map && tags.values.every((v) => v is String),
      'catalog.tags values are strings');
  tags as Map;
  _need(tags['Cipher'] == sealCipher, 'catalog.tags.Cipher must be AES256-GCM');
  fromB64u(tags['Cipher-IV'], bytes: ivBytes, what: 'catalog Cipher-IV');

  final files = block['files'];
  _need(files is Map, 'files must be an object');
  final fileKeys = <String, Uint8List>{};
  for (final MapEntry(:key, :value) in (files as Map).entries) {
    _need(_isUuid(key), 'a files key must be a lowercase UUID');
    fileKeys[key as String] =
        fromB64u(value, bytes: keyBytes, what: 'the key of $key');
  }

  final ciphers = block['ciphers'];
  _need(ciphers is Map, 'ciphers must be an object');
  final dataCiphers = <String, SealedCipher>{};
  for (final MapEntry(:key, :value) in (ciphers as Map).entries) {
    _need(_isTxId(key), 'a ciphers key must be a transaction ID');
    _need(value is Map && value['cipher'] is String,
        'ciphers.$key needs a cipher');
    final cipher = (value as Map)['cipher'] as String;
    final iv = value['iv'];
    if (knownDataCiphers.contains(cipher)) {
      _need(iv is String && iv.isNotEmpty, 'ciphers.$key needs an iv');
      fromB64u(iv, what: 'ciphers.$key.iv');
    }
    dataCiphers[key as String] =
        SealedCipher(cipher: cipher, iv: iv is String ? iv : null);
  }

  return SealedBlock(
    json: block,
    rootFolderId: block['rootFolderId'] as String,
    catalog: SealedCatalog(
      path: c['path'] as String,
      txId: c['txId'] as String,
      key: catalogKey,
      tags: tags.cast<String, String>(),
    ),
    files: fileKeys,
    ciphers: dataCiphers,
  );
}

final _keyShaped = RegExp(r'^[A-Za-z0-9_-]{43}$');

/// Whether typed text could be a pasted publication key: 43 base64url
/// characters.
bool looksLikeKey(String text) => _keyShaped.hasMatch(text);

/// The key [text] spells, or null: a non-canonical spelling is not a key,
/// and may be a password.
Uint8List? keyFrom(String? text) {
  if (text == null || !looksLikeKey(text)) return null;
  try {
    return fromB64u(text, bytes: keyBytes, what: 'a key');
  } on SealError {
    return null;
  }
}

// ---- private apps -----------------------------------------------------

/// An app lists at most this many paths.
const maxAppPaths = 20000;

/// A writer warns above this many.
const warnAppPaths = 5000;

/// A path in an app's `paths`, in UTF-8 bytes.
const maxAppPathBytes = 1024;

/// The data encodings an app entry can name. An entry with any other value is
/// refused.
const knownEncodings = ['gzip'];

// C0, DEL and C1.
final _control = RegExp(r'[\u0000-\u001f\u007f-\u009f]');

bool _hasLoneSurrogate(String text) {
  final units = text.codeUnits;
  for (var i = 0; i < units.length; i++) {
    final u = units[i];
    if (u >= 0xd800 && u <= 0xdbff) {
      if (i + 1 < units.length &&
          units[i + 1] >= 0xdc00 &&
          units[i + 1] <= 0xdfff) {
        i++;
        continue;
      }
      return true;
    }
    if (u >= 0xdc00 && u <= 0xdfff) return true;
  }
  return false;
}

/// Whether [key] is a valid key of an app's `paths`: well-formed UTF-8, NFC,
/// relative, no empty, `.` or `..` segment, no `\`, `?`, `#` or control
/// character, at most 1,024 bytes. A key that is not NFC is refused rather
/// than normalised, so no two keys can be one path.
bool isAppPath(Object? key) {
  if (key is! String || key.isEmpty) return false;
  if (_hasLoneSurrogate(key)) return false;
  if (platform.nfc(key) != key) return false;
  if (utf8.encode(key).length > maxAppPathBytes) return false;
  if (key.contains(RegExp(r'[\\?#]')) || _control.hasMatch(key)) return false;
  return key.split('/').every((s) => s.isNotEmpty && s != '.' && s != '..');
}

/// The largest file stored gzipped, and the largest `size` a reader inflates
/// to.
const maxStoredGzipBytes = 8 * 1024 * 1024;

final _tchars = RegExp(r"^[a-z0-9!#$%&'*+.^_`|~-]+$");

/// The type essence of a media type: parameters dropped, lowercased, and a
/// strict `type/subtype` of two HTTP tokens. Null when it does not parse: a
/// browser sniffs what it cannot parse, so such a type is never trusted.
String? typeEssence(Object? type) {
  if (type is! String) return null;
  final essence = type.split(';').first.trim().toLowerCase();
  final parts = essence.split('/');
  return parts.length == 2 &&
          _tchars.hasMatch(parts[0]) &&
          _tchars.hasMatch(parts[1])
      ? essence
      : null;
}

// The only types an AES256-CTR entry may have. CTR is not authenticated, so
// it is limited to what a browser shows as data and never runs or renders as
// a document. JSON and plain text are not on it: an app's own script reads
// them as its data and acts on what they say, so they need the tag.
const _ctrTypes = {
  'image/png', 'image/jpeg', 'image/gif', 'image/webp', 'image/avif',
  'image/bmp', 'application/pdf', 'application/octet-stream',
  'application/zip', //
};

final _ctrFamily = RegExp(r'^(audio|video|font)/[^/]+$');

/// Whether an AES256-CTR entry may have this type: an allowlist.
bool isCtrType(Object? type) {
  final essence = typeEssence(type);
  if (essence == null) return false;
  // An XML type (`audio/x+xml`, an SVG-like `font/...+xml`) is markup a
  // browser runs, whatever its family: a CTR file has no tag to vouch for it.
  if (essence.endsWith('+xml')) return false;
  return _ctrTypes.contains(essence) || _ctrFamily.hasMatch(essence);
}

/// Whether a type must come from an AES256-GCM entry: it parses, and is not
/// one a CTR entry may have.
bool isExecutableType(Object? type) =>
    typeEssence(type) != null && !isCtrType(type);

/// Whether [path] is one the loader keeps for itself: `sw.js`,
/// `publication.json`, `sealed` and everything under `_pa/`. A file of the
/// app at one is shadowed.
bool isReservedAppPath(String path) =>
    path == 'sw.js' ||
    path == 'publication.json' ||
    path == 'sealed' ||
    path.startsWith('_pa/');

/// Whether [type] can be an entry's `type`: what the block's reader accepts.
bool isServableType(Object? type) => _isMediaType(type);

bool _isMediaType(Object? v) =>
    v is String &&
    v.isNotEmpty &&
    v.length <= 255 &&
    !_control.hasMatch(v) &&
    typeEssence(v) != null;

/// One entry of an app's `paths`: how to fetch and open one file.
class SealedAppEntry {
  const SealedAppEntry({
    required this.dataTxId,
    required this.size,
    required this.type,
    required this.cipher,
    required this.iv,
    required this.key,
    this.encoding,
    this.fileId,
  });

  final String dataTxId;

  /// The length as the app receives it: the decoded length when [encoding]
  /// is set.
  final int size;
  final String type;

  /// `AES256-GCM` or `AES256-CTR`.
  final String cipher;

  /// The data transaction's `Cipher-IV`, 12 bytes.
  final Uint8List iv;

  /// The file's ArFS key, 32 bytes.
  final Uint8List key;

  /// `gzip`, or null when absent.
  final String? encoding;
  final String? fileId;

  /// The entry as the sealed block writes it.
  Map<String, Object?> toJson() => {
        'dataTxId': dataTxId,
        'size': size,
        'type': type,
        'cipher': cipher,
        'iv': b64u(iv),
        'key': b64u(key),
        if (encoding != null) 'encoding': encoding,
        if (fileId != null) 'fileId': fileId,
      };
}

SealedAppEntry _readAppEntry(String path, Object? entry) {
  final what = 'paths[${jsonEncode(path)}]';
  _need(entry is Map, '$what must be an object');
  entry as Map;
  _need(_isTxId(entry['dataTxId']), '$what.dataTxId must be a transaction ID');
  final size = _wholeNumber(entry['size']);
  _need(size != null && size >= 0 && size <= 9007199254740991,
      '$what.size must be an integer, 0 or more');
  _need(_isMediaType(entry['type']), '$what.type must be a media type');
  final cipher = entry['cipher'];
  _need(knownDataCiphers.contains(cipher),
      '$what.cipher must be AES256-GCM or AES256-CTR');
  // 12 bytes for both ciphers: the counter block is iv || 4-byte counter.
  final iv = fromB64u(entry['iv'], bytes: ivBytes, what: '$what.iv');
  final key = fromB64u(entry['key'], bytes: keyBytes, what: '$what.key');
  // An encoding changes how the bytes are decoded, so one this reader does
  // not know cannot be served: the entry is refused, never served as stored.
  final encoding = entry['encoding'];
  _need(!entry.containsKey('encoding') || knownEncodings.contains(encoding),
      '$what.encoding must be gzip');
  final fileId = entry['fileId'];
  // The loader never reads fileId (it is for the owner's client): any string.
  _need(!entry.containsKey('fileId') || fileId is String,
      '$what.fileId must be a string');
  if (encoding == 'gzip') {
    // A reader inflates to `size`, so `size` is capped; and a gzip is decoded
    // only after a tag has checked it, which CTR has none of.
    _need(size! <= maxStoredGzipBytes,
        '$what.size is over the $maxStoredGzipBytes byte limit of a gzip entry');
    _need(cipher == 'AES256-GCM', '$what: a gzip entry must be AES256-GCM');
  }
  // CTR data is not authenticated: only the allowlisted types come from it.
  _need(cipher == 'AES256-GCM' || isCtrType(entry['type']),
      '$what: a CTR entry must have a type CTR may carry');
  return SealedAppEntry(
    dataTxId: entry['dataTxId'] as String,
    size: size!,
    type: entry['type'] as String,
    cipher: cipher as String,
    iv: iv,
    key: key,
    encoding: encoding as String?,
    fileId: fileId as String?,
  );
}

/// The decrypted sealed block of an app, checked against its page.
class SealedAppBlock {
  const SealedAppBlock({
    required this.json,
    required this.index,
    required this.fallback,
    required this.paths,
  });

  final Map<String, dynamic> json;

  /// A key of [paths]: served at `/`.
  final String index;

  /// A key of [paths], or null.
  final String? fallback;

  /// Path to entry.
  final Map<String, SealedAppEntry> paths;
}

/// The checks on the decrypted sealed block of an app page: it has `paths`,
/// `index` and `fallback`, and no catalog, files or root folder.
SealedAppBlock readSealedAppBlock(Object? block, Map config) {
  final checked = _checkedBlock(block, config);
  _need((config['scope'] as Map)['type'] == 'app',
      'a page that is not an app has no list of paths');
  for (final key in ['rootFolderId', 'catalog', 'files']) {
    _need(!checked.containsKey(key), 'an app block has no $key');
  }
  final raw = checked['paths'];
  _need(raw is Map, 'paths must be an object');
  raw as Map;
  _need(raw.length <= maxAppPaths, 'paths has more than $maxAppPaths entries');
  final paths = <String, SealedAppEntry>{};
  for (final MapEntry(:key, :value) in raw.entries) {
    _need(isAppPath(key), 'paths has an invalid path');
    paths[key as String] = _readAppEntry(key, value);
  }
  final index = checked['index'];
  _need(index is String && paths.containsKey(index),
      'index must be a key of paths');
  final fallback = checked['fallback'];
  _need(
      !checked.containsKey('fallback') ||
          (fallback is String && paths.containsKey(fallback)),
      'fallback must be a key of paths');
  return SealedAppBlock(
    json: checked,
    index: index as String,
    fallback: fallback as String?,
    paths: paths,
  );
}

/// [text] in Unicode NFC, as this platform computes it (the browser's own in
/// a browser). The form an app's paths are written in.
String nfcOf(String text) => platform.nfc(text);

/// The first key some object of [text] repeats (compared after unescaping, so
/// `"a"` and `"\u0061"` are one key), or null. [text] must be valid JSON. An
/// iterative scan: a hostile block may nest deeper than a recursive one can.
/// `seal.mjs` `findDuplicateKey` is the reference.
String? findDuplicateKey(String text) {
  final stack = <Set<String>?>[]; // keys seen for an object, null for an array
  var expectKey = false;
  for (var i = 0; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x22) {
      var j = i + 1;
      while (text.codeUnitAt(j) != 0x22) {
        j += text.codeUnitAt(j) == 0x5c ? 2 : 1;
      }
      if (expectKey) {
        final key = jsonDecode(text.substring(i, j + 1)) as String;
        final seen = stack.last!;
        if (!seen.add(key)) return key;
        expectKey = false;
      }
      i = j;
    } else if (c == 0x7b) {
      stack.add(<String>{});
      expectKey = true;
    } else if (c == 0x5b) {
      stack.add(null);
      expectKey = false;
    } else if (c == 0x7d || c == 0x5d) {
      stack.removeLast();
      expectKey = false;
    } else if (c == 0x2c) {
      expectKey = stack.isNotEmpty && stack.last != null;
    }
  }
  return null;
}

/// The decrypted sealed block's bytes as a value: strict UTF-8 (a byte order
/// mark is not JSON), valid JSON, and no object with a repeated key at any
/// depth. A repeated key is invalid, so no two readers can differ on which of
/// two values wins.
Object? parseSealedBlock(Uint8List bytes) {
  // Dart's UTF-8 decoder drops a leading byte order mark, which JavaScript
  // keeps and JSON.parse refuses. Refused here too, so a block has one
  // spelling.
  if (bytes.length >= 3 &&
      bytes[0] == 0xef &&
      bytes[1] == 0xbb &&
      bytes[2] == 0xbf) {
    _invalid('the sealed block is not JSON');
  }
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    _invalid('the sealed block is not UTF-8');
  }
  final Object? block;
  try {
    block = jsonDecode(text);
  } on FormatException {
    _invalid('the sealed block is not JSON');
  }
  final repeated = findDuplicateKey(text);
  _need(repeated == null,
      'the sealed block repeats the key ${jsonEncode(repeated)}');
  return block;
}

/// The top-level keys of a sealed block that a reader of this version
/// defines, by kind of page.
const _knownBlockKeys = {
  'drive': [
    'v',
    'scope',
    'pad',
    'revision',
    'rootFolderId',
    'catalog',
    'files',
    'ciphers'
  ],
  'app': ['v', 'scope', 'pad', 'revision', 'index', 'fallback', 'paths'],
};

/// The keys of [block] this version does not define. A writer that updates a
/// publication carries them into the new block unchanged. A writer that
/// cannot read the block (a `v` or `scope.type` it does not know) cannot get
/// here: the reader refuses it, and so does the update.
Map<String, Object?> unknownBlockKeys(Map<String, Object?> block, Map config) {
  final known = _knownBlockKeys[
      (config['scope'] as Map)['type'] == 'app' ? 'app' : 'drive']!;
  return {
    for (final MapEntry(:key, :value) in block.entries)
      if (!known.contains(key)) key: value,
  };
}
