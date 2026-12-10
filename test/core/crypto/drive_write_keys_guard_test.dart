import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Every write to a private drive asks DriveWriteKeys
/// (lib/core/crypto/drive_write_keys.dart) for its key: it picks the drive's
/// newest key, tags the write with its `Drive-Key-Id`, and keeps a file's
/// contents key as `dataKey` (docs/ArweaveFS.md, "Drive key versions"). A
/// writer that takes `DriveDao.getDriveKey` itself writes no tag and no
/// `dataKey`, so after a password change it can leave a file's contents
/// unreadable.
///
/// This fails when new code under lib/ calls `.getDriveKey(`. The places
/// below may, each for its reason, and each only as many times as it does
/// today. When one stops, lower its count; the list only shrinks.
const allowed = <String, ({int calls, String why})>{
  'lib/blocs/drive_share/drive_share_cubit.dart': (
    calls: 1,
    why: 'reads the key for a share link; writes nothing'
  ),
  'lib/sync/domain/repositories/sync_repository.dart': (
    calls: 2,
    why: 'sync reads; it writes nothing to the network'
  ),
  'lib/core/arfs/use_cases/bulk_import_files.dart': (
    calls: 1,
    why: 'import from a manifest is offered on public drives only'
  ),
  'lib/drive_state/presentation/drive_state_creation_cubit/'
      'drive_state_creation_cubit.dart': (
    calls: 1,
    why: 'drive state files: W6b moves them with their reader'
  ),
};

final _call = RegExp(r'\.getDriveKey\s*\(');

/// Calls in [source], with line comments taken out.
int callsIn(String source) =>
    _call.allMatches(source.replaceAll(RegExp(r'//[^\n]*'), '')).length;

void main() {
  test('writes get their drive key from DriveWriteKeys', () {
    final found = <String, int>{};
    for (final entity in Directory('lib').listSync(recursive: true)) {
      final path = entity.path.replaceAll(r'\', '/');
      if (entity is! File ||
          !path.endsWith('.dart') ||
          path.endsWith('.g.dart')) {
        continue;
      }
      final calls = callsIn(entity.readAsStringSync());
      if (calls > 0) found[path] = calls;
    }

    final problems = <String>[
      for (final MapEntry(key: path, value: calls) in found.entries)
        if (allowed[path] == null)
          '$path takes the drive key $calls time(s); '
              'ask DriveWriteKeys instead'
        else if (calls > allowed[path]!.calls)
          '$path takes the drive key $calls times, '
              'more than its ${allowed[path]!.calls}; ask DriveWriteKeys',
      for (final MapEntry(key: path, value: entry) in allowed.entries)
        if ((found[path] ?? 0) < entry.calls)
          '$path now takes the drive key ${found[path] ?? 0} time(s); '
              'lower its count here to match',
    ];
    expect(problems, isEmpty, reason: problems.join('\n'));
  });

  test('a call in a comment is not a call', () {
    expect(callsIn('// dao.getDriveKey(id, key)\n'), 0);
    expect(callsIn('await dao.getDriveKey(id, key);'), 1);
    expect(
        callsIn('dao.getDriveKeyRing(id); dao.getDriveKeyFromMemory(id);'), 0);
  });
}
