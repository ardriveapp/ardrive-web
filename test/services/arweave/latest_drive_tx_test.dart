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

/// The drive's newest entry, which a password change rewrites: by block,
/// pending above mined, then by Unix-Time inside one. The index orders by
/// height only, so whichever came back first is not it. Taking the first one
/// wrote a drive back under the name it had before its last rename.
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

  test('a rename not yet mined beats the entry listed before it', () async {
    service.graphQLRetry = _Answers([
      _edge('created', unixTime: 1000),
      _edge('renamed', unixTime: 2000),
      _edge('mined', height: 10, unixTime: 500),
    ]);

    expect((await service.getLatestDriveTx('drive', 'owner'))?.id, 'renamed');
  });

  test('inside one block, the later Unix-Time wins', () async {
    service.graphQLRetry = _Answers([
      _edge('created', height: 10, unixTime: 1000),
      _edge('renamed', height: 10, unixTime: 2000),
      _edge('older', height: 9, unixTime: 3000),
    ]);

    expect((await service.getLatestDriveTx('drive', 'owner'))?.id, 'renamed');
  });

  test('a pending entry listed after a mined one still wins', () async {
    service.graphQLRetry = _Answers([
      _edge('mined', height: 10, unixTime: 3000),
      _edge('pending', unixTime: 2000),
    ]);

    expect((await service.getLatestDriveTx('drive', 'owner'))?.id, 'pending');
  });

  test('a newest block longer than a page is read to its end', () async {
    final answers = _Answers.pages([
      [
        for (var i = 0; i < 10; i++)
          _edge('entry-$i', height: 10, unixTime: 1000 + i)
      ],
      [
        _edge('newest', height: 10, unixTime: 5000),
        _edge('older', height: 9, unixTime: 9000),
      ],
      [_edge('never-read', height: 8, unixTime: 9999)],
    ]);
    service.graphQLRetry = answers;

    expect((await service.getLatestDriveTx('drive', 'owner'))?.id, 'newest');
    expect(answers.asked, hasLength(2),
        reason: 'the second page reached an older block');
  });

  test('a page that reaches an older block is the last one read', () async {
    final answers = _Answers.pages([
      [
        _edge('newest', height: 10, unixTime: 1000),
        _edge('older', height: 9, unixTime: 500),
      ],
      [_edge('never-read', height: 8, unixTime: 9999)],
    ]);
    service.graphQLRetry = answers;

    expect((await service.getLatestDriveTx('drive', 'owner'))?.id, 'newest');
    expect(answers.asked, hasLength(1));
  });

  test('a gateway that answers the same page again is not read for ever',
      () async {
    final same = [
      for (var i = 0; i < 10; i++)
        _edge('entry-$i', height: 10, unixTime: 1000 + i)
    ];
    final answers = _Answers.pages([same, same, same, same, same]);
    service.graphQLRetry = answers;

    expect((await service.getLatestDriveTx('drive', 'owner'))?.id, 'entry-9');
    expect(answers.asked, hasLength(2),
        reason: 'the second page ended on a cursor already asked after');
  });

  test('a block that never ends stops after a bounded number of pages',
      () async {
    final answers = _Answers.pages([
      for (var p = 0; p < 200; p++)
        [
          for (var i = 0; i < 10; i++)
            _edge('entry-$p-$i', height: 10, unixTime: p * 10 + i)
        ]
    ]);
    service.graphQLRetry = answers;

    expect(await service.getLatestDriveTx('drive', 'owner'), isNotNull);
    expect(answers.asked.length, lessThanOrEqualTo(50));
  });

  test('no entries is null', () async {
    service.graphQLRetry = _Answers([]);

    expect(await service.getLatestDriveTx('drive', 'owner'), isNull);
  });
}
