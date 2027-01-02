@Tags(['measurement'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:ardrive/item_locations/data/item_locator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// Locates every metadata item of a real drive on a real gateway, and
/// reports the requests and the time (D21, "measure before and after").
///
///   ITEM_LOCATIONS_DRIVE_ID=<drive> flutter test <this file> \
///     --run-skipped --tags=measurement
///
/// Read-only. Without the variable it measures the drive of the shared
/// vector's item.
void main() {
  const gateway = 'https://turbo-gateway.com';
  test('locate a real drive', () async {
    final counting = _Counting(http.Client());
    Future<Map<String, dynamic>> gql(String query, Map vars) async {
      final r = await counting.post(Uri.parse('$gateway/graphql'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({'query': query, 'variables': vars}));
      return jsonDecode(r.body) as Map<String, dynamic>;
    }

    var driveId = const String.fromEnvironment('ITEM_LOCATIONS_DRIVE_ID');
    if (driveId.isEmpty) {
      final vector = jsonDecode(
          await _read('test/drive_state/item_locations_vectors.json')) as Map;
      final ids = [
        for (final e in (vector['vectors'] as List).first['expected'] as List)
          e['id'] as String
      ];
      final r = await gql(
          'query(\$ids:[ID!]){transactions(ids:\$ids){edges{node{tags{name value}}}}}',
          {'ids': ids});
      driveId = [
        for (final e in r['data']['transactions']['edges'] as List)
          for (final t in e['node']['tags'] as List)
            if (t['name'] == 'Drive-Id') t['value'] as String
      ].first;
    }

    final items = <String, String>{};
    String? cursor;
    do {
      final r = await gql(
          'query(\$d:[String!]!,\$c:String){transactions(first:100,after:\$c,'
          'tags:[{name:"Drive-Id",values:\$d}]){pageInfo{hasNextPage}'
          'edges{cursor node{id bundledIn{id}}}}}',
          {
            'd': [driveId],
            'c': cursor
          });
      final t = r['data']['transactions'];
      for (final e in t['edges'] as List) {
        final b = e['node']['bundledIn']?['id'];
        if (b != null) items[e['node']['id']] = b;
        cursor = e['cursor'];
      }
      if (t['pageInfo']['hasNextPage'] != true) cursor = null;
    } while (cursor != null);
    final listed = counting.count;

    final stopwatch = Stopwatch()..start();
    final found = await ItemLocator(
      client: counting,
      gateway: Uri.parse(gateway),
      graphql: Uri.parse('$gateway/graphql'),
      concurrency: const int.fromEnvironment('CONCURRENCY', defaultValue: 6),
    ).locate(items.keys.toSet(), bundledIn: items);
    stopwatch.stop();

    final bundles = items.values.toSet().length;
    // ignore: avoid_print
    print('items ${items.length} in $bundles bundles: located '
        '${found.length} with ${counting.count - listed} requests in '
        '${stopwatch.elapsedMilliseconds} ms');
    final foundIds = {for (final l in found) l.id};
    final missing = {
      for (final e in items.entries)
        if (!foundIds.contains(e.key)) e.key: e.value
    };
    for (final b in missing.values.toSet().take(3)) {
      final r = await http.get(Uri.parse('$gateway/raw/$b'),
          headers: {'range': 'bytes=0-4095'});
      final n =
          r.bodyBytes.length >= 32 ? r.bodyBytes[0] + 256 * r.bodyBytes[1] : -1;
      final o = await http.get(Uri.parse('$gateway/ar-io/offsets/$b'));
      // ignore: avoid_print
      print(
          'missing bundle $b: status ${r.statusCode} len ${r.bodyBytes.length} '
          'count $n ct ${r.headers['content-type']} offsets ${o.statusCode} ${o.body.substring(0, o.body.length.clamp(0, 200))}');
    }
    final summary = <String, List<int>>{};
    for (final l in counting.log) {
      final p = l.split(' ');
      summary.putIfAbsent('${p[0]} ${p[1]}', () => []).add(int.parse(p[2]));
    }
    summary.forEach((k, v) {
      v.sort();
      // ignore: avoid_print
      print('$k: n=${v.length} median=${v[v.length ~/ 2]} max=${v.last}');
    });
    expect(found, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 10)));
}

Future<String> _read(String path) => File(path).readAsString();

class _Counting extends http.BaseClient {
  _Counting(this._inner);
  final http.Client _inner;
  int count = 0;
  final log = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    count++;
    final sw = Stopwatch()..start();
    final r = await _inner.send(request);
    final path = request.url.path;
    final kind = path.startsWith('/raw')
        ? 'raw'
        : path.startsWith('/ar-io')
            ? 'offsets'
            : path.startsWith('/tx')
                ? 'tx'
                : 'gql';
    log.add('$kind ${r.statusCode} ${sw.elapsedMilliseconds}');
    return r;
  }
}
