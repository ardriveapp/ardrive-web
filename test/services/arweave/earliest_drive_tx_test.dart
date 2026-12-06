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

/// A gateway that answers with [edges], in the order given.
class _Answers extends GraphQLRetry {
  _Answers(this.edges)
      : super(_MockArtemisClient(), internetChecker: _MockInternetChecker());

  final List<Map<String, dynamic>> edges;

  @override
  Future<GraphQLResponse<T>> execute<T, U extends JsonSerializable>(
    GraphQLQuery<T, U> query, {
    Function(Exception e)? onRetry,
    int maxAttempts = GraphQLRetry.defaultMaxAttempts,
  }) async =>
      GraphQLResponse<T>(
        data: query.parse({
          'transactions': {'edges': edges},
        }),
      );
}

Map<String, dynamic> _edge(String id, {int? height, required int unixTime}) => {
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
          {'name': 'Unix-Time', 'value': '$unixTime'},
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
