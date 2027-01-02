import 'package:ardrive/models/database/older_stores_cleanup.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late bool pending;
  late int deletes;
  late bool deleteFails;

  setUp(() {
    pending = false;
    deletes = 0;
    deleteFails = false;
  });

  Future<bool> run({required bool owns}) => deleteOlderStoresIfPending(
        ownsOpfsDatabase: owns,
        isPending: () => pending,
        setPending: (p) => pending = p,
        deleteStores: () async {
          deletes++;
          if (deleteFails) throw StateError('held open');
          return ['ardrive_sqlite3'];
        },
      );

  test('a moved database has its older stores deleted, once', () async {
    pending = true;
    expect(await run(owns: true), isTrue);
    expect(deletes, 1);
    expect(pending, isFalse);
    expect(await run(owns: true), isFalse);
    expect(deletes, 1);
  });

  test(
      'a start that moved the database but fell back to IndexedDB deletes '
      'nothing, and the next start that owns it on OPFS does', () async {
    pending = true;
    expect(await run(owns: false), isFalse);
    expect(deletes, 0, reason: 'IndexedDB is the database this start');
    expect(pending, isTrue);

    expect(await run(owns: true), isTrue);
    expect(deletes, 1);
    expect(pending, isFalse);
  });

  test('a delete that fails stays pending for the next start', () async {
    pending = true;
    deleteFails = true;
    expect(await run(owns: true), isFalse);
    expect(pending, isTrue);

    deleteFails = false;
    expect(await run(owns: true), isTrue);
    expect(pending, isFalse);
  });

  test('nothing moved: nothing deleted', () async {
    expect(await run(owns: true), isFalse);
    expect(deletes, 0);
  });
}
