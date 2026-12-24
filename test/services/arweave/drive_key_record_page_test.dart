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

/// A gateway that answers the record listing with one page.
class _OnePage extends GraphQLRetry {
  _OnePage({required this.hasNextPage})
      : super(_MockArtemisClient(), internetChecker: _MockInternetChecker());

  final bool hasNextPage;

  @override
  Future<GraphQLResponse<T>> execute<T, U extends JsonSerializable>(
    GraphQLQuery<T, U> query, {
    Function(Exception e)? onRetry,
    int maxAttempts = GraphQLRetry.defaultMaxAttempts,
  }) async =>
      GraphQLResponse<T>(
        data: query.parse({
          'transactions': {
            'pageInfo': {'hasNextPage': hasNextPage},
            'edges': <dynamic>[],
          },
        }),
      );
}

/// A listing page with no records that says more follow is a read that
/// failed, never the end of the records.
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

  for (final driveId in [null, 'drive']) {
    final which = driveId == null ? 'the account' : 'one drive';

    test('an empty page that says more follow fails ($which)', () async {
      service.graphQLRetry = _OnePage(hasNextPage: true);

      await expectLater(
        service.driveKeyRecordPage('owner', driveId: driveId, after: ''),
        throwsA(isA<StateError>()),
      );
    });

    test('an empty last page is the end ($which)', () async {
      service.graphQLRetry = _OnePage(hasNextPage: false);

      final page = await service.driveKeyRecordPage('owner',
          driveId: driveId, after: '');

      expect(page.transactions, isEmpty);
      expect(page.nextCursor, isNull);
    });
  }
}
