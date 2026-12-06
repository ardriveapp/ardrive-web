import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/arweave/graphql/graphql_api.graphql.dart';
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

/// A gateway whose pending-transactions query throws, or answers with no
/// data.
class _BrokenRetry extends GraphQLRetry {
  _BrokenRetry({required this.throws})
      : super(_MockArtemisClient(), internetChecker: _MockInternetChecker());

  final bool throws;

  @override
  Future<GraphQLResponse<T>> execute<T, U extends JsonSerializable>(
    GraphQLQuery<T, U> query, {
    Function(Exception e)? onRetry,
    int maxAttempts = GraphQLRetry.defaultMaxAttempts,
  }) async {
    expect(query, isA<PendingDriveEntitiesQuery>());
    if (throws) throw Exception('gateway down');
    return GraphQLResponse<T>(data: null);
  }
}

/// A pending-transactions read that fails is not the end of the list: the
/// sync keeps a drive held for its key unless the read completed.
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

  for (final throws in [true, false]) {
    test(
        throws
            ? 'a query that throws ends the stream with an error'
            : 'a query with no data ends the stream with an error', () async {
      service.graphQLRetry = _BrokenRetry(throws: throws);

      await expectLater(
        service.getPendingTransactionsForDrive('drive', ownerAddress: 'owner'),
        emitsError(isA<PendingTransactionsUnreadException>()),
      );
    });
  }
}
