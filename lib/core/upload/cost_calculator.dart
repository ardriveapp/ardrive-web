import 'dart:async';

import 'package:ardrive/services/arweave/arweave.dart';
import 'package:ardrive/turbo/turbo.dart';
import 'package:ardrive/utils/logger.dart';
import 'package:ardrive_utils/ardrive_utils.dart';
import 'package:arweave/utils.dart';
import 'package:equatable/equatable.dart';
import 'package:pst/pst.dart';

abstract class ArDriveUploadCostCalculator {
  Future<UploadCostEstimate> calculateCost({required int totalSize});
}

class UploadCostEstimate extends Equatable {
  final double? usdUploadCost;

  /// The fee amount provided to PST holders.
  final BigInt pstFee;

  /// The sum of the upload cost and fees.
  final BigInt totalCost;

  final int totalSize;

  const UploadCostEstimate({
    required this.pstFee,
    required this.totalCost,
    required this.totalSize,
    required this.usdUploadCost,
  });

  factory UploadCostEstimate.zero() {
    return UploadCostEstimate(
      pstFee: BigInt.zero,
      totalCost: BigInt.zero,
      totalSize: 0,
      usdUploadCost: 0,
    );
  }

  @override
  List<Object?> get props => [
        usdUploadCost,
        pstFee,
        totalCost,
        totalSize,
      ];
}

class UploadCostEstimateCalculatorForAR extends ArDriveUploadCostCalculator {
  /// How long to wait for the community tip before giving up on it.
  ///
  /// The fee is already optional - the `catch` below proceeds without it - so
  /// this only decides how long "optional" is allowed to block a price the
  /// user is waiting on.
  static const kPstFeeTimeout = Duration(seconds: 6);

  final ArweaveService _arweaveService;
  final PstService _pstService;
  final ConvertArToUSD _arCostToUsd;
  final Duration _pstFeeTimeout;

  UploadCostEstimateCalculatorForAR({
    required ArweaveService arweaveService,
    required PstService pstService,
    required ConvertArToUSD arCostToUsd,
    Duration pstFeeTimeout = kPstFeeTimeout,
  })  : _arweaveService = arweaveService,
        _arCostToUsd = arCostToUsd,
        _pstService = pstService,
        _pstFeeTimeout = pstFeeTimeout;

  @override
  Future<UploadCostEstimate> calculateCost({
    required int totalSize,
  }) async {
    final costInAR = await _arweaveService.getPrice(byteSize: totalSize);

    final pstFee = await _tipFor(costInAR);

    final totalCostAR = costInAR + pstFee.value;

    final arUploadCost = winstonToAr(totalCostAR);

    logger.i('Upload cost in AR: $arUploadCost');

    final usdUploadCost = await _arCostToUsd.convertForUSD(
      double.parse(arUploadCost),
    );

    return UploadCostEstimate(
      pstFee: pstFee.value,
      totalCost: totalCostAR,
      totalSize: totalSize,
      usdUploadCost: usdUploadCost,
    );
  }

  /// How many prices are asked for at once by [calculateCostOfTransactions].
  static const _concurrentPrices = 6;

  /// The cost of sending one transaction of each of [sizes] bytes.
  ///
  /// Each is priced on its own, as each is paid for on its own: every
  /// transaction pays for at least one chunk and carries its own tip, which
  /// has a minimum. Pricing their total size as one would come out lower than
  /// what is charged. Throws if any price cannot be read, rather than leaving
  /// it out of the total.
  Future<UploadCostEstimate> calculateCostOfTransactions(
    List<int> sizes,
  ) async {
    final costs = <int, Future<(BigInt, Winston)>>{};

    // Uploads of many files often have bundles of the same size.
    Future<(BigInt, Winston)> costOf(int size) => costs[size] ??= () async {
          final price = await _arweaveService.getPrice(byteSize: size);
          return (price, await _tipFor(price));
        }();

    var totalCostAR = BigInt.zero;
    var totalPstFee = BigInt.zero;
    for (var i = 0; i < sizes.length; i += _concurrentPrices) {
      final batch = await Future.wait(
        sizes.skip(i).take(_concurrentPrices).map(costOf),
      );
      for (final (price, tip) in batch) {
        totalCostAR += price + tip.value;
        totalPstFee += tip.value;
      }
    }

    final usdUploadCost = await _arCostToUsd.convertForUSD(
      double.parse(winstonToAr(totalCostAR)),
    );

    return UploadCostEstimate(
      pstFee: totalPstFee,
      totalCost: totalCostAR,
      totalSize: sizes.fold(0, (sum, size) => sum + size),
      usdUploadCost: usdUploadCost,
    );
  }

  /// The community tip on an upload costing [costInAR], or none if it cannot
  /// be read in time: the tip is optional.
  Future<Winston> _tipFor(BigInt costInAR) async {
    try {
      return await _pstService.getPSTFee(costInAR).timeout(_pstFeeTimeout);
    } on TimeoutException {
      // The same outcome as the `catch` below, for the case that `catch` never
      // sees. Reading the community contract goes through a chain of oracles
      // and retries, none of which has a deadline, so a request that hangs
      // rather than fails hangs this call for ever - and the fee is already
      // treated as optional here, so waiting for it indefinitely buys nothing.
      logger.e(
        'The community tip could not be read within '
        '${_pstFeeTimeout.inSeconds}s. Proceeding without it.',
      );
    } catch (e) {
      logger.e('Error adding community tip to transaction. Proceeding.', e);
    }
    return Winston(BigInt.zero);
  }
}

class TurboUploadCostCalculator extends ArDriveUploadCostCalculator {
  final TurboCostCalculator _turboCostCalculator;
  final TurboPriceEstimator _priceEstimator;

  TurboUploadCostCalculator({
    required TurboCostCalculator turboCostCalculator,
    required TurboPriceEstimator priceEstimator,
  })  : _turboCostCalculator = turboCostCalculator,
        _priceEstimator = priceEstimator;

  @override
  Future<UploadCostEstimate> calculateCost({
    required int totalSize,
  }) async {
    final cost =
        await _turboCostCalculator.getCostForBytes(byteSize: totalSize);

    final totalCostCredits = cost;

    final usdUploadCostForARWithTurbo = await _priceEstimator.convertForUSD(
      totalCostCredits,
    );

    return UploadCostEstimate(
      pstFee: BigInt.zero,
      totalCost: totalCostCredits,
      totalSize: totalSize,
      usdUploadCost: usdUploadCostForARWithTurbo,
    );
  }
}

abstract class ConvertForUSD<T> {
  Future<double?> convertForUSD(T value);
}

class ConvertArToUSD implements ConvertForUSD<double> {
  /// How long to wait for the AR/USD rate before giving up on it.
  ///
  /// The rate comes from CoinGecko through `ArDriveHTTP(retries: 3)`, and
  /// neither the request nor the retries have a deadline of their own.
  static const kUsdRateTimeout = Duration(seconds: 6);

  final ArweaveService arweave;
  final Duration _usdRateTimeout;

  ConvertArToUSD({
    required this.arweave,
    Duration usdRateTimeout = kUsdRateTimeout,
  }) : _usdRateTimeout = usdRateTimeout;

  @override
  Future<double?> convertForUSD(
    double arCost,
  ) async {
    final double? arUsdConversionRate;
    try {
      arUsdConversionRate =
          await arweave.getArUsdConversionRateOrNull().timeout(_usdRateTimeout);
    } on TimeoutException {
      // `getArUsdConversionRateOrNull` already answers "no rate available" with
      // null, and its `catch` covers a request that fails. It cannot cover one
      // that never returns, which is the same gap the community tip had: the
      // USD figure is a convenience beside a price quoted in AR, so waiting on
      // it indefinitely trades the whole estimate for a nicety.
      logger.e(
        'The AR/USD rate did not arrive within ${_usdRateTimeout.inSeconds}s. '
        'Pricing without a USD figure.',
      );
      return null;
    }

    if (arUsdConversionRate == null) {
      return null;
    }

    return arCost * arUsdConversionRate;
  }
}
