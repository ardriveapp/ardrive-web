import 'dart:convert';
import 'dart:typed_data';

import 'package:ardrive/publication/data/publication_repository.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../../test_utils/utils.dart';

/// The witness agreement rule (docs/ArweaveFS.md, "Cross-checking"): agree as
/// soon as one witness serves identical bytes; differ only when two
/// witnesses served plausible, different bytes and none agreed; otherwise
/// the check can't be made.
void main() {
  final id = 'A' * 43;
  final real = utf8.encode('real settings');
  final other = utf8.encode('other settings');

  http.Response data(List<int> bytes) =>
      http.Response.bytes(bytes, 200, headers: {'content-type': 'text/plain'});

  // How a witness fails or answers.
  Future<http.Response> honest(http.Request r) async => data(real);
  Future<http.Response> dissent(http.Request r) async => data(other);
  Future<http.Response> dns(http.Request r) async =>
      throw http.ClientException('Failed host lookup');
  Future<http.Response> tls(http.Request r) async =>
      throw http.ClientException('CERTIFICATE_VERIFY_FAILED');
  Future<http.Response> notFound(http.Request r) async =>
      http.Response('no', 404);
  // ar-io.dev, 2026-12-02: 200 application/json wrapping the body.
  Future<http.Response> envelope(http.Request r) async => http.Response(
      jsonEncode({'accept-ranges': 'bytes', 'body': 'real settings'}), 200,
      headers: {'content-type': 'application/json'});

  Future<bool?> check(
      Map<String, Future<http.Response> Function(http.Request)>
          witnesses) async {
    final repository = PublicationRepository(
      graphQLRetry: MockGraphQLRetry(),
      gatewayUrl: () => 'https://g.net',
      crossCheckGatewayUrls: () =>
          [for (final h in witnesses.keys) 'https://$h'],
      client: MockClient((request) async {
        if (request.url.host == 'g.net') return data(real);
        return witnesses[request.url.host]!(request);
      }),
    );
    // The primary read the caller made, which records its type.
    await repository.readData(id);
    final hash = await Sha256().hash(real);
    return repository.bytesAgreeOnSecondGateway(id, hash.bytes);
  }

  group('a broken witness is not a difference', () {
    for (final (name, broken) in [
      ('a DNS failure', dns),
      ('a TLS failure', tls),
      ('a 404', notFound),
      ('a JSON envelope', envelope),
    ]) {
      test(name, () async {
        expect(await check({'a.net': broken}), isNull);
        expect(await check({'a.net': broken, 'b.net': broken}), isNull);
      });
      test('$name, then an honest witness', () async {
        expect(await check({'a.net': broken, 'b.net': honest}), isTrue);
      });
    }

    test('an envelope is not a vote beside one dissenter', () async {
      expect(await check({'a.net': envelope, 'b.net': dissent}), isNull);
    });
  });

  test('one dissenter and one that agrees: agreement', () async {
    expect(await check({'a.net': dissent, 'b.net': honest}), isTrue);
    expect(await check({'a.net': honest, 'b.net': dissent}), isTrue);
  });

  test('one dissenter alone can not be told from a bad witness', () async {
    expect(await check({'a.net': dissent}), isNull);
    expect(await check({'a.net': dissent, 'b.net': dns}), isNull);
  });

  test('two dissenters, none agreeing: a difference', () async {
    expect(await check({'a.net': dissent, 'b.net': dissent}), isFalse);
    expect(await check({'a.net': dissent, 'b.net': dns, 'c.net': dissent}),
        isFalse);
  });

  test('a witness of another type is a bad witness, not a difference',
      () async {
    Future<http.Response> html(http.Request r) async =>
        http.Response.bytes(other, 200, headers: {'content-type': 'text/html'});
    expect(await check({'a.net': html, 'b.net': html}), isNull);
  });

  test('no witness answering is "can not check"', () async {
    expect(await check({}), isNull);
    expect(
        await check({'a.net': dns, 'b.net': tls, 'c.net': notFound}), isNull);
  });

  test('witnesses are not asked once one agrees', () async {
    final asked = <String>[];
    final repository = PublicationRepository(
      graphQLRetry: MockGraphQLRetry(),
      gatewayUrl: () => 'https://g.net',
      crossCheckGatewayUrls: () => const ['https://a.net', 'https://b.net'],
      client: MockClient((request) async {
        asked.add(request.url.host);
        return data(real);
      }),
    );
    await repository.readData(id);
    final hash = await Sha256().hash(real);
    expect(await repository.bytesAgreeOnSecondGateway(id, hash.bytes), isTrue);
    expect(asked, ['g.net', 'a.net']);
    expect(Uint8List(0), isEmpty);
  });
}
