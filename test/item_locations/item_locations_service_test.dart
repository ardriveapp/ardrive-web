import 'package:ardrive/item_locations/data/item_locations_store.dart';
import 'package:ardrive/item_locations/data/item_locator.dart';
import 'package:ardrive/item_locations/domain/item_locations_service.dart';
import 'package:ardrive/models/database/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class MockLocator extends Mock implements ItemLocator {}

class FakeStore extends Fake implements ItemLocationsStore {
  FakeStore(this.items);
  final Map<String, String?> items;
  final saved = <String, ItemLocation>{};

  /// The items made since a given time: every item unless a test says.
  Set<String>? recent;
  DateTime? askedSince;

  @override
  Future<Map<String, String?>> itemsOf(String driveId) async => {...items};

  @override
  Future<Map<String, ItemLocation>> recordsFor(Set<String> ids) async => {
        for (final id in ids)
          if (saved.containsKey(id)) id: saved[id]!,
      };

  @override
  Future<Set<String>> itemsAddedSince(String driveId, DateTime since) async {
    askedSince = since;
    return recent ?? items.keys.toSet();
  }

  @override
  Future<void> save(Iterable<ItemLocation> locations) async {
    for (final l in locations) {
      saved[l.id] = l;
    }
  }
}

ItemLocation at(String id) =>
    ItemLocation(id: id, rootTxId: 'R', rootOffset: 0, size: 1, verified: true);

void main() {
  late MockLocator locator;
  late FakeStore store;
  late ItemLocationsService service;

  setUp(() {
    locator = MockLocator();
    store = FakeStore({'a': 'B', 'b': null, 'c': null});
    service = ItemLocationsService(
      store: store,
      locator: ({required background}) => locator,
      now: () => DateTime(2026, 12, 22, 12),
    );
  });

  void answer(List<ItemLocation> found) => when(() => locator.locate(any(),
      bundledIn: any(named: 'bundledIn'),
      onProgress: any(named: 'onProgress'),
      isCanceled: any(named: 'isCanceled'))).thenAnswer((_) async => found);

  Set<String> askedFor() => verify(() => locator.locate(captureAny(),
      bundledIn: any(named: 'bundledIn'),
      onProgress: any(named: 'onProgress'),
      isCanceled: any(named: 'isCanceled'))).captured.last as Set<String>;

  test('asks only for items with no record, passing known bundles', () async {
    store.saved['c'] = at('c');
    answer([at('a')]);

    final result = await service.locateDrive('d');

    final captured = verify(() => locator.locate(captureAny(),
        bundledIn: captureAny(named: 'bundledIn'),
        onProgress: any(named: 'onProgress'),
        isCanceled: any(named: 'isCanceled'))).captured;
    expect(captured[0], {'a', 'b'});
    expect(captured[1], {'a': 'B'});
    expect(result.located, 2);
    expect(result.missing, 1);
    expect(store.saved.keys, containsAll(['a', 'c']));
  });

  test('the background pass does not ask again for what was not found',
      () async {
    answer([at('a')]);
    await service.locateDrive('d', background: true);
    answer([]);
    await service.locateDrive('d', background: true);

    verify(() => locator.locate(any(),
        bundledIn: any(named: 'bundledIn'),
        onProgress: any(named: 'onProgress'),
        isCanceled: any(named: 'isCanceled'))).called(1);
  });

  test('Create snapshot asks again for what was not found', () async {
    answer([]);
    await service.locateDrive('d', background: true);
    await service.locateDrive('d');

    expect(askedFor(), {'a', 'b', 'c'});
  });

  test('a canceled pass leaves its items to be asked for again', () async {
    answer([]);
    await service.locateDrive('d', background: true, isCanceled: () => true);
    await service.locateDrive('d', background: true);

    final calls = verify(() => locator.locate(captureAny(),
        bundledIn: any(named: 'bundledIn'),
        onProgress: any(named: 'onProgress'),
        isCanceled: any(named: 'isCanceled'))).captured;
    expect(calls, hasLength(2));
    expect(calls.last, {'a', 'b', 'c'});
  });

  test('only items made in the last day count as worth saying', () async {
    store.recent = {'b'};
    answer([]);

    final result = await service.locateDrive('d');

    expect(result.missing, 3);
    expect(result.recentMissing, 1,
        reason: 'a and c are older: waiting will not place them');
    expect(store.askedSince, DateTime(2026, 12, 21, 12));
  });

  test(
      'an older item with no location, already asked for, is still not '
      'worth saying', () async {
    store.recent = {};
    answer([]);
    await service.locateDrive('d', background: true);

    final result = await service.locateDrive('d', background: true);

    expect(result.missing, 3);
    expect(result.recentMissing, 0);
  });

  test('nothing to locate makes no request', () async {
    for (final id in ['a', 'b', 'c']) {
      store.saved[id] = at(id);
    }

    final result = await service.locateDrive('d');

    verifyNever(() => locator.locate(any(),
        bundledIn: any(named: 'bundledIn'),
        onProgress: any(named: 'onProgress'),
        isCanceled: any(named: 'isCanceled')));
    expect(result.missing, 0);
  });
}
