import 'package:ardrive/models/models.dart';
import 'package:test/test.dart';

import '../../test_utils/utils.dart';

/// Ignore these is for good: nothing written after it brings an ignored key
/// back.
void main() {
  late Database db;

  setUp(() => db = getTestDb());
  tearDown(() async => db.close());

  test(
      'a sync that read its holds before Ignore these does not write the '
      'ignored ones back as it ends', () async {
    final dao = db.driveDao;
    await dao.setHeldTxs('drive', {'a': 'key-1'});
    // The sync starts and reads its holds.
    final readAtStart = await dao.heldTxs('drive');

    await dao.ignoreUnreadKeys('drive');
    // The sync ends: its holds, plus one it found under another key.
    await dao.setHeldTxs('drive', {...readAtStart, 'b': 'key-2'});

    expect(await dao.heldTxs('drive'), {'b': 'key-2'});

    await dao.addHeldTxs('drive', {'c': 'key-1'});
    expect(await dao.heldTxs('drive'), {'b': 'key-2'});
  });

  test('with only, key ids found since the check are left as they are',
      () async {
    final dao = db.driveDao;
    await dao.setUnopenedKeyRecords('drive', {'r1': 'key-1', 'r2': 'key-2'});
    await dao.setHeldTxs('drive', {'a': 'key-1', 'b': 'key-2'});

    await dao.ignoreUnreadKeys('drive', only: {'key-1'});

    expect(await dao.ignoredKeyIds('drive'), {'key-1'});
    expect(await dao.unopenedKeyRecords('drive'), {'r2': 'key-2'});
    expect(await dao.heldTxs('drive'), {'b': 'key-2'});
    expect(await dao.watchDriveIdsNeedingAnotherPassword().first, {'drive'});
  });
}
