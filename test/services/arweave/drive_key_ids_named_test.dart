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

/// A gateway holding [entries] (key id of each drive entry, newest first).
/// Like a real one, it answers at most the query's page size.
class _Gateway extends GraphQLRetry {
  _Gateway(this.entries)
      : super(_MockArtemisClient(), internetChecker: _MockInternetChecker());

  final List<String> entries;
  // A gateway's largest page.
  static const pageSize = 100;

  @override
  Future<GraphQLResponse<T>> execute<T, U extends JsonSerializable>(
    GraphQLQuery<T, U> query, {
    Function(Exception e)? onRetry,
    int maxAttempts = GraphQLRetry.defaultMaxAttempts,
  }) async {
    final asked =
        (query as DriveEntitiesUnderKeysQuery).variables.keyIds.toSet();
    var i = 0;
    final edges = [
      for (final keyId in entries)
        if (asked.contains(keyId))
          {
            'node': {
              'id': 'tx-${i++}',
              'owner': {'address': 'owner'},
              'bundledIn': null,
              'block': {'height': 1, 'timestamp': 1},
              'tags': [
                {'name': 'Entity-Type', 'value': 'drive'},
                {'name': 'Drive-Id', 'value': 'drive'},
                {'name': 'Drive-Key-Id', 'value': keyId},
              ],
            },
          },
    ].take(pageSize).toList();
    return GraphQLResponse<T>(
      data: query.parse({
        'transactions': {'edges': edges}
      }),
    );
  }
}

/// A finished password change always posts a drive entry naming its key:
/// the evidence a record is not an orphan. Asked about each key on its
/// own, so a page full of another key's entries never hides one.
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

  test('a key named once, behind a full page of another key, is found',
      () async {
    service.graphQLRetry = _Gateway([...List.filled(150, 'a'), 'b']);

    expect(
        await service.driveKeyIdsNamedByEntries('owner', 'drive', ['a', 'b']),
        {'a', 'b'});
  });

  test('a key no entry names is not', () async {
    service.graphQLRetry = _Gateway(['a']);

    expect(
        await service.driveKeyIdsNamedByEntries('owner', 'drive', ['a', 'c']),
        {'a'});
  });
}
