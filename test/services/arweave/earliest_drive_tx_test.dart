import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/config/app_config.dart';
import 'package:ardrive/utils/graphql_retry.dart';
import 'package:ardrive/utils/internet_checker.dart';
import 'package:artemis/artemis.dart';
import 'package:arweave/arweave.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/mocks.dart';

class _MockArtemisClient extends Mock implements ArtemisClient {}

class _MockInternetChecker extends Mock implements InternetChecker {}

/// A gateway that answers with [pages] of edges, in the order given, each
/// but the last saying another follows.
class _Answers extends GraphQLRetry {
  _Answers(List<Map<String, dynamic>> edges) : this.pages([edges]);

  _Answers.pages(this.pages)
      : super(_MockArtemisClient(), internetChecker: _MockInternetChecker());

  final List<List<Map<String, dynamic>>> pages;

  /// The cursor each request asked after.
  final asked = <String?>[];

  @override
  Future<GraphQLResponse<T>> execute<T, U extends JsonSerializable>(
    GraphQLQuery<T, U> query, {
    Function(Exception e)? onRetry,
    int maxAttempts = GraphQLRetry.defaultMaxAttempts,
  }) async {
    final after = query.variables?.toJson()['after'] as String?;
    asked.add(after);
    final index = asked.length - 1;
    final page = index < pages.length ? pages[index] : <Map<String, dynamic>>[];
    return GraphQLResponse<T>(
      data: query.parse({
        'transactions': {
          'edges': page,
          'pageInfo': {'hasNextPage': index < pages.length - 1},
        },
      }),
    );
  }
}

Map<String, dynamic> _edge(String id,
        {int? height,
        required int unixTime,
        bool dated = true,
        String? keyId}) =>
    {
      'cursor': id,
      'node': {
        'id': id,
        'owner': {'address': 'owner'},
        'bundledIn': null,
        'block':
            height == null ? null : {'height': height, 'timestamp': unixTime},
        'tags': [
          {'name': 'ArFS', 'value': '0.15'},
          {'name': 'Entity-Type', 'value': 'drive'},
          {'name': 'Drive-Id', 'value': 'drive'},
          if (dated) {'name': 'Unix-Time', 'value': '$unixTime'},
          if (keyId != null) {'name': 'Drive-Key-Id', 'value': keyId},
        ],
      },
    };

/// The drive's creation entry is its first mined revision by block, then by
/// Unix-Time within a block: the index orders by height only.
void main() {
  late ArweaveService service;

  setUp(() {
    final configService = MockConfigService();
    when(() => configService.config).thenReturn(AppConfig(
      allowedDataItemSizeForTurbo: 0,
      stripePublishableKey: '',
    ));
    service = ArweaveService(
      Arweave(api: ArweaveApi(gatewayUrl: Uri.parse('https://example.test'))),
      MockArDriveCrypto(),
      MockDriveDao(),
      configService,
      artemisClient: _MockArtemisClient(),
    );
  });

  test('a revision in the creation\'s block that comes back first is not it',
      () async {
    service.graphQLRetry = _Answers([
      _edge('revision', height: 10, unixTime: 2000),
      _edge('creation', height: 10, unixTime: 1000),
      _edge('later', height: 11, unixTime: 500),
    ]);

    final earliest = await service.getEarliestDriveTx('drive', 'owner');

    expect(earliest?.id, 'creation');
  });

  test('a first block longer than a page is read to its end', () async {
    final answers = _Answers.pages([
      [
        for (var i = 0; i < 10; i++)
          _edge('revision-$i', height: 10, unixTime: 2000 + i)
      ],
      [
        _edge('creation', height: 10, unixTime: 1000),
        _edge('later', height: 11, unixTime: 500),
      ],
      [_edge('never-read', height: 12, unixTime: 1)],
    ]);
    service.graphQLRetry = answers;

    final earliest = await service.getEarliestDriveTx('drive', 'owner');

    expect(earliest?.id, 'creation');
    expect(answers.asked, [null, 'revision-9'],
        reason: 'the second page reached a later block');
  });

  test('a page that reaches a later block is the last one read', () async {
    final answers = _Answers.pages([
      [
        _edge('creation', height: 10, unixTime: 1000),
        _edge('later', height: 11, unixTime: 500),
      ],
      [_edge('never-read', height: 12, unixTime: 1)],
    ]);
    service.graphQLRetry = answers;

    expect(
        (await service.getEarliestDriveTx('drive', 'owner'))?.id, 'creation');
    expect(answers.asked, [null]);
  });

  test('a first block that never ends is an error, not a guess', () async {
    service.graphQLRetry = _Answers.pages([
      for (var p = 0; p < ArweaveService.earliestDriveTxMaxPages + 1; p++)
        [
          for (var i = 0; i < 10; i++)
            _edge('r-$p-$i', height: 10, unixTime: 2000)
        ],
    ]);

    expect(service.getEarliestDriveTx('drive', 'owner'), throwsStateError);
  });

  test('an undated entry in a first block of several is an error, not a guess',
      () async {
    service.graphQLRetry = _Answers([
      _edge('revision', height: 10, unixTime: 2000),
      _edge('undated', height: 10, unixTime: 0, dated: false),
      _edge('later', height: 11, unixTime: 500),
    ]);

    expect(service.getEarliestDriveTx('drive', 'owner'), throwsStateError);
  });

  test('the same second under different keys is an error, not a guess',
      () async {
    service.graphQLRetry = _Answers([
      _edge('changed', height: 10, unixTime: 1000, keyId: 'k1'),
      _edge('creation', height: 10, unixTime: 1000),
      _edge('later', height: 11, unixTime: 500),
    ]);

    expect(service.getEarliestDriveTx('drive', 'owner'), throwsStateError);
  });

  test('the same entry posted twice in one second is still the creation',
      () async {
    service.graphQLRetry = _Answers([
      _edge('retry', height: 10, unixTime: 1000),
      _edge('creation', height: 10, unixTime: 1000),
      _edge('revision', height: 10, unixTime: 1001, keyId: 'k1'),
    ]);

    expect((await service.getEarliestDriveTx('drive', 'owner'))?.id, 'retry');
  });

  test('an undated entry alone in the first block is the creation', () async {
    service.graphQLRetry = _Answers([
      _edge('creation', height: 10, unixTime: 0, dated: false),
      _edge('later', height: 11, unixTime: 500, dated: false),
    ]);

    expect(
        (await service.getEarliestDriveTx('drive', 'owner'))?.id, 'creation');
  });

  test('one still pending is never the first; none mined is null', () async {
    service.graphQLRetry = _Answers([
      _edge('pending', unixTime: 1),
      _edge('mined', height: 12, unixTime: 3000),
    ]);
    expect((await service.getEarliestDriveTx('drive', 'owner'))?.id, 'mined');

    service.graphQLRetry = _Answers([_edge('pending', unixTime: 1)]);
    expect(await service.getEarliestDriveTx('drive', 'owner'), isNull);
  });
}
