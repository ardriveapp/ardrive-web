import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:ardrive/item_locations/data/bundle_header.dart';
import 'package:ardrive/models/database/database.dart' show ItemLocation;
import 'package:ardrive/utils/logger.dart';
import 'package:http/http.dart' as http;

/// Finds where items live on Arweave, bundle by bundle.
///
/// docs/drive-state/ITEM_LOCATIONS.md, section 3. For each bundle: one read
/// of its header places every item in it and checks their IDs, and one
/// `/ar-io/offsets` lookup places the bundle. An item whose bundle isn't known
/// is asked of GraphQL, 100 at a time. Anything not found yet is left out: it
/// is never an error.
class ItemLocator {
  ItemLocator({
    required http.Client client,
    required Uri gateway,
    required Uri graphql,
    // The gateway's paths are resolved against it, so it ends in '/'.
    this.concurrency = 4,
    this.maxAttempts = 3,
    this.retryDelay = const Duration(seconds: 1),
  })  : _client = client,
        _gateway = gateway.path.endsWith('/')
            ? gateway
            : gateway.replace(path: '${gateway.path}/'),
        _graphql = graphql;

  final http.Client _client;
  final Uri _gateway;
  final Uri _graphql;

  /// Bundles read at once.
  final int concurrency;

  /// Tries per request, for a rate limit, a server error or no answer.
  final int maxAttempts;
  final Duration retryDelay;

  static const _headerFirstRead = 4096;
  static const _graphqlPage = 100;

  /// Locates [ids]. [bundledIn] gives the bundle of those whose bundle is
  /// already known (sync stores it for metadata); the rest, including any
  /// stored without one, are asked of GraphQL. Returns a location for each item found, and only for [ids].
  ///
  /// [onProgress] counts bundles. [isCanceled] is checked between bundles:
  /// what was found by then is returned.
  Future<List<ItemLocation>> locate(
    Set<String> ids, {
    Map<String, String> bundledIn = const {},
    void Function(int done, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    final found = <String, ItemLocation>{};
    final bundlesTried = <String>{};

    // Bundles already known first: their headers place the data and
    // thumbnails that share them, so those need no GraphQL lookup.
    final known = <String, String?>{
      for (final id in ids)
        if (bundledIn[id] != null) id: bundledIn[id],
    };
    await _placeAll(ids, known, found, bundlesTried, onProgress, isCanceled);

    final unknown = [
      for (final id in ids)
        if (!found.containsKey(id) && !known.containsKey(id)) id,
    ];
    if (unknown.isNotEmpty && !(isCanceled?.call() ?? false)) {
      final asked = await _bundledInOf(unknown, isCanceled);
      await _placeAll(ids, asked, found, bundlesTried, onProgress, isCanceled);

      // GraphQL doesn't index every item a gateway serves (thumbnails often
      // go missing). The gateway can still say which root holds one, and
      // that root's header then places and checks it like any other item.
      // One nested deeper than its root stays unrecorded: its own bundle is
      // not known.
      final unindexed = [
        for (final id in unknown)
          if (!found.containsKey(id) && !asked.containsKey(id)) id,
      ];
      if (unindexed.isNotEmpty && !(isCanceled?.call() ?? false)) {
        final roots = await _rootsOf(unindexed, isCanceled);
        await _placeAll(
            ids, roots, found, bundlesTried, onProgress, isCanceled);
      }
    }
    return found.values.toList();
  }

  /// The root transaction of each of [ids], from the gateway's offsets: null
  /// for one that is a transaction itself. An ID the gateway doesn't know is
  /// left out.
  Future<Map<String, String?>> _rootsOf(
    List<String> ids,
    bool Function()? isCanceled,
  ) async {
    final roots = <String, String?>{};
    var next = 0;
    Future<void> worker() async {
      while (next < ids.length) {
        if (isCanceled?.call() ?? false) return;
        final id = ids[next++];
        final offsets = await _getJson(_gateway.resolve('ar-io/offsets/$id'));
        final root = offsets?['rootTxId'];
        if (root is String && root.isNotEmpty) {
          roots[id] = root == id ? null : root;
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < min(concurrency, ids.length); i++) worker(),
    ]);
    return roots;
  }

  Future<void> _placeAll(
    Set<String> wanted,
    Map<String, String?> bundleOf,
    Map<String, ItemLocation> found,
    Set<String> bundlesTried,
    void Function(int done, int total)? onProgress,
    bool Function()? isCanceled,
  ) async {
    final bundles = <String>{};
    final unbundled = <String>[];
    bundleOf.forEach((id, bundle) {
      if (found.containsKey(id)) return;
      if (bundle == null) {
        unbundled.add(id);
      } else if (!bundlesTried.contains(bundle)) {
        bundles.add(bundle);
      }
    });
    bundlesTried.addAll(bundles);

    final work = <Future<void> Function()>[
      for (final bundle in bundles)
        () async {
          for (final location in await _placeBundle(bundle)) {
            if (wanted.contains(location.id)) found[location.id] = location;
          }
        },
      for (final id in unbundled)
        () async {
          final location = await _placeUnbundled(id);
          if (location != null) found[id] = location;
        },
    ];
    var done = 0;
    var next = 0;
    Future<void> worker() async {
      while (next < work.length) {
        if (isCanceled?.call() ?? false) return;
        final task = work[next++];
        try {
          await task();
        } catch (e) {
          logger.w('Could not locate a bundle or transaction: $e');
        }
        onProgress?.call(++done, work.length);
      }
    }

    await Future.wait([
      for (var i = 0; i < min(concurrency, work.length); i++) worker(),
    ]);
  }

  /// Every item in [bundle], placed, or none when the bundle can't be read
  /// or placed yet.
  Future<List<ItemLocation>> _placeBundle(String bundle) async {
    // Both at once: each is one small request, and a bundle waits on the
    // slower of the two rather than their sum.
    final headerRead = _readHeader(bundle);
    final offsetsRead = _getJson(_gateway.resolve('ar-io/offsets/$bundle'));
    final header = await headerRead;
    final offsets = await offsetsRead;
    if (header == null) return const [];

    String rootTxId;
    int rootStart;
    int? weaveStart;
    final rootFromGateway = offsets?['rootTxId'];
    if (rootFromGateway is String && rootFromGateway.isNotEmpty) {
      rootTxId = rootFromGateway;
      // A bundle sent straight to the network is its own root: the gateway
      // gives no offset into a root for it, and its data starts at 0.
      final inRoot = _int(offsets!['rootDataOffset']);
      if (inRoot == null && rootTxId != bundle) return const [];
      rootStart = inRoot ?? 0;
      weaveStart = _int(offsets['dataArweaveStartOffset']);
    } else {
      // Not something the gateway has indexed: a bundle sent straight to
      // the network can still be placed by its transaction.
      final weave = await _transactionStart(bundle);
      if (weave == null) return const [];
      rootTxId = bundle;
      rootStart = 0;
      weaveStart = weave.start;
    }

    return [
      for (var i = 0; i < header.entries.length; i++)
        ItemLocation(
          id: header.entries[i].id,
          bundledIn: bundle,
          rootTxId: rootTxId,
          rootOffset: rootStart + header.offsets[i],
          size: header.entries[i].size,
          weaveOffset:
              weaveStart == null ? null : weaveStart + header.offsets[i],
          verified: true,
        ),
    ];
  }

  Future<ItemLocation?> _placeUnbundled(String id) async {
    final weave = await _transactionStart(id);
    if (weave == null) return null;
    return ItemLocation(
      id: id,
      bundledIn: null,
      rootTxId: id,
      rootOffset: 0,
      size: weave.size,
      weaveOffset: weave.start,
      verified: true,
    );
  }

  /// Where a transaction's data starts on the weave, and its size. Arweave
  /// gives the last byte, inclusive.
  Future<({int start, int size})?> _transactionStart(String id) async {
    final json = await _getJson(_gateway.resolve('tx/$id/offset'));
    final end = _int(json?['offset']);
    final size = _int(json?['size']);
    if (end == null || size == null || size <= 0) return null;
    return (start: end - size + 1, size: size);
  }

  Future<BundleHeader?> _readHeader(String bundle) async {
    final uri = _gateway.resolve('raw/$bundle');
    var bytes = await _getBytes(uri, 0, _headerFirstRead - 1);
    if (bytes == null) return null;
    final count = BundleHeader.countOf(bytes);
    if (count == null) return null;
    final length = BundleHeader.lengthFor(count);
    if (bytes.length < length) {
      bytes = await _getBytes(uri, 0, length - 1);
      if (bytes == null) return null;
    }
    return BundleHeader.parse(bytes);
  }

  /// The bundle each of [ids] sits in, from GraphQL: null for one that is an
  /// Arweave transaction itself. An ID GraphQL doesn't return is left out.
  Future<Map<String, String?>> _bundledInOf(
    List<String> ids,
    bool Function()? isCanceled,
  ) async {
    final result = <String, String?>{};
    for (var i = 0; i < ids.length; i += _graphqlPage) {
      if (isCanceled?.call() ?? false) break;
      final page = ids.sublist(i, min(i + _graphqlPage, ids.length));
      final body = jsonEncode({
        'query': 'query(\$ids:[ID!],\$first:Int){transactions(ids:\$ids,'
            'first:\$first){edges{node{id bundledIn{id}}}}}',
        'variables': {'ids': page, 'first': page.length},
      });
      final json = await _send(() => _client.post(
            _graphql,
            headers: {'content-type': 'application/json'},
            body: body,
          ));
      if (json == null) continue;
      final edges = ((json['data'] as Map?)?['transactions'] as Map?)?['edges'];
      if (edges is! List) continue;
      for (final edge in edges) {
        final node = (edge as Map)['node'] as Map;
        result[node['id'] as String] =
            (node['bundledIn'] as Map?)?['id'] as String?;
      }
    }
    return result;
  }

  Future<Map<String, dynamic>?> _getJson(Uri uri) =>
      _send(() => _client.get(uri));

  Future<Uint8List?> _getBytes(Uri uri, int from, int to) async {
    final response = await _request(
        () => _client.get(uri, headers: {'range': 'bytes=$from-$to'}));
    if (response == null) return null;
    return response.bodyBytes;
  }

  Future<Map<String, dynamic>?> _send(
      Future<http.Response> Function() request) async {
    final response = await _request(request);
    if (response == null) return null;
    try {
      final json = jsonDecode(response.body);
      return json is Map<String, dynamic> ? json : null;
    } on FormatException {
      return null;
    }
  }

  /// [request]'s answer when it succeeds, or null for not found. Retries a
  /// rate limit, a server error or no answer, then gives up with null.
  Future<http.Response?> _request(
      Future<http.Response> Function() request) async {
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        final response = await request();
        if (response.statusCode == 200 || response.statusCode == 206) {
          return response;
        }
        if (response.statusCode != 429 && response.statusCode < 500) {
          return null;
        }
      } catch (e) {
        if (attempt == maxAttempts) return null;
      }
      if (attempt < maxAttempts) {
        await Future<void>.delayed(retryDelay * attempt);
      }
    }
    return null;
  }

  static int? _int(Object? value) => switch (value) {
        int v => v,
        String v => int.tryParse(v),
        num v => v.toInt(),
        _ => null,
      };
}
