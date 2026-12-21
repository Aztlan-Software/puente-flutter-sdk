@TestOn('browser')
library;

import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

/// Browser-only: a real `fetch` (package:http's BrowserClient) against a
/// loopback server that answers every API call with a redirect. Run with
/// `dart test -p chrome test/transport/browser_redirect_test.dart`.
///
/// The server runs on the VM through `spawnHybridCode` and counts what it
/// receives, so the test can prove the browser neither followed the
/// redirect nor re-sent the request.

const _server = r'''
import 'dart:io';
import 'package:stream_channel/stream_channel.dart';

Future<void> hybridMain(StreamChannel<Object?> channel) async {
  final hits = <String, int>{};
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    await req.drain<void>();
    final res = req.response;
    res.headers.set('access-control-allow-origin', '*');
    if (req.method == 'OPTIONS') {
      res.headers
        ..set('access-control-allow-methods', 'GET, POST')
        ..set('access-control-allow-headers',
            req.headers.value('access-control-request-headers') ?? '*')
        ..set('access-control-max-age', '0');
      res.statusCode = 204;
    } else {
      final k = '${req.method} ${req.uri.path}';
      hits[k] = (hits[k] ?? 0) + 1;
      if (req.uri.path.startsWith('/elsewhere')) {
        res.statusCode = 200;
        res.headers.contentType = ContentType.json;
        res.write('{"id":"tx_elsewhere"}');
      } else {
        res.statusCode = 307;
        res.headers.set('location', '/elsewhere${req.uri.path}');
      }
    }
    await res.close();
  });
  channel.sink.add(server.port);
  await for (final msg in channel.stream) {
    if (msg == 'hits') channel.sink.add(Map<String, int>.of(hits));
  }
  await server.close(force: true);
}
''';

void main() {
  test(
      'a redirect is refused by the browser, surfaces as a TransportException '
      'and is never re-sent', () async {
    final channel = spawnHybridCode(_server);
    final replies = channel.stream.asBroadcastStream();
    final port = await replies.first as int;

    final client = PuenteClient(
      config: PuenteConfig(
        environment: PuenteEnvironment.testnet,
        tokenProvider: () async => 'fake-id-token',
        baseUrlOverride: Uri.parse('http://127.0.0.1:$port/v1'),
        maxRetries: 3,
        baseRetryDelay: Duration.zero,
      ),
    );
    addTearDown(client.close);

    try {
      await client.quotes.create(
        sourceAmount: const Money.fromMinor(100, Currency.usd),
        targetCurrency: Currency.mxn,
        idempotencyKey: 'idem-browser-1',
      );
      fail('expected TransportException');
    } on TransportException catch (e) {
      expect(e, isNot(isA<ApiException>()));
      expect(e.idempotencyKey, 'idem-browser-1');
      expect(e.message, contains('not retried'));
      expect(e.toString(), isNot(contains('/v1/quotes')));
    }

    try {
      await client.transfers.retrieve('tx_1');
      fail('expected TransportException');
    } on TransportException catch (e) {
      expect(e.toString(), isNot(contains('tx_1')));
    }

    channel.sink.add('hits');
    final hits = Map<String, int>.from(await replies.first as Map);
    // maxRetries is 3, yet each request reached the server once, and the
    // redirect target was never asked for.
    expect(hits['POST /v1/quotes'], 1);
    expect(hits['GET /v1/transfers/tx_1'], 1);
    expect(hits.keys.where((k) => k.contains('/elsewhere')), isEmpty);
    await channel.sink.close();
  });
}
