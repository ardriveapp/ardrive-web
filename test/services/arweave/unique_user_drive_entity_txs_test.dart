import 'package:ardrive/locked_drives/domain/drive_unlocker.dart';
import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/utils/graphql_retry.dart';
import 'package:ardrive/utils/internet_checker.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:artemis/artemis.dart';
import 'package:arweave/arweave.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show Response;
import 'package:json_annotation/json_annotation.dart';
import 'package:mocktail/mocktail.dart';

import '../../test_utils/mocks.dart';

class _MockArtemisClient extends Mock implements ArtemisClient {}

class _MockArweaveApi extends Mock implements ArweaveApi {}

class _MockWallet extends Mock implements Wallet {}

class _MockInternetChecker extends Mock implements InternetChecker {}

typedef _Tx
    = UserDriveEntities$Query$TransactionConnection$TransactionEdge$Transaction;

/// Answers `UserDriveEntities` one page at a time, in the order given, the way
/// a gateway would: `hasNextPage` is true on every page but the last.
class _PagedRetry extends GraphQLRetry {
  _PagedRetry(this._pages)
      : super(_MockArtemisClient(), internetChecker: _MockInternetChecker());

  final List<List<_Tx>> _pages;

  int _next = 0;

  @override
  Future<GraphQLResponse<T>> execute<T, U extends JsonSerializable>(
    GraphQLQuery<T, U> query, {
    Function(Exception e)? onRetry,
    int maxAttempts = GraphQLRetry.defaultMaxAttempts,
  }) async {
    final page = _pages[_next];
    final isLast = _next == _pages.length - 1;
    _next++;

    final data = UserDriveEntities$Query()
      ..transactions = (UserDriveEntities$Query$TransactionConnection()
        ..edges = [
          for (final tx in page)
            UserDriveEntities$Query$TransactionConnection$TransactionEdge()
              ..node = tx
              ..cursor = tx.id,
        ]
        ..pageInfo = (UserDriveEntities$Query$TransactionConnection$PageInfo()
          ..hasNextPage = !isLast));

    return GraphQLResponse<T>(data: data as T);
  }
}

/// A drive's entity transactions can share a block, and the gateway lists
/// those in whatever order it likes. The drive list has to pick the newest
/// revision anyway, or a drive that was renamed and then hidden in one block
/// comes back unhidden on the next device.
void main() {
  const owner = 'owner-address';
  const driveId = '70802dc8-63a4-48c5-b3f7-e6946f8553e6';
  const block = 2019598;

  _Tx driveTx(
    String id, {
    required int? height,
    required int unixTime,
    String drive = driveId,
  }) =>
      _Tx()
        ..id = id
        ..owner = (TransactionCommonMixin$Owner()..address = owner)
        ..block = height == null
            ? null
            : (TransactionCommonMixin$Block()
              ..height = height
              ..timestamp = 0)
        ..tags = [
          TransactionCommonMixin$Tag()
            ..name = EntityTag.arFs
            ..value = '0.15',
          TransactionCommonMixin$Tag()
            ..name = EntityTag.entityType
            ..value = 'drive',
          TransactionCommonMixin$Tag()
            ..name = EntityTag.driveId
            ..value = drive,
          TransactionCommonMixin$Tag()
            ..name = EntityTag.unixTime
            ..value = '$unixTime',
        ];

  // The four transactions from the report, all in one block. Unix-Time is
  // 2026-10-12 UTC.
  final create = driveTx('LDcy', height: block, unixTime: 1791778064);
  final firstRename = driveTx('aXws', height: block, unixTime: 1791778162);
  final secondRename = driveTx('stzt', height: block, unixTime: 1791778214);
  final hide = driveTx('XWmU', height: block, unixTime: 1791778223);

  ArweaveService serviceWith(List<List<_Tx>> pages) {
    final configService = MockConfigService();
    final config = MockConfig();

    when(() => configService.config).thenReturn(config);
    when(() => config.arweaveGatewayUrl).thenReturn('https://arweave.net');
    when(() => config.maxConcurrentDataFetches).thenReturn(4);

    final service = ArweaveService(
      MockArweave(),
      MockArDriveCrypto(),
      MockDriveDao(),
      configService,
      artemisClient: _MockArtemisClient(),
    );

    service.graphQLRetry = _PagedRetry(pages);

    return service;
  }

  Future<List<String>> idsFor(List<List<_Tx>> pages) async {
    final txs = await serviceWith(pages).getUniqueUserDriveEntityTxs(owner);
    return txs.map((tx) => tx.id).toList();
  }

  test('inside one block, the latest Unix-Time wins, in the order reported',
      () async {
    // The order turbo-gateway.com returned for HEIGHT_DESC.
    expect(
      await idsFor([
        [secondRename, firstRename, hide, create],
      ]),
      ['XWmU'],
    );
  });

  test('and in any other order', () async {
    final orders = [
      [create, firstRename, secondRename, hide],
      [hide, secondRename, firstRename, create],
      [firstRename, hide, create, secondRename],
    ];

    for (final order in orders) {
      expect(await idsFor([order]), ['XWmU'], reason: 'order: $order');
    }
  });

  test('a drive split across pages still comes back once, as its newest',
      () async {
    expect(
      await idsFor([
        [secondRename, firstRename],
        [hide, create],
      ]),
      ['XWmU'],
    );
  });

  test('a higher block wins over a later Unix-Time in a lower one', () async {
    // Unix-Time is the uploader's clock. Across blocks the chain's order
    // stands, as it does in sync.
    final later = driveTx('later-block', height: block + 1, unixTime: 1);

    expect(
      await idsFor([
        [hide, later],
      ]),
      ['later-block'],
    );
  });

  test('a pending transaction wins over a mined one', () async {
    final pending = driveTx('pending', height: null, unixTime: 1);

    expect(
      await idsFor([
        [hide],
        [pending],
      ]),
      ['pending'],
    );
  });

  test('a tie on block and Unix-Time keeps the one listed first', () async {
    final twin = driveTx('twin', height: block, unixTime: 1791778223);

    expect(
      await idsFor([
        [twin, hide],
      ]),
      ['twin'],
    );
  });

  test('drives keep the order they were first listed in', () async {
    final other = driveTx('other', height: block, unixTime: 1, drive: 'd2');

    expect(
      await idsFor([
        [secondRename, other, hide],
      ]),
      ['XWmU', 'other'],
    );
  });

  test('a bad Unix-Time loses the tie instead of throwing', () async {
    // Missing, not a number, and a number DateTime cannot hold, which
    // getCommitTime reads as milliseconds and then throws a RangeError on.
    // Any of these escaping would fail discovery for the whole wallet.
    final badValues = <String?>[null, 'not-a-number', '9000000000000000'];

    for (final value in badValues) {
      final bad = driveTx('bad', height: block, unixTime: 0);
      bad.tags.removeWhere((t) => t.name == EntityTag.unixTime);
      if (value != null) {
        bad.tags.add(TransactionCommonMixin$Tag()
          ..name = EntityTag.unixTime
          ..value = value);
      }

      expect(
        await idsFor([
          [bad, hide],
        ]),
        ['XWmU'],
        reason: 'Unix-Time: $value, listed first',
      );
      expect(
        await idsFor([
          [hide, bad],
        ]),
        ['XWmU'],
        reason: 'Unix-Time: $value, listed second',
      );
    }
  });

  /// The same listing has each drive's whole history, so it also says when
  /// the drive was made: its oldest transaction, by the same order.
  group('creation times', () {
    Future<Map<String, DateTime>> timesFor(List<List<_Tx>> pages) async {
      final service = serviceWith(pages);
      await service.getUniqueUserDriveEntityTxs(owner);
      return service.cachedUserDriveCreationTimes(owner);
    }

    DateTime at(int unixTime) =>
        DateTime.fromMillisecondsSinceEpoch(unixTime * 1000);

    test('are the oldest transaction, in any order and across pages', () async {
      final orders = [
        [
          [secondRename, firstRename, hide, create],
        ],
        [
          [create, hide],
          [firstRename, secondRename],
        ],
        [
          [hide],
          [secondRename],
          [create, firstRename],
        ],
      ];

      for (final pages in orders) {
        expect(
          await timesFor(pages),
          {driveId: at(1791778064)},
          reason: 'pages: $pages',
        );
      }
    });

    test('a lower block is older than an earlier Unix-Time in a higher one',
        () async {
      final earlierClock =
          driveTx('earlier-clock', height: block + 1, unixTime: 1);

      expect(
        await timesFor([
          [earlierClock, create],
        ]),
        {driveId: at(1791778064)},
      );
    });

    test('are kept per drive', () async {
      final other =
          driveTx('other', height: block, unixTime: 1700000000, drive: 'd2');

      expect(
        await timesFor([
          [hide, other, create],
        ]),
        {driveId: at(1791778064), 'd2': at(1700000000)},
      );
    });

    /// It cannot date the drive, and ranked as the oldest it would hide the
    /// transaction that can.
    test('pass over a transaction with no usable Unix-Time', () async {
      final bad = driveTx('bad', height: block - 1, unixTime: 0);
      bad.tags.removeWhere((t) => t.name == EntityTag.unixTime);

      expect(
        await timesFor([
          [hide, bad, create],
        ]),
        {driveId: at(1791778064)},
      );
    });

    /// No date rather than 1970: the stored one is kept instead.
    test('leave out a drive with no usable Unix-Time at all', () async {
      final bad = driveTx('bad', height: block, unixTime: 0);
      bad.tags.removeWhere((t) => t.name == EntityTag.unixTime);

      expect(
        await timesFor([
          [bad],
        ]),
        isEmpty,
      );
    });

    /// Read from the cache only, so asking can never fail discovery or
    /// cost a request.
    test('are empty until the listing is cached, and for another wallet',
        () async {
      final service = serviceWith([
        [hide, create],
      ]);

      expect(service.cachedUserDriveCreationTimes(owner), isEmpty);

      await service.getUniqueUserDriveEntityTxs(owner);
      expect(service.cachedUserDriveCreationTimes(owner),
          {driveId: at(1791778064)});
      expect(service.cachedUserDriveCreationTimes('someone-else'), isEmpty);

      service.clearUserDriveTxsCache();
      expect(service.cachedUserDriveCreationTimes(owner), isEmpty);
    });
  });

  test('a locked drive with no usable Unix-Time does not hide the others',
      () async {
    void private(_Tx tx) => tx.tags.add(TransactionCommonMixin$Tag()
      ..name = EntityTag.drivePrivacy
      ..value = 'private');
    final missing = driveTx('t1', height: block, unixTime: 1, drive: 'd1')
      ..tags.removeWhere((t) => t.name == EntityTag.unixTime);
    final broken = driveTx('t2', height: block, unixTime: 1, drive: 'd2');
    broken.tags.singleWhere((t) => t.name == EntityTag.unixTime).value = 'soon';
    final fine =
        driveTx('t3', height: block, unixTime: 1791778064, drive: 'd3');
    [missing, broken, fine].forEach(private);

    final service = serviceWith([
      [missing, broken, fine],
    ]);
    final api = _MockArweaveApi();
    when(() => api.gatewayUrl).thenReturn(Uri.parse('https://g.test'));
    when(() => api.getSandboxedTx(any()))
        .thenAnswer((_) async => Response('{}', 200));
    when(() => service.client.api).thenReturn(api);
    final wallet = _MockWallet();
    when(() => wallet.getAddress()).thenAnswer((_) async => owner);

    final found = await service.getUniqueUserDriveEntities(
      wallet,
      '',
      resolvePrivateDriveKey: (_, __) async =>
          const DriveKeyAttempt.failed(DriveUnlockFailure.wrongPassword),
    );

    expect(found.lockedDrives.map((d) => d.driveId), ['d1', 'd2', 'd3']);
  });
}
