import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/item_locations/data/bundle_header.dart';
import 'package:ardrive/item_locations/data/item_locator.dart';
import 'package:ardrive/models/database/database.dart' show ItemLocation;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A bundle header listing [items] (ID, size), with [extra] bytes after it.
Uint8List header(List<(String, int)> items, {int extra = 0}) {
  final bytes = BytesBuilder();
  bytes.add(_le(items.length));
  for (final (id, size) in items) {
    bytes.add(_le(size));
    bytes.add(base64Url.decode(base64Url.normalize(id)));
  }
  bytes.add(Uint8List(extra));
  return bytes.toBytes();
}

Uint8List _le(int value) {
  final out = Uint8List(32);
  for (var i = 0; i < 8; i++) {
    out[i] = (value >> (8 * i)) & 0xff;
  }
  return out;
}

String fakeId(int n) => base64Url
    .encode(List.generate(32, (i) => (n + i) % 256))
    .replaceAll('=', '');

/// A gateway answering from these maps, recording every request.
class FakeGateway {
  final headers = <String, Uint8List>{};
  final offsets = <String, Map<String, Object>>{};
  final txOffsets = <String, Map<String, Object>>{};
  final bundledIn = <String, String?>{};
  final requests = <String>[];
  var failFirst = 0;

  late final client = MockClient((request) async {
    final path = request.url.path;
    requests.add('${request.method} $path');
    if (failFirst > 0) {
      failFirst--;
      return http.Response('slow down', 429);
    }
    if (path.endsWith('/graphql')) {
      final ids =
          (jsonDecode(request.body)['variables']['ids'] as List).cast<String>();
      return http.Response(
          jsonEncode({
            'data': {
              'transactions': {
                'edges': [
                  for (final id in ids)
                    if (bundledIn.containsKey(id))
                      {
                        'node': {
                          'id': id,
                          'bundledIn': bundledIn[id] == null
                              ? null
                              : {'id': bundledIn[id]},
                        }
                      }
                ]
              }
            }
          }),
          200);
    }
    final raw = RegExp(r'^/raw/(.+)$').firstMatch(path);
    if (raw != null) {
      final bytes = headers[raw[1]];
      if (bytes == null) return http.Response('', 404);
      final range = RegExp(r'bytes=(\d+)-(\d+)')
          .firstMatch(request.headers['range'] ?? '')!;
      final end = int.parse(range[2]!) + 1;
      return http.Response.bytes(
          bytes.sublist(int.parse(range[1]!), end.clamp(0, bytes.length)), 206);
    }
    final off = RegExp(r'^/ar-io/offsets/(.+)$').firstMatch(path);
    if (off != null) {
      final json = offsets[off[1]];
      return json == null
          ? http.Response('Offsets not found', 404)
          : http.Response(jsonEncode(json), 200);
    }
    final tx = RegExp(r'^/tx/(.+)/offset$').firstMatch(path);
    if (tx != null) {
      final json = txOffsets[tx[1]];
      return json == null
          ? http.Response('Not Found', 404)
          : http.Response(jsonEncode(json), 200);
    }
    return http.Response('', 404);
  });

  ItemLocator locator() => ItemLocator(
        client: client,
        gateway: Uri.parse('https://gw.test'),
        graphql: Uri.parse('https://gw.test/graphql'),
        retryDelay: Duration.zero,
      );
}

void main() {
  final vectorFile = jsonDecode(
      File('test/drive_state/item_locations_vectors.json')
          .readAsStringSync()) as Map<String, dynamic>;
  final vector = (vectorFile['vectors'] as List).first as Map<String, dynamic>;
  final bundle = vector['bundle'] as Map<String, dynamic>;
  final bundleId = bundle['id'] as String;
  final items = [
    for (final e in bundle['headerItems'] as List)
      ((e as Map)['id'] as String, e['size'] as int),
  ];
  final expected = {
    for (final e in vector['expected'] as List) (e as Map)['id'] as String: e,
  };

  FakeGateway vectorGateway() => FakeGateway()
    ..headers[bundleId] = header(items, extra: 5000)
    ..offsets[bundleId] = Map<String, Object>.from(
        (bundle['arioOffsets'] as Map).cast<String, Object>());

  void expectMatches(ItemLocation got, Map want) {
    expect(got.bundledIn, want['bundledIn']);
    expect(got.rootTxId, want['rootTxId']);
    expect(got.rootOffset, want['rootOffset']);
    expect(got.size, want['size']);
    expect(got.weaveOffset, want['weaveOffset']);
    expect(got.verified, want['verified']);
  }

  test('places every item of a known bundle as the vector says', () async {
    final gateway = vectorGateway();
    final found = await gateway.locator().locate(
      expected.keys.toSet(),
      bundledIn: {items.last.$1: bundleId},
    );

    expect(found.map((l) => l.id).toSet(), expected.keys.toSet());
    for (final location in found) {
      expectMatches(location, expected[location.id]!);
    }
    // The data item shared its metadata's bundle: no GraphQL lookup.
    expect(gateway.requests.where((r) => r.contains('graphql')), isEmpty);
    expect(gateway.requests, hasLength(2));
  });

  test('asks GraphQL for an item whose bundle is not known', () async {
    final gateway = vectorGateway()..bundledIn[items.first.$1] = bundleId;
    final found = await gateway.locator().locate({items.first.$1});

    expect(found, hasLength(1));
    expectMatches(found.single, expected[items.first.$1]!);
  });

  test('returns only the items asked for', () async {
    final gateway = vectorGateway();
    final found = await gateway.locator().locate(
      {items.first.$1},
      bundledIn: {items.first.$1: bundleId},
    );

    expect(found.map((l) => l.id), [items.first.$1]);
  });

  test('reads the rest of a header longer than the first read', () async {
    final many = [for (var i = 0; i < 70; i++) (fakeId(i), 100 + i)];
    final gateway = FakeGateway()
      ..headers['B'] = header(many)
      ..offsets['B'] = {'rootTxId': 'ROOT', 'rootDataOffset': 1000};
    final last = many.last.$1;

    final found =
        await gateway.locator().locate({last}, bundledIn: {last: 'B'});

    final start = BundleHeader.lengthFor(70) +
        many.take(69).fold<int>(0, (sum, e) => sum + e.$2);
    expect(found.single.rootOffset, 1000 + start);
    expect(found.single.weaveOffset, isNull);
    expect(gateway.requests.where((r) => r.contains('/raw/')), hasLength(2));
  });

  test('an unbundled transaction is its own root', () async {
    final gateway = FakeGateway()
      ..bundledIn['TX'] = null
      ..txOffsets['TX'] = {'offset': '1000099', 'size': '100'};

    final found = await gateway.locator().locate({'TX'});

    final l = found.single;
    expect(l.bundledIn, isNull);
    expect(l.rootTxId, 'TX');
    expect(l.rootOffset, 0);
    expect(l.size, 100);
    expect(l.weaveOffset, 1000000);
    expect(l.verified, isTrue);
  });

  test('a bundle sent straight to the network is the root', () async {
    final gateway = FakeGateway()
      ..headers['L1'] = header([('A' * 43, 50)])
      ..txOffsets['L1'] = {'offset': '5000', 'size': '1000'};

    final found =
        await gateway.locator().locate({'A' * 43}, bundledIn: {'A' * 43: 'L1'});

    final l = found.single;
    expect(l.rootTxId, 'L1');
    expect(l.rootOffset, 96);
    expect(l.weaveOffset, 4001 + 96);
  });

  test(
      'a bundle sent to the network that the gateway has indexed is its own '
      'root', () async {
    final gateway = FakeGateway()
      ..headers['L1'] = header([('A' * 43, 50)])
      ..offsets['L1'] = {
        'rootTxId': 'L1',
        'dataSize': 1000,
        'dataArweaveStartOffset': 4001,
      };

    final found =
        await gateway.locator().locate({'A' * 43}, bundledIn: {'A' * 43: 'L1'});

    final l = found.single;
    expect(l.rootTxId, 'L1');
    expect(l.rootOffset, 96);
    expect(l.weaveOffset, 4001 + 96);
    expect(gateway.requests.where((r) => r.contains('/tx/')), isEmpty);
  });

  test('a nested bundle the gateway gives no offset for is left out', () async {
    final gateway = FakeGateway()
      ..headers['B'] = header([('A' * 43, 50)])
      ..offsets['B'] = {'rootTxId': 'ROOT', 'dataSize': 1000};

    final found =
        await gateway.locator().locate({'A' * 43}, bundledIn: {'A' * 43: 'B'});

    expect(found, isEmpty);
  });

  test('a bundle not indexed yet leaves its items out', () async {
    final gateway = FakeGateway()..headers['NEW'] = header([('A' * 43, 50)]);

    final found = await gateway
        .locator()
        .locate({'A' * 43}, bundledIn: {'A' * 43: 'NEW'});

    expect(found, isEmpty);
  });

  test('an item GraphQL does not know is left out', () async {
    final found = await FakeGateway().locator().locate({'UNKNOWN'});

    expect(found, isEmpty);
  });

  group('an item GraphQL does not index', () {
    test('is placed through the root the gateway names, by its header',
        () async {
      final gateway = FakeGateway()
        ..offsets['A' * 43] = {'rootTxId': 'L1'}
        ..headers['L1'] = header([('${'C' * 42}A', 20), ('A' * 43, 50)])
        ..offsets['L1'] = {'rootTxId': 'L1', 'dataArweaveStartOffset': 4001};

      final found = await gateway.locator().locate({'A' * 43});

      final l = found.single;
      expect(l.id, 'A' * 43);
      expect(l.bundledIn, 'L1');
      expect(l.rootTxId, 'L1');
      expect(l.rootOffset, 32 + 2 * 64 + 20);
      expect(l.weaveOffset, 4001 + 32 + 2 * 64 + 20);
      expect(l.verified, isTrue);
    });

    test('nested deeper than its root, is left out', () async {
      final gateway = FakeGateway()
        ..offsets['A' * 43] = {'rootTxId': 'ROOT'}
        // The root lists the bundle that holds the item, not the item.
        ..headers['ROOT'] = header([('${'B' * 42}A', 500)])
        ..offsets['ROOT'] = {'rootTxId': 'ROOT', 'dataArweaveStartOffset': 1};

      expect(await gateway.locator().locate({'A' * 43}), isEmpty);
    });

    test('that is a transaction itself, is placed as one', () async {
      final gateway = FakeGateway()
        ..offsets['T' * 43] = {'rootTxId': 'T' * 43}
        ..txOffsets['T' * 43] = {'offset': '1100', 'size': '100'};

      final l = (await gateway.locator().locate({'T' * 43})).single;
      expect(l.bundledIn, isNull);
      expect(l.rootTxId, 'T' * 43);
      expect(l.weaveOffset, 1001);
    });
  });

  test('a rate limit is tried again', () async {
    final gateway = vectorGateway()..failFirst = 2;

    final found = await gateway.locator().locate(
      {items.first.$1},
      bundledIn: {items.first.$1: bundleId},
    );

    expect(found, hasLength(1));
  });

  test('a cancel before the first bundle finds nothing', () async {
    final gateway = vectorGateway();

    final found = await gateway.locator().locate(
      {items.first.$1},
      bundledIn: {items.first.$1: bundleId},
      isCanceled: () => true,
    );

    expect(found, isEmpty);
    expect(gateway.requests, isEmpty);
  });

  group('BundleHeader', () {
    test('needs every header byte', () {
      final bytes = header([('A' * 43, 10), (fakeId(1), 20)]);
      expect(BundleHeader.parse(bytes), isNotNull);
      expect(BundleHeader.parse(bytes.sublist(0, bytes.length - 1)), isNull);
      expect(BundleHeader.countOf(Uint8List(31)), isNull);
    });

    test('refuses an item of size 0', () {
      expect(BundleHeader.parse(header([('A' * 43, 0)])), isNull);
    });

    test('places items one after another after the header', () {
      final h = BundleHeader.parse(header([('A' * 43, 10), (fakeId(1), 20)]))!;
      expect(h.offsets, [160, 170]);
      expect(h.entries.map((e) => e.id), ['A' * 43, fakeId(1)]);
    });
  });
}
