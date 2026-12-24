import 'package:ardrive/core/crypto/crypto.dart'
    show EntityKeyRejectedException;
import 'package:ardrive/entities/entities.dart';
import 'package:ardrive/services/arweave/newest_openable.dart';
import 'package:flutter_test/flutter_test.dart';

/// An old link opens the newest revision its key can open, and reads as
/// little as it can to find it.
/// A revision: its id and the Drive-Key-Id it carries.
typedef Rev = ({String id, String? keyId});

void main() {
  const keyId1 = '3f2b0c1e-6a4d-4e1b-9c55-0f6f1f2a7b10';
  const keyId2 = '7c1d2e3f-4a5b-4c6d-8e7f-901234567890';

  late List<String> read;

  Future<String?> newest(
    List<Rev> revisions, {
    required Set<String?> opens,
    Set<String?>? tried,
    Set<String> damaged = const {},
  }) =>
      openNewest<Rev, String>(
        revisions,
        keyIdOf: (r) => r.keyId,
        tried: tried ?? {},
        open: (r) async {
          read.add(r.id);
          if (damaged.contains(r.id)) {
            throw EntityTransactionParseException(
                transactionId: r.id, cause: const FormatException());
          }
          if (!opens.contains(r.keyId)) {
            throw EntityTransactionParseException(
                transactionId: r.id, cause: EntityKeyRejectedException());
          }
          return r.id;
        },
      );

  setUp(() => read = []);

  test('the newest revision, when the key opens it', () async {
    expect(
        await newest([(id: 'b', keyId: null), (id: 'a', keyId: null)],
            opens: {null}),
        'b');
    expect(read, ['b']);
  });

  test('a link from before the change: the newest under the old key', () async {
    final found = await newest([
      (id: 'renamed2', keyId: keyId1),
      (id: 'renamed', keyId: keyId1.toUpperCase()),
      (id: 'before', keyId: null),
      (id: 'first', keyId: null),
    ], opens: {
      null
    });

    expect(found, 'before');
    // One read per key: the second revision under the new key is skipped.
    expect(read, ['renamed2', 'before']);
  });

  test('a key that opens nothing reads one revision per key', () async {
    final found = await newest([
      (id: 'c', keyId: keyId2),
      (id: 'b', keyId: keyId1),
      (id: 'b2', keyId: keyId1),
      (id: 'a', keyId: null),
      (id: 'a2', keyId: null),
    ], opens: {});

    expect(found, isNull);
    expect(read, ['c', 'b', 'a']);
  });

  test('a damaged revision skips only itself, not its key', () async {
    final tried = <String?>{};
    final found = await newest([
      (id: 'damaged', keyId: keyId1),
      (id: 'renamed', keyId: keyId1),
      (id: 'before', keyId: null),
    ], opens: {
      keyId1,
      null
    }, damaged: {
      'damaged'
    }, tried: tried);

    expect(found, 'renamed');
    expect(read, ['damaged', 'renamed']);
    expect(tried, isEmpty);
  });

  test('what failed on one page is skipped on the next', () async {
    final tried = <String?>{};
    await newest([(id: 'new', keyId: keyId1)], opens: {null}, tried: tried);
    final found = await newest(
        [(id: 'new2', keyId: keyId1), (id: 'old', keyId: null)],
        opens: {null}, tried: tried);

    expect(found, 'old');
    expect(read, ['new', 'old']);
  });
}
