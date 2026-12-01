import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
import 'package:ardrive/utils/graphql_retry.dart';
import 'package:artemis/schema/graphql_query.dart';
import 'package:artemis/schema/graphql_response.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:json_annotation/json_annotation.dart';

String _id(int n) => 'tx$n'.padRight(43, '_');

/// A gateway that knows [known] by transaction ID, with its tags, and keeps
/// the IDs of each query it was asked.
class _Gateway implements GraphQLRetry {
  _Gateway(this.known,
      {this.failOnCall, this.extra = const [], this.sizes = const {}});

  final Map<String, String> sizes;

  final Map<String, Map<String, String>> known;
  final int? failOnCall;
  final List<Map<String, dynamic>> extra;
  final asked = <List<String>>[];

  @override
  String get fallbackGraphqlUrl => GraphQLRetry.defaultFallbackGraphqlUrl;

  @override
  Future<GraphQLResponse<T>> execute<T, U extends JsonSerializable>(
    GraphQLQuery<T, U> query, {
    Function(Exception e)? onRetry,
    int maxAttempts = GraphQLRetry.defaultMaxAttempts,
  }) async {
    final variables = (query as DataCiphersByIdsQuery).variables;
    final ids = variables.ids!.cast<String>();
    expect(variables.first, ids.length);
    asked.add(ids);
    if (failOnCall == asked.length) throw StateError('gateway down');
    return GraphQLResponse(
      data: query.parse({
        'transactions': {
          'edges': [
            for (final id in ids)
              if (known.containsKey(id))
                {
                  'node': {
                    'id': id,
                    'data': {'size': sizes[id] ?? '0'},
                    'tags': [
                      for (final e in known[id]!.entries)
                        {'name': e.key, 'value': e.value},
                    ],
                  },
                },
            ...extra,
          ],
        },
      }),
    );
  }
}

PublicationRepository _repository(_Gateway gateway) => PublicationRepository(
      graphQLRetry: gateway,
      gatewayUrl: () => 'https://turbo-gateway.com',
    );

Map<String, String> _gcm(String iv) => {
      'Cipher': 'AES256-GCM',
      'Cipher-IV': iv,
      'Content-Type': 'application/octet-stream',
    };

void main() {
  test('reads Cipher and Cipher-IV of each transaction', () async {
    final gateway = _Gateway({
      _id(1): _gcm('iv1'),
      _id(2): {'Cipher': 'AES256-CTR', 'Cipher-IV': 'iv2'},
    });
    final found = await _repository(gateway).readDataCiphers([_id(1), _id(2)]);
    expect(found.keys, {_id(1), _id(2)});
    expect(found[_id(1)]!.cipher, 'AES256-GCM');
    expect(found[_id(1)]!.iv, 'iv1');
    expect(found[_id(2)]!.cipher, 'AES256-CTR');
  });

  test('reads the stored length, when the gateway says it', () async {
    final gateway = _Gateway(
      {_id(1): _gcm('a'), _id(2): _gcm('b')},
      sizes: {_id(1): '5016'},
    );
    final found = await _repository(gateway).readDataCiphers([_id(1), _id(2)]);
    expect(found[_id(1)]!.storedSize, 5016);
    // The test gateway says 0 for what it was not told.
    expect(found[_id(2)]!.storedSize, 0);
  });

  test('an ID the gateway has no node for is absent, the rest are found',
      () async {
    final gateway = _Gateway({_id(1): _gcm('a'), _id(3): _gcm('c')});
    final found =
        await _repository(gateway).readDataCiphers([_id(1), _id(2), _id(3)]);
    expect(found.keys, {_id(1), _id(3)});
    expect(found.containsKey(_id(2)), isFalse);
  });

  test('a node without the tags is there, with nothing in it', () async {
    final gateway = _Gateway({
      _id(1): {'Content-Type': 'text/plain'},
    });
    final found = await _repository(gateway).readDataCiphers([_id(1)]);
    expect(found[_id(1)]!.cipher, isNull);
    expect(found[_id(1)]!.iv, isNull);
  });

  test('asks in chunks of 100, each ID once', () async {
    final ids = [for (var i = 0; i < 250; i++) _id(i)];
    final gateway = _Gateway({for (final id in ids) id: _gcm('iv')});
    final found =
        await _repository(gateway).readDataCiphers([...ids, ...ids.take(10)]);
    expect(gateway.asked.map((a) => a.length), [100, 100, 50]);
    expect(gateway.asked.expand((a) => a).toSet(), ids.toSet());
    expect(found, hasLength(250));
  });

  test('partial results across chunks', () async {
    final ids = [for (var i = 0; i < 150; i++) _id(i)];
    final gateway = _Gateway({
      for (final id in ids.where((id) => id != _id(5) && id != _id(120)))
        id: _gcm('iv'),
    });
    final found = await _repository(gateway).readDataCiphers(ids);
    expect(found, hasLength(148));
    expect(found.containsKey(_id(5)), isFalse);
    expect(found.containsKey(_id(120)), isFalse);
  });

  test('a node the query did not ask for is ignored, the first of an ID wins',
      () async {
    final gateway = _Gateway({
      _id(1): _gcm('first'),
    }, extra: [
      {
        'node': {
          'id': _id(9),
          'data': {'size': '0'},
          'tags': [
            {'name': 'Cipher', 'value': 'AES256-GCM'}
          ],
        },
      },
      {
        'node': {
          'id': _id(1),
          'data': {'size': '0'},
          'tags': [
            {'name': 'Cipher-IV', 'value': 'second'}
          ],
        },
      },
    ]);
    final found = await _repository(gateway).readDataCiphers([_id(1)]);
    expect(found.keys, [_id(1)]);
    expect(found[_id(1)]!.iv, 'first');
  });

  test('a duplicated tag name takes the first', () async {
    final gateway = _Gateway({}, extra: [
      {
        'node': {
          'id': _id(1),
          'data': {'size': '0'},
          'tags': [
            {'name': 'Cipher-IV', 'value': 'one'},
            {'name': 'Cipher-IV', 'value': 'two'},
          ],
        },
      },
    ]);
    final found = await _repository(gateway).readDataCiphers([_id(1)]);
    expect(found[_id(1)]!.iv, 'one');
  });

  test('a chunk that fails fails the lookup', () async {
    final ids = [for (var i = 0; i < 150; i++) _id(i)];
    final gateway =
        _Gateway({for (final id in ids) id: _gcm('iv')}, failOnCall: 2);
    await expectLater(
      _repository(gateway).readDataCiphers(ids),
      throwsA(isA<PublicationReadException>()),
    );
  });

  test('nothing is asked for no IDs', () async {
    final gateway = _Gateway({});
    expect(await _repository(gateway).readDataCiphers([]), isEmpty);
    expect(gateway.asked, isEmpty);
  });
}
