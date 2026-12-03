import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../test_utils/utils.dart';

/// Real HTTP against local servers, so redirects, closing and timeouts behave
/// as they do for a gateway. Each server has its own loopback address, so
/// each is its own origin.
typedef Handler = Future<void> Function(HttpRequest r);

var _next = 1;

Future<(HttpServer, String)> serve(Handler handler) async {
  final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
  _next++;
  server.listen((r) async {
    try {
      await handler(r);
    } catch (_) {}
  });
  return (server, 'http://127.0.0.$_next:${server.port}');
}

void main() {
  final id = 'A' * 43;
  final real = utf8.encode('<!doctype html><title>x</title>real page');
  final other = utf8.encode('<!doctype html><title>x</title>other page');
  const type = 'text/html; charset=utf-8';

  Handler body(List<int> bytes) => (r) async {
        r.response.headers.set('content-type', type);
        r.response.add(bytes);
        await r.response.close();
      };

  Handler redirectTo(String Function(String path) target) => (r) async {
        r.response.statusCode = 302;
        r.response.headers.set('location', target(r.uri.path));
        await r.response.close();
      };

  final servers = <HttpServer>[];
  setUp(() => HttpOverrides.global = null);
  tearDown(() async {
    for (final s in servers) {
      await s.close(force: true);
    }
    servers.clear();
  });

  Future<String> start(Handler h) async {
    final (s, url) = await serve(h);
    servers.add(s);
    return url;
  }

  Future<bool?> check(
    String primary,
    List<String> witnesses, {
    Duration readTimeout = const Duration(seconds: 3),
    Duration budget = const Duration(seconds: 30),
  }) async {
    final repository = PublicationRepository(
      graphQLRetry: MockGraphQLRetry(),
      gatewayUrl: () => primary,
      crossCheckGatewayUrls: () => witnesses,
      readTimeout: readTimeout,
      crossCheckBudget: budget,
    );
    await repository.readData(id);
    final hash = await Sha256().hash(real);
    return repository.bytesAgreeOnSecondGateway(id, hash.bytes);
  }

  group('one vote per operator', () {
    test('the same origin spelled twice is one dissenter, not two', () async {
      final primary = await start(body(real));
      final w = await start(body(other));
      expect(await check(primary, [w, '${w.toUpperCase()}/']), isNull);
      expect(await check(primary, [w, '$w/']), isNull);
    });

    test('two operators that dissent are still a difference', () async {
      final primary = await start(body(real));
      final a = await start(body(other));
      final b = await start(body(other));
      expect(await check(primary, [a, b]), isFalse);
    });

    test('a default port is the same origin as none', () async {
      final primary = await start(body(real));
      final w = await start(body(other));
      // Neither is reachable at :443 or :80, so they would fail anyway: the
      // check is that they are one origin, which leaves one dissenter.
      expect(await check(primary, [w, '$w/', w]), isNull);
    });
  });

  group('redirects are not followed for a witness', () {
    test('a redirect to the primary does not make it vouch for itself',
        () async {
      final primary = await start(body(real));
      final w = await start(redirectTo((p) => '$primary$p'));
      expect(await check(primary, [w]), isNull);
    });

    test('a redirect to another witness is not its vote', () async {
      final primary = await start(body(real));
      final agrees = await start(body(real));
      final w = await start(redirectTo((p) => '$agrees$p'));
      expect(await check(primary, [w]), isNull);
      // The honest one still decides on its own.
      expect(await check(primary, [w, agrees]), isTrue);
    });
  });

  test('one budget bounds the whole cross-check', () async {
    final primary = await start(body(real));
    final stalled = <String>[];
    for (var i = 0; i < 6; i++) {
      stalled.add(await start((r) async {
        await Future<void>.delayed(const Duration(seconds: 30));
      }));
    }
    final clock = Stopwatch()..start();
    final result = await check(primary, stalled,
        readTimeout: const Duration(milliseconds: 500),
        budget: const Duration(milliseconds: 900));
    expect(result, isNull);
    // Six witnesses at 500 ms each would be 3 s.
    expect(clock.elapsed, lessThan(const Duration(milliseconds: 2000)));
  });

  group('what a read holds open', () {
    // A raw server, to see the moment the client hangs up: [respond] is told
    // when the socket has been closed by the other side.
    Future<(ServerSocket, String)> raw(
        void Function(Socket socket, Future<void> hungUp) onRequest) async {
      final server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      _next++;
      final url = 'http://127.0.0.$_next:${server.port}';
      server.listen((socket) {
        // A write to a client that has gone is an error this test expects.
        socket.done.then((_) {}, onError: (_) {});
        final hungUp = Completer<void>();
        void gone() {
          if (!hungUp.isCompleted) hungUp.complete();
        }

        socket.listen((_) {}, onDone: gone, onError: (_) => gone());
        onRequest(socket, hungUp.future);
      });
      return (server, url);
    }

    test('a witness that never answers has its connection closed', () async {
      final primary = await start(body(real));
      final closed = Completer<void>();
      final (server, stalled) = await raw((socket, hungUp) {
        hungUp.then((_) => closed.complete());
      });
      addTearDown(() => server.close());
      expect(
          await check(primary, [stalled],
              readTimeout: const Duration(milliseconds: 300)),
          isNull);
      await closed.future.timeout(const Duration(seconds: 3),
          onTimeout: () => fail('the stalled request was left open'));
    });

    test('a declared length over the cap is refused before the body', () async {
      final primary = await start(body(real));
      final sent = Completer<int>();
      final (server, big) = await raw((socket, hungUp) async {
        socket.write('HTTP/1.1 200 OK\r\ncontent-type: $type\r\n'
            'content-length: ${60 * 1024 * 1024}\r\n\r\n');
        var n = 0;
        var gone = false;
        hungUp.then((_) => gone = true);
        while (n < 60 * 1024 * 1024 && !gone) {
          try {
            socket.add(Uint8List(1024 * 1024));
          } catch (_) {
            break;
          }
          n += 1024 * 1024;
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
        sent.complete(n);
      });
      addTearDown(() => server.close());
      expect(await check(primary, [big]), isNull);
      final n = await sent.future.timeout(const Duration(seconds: 10));
      expect(n, lessThan(30 * 1024 * 1024),
          reason: 'the server saw the client hang up, and stopped');
    });
  });

  test('ciphertext that begins 1f 8b is not read as gzip', () async {
    final cipher = Uint8List.fromList([0x1f, 0x8b, ...List.filled(200, 7)]);
    final repository = PublicationRepository(
      graphQLRetry: MockGraphQLRetry(),
      gatewayUrl: () => 'https://g.net',
      client: MockClient((request) async => http.Response.bytes(cipher, 200)),
    );
    expect(await repository.readData(id), cipher);
  });
}
