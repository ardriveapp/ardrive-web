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

// A raw server, to see the moment the client hangs up: [respond] is told
// when the socket has been closed by the other side.
Future<(ServerSocket, String)> _raw(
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

  // A server on a fixed loopback address, so two of them share a host and
  // differ only in their port.
  Future<String> startAt(String host, Handler h) async {
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    server.listen((r) async {
      try {
        await h(r);
      } catch (_) {}
    });
    servers.add(server);
    return 'http://$host:${server.port}';
  }

  group('one vote per operator', () {
    test('a trailing slash is the same witness', () async {
      final primary = await start(body(real));
      final w = await start(body(other));
      expect(await check(primary, [w, '$w/']), isNull);
    });

    test('the same host on another port is the same operator', () async {
      final primary = await start(body(real));
      final a = await startAt('127.0.0.90', body(other));
      final b = await startAt('127.0.0.90', body(other));
      expect(await check(primary, [a, b]), isNull);
    });

    test('the same host in another case is the same operator', () async {
      final primary = await start(body(real));
      final a = await startAt('localhost', body(other));
      final b = a.replaceFirst('localhost', 'LOCALHOST');
      expect(await check(primary, [a, b]), isNull);
    });

    test('two operators that dissent are still a difference', () async {
      final primary = await start(body(real));
      final a = await start(body(other));
      final b = await start(body(other));
      expect(await check(primary, [a, b]), isFalse);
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
    test('a witness that never answers has its connection closed', () async {
      final primary = await start(body(real));
      final closed = Completer<void>();
      final (server, stalled) = await _raw((socket, hungUp) {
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
      final (server, big) = await _raw((socket, hungUp) async {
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

  test('an over-cap body with no declared length ends its connection',
      () async {
    final primary = await start(body(real));
    final done = Completer<int>();
    final (server, big) = await _raw((socket, hungUp) async {
      // No content-length: the body just keeps coming.
      socket.write('HTTP/1.1 200 OK\r\ncontent-type: $type\r\n\r\n');
      var n = 0;
      var gone = false;
      hungUp.then((_) => gone = true);
      while (n < 120 * 1024 * 1024 && !gone) {
        try {
          socket.add(Uint8List(1024 * 1024));
        } catch (_) {
          break;
        }
        n += 1024 * 1024;
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      done.complete(n);
    });
    addTearDown(() => server.close());
    expect(await check(primary, [big]), isNull);
    final n = await done.future.timeout(const Duration(seconds: 20));
    expect(n, lessThan(100 * 1024 * 1024),
        reason: 'the server saw the client hang up soon after the cap');
  });

  test('the client of a read is closed when the read ends, over the cap too',
      () async {
    // Cancelling the body already hangs up on the VM; closing the client is
    // what frees it, and in the browser aborts the fetch.
    final primary = await start(body(real));
    final big = await start((r) async {
      r.response.headers.set('content-type', type);
      r.response.contentLength = 60 * 1024 * 1024;
      await r.response.close();
    });
    final closes = <bool>[];
    final repository = PublicationRepository(
      graphQLRetry: MockGraphQLRetry(),
      gatewayUrl: () => primary,
      crossCheckGatewayUrls: () => [big],
      readClientFactory: (witness) =>
          _CountingClient(() => closes.add(witness)),
    );
    await repository.readData(id);
    final hash = await Sha256().hash(real);
    expect(await repository.bytesAgreeOnSecondGateway(id, hash.bytes), isNull);
    // One close for the primary's read, one for the witness's over-cap read.
    expect(closes, [false, true]);
  });

  group('ArDrive\'s own gateways are the witnesses', () {
    Future<Set<String>> asked({
      required String primary,
      List<String>? witnesses,
    }) async {
      final hosts = <String>{};
      final repository = PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => primary,
        crossCheckGatewayUrls: witnesses == null ? null : () => witnesses,
        client: MockClient((request) async {
          if (request.url.host != Uri.parse(primary).host) {
            hosts.add(request.url.host);
          }
          return http.Response.bytes(real, 200,
              headers: {'content-type': 'text/plain'});
        }),
      );
      await repository.readData(id);
      final hash = await Sha256().hash(real);
      await repository.bytesAgreeOnSecondGateway(id, hash.bytes);
      return hosts;
    }

    test('the default witness of ardrive.net is turbo-gateway.com', () async {
      expect(
          await asked(primary: 'https://ardrive.net'), {'turbo-gateway.com'});
    });

    test('and of turbo-gateway.com it is ardrive.net', () async {
      expect(
          await asked(primary: 'https://turbo-gateway.com'), {'ardrive.net'});
    });

    test('an alias may witness the other', () async {
      expect(
          await asked(
              primary: 'https://ardrive.net',
              witnesses: ['https://turbo-gateway.com']),
          {'turbo-gateway.com'});
    });

    test('a host never witnesses itself', () async {
      expect(
          await asked(
              primary: 'https://ardrive.net',
              witnesses: ['https://ardrive.net', 'https://ARDRIVE.net:443/']),
          isEmpty);
    });

    test('the default list is only ArDrive\'s own two gateways', () {
      expect(defaultCrossCheckGatewayUrls,
          ['https://turbo-gateway.com', 'https://ardrive.net']);
    });

    test('a user\'s data gateway can not add a vote', () {
      final main = File('lib/main.dart').readAsStringSync();
      final at = main.indexOf('PublicationRepository(');
      final block = main.substring(at, main.indexOf('),', at));
      expect(block, isNot(contains('crossCheckGatewayUrls')));
    });
  });

  group('the viewer name is also resolved through ar.io', () {
    // `ardrive.<primary>` and `ardrive.ar.io` answer HEAD with an id.
    Future<PublicationRepository> repo({
      required Future<http.Response> Function(http.Request) arIo,
      List<http.Request>? seen,
    }) async {
      const resolved = 'kQJt49W-uYw_E7YSqQqkUARNZPg4H38hFnOMP4hf9MA';
      return PublicationRepository(
        graphQLRetry: MockGraphQLRetry(),
        gatewayUrl: () => 'https://ardrive.net',
        client: MockClient((request) async {
          if (request.url.host == 'ardrive.ardrive.net') {
            return http.Response('', 200,
                headers: {'x-arns-resolved-id': resolved});
          }
          if (request.url.host == 'ardrive.ar.io') {
            seen?.add(request);
            return arIo(request);
          }
          // The manifest itself: absent, so a run that gets this far stops.
          return http.Response('no', 404);
        }),
      );
    }

    Future<Object?> run(PublicationRepository r) async {
      try {
        await r.readRelease('ardrive');
        return null;
      } catch (e) {
        return e;
      }
    }

    test('agreeing goes on to read the release', () async {
      final seen = <http.Request>[];
      final e = await run(await repo(
          seen: seen,
          arIo: (r) async => http.Response('', 200, headers: {
                'x-arns-resolved-id':
                    'kQJt49W-uYw_E7YSqQqkUARNZPg4H38hFnOMP4hf9MA'
              })));
      expect(e, isA<PublicationReadException>());
      expect((e! as PublicationReadException).message,
          contains('kQJt49W-uYw_E7YSqQqkUARNZPg4H38hFnOMP4hf9MA'),
          reason: 'it got as far as the manifest');
      expect(e, isNot(isA<PublicationNameMismatch>()));
      expect(seen.single.method, 'HEAD');
      expect(seen.single.followRedirects, isFalse);
    });

    test('a different id refuses', () async {
      final e = await run(await repo(
          arIo: (r) async => http.Response('', 200, headers: {
                'x-arns-resolved-id': 'A' * 43,
              })));
      expect(e, isA<PublicationNameMismatch>());
    });

    test('unreachable, a redirect, another status or no id is try again',
        () async {
      for (final arIo in <Future<http.Response> Function(http.Request)>[
        (r) async => throw http.ClientException('Failed host lookup'),
        (r) async => http.Response('', 302,
            headers: {'location': 'https://elsewhere.test/'}),
        (r) async => http.Response('', 503),
        (r) async => http.Response('', 200),
      ]) {
        final e = await run(await repo(arIo: arIo));
        expect(e, isA<PublicationReadException>());
        expect(e, isNot(isA<PublicationNameMismatch>()));
        expect((e! as PublicationReadException).message,
            contains('Try again in a minute'));
      }
    });
  });

  test('the default budget is a minute', () {
    expect(crossCheckTimeBudget, const Duration(seconds: 60));
  });

  test('a tight budget is kept to, per read and in all', () async {
    final primary = await start(body(real));
    final stalled = <String>[];
    for (var i = 0; i < 4; i++) {
      stalled.add(await start((r) async {
        await Future<void>.delayed(const Duration(seconds: 30));
      }));
    }
    final clock = Stopwatch()..start();
    expect(
        await check(primary, stalled,
            readTimeout: const Duration(milliseconds: 800),
            budget: const Duration(milliseconds: 900)),
        isNull);
    // Without the per-read clip, the second read alone would take 800 ms more.
    expect(clock.elapsed, lessThan(const Duration(milliseconds: 1200)));
  });

  test(
      'witnesses are read the way the primary was: ciphertext starting 1f 8b agrees',
      () async {
    final cipher = Uint8List.fromList([0x1f, 0x8b, ...List.filled(200, 9)]);
    final repository = PublicationRepository(
      graphQLRetry: MockGraphQLRetry(),
      gatewayUrl: () => 'https://g.net',
      crossCheckGatewayUrls: () => const ['https://a.net', 'https://b.net'],
      client: MockClient((request) async => http.Response.bytes(cipher, 200)),
    );
    await repository.readData(id);
    final hash = await Sha256().hash(cipher);
    expect(await repository.bytesAgreeOnSecondGateway(id, hash.bytes), isTrue);
  });

  test('the body of a non-200 answer is not read', () async {
    final primary = await start(body(real));
    final done = Completer<int>();
    final (server, bad) = await _raw((socket, hungUp) async {
      socket.write('HTTP/1.1 503 Service Unavailable\r\n'
          'content-type: $type\r\n\r\n');
      var n = 0;
      var gone = false;
      hungUp.then((_) => gone = true);
      while (n < 100 * 1024 * 1024 && !gone) {
        try {
          socket.add(Uint8List(1024 * 1024));
        } catch (_) {
          break;
        }
        n += 1024 * 1024;
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      done.complete(n);
    });
    addTearDown(() => server.close());
    expect(await check(primary, [bad]), isNull);
    expect(await done.future.timeout(const Duration(seconds: 20)),
        lessThan(20 * 1024 * 1024),
        reason: 'stopped well before the 48 MiB cap would have');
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

/// A real client that says when it is closed.
class _CountingClient extends http.BaseClient {
  _CountingClient(this.onClose);

  final void Function() onClose;
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    onClose();
    _inner.close();
  }
}
