import 'package:ardrive/utils/shared_file_link.dart' show SharedFileLinkParams;

/// What a QR code's link says about who can open it.
enum QrKeyNote {
  /// A public link: nothing to say.
  none,

  /// The link carries a key: whoever scans it can open it.
  keyInLink,

  /// The page behind the link also asks for a password.
  needsPassword,

  /// A private item whose key is sent apart from the link.
  needsAccessKey,
}

/// The key parameters a link can carry, in a hash route's query or an
/// ordinary one: `k` (v2), `fileKey` (v1) and `driveKey`.
const _keyParams = {
  SharedFileLinkParams.key,
  SharedFileLinkParams.legacyKey,
  'driveKey',
};

/// The query parameters [link] carries, from its query and from its fragment.
///
/// The app routes by hash, so a link's parameters usually sit in the
/// fragment, after the route: `#/folders/id?k=...`. A fragment that is
/// only parameters (`#k=...`) counts too.
List<MapEntry<String, String>> _params(String link) {
  final hash = link.indexOf('#');
  final beforeHash = hash == -1 ? link : link.substring(0, hash);
  final fragment = hash == -1 ? '' : link.substring(hash + 1);
  final queries = <String>[];

  final q = beforeHash.indexOf('?');
  if (q != -1) queries.add(beforeHash.substring(q + 1));

  final fq = fragment.indexOf('?');
  if (fq != -1) {
    queries.add(fragment.substring(fq + 1));
  } else if (fragment.contains('=') && !fragment.startsWith('/')) {
    queries.add(fragment);
  }

  return [
    for (final query in queries)
      for (final pair in query.split('&'))
        if (pair.isNotEmpty)
          MapEntry(
            pair.split('=').first,
            pair.contains('=') ? pair.substring(pair.indexOf('=') + 1) : '',
          ),
  ];
}

/// Whether [link] holds a key: a non-empty `k`, `fileKey` or `driveKey`.
bool qrLinkHasKey(String link) =>
    _params(link).any((p) => _keyParams.contains(p.key) && p.value.isNotEmpty);

/// What to say under a QR code of [link], read from the link itself.
///
/// [needsPassword] is for a spot that knows the page is password protected,
/// which a link cannot say. It wins: the password is then what stands between
/// a scan and the page, so "anyone who scans this can open it" would be
/// false.
///
/// [needsAccessKey] is for a private item shared with its key apart: the link
/// holds none, and a scan alone opens nothing.
QrKeyNote qrKeyNoteFor(
  String link, {
  bool needsPassword = false,
  bool needsAccessKey = false,
}) {
  if (needsPassword) return QrKeyNote.needsPassword;
  if (qrLinkHasKey(link)) return QrKeyNote.keyInLink;
  return needsAccessKey ? QrKeyNote.needsAccessKey : QrKeyNote.none;
}

/// The file a QR code of [title] is saved to: `<title>-<suffix>.png`, with
/// what a file name cannot hold replaced, and a name no longer than
/// [maxLength] before the suffix.
///
/// [stripsExtension] is for a title that is a file's own name: a code of
/// `report.pdf` is `report-qr.png`. Any other title keeps its dots (`name.ar.io`,
/// `Plan.v2`), which are not an extension.
String qrFileName(
  String title, {
  int maxLength = 80,
  bool stripsExtension = false,
  String suffix = 'qr',
}) {
  var base = title;
  if (stripsExtension) {
    // Done by hand: a lookbehind in a regex fails to compile on Safari before
    // 16.4, and the download would fail with it.
    final dot = base.lastIndexOf('.');
    if (dot > 0 &&
        RegExp(r'^[A-Za-z][A-Za-z0-9]{0,7}$')
            .hasMatch(base.substring(dot + 1))) {
      base = base.substring(0, dot);
    }
  }
  var name = base
      // Separators, the characters Windows forbids, control characters and
      // bidi controls, which can disguise an extension.
      .replaceAll(
          RegExp(
              r'[\\/:*?"<>|\u0000-\u001f\u007f\u200e\u200f\u061c\u202a-\u202e\u2066-\u2069]'),
          '-')
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'-{2,}'), '-')
      .trim();
  if (name.length > maxLength) {
    // By characters, not UTF-16 units: a cut inside an emoji is not a name.
    name = String.fromCharCodes(name.runes.take(maxLength)).trimRight();
  }
  // No leading or trailing dots or dashes: a hidden file, or one Windows
  // quietly renames.
  name = name.replaceAll(RegExp(r'^[.\-\s]+|[.\-\s]+$'), '');
  if (name.isEmpty) name = 'qr-code';
  return '$name-$suffix.png';
}
