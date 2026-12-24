import 'dart:async';

import 'package:ardrive/download/ardrive_downloader.dart';
import 'package:ardrive/download/download_exceptions.dart';
import 'package:ardrive/services/arweave/arweave_service.dart';
import 'package:ardrive/services/arweave/data_gateway_fallback.dart';
import 'package:arweave/arweave.dart' show Arweave, ArweaveApi;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';

class _MockArweaveService extends Mock implements ArweaveService {}

class _MockArweave extends Mock implements Arweave {}

class _MockFallback extends Mock implements DataGatewayFallback {}

class _StubHttpClient extends http.BaseClient {
  _StubHttpClient(this._respond);

  final http.StreamedResponse Function(http.BaseRequest request) _respond;
  final List<http.BaseRequest> requests = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    return _respond(request);
  }
}

/// Which error a download ends with when no gateway can serve it: the type
/// decides what the dialog says.
///
/// On the web these were all "unknown error" until the loop lost its
/// `continue` inside the `try`; see test/dart2js_try_exit_guard_test.dart,
/// which is what keeps that from coming back. This file runs on the VM,
/// which was never wrong, and pins the types themselves.
void main() {
  const txId = 'EZ-88UUlZEO5d2Q9X7XF9bl0SzppK4_bymJcFJTld-w';

  ({GatewayDownloadSource source, _StubHttpClient client}) build(
    http.StreamedResponse Function(http.BaseRequest request) respond,
  ) {
    final client = _StubHttpClient(respond);
    final arweaveService = _MockArweaveService();
    final arweaveClient = _MockArweave();
    final fallback = _MockFallback();
    when(() => arweaveService.client).thenReturn(arweaveClient);
    // Not arweave.net, so arweave.net is tried after it: two origins.
    when(() => arweaveClient.api).thenReturn(
      ArweaveApi(gatewayUrl: Uri.parse('https://ar-io.dev')),
    );
    when(() => arweaveService.gatewayFallback).thenReturn(fallback);
    when(() => fallback.cachedGateways).thenReturn(null);
    return (
      source:
          GatewayDownloadSource(arweaveService, clientFactory: () => client),
      client: client,
    );
  }

  http.StreamedResponse status(int code) =>
      http.StreamedResponse(const Stream<List<int>>.empty(), code);

  test('every gateway answering 404 is "not found"', () async {
    final harness = build((_) => status(404));

    await expectLater(
      harness.source.open(txId: txId),
      throwsA(isA<DownloadFileNotFoundException>()),
    );
    expect(harness.client.requests, hasLength(2));
  });

  test('every gateway failing is a network error naming the last one',
      () async {
    final harness = build(
        (request) => status(request.url.host == 'arweave.net' ? 404 : 402));

    await expectLater(
      harness.source.open(txId: txId),
      throwsA(isA<DownloadNetworkException>().having(
        (e) => e.lastError,
        'lastError',
        'HTTP 404 from https://arweave.net',
      )),
    );
  });

  test('a resume no gateway can serve keeps its type', () async {
    final harness = build((_) => status(404));

    await expectLater(
      harness.source.open(txId: txId, startOffsetBytes: 1024),
      throwsA(isA<DownloadFileNotFoundException>()),
    );
  });

  test('a gateway that ignores the Range, then one that fails, is a restart',
      () async {
    final harness = build((request) => request.url.host == 'arweave.net'
        ? status(500)
        : http.StreamedResponse(
            Stream<List<int>>.fromIterable([
              [1, 2, 3]
            ]),
            200,
          ));

    final response =
        await harness.source.open(txId: txId, startOffsetBytes: 1024);

    expect(response.startOffsetBytes, 0);
  });

  test('a 404 then a gateway that serves the file returns it', () async {
    final harness = build((request) => request.url.host == 'arweave.net'
        ? http.StreamedResponse(
            Stream<List<int>>.fromIterable([
              [1, 2, 3]
            ]),
            200,
          )
        : status(404));

    final response = await harness.source.open(txId: txId);

    expect(response.statusCode, 200);
    expect(await response.stream.expand((c) => c).toList(), [1, 2, 3]);
  });
}
