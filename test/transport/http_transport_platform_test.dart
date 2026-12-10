import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

/// Runs on the Dart VM (`dart test`) and in a browser
/// (`dart test -p chrome`). It pins the per-platform retry rule for an
/// attempt that got no response, using the transport's real platform
/// switch.

/// True when this test was compiled for the web.
const bool _isWeb = bool.fromEnvironment('dart.library.js_interop');

PuenteConfig _cfg({int maxRetries = 3}) => PuenteConfig(
      environment: PuenteEnvironment.testnet,
      tokenProvider: () async => 'fake-id-token',
      baseUrlOverride: Uri.parse('https://api.example.test/v1'),
      maxRetries: maxRetries,
      baseRetryDelay: Duration.zero,
    );

void main() {
  group('retry rule for an attempt with no response', () {
    test('the decision function, both platforms', () {
      final fetchFailure = http.ClientException('Failed to fetch');
      expect(
        HttpTransport.retriesTransportError(fetchFailure, isWeb: true),
        isFalse,
      );
      expect(
        HttpTransport.retriesTransportError(fetchFailure, isWeb: false),
        isTrue,
      );
      // An aborted request is a ClientException too.
      expect(
        HttpTransport.retriesTransportError(http.RequestAbortedException(),
            isWeb: true),
        isFalse,
      );
      for (final isWeb in [true, false]) {
        expect(
          HttpTransport.retriesTransportError(TimeoutException('t'),
              isWeb: isWeb),
          isTrue,
          reason: 'a timeout is retried (isWeb: $isWeb)',
        );
        expect(
          HttpTransport.retriesTransportError(StateError('x'), isWeb: isWeb),
          isTrue,
        );
      }
    });

    test(
        'a POST whose fetch fails is sent once on the web and retried on the '
        'VM (this platform: ${_isWeb ? 'web' : 'vm'})', () async {
      final sent = <http.Request>[];
      final client = PuenteClient(
        config: _cfg(),
        innerHttpClient: MockClient((req) async {
          sent.add(req);
          // What BrowserClient throws when fetch refuses a redirect.
          throw http.ClientException('Failed to fetch', req.url);
        }),
      );
      addTearDown(client.close);
      try {
        await client.quotes.create(
          sourceAmount: const Money.fromMinor(100, Currency.usd),
          targetCurrency: Currency.mxn,
          idempotencyKey: 'idem-web-1',
        );
        fail('expected TransportException');
      } on TransportException catch (e) {
        expect(e.idempotencyKey, 'idem-web-1');
        if (_isWeb) {
          expect(e.message, contains('not retried'));
        }
      }
      expect(sent, hasLength(_isWeb ? 1 : 4));
      for (final r in sent) {
        expect(r.followRedirects, isFalse);
        expect(r.method, 'POST');
      }
    });

    test('a 503 is still retried on every platform', () async {
      var calls = 0;
      final client = PuenteClient(
        config: _cfg(maxRetries: 2),
        innerHttpClient: MockClient((req) async {
          calls++;
          return http.Response('{"error":"unavailable"}', 503,
              headers: const {'content-type': 'application/json'});
        }),
      );
      addTearDown(client.close);
      await expectLater(
        client.transfers.list(),
        throwsA(isA<ApiException>()),
      );
      expect(calls, 3);
    });
  });
}
