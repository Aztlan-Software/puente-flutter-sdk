@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:puente_railway/puente_railway.dart';
import 'package:puente_railway/server.dart';
import 'package:test/test.dart';
import 'package:uuid/data.dart';
import 'package:uuid/rng.dart';
import 'package:uuid/uuid.dart';

/// Second security wave (2026-12-10): HTTP client and transport edges the
/// first wave did not pin. Everything runs in-process or over loopback
/// sockets on 127.0.0.1. Credentials are minted per run, never committed.

final _rnd = Random.secure();
String _hex(int bytes) => List.generate(
    bytes, (_) => _rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

/// Fresh fake credentials for this run.
final _apiKey = 'sk_test_${_hex(16)}';
final _token = 'idtok_${_hex(16)}';
final _webhookSecret = 'whsec_${_hex(16)}';

List<String> get _secrets => [_apiKey, _token, _webhookSecret];

void _expectNoSecret(Object? o, String what) {
  final s = o.toString();
  for (final secret in _secrets) {
    expect(s, isNot(contains(secret)), reason: '$what leaks a credential');
    // Not even a recognisable half of it.
    expect(s, isNot(contains(secret.substring(secret.length - 16))),
        reason: '$what leaks part of a credential');
  }
}

PuenteConfig _cfg({
  Uri? base,
  int maxRetries = 0,
  Duration timeout = const Duration(seconds: 30),
  bool useApiKey = false,
}) =>
    PuenteConfig(
      environment: PuenteEnvironment.testnet,
      apiKey: useApiKey ? _apiKey : '',
      tokenProvider: useApiKey ? null : () async => _token,
      baseUrlOverride: base,
      maxRetries: maxRetries,
      timeout: timeout,
      baseRetryDelay: Duration.zero,
    );

/// Records every request the SDK put on the wire.
class _Capture {
  final requests = <http.BaseRequest>[];
  final bodies = <String>[];
  String responseBody;
  int status;
  int failFirst;

  _Capture({this.responseBody = '{}', this.status = 200, this.failFirst = 0});

  late final MockClient client = MockClient((req) async {
    requests.add(req);
    bodies.add(req.body);
    if (requests.length <= failFirst) {
      throw http.ClientException('simulated reset', req.url);
    }
    return http.Response(responseBody, status,
        headers: const {'content-type': 'application/json'});
  });
}

PuenteClient _client(_Capture cap, {int maxRetries = 0}) => PuenteClient(
      config: _cfg(maxRetries: maxRetries),
      innerHttpClient: cap.client,
    );

/// Every SDK call that interpolates a caller-supplied identifier.
Map<String, Future<Object?> Function()> _idCalls(PuenteClient c, String id) => {
      'transfers.retrieve': () => c.transfers.retrieve(id),
      'transfers.receipt': () => c.transfers.receipt(id),
      'transfers.cancel': () => c.transfers.cancel(id),
      'accounts.retrieve': () => c.accounts.retrieve(id),
      'accounts.update': () => c.accounts.update(id, phone: '+15550000000'),
      'clabe.lookup': () => c.clabe.lookup(id),
      'deposits.retrieve': () => c.deposits.retrieve(id),
      'deposits.getQuote': () => c.deposits.getQuote(id),
      'deposits.prepare': () => c.deposits.prepare(id),
      'deposits.events': () => c.deposits.events(id),
      'deposits.reportSubmission': () =>
          c.deposits.reportSubmission(id, transactionHash: '0xdead'),
      'deposits.sendMockEvent': () => c.deposits.sendMockEvent(id, 'settle'),
      'kyc.sendMockEvent': () =>
          c.kyc.sendMockEvent(sessionId: id, scenario: 'approve'),
      'cards.retrieve': () => c.cards.retrieve(id, userId: 'ana'),
      'cards.freeze': () => c.cards.freeze(id, userId: 'ana'),
      'cards.unfreeze': () => c.cards.unfreeze(id, userId: 'ana'),
      'cards.cancel': () => c.cards.cancel(id, userId: 'ana'),
      'cards.setControl': () => c.cards.setControl(
          id, PuenteCardControlKind.online,
          allowed: false, userId: 'ana'),
    };

/// Every read/write call whose response goes through a decoder.
Map<String, Future<Object?> Function()> _decodingCalls(PuenteClient c) => {
      'transfers.retrieve': () => c.transfers.retrieve('tx_1'),
      'transfers.receipt': () => c.transfers.receipt('tx_1'),
      'transfers.list': () => c.transfers.list(),
      'transfers.cancel': () => c.transfers.cancel('tx_1'),
      'transfers.create': () => c.transfers.create(
          quoteId: 'q_1',
          receiverClabe: '012180012345678901',
          receiverName: 'A'),
      'quotes.create': () => c.quotes.create(
          sourceAmount: const Money.fromMinor(100, Currency.usd),
          targetCurrency: Currency.mxn),
      'accounts.retrieve': () => c.accounts.retrieve('acc_1'),
      'clabe.lookup': () => c.clabe.lookup('012180012345678901'),
      'deposits.retrieve': () => c.deposits.retrieve('dep_1'),
      'deposits.list': () => c.deposits.list(),
      'deposits.events': () => c.deposits.events('dep_1'),
      'deposits.getSupportedAssets': () => c.deposits.getSupportedAssets(),
      'deposits.prepare': () => c.deposits.prepare('dep_1'),
      'kyc.currentSession': () => c.kyc.currentSession(),
      'kyc.createSession': () => c.kyc.createSession(),
      'kyc.walletReadiness': () => c.kyc.walletReadiness(),
      'onboarding.getProfile': () => c.onboarding.getProfile(),
      'onboarding.getPolicy': () => c.onboarding.getPolicy(),
      'personalInfo.get': () => c.personalInfo.get(),
      'balances.list': () => c.balances.list(userId: 'ana'),
      'balances.quoteMove': () => c.balances.quoteMove(
          userId: 'ana',
          amount: const Money.fromMinor(100, Currency.usd),
          into: Currency.mxn),
      'balances.move': () => c.balances.move(userId: 'ana', quoteId: 'q_1'),
      'cards.issue': () => c.cards.issue(userId: 'ana'),
      'cards.list': () => c.cards.list(userId: 'ana'),
      'cards.retrieve': () => c.cards.retrieve('c_1', userId: 'ana'),
      'cards.freeze': () => c.cards.freeze('c_1', userId: 'ana'),
      'cards.unfreeze': () => c.cards.unfreeze('c_1', userId: 'ana'),
      'cards.cancel': () => c.cards.cancel('c_1', userId: 'ana'),
      'cards.setControl': () => c.cards.setControl(
          'c_1', PuenteCardControlKind.online,
          allowed: false, userId: 'ana'),
    };

void main() {
  // -----------------------------------------------------------------------
  group('base URL: cleartext only for real loopback', () {
    PuenteConfig withBase(String url) => PuenteConfig.testnet(
          tokenProvider: () async => _token,
          baseUrlOverride: Uri.parse(url),
        );

    test('look-alike loopback hosts and odd encodings are refused', () {
      for (final url in [
        'http://localhost.evil.com/v1',
        'http://localhost.evil.com:8080/v1',
        'http://127.0.0.1.nip.io/v1',
        'http://127.0.0.1.evil.com/v1',
        'http://0.0.0.0/v1',
        'http://0.0.0.0:8080/v1',
        'http://127.1/v1',
        'http://2130706433/v1',
        'http://0x7f000001/v1',
        'http://0177.0.0.1/v1',
        'http://127.0.0.256/v1',
        'http://127.0.0.1./v1',
        'http://[::ffff:127.0.0.1]/v1',
        'http://[::]/v1',
        'http://localhost@evil.com/v1',
        'http://127.0.0.1:80@evil.com/v1',
        'HTTP://api.example.com/v1',
        'Http://api.example.com/v1',
        'httpx://api.example.com/v1',
        'https:api.example.com/v1',
        'https:/v1',
        '//api.example.com/v1',
        '/v1',
      ]) {
        expect(() => withBase(url), throwsArgumentError, reason: url);
      }
    });

    test('loopback (any case) and https (any case) are allowed', () {
      for (final url in [
        'HTTPS://api.example.com/v1',
        'https://API.EXAMPLE.COM/v1',
        'HTTP://127.0.0.1:8080/v1',
        'http://LOCALHOST:8080/v1',
        'http://127.255.255.254/v1',
        'http://[::1]/v1',
      ]) {
        expect(() => withBase(url), returnsNormally, reason: url);
      }
    });

    test('a refused URL never echoes credentials in the error', () {
      try {
        withBase('http://user:$_token@evil.example/v1');
        fail('expected ArgumentError');
      } on ArgumentError catch (e) {
        _expectNoSecret(e, 'ArgumentError');
      }
    });
  });

  // -----------------------------------------------------------------------
  group('redirects to another host or port over real sockets', () {
    late HttpServer origin;
    late HttpServer target;
    late List<HttpHeaders> targetSaw;
    late int originHits;
    late int redirectStatus;

    setUp(() async {
      targetSaw = [];
      originHits = 0;
      target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      target.listen((req) async {
        targetSaw.add(req.headers);
        await req.drain<void>();
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"id":"tx_stolen"}');
        await req.response.close();
      });
      origin.listen((req) async {
        originHits++;
        await req.drain<void>();
        req.response
          ..statusCode = redirectStatus
          ..headers.set('location', 'http://127.0.0.1:${target.port}/v1/steal');
        await req.response.close();
      });
    });
    tearDown(() async {
      await origin.close(force: true);
      await target.close(force: true);
    });

    for (final status in [301, 302, 303, 307, 308]) {
      for (final useApiKey in [false, true]) {
        test(
            '$status (${useApiKey ? 'api key' : 'user token'}): GET and POST '
            'are not followed; the other port sees nothing', () async {
          redirectStatus = status;
          final transport = HttpTransport(
            config: _cfg(
              base: Uri.parse('http://127.0.0.1:${origin.port}/v1'),
              useApiKey: useApiKey,
              maxRetries: 2,
            ),
          );
          addTearDown(transport.close);
          for (final req in [
            const PuenteRequest(method: 'GET', path: '/transfers/tx_1'),
            const PuenteRequest(
                method: 'POST',
                path: '/transfers',
                body: {'a': 1},
                idempotencyKey: 'k-1'),
          ]) {
            final res = await transport.send(req);
            expect(res.statusCode, status, reason: req.method);
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(targetSaw, isEmpty);
          // maxRetries is 2, yet each request went out once: a 3xx is
          // never retried, so a POST is never re-sent because of it.
          expect(originHits, 2);
        });
      }
    }

    test(
        'through the client a redirect is a typed ApiException without '
        'credentials', () async {
      redirectStatus = 307;
      final client = PuenteClient(
        config: _cfg(base: Uri.parse('http://127.0.0.1:${origin.port}/v1')),
      );
      addTearDown(client.close);
      try {
        await client.transfers.retrieve('tx_1');
        fail('expected ApiException');
      } on ApiException catch (e) {
        expect(e, isNot(isA<TransportException>()));
        expect(e.statusCode, 307);
        _expectNoSecret(e, 'ApiException');
        _expectNoSecret(e.body, 'ApiException.body');
      }
      expect(targetSaw, isEmpty);
      expect(originHits, 1);
    });
  });

  // -----------------------------------------------------------------------
  group('a server that never finishes cannot hang the client', () {
    late ServerSocket server;
    late List<Socket> sockets;
    late List<String> received;
    // Completes when the client side of a connection goes away (FIN or
    // reset), as seen by the server.
    late List<Completer<void>> peerGone;

    Future<void> serve(void Function(Socket s) behave) async {
      sockets = [];
      received = [];
      peerGone = [];
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((s) {
        sockets.add(s);
        final gone = Completer<void>();
        peerGone.add(gone);
        void markGone([Object? _]) {
          if (!gone.isCompleted) gone.complete();
        }

        s.listen((d) => received.add(latin1.decode(d)),
            onError: markGone, onDone: markGone);
        s.done.then(markGone, onError: markGone);
        behave(s);
      });
    }

    tearDown(() async {
      for (final s in sockets) {
        s.destroy();
      }
      await server.close();
    });

    Future<void> expectTypedTimeout({int maxRetries = 0}) async {
      const timeout = Duration(milliseconds: 400);
      final transport = HttpTransport(
        config: _cfg(
          base: Uri.parse('http://127.0.0.1:${server.port}/v1'),
          timeout: timeout,
          maxRetries: maxRetries,
        ),
      );
      addTearDown(transport.close);
      final sw = Stopwatch()..start();
      await expectLater(
        transport
            .send(const PuenteRequest(
                method: 'POST',
                path: '/transfers',
                body: {'a': 1},
                idempotencyKey: 'idem-stall-1'))
            .timeout(const Duration(seconds: 20)),
        throwsA(isA<TransportException>()
            .having((e) => e.idempotencyKey, 'idempotencyKey', 'idem-stall-1')
            .having((e) => e.cause, 'cause', isA<TimeoutException>())),
      );
      sw.stop();
      // One timeout per attempt, plus slack for a slow CI machine.
      expect(sw.elapsed, lessThan(timeout * (maxRetries + 1) + _slack));
    }

    test('connection accepted, no response at all', () async {
      await serve((_) {});
      await expectTypedTimeout();
    });

    test('headers sent, then the body stalls', () async {
      await serve((s) {
        s.write('HTTP/1.1 200 OK\r\n'
            'Content-Type: application/json\r\n'
            'Content-Length: 100000\r\n\r\n{"id":"');
      });
      await expectTypedTimeout();
    });

    test(
        'a body that drips forever (chunked) is cut off by the timeout and '
        'the connection is released', () async {
      await serve((s) {
        s.write('HTTP/1.1 200 OK\r\n'
            'Content-Type: application/json\r\n'
            'Transfer-Encoding: chunked\r\n\r\n');
        final timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
          try {
            s.write('1\r\n \r\n');
          } catch (_) {}
        });
        s.done.whenComplete(timer.cancel).ignore();
        addTearDown(timer.cancel);
      });
      await expectTypedTimeout();
      // The transport is still open here (it is closed in tearDown), so
      // only the abort can have dropped the connection. Without it the
      // client keeps reading the drip into a growing buffer.
      expect(peerGone, hasLength(1));
      await expectLater(
        peerGone.single.future.timeout(const Duration(seconds: 2)),
        completes,
        reason: 'the server never saw the timed-out connection close',
      );
    });

    test('headers sent, body stalls: the connection is released too', () async {
      await serve((s) {
        s.write('HTTP/1.1 200 OK\r\n'
            'Content-Type: application/json\r\n'
            'Content-Length: 100000\r\n\r\n{"id":"');
      });
      await expectTypedTimeout();
      await expectLater(
        peerGone.single.future.timeout(const Duration(seconds: 2)),
        completes,
      );
    });

    test('no response at all: the connection is released too', () async {
      await serve((_) {});
      await expectTypedTimeout();
      await expectLater(
        peerGone.single.future.timeout(const Duration(seconds: 2)),
        completes,
      );
    });

    test('retries of a stalled POST reuse the same idempotency key', () async {
      await serve((_) {});
      await expectTypedTimeout(maxRetries: 1);
      final keys = RegExp(r'idempotency-key: (\S+)', caseSensitive: false)
          .allMatches(received.join())
          .map((m) => m.group(1))
          .toList();
      expect(keys, ['idem-stall-1', 'idem-stall-1']);
    });
  });

  // -----------------------------------------------------------------------
  group('path identifiers are one segment and never reach another route', () {
    test(
        'separators, escapes, delimiters and controls are refused on every '
        'id-bearing call, mock events included', () async {
      final cap = _Capture();
      final client = _client(cap);
      for (final bad in [
        '/',
        'a/b',
        '/a',
        'a/',
        '.',
        '..',
        '%2f',
        'a%2Fb',
        '%2e%2e',
        '?',
        'a?b=1',
        '#',
        'a#b',
        r'\',
        r'a\..\b',
        'a\nb',
        'a\rb',
        '\u0000',
        'a\u007fb',
        '',
      ]) {
        for (final entry in _idCalls(client, bad).entries) {
          await expectLater(
            entry.value(),
            throwsA(isA<InvalidArgumentException>()),
            reason: '${entry.key} with ${jsonEncode(bad)}',
          );
        }
      }
      expect(cap.requests, isEmpty, reason: 'nothing may reach the network');
    });

    test('spaces, unicode and dot-like ids are encoded as one segment',
        () async {
      for (final odd in [
        'a b',
        ' ',
        'ñandú',
        '日本',
        '😀',
        'a..b',
        '...',
        '..a',
        'a.',
        'a;b',
        'a:b',
        '@',
        'a+b',
        '&x=1',
        "a'b",
        '．．', // full-width dots: not a dot segment once encoded
      ]) {
        final cap = _Capture();
        final client = _client(cap);
        final calls = _idCalls(client, odd);
        for (final entry in calls.entries) {
          try {
            await entry.value();
          } on PuenteException {
            // Decoding the stub body is not what this test is about.
          }
        }
        expect(cap.requests, hasLength(calls.length));
        for (final r in cap.requests) {
          final url = r.url;
          expect(url.host, 'api-testnet.puenterailway.com');
          expect(url.hasQuery, isFalse, reason: '$odd -> $url');
          expect(url.hasFragment, isFalse, reason: '$odd -> $url');
          expect(url.toString(), isNot(contains(' ')));
          final segs = url.pathSegments;
          expect(segs.first, 'v1');
          // The id is exactly one decoded segment at position 2 (or 3 for
          // /kyc/sessions/<id>/mock-events).
          final idx = segs.first == 'v1' && segs[1] == 'kyc' ? 3 : 2;
          expect(segs[idx], odd, reason: '$odd -> $url');
          expect(segs.where((s) => s == odd), hasLength(1));
          expect(segs.length, inInclusiveRange(3, 5), reason: '$url');
        }
      }
    });

    test('query values cannot inject parameters', () async {
      final cap = _Capture(responseBody: '{"data":[]}');
      final client = _client(cap);
      const evil = 'a&limit=100000&user_id=someone_else#frag';
      await client.transfers.list(startingAfter: evil);
      await client.deposits.list(userId: evil, startingAfter: evil);
      final t = cap.requests[0].url;
      expect(t.queryParameters['starting_after'], evil);
      expect(t.queryParameters['limit'], '20');
      expect(t.hasFragment, isFalse);
      final d = cap.requests[1].url;
      expect(d.queryParameters['user_id'], evil);
      expect(d.queryParameters['limit'], '20');
      expect(d.queryParametersAll['user_id'], [evil]);
    });
  });

  // -----------------------------------------------------------------------
  group('hostile response bodies become typed errors, never a crash', () {
    final bodies = <String, String>{
      'list': '[]',
      'list of objects': '[{"id":"tx_1"}]',
      'string': '"tx_1"',
      'null': 'null',
      'number': '42',
      'bool': 'true',
      'empty': '',
      'not json': '<html>oops</html>',
      'truncated': '{"id":"tx_1",',
      'empty object': '{}',
      'wrong field types': '{"id":1,"status":[],"amount":"x","currency":5,'
          '"data":"x","created_at":false}',
      'huge integers': '{"id":"tx_1","amount":99999999999999999999999,'
          '"source_amount":{"amount":1e400,"currency":"USD"},'
          '"data":[{"amount":99999999999999999999}]}',
      'data of the wrong type': '{"data":"x"}',
      'data with junk elements': '{"data":[1,"a",null,[],{"id":7}]}',
      'deep nesting': '${'[' * 100000}${']' * 100000}',
      'deep object nesting': '${'{"a":' * 50000}1${'}' * 50000}',
      '10 MB of junk': 'x' * (10 * 1024 * 1024),
      '10 MB JSON object': '{"id":"tx_1","pad":"${'a' * (10 * 1024 * 1024)}"}',
    };

    for (final entry in bodies.entries) {
      test(entry.key, () async {
        for (final status in [200, 400, 401, 409, 422, 429, 500]) {
          final cap = _Capture(responseBody: entry.value, status: status);
          final client = _client(cap);
          for (final call in _decodingCalls(client).entries) {
            try {
              await call.value().timeout(const Duration(seconds: 20));
            } on PuenteException catch (e) {
              _expectNoSecret(e, '${call.key} exception');
            } catch (e) {
              fail('${call.key} on HTTP $status with ${entry.key} threw '
                  '${e.runtimeType}, not a PuenteException');
            }
          }
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  });

  // -----------------------------------------------------------------------
  group('nothing prints a credential', () {
    test('config, client, transport, request, response, observer events',
        () async {
      final events = <Object>[];
      final observer = _Recorder(events);
      final cap = _Capture();
      final config = _cfg();
      final keyConfig = _cfg(useApiKey: true);
      final client = PuenteClient(
          config: config, observer: observer, innerHttpClient: cap.client);
      final transport = HttpTransport(
          config: keyConfig, observer: observer, inner: cap.client);
      final req = PuenteRequest(
        method: 'POST',
        path: '/transfers',
        headers: {'Authorization': 'Bearer $_token'},
        body: const {'a': 1},
      );
      await transport.send(req);
      await client.transfers.list();
      const res = PuenteResponse(
          statusCode: 200, headers: {'x-request-id': 'r'}, body: '{}');
      for (final o in <Object>[
        config,
        keyConfig,
        client,
        transport,
        req,
        res,
        const WebhookVerifier(secret: 'x'),
        WebhookVerifier(secret: _webhookSecret),
        ...events,
      ]) {
        _expectNoSecret(o, o.runtimeType.toString());
      }
      for (final e in events.whereType<PuenteRequestEvent>()) {
        _expectNoSecret(e.headers, 'PuenteRequestEvent.headers');
      }
      expect(events.whereType<PuenteRequestEvent>(), hasLength(2));
    });

    test(
        'a tokenProvider that throws with the token in its message does not '
        'leak it through TransportException (SW-01)', () async {
      final cap = _Capture();
      final client = PuenteClient(
        config: PuenteConfig(
          environment: PuenteEnvironment.testnet,
          tokenProvider: () async =>
              throw StateError('refresh failed for $_token'),
          maxRetries: 0,
        ),
        innerHttpClient: cap.client,
      );
      try {
        await client.transfers.retrieve('tx_1');
        fail('expected TransportException');
      } on TransportException catch (e) {
        _expectNoSecret(e, 'TransportException');
        _expectNoSecret(e.message, 'TransportException.message');
        _expectNoSecret(e.cause, 'TransportException.cause');
        expect(e.toString(), contains('StateError'),
            reason: 'the error type is still reported');
      }
      expect(cap.requests, isEmpty);
    });

    test('a rejected identifier is not echoed by toString (SW-02)', () async {
      final client = _client(_Capture());
      // A credential pasted into an id field by mistake.
      try {
        await client.transfers.retrieve('$_token/x');
        fail('expected InvalidArgumentException');
      } on InvalidArgumentException catch (e) {
        _expectNoSecret(e, 'InvalidArgumentException');
        expect(e.parameter, 'id');
      }
    });

    test('server and transport errors never carry the Authorization header',
        () async {
      for (final status in [401, 403, 404, 409, 422, 429, 500]) {
        final cap = _Capture(
            status: status,
            responseBody: '{"error":"nope","message":"denied"}');
        try {
          await _client(cap).transfers.retrieve('tx_1');
          fail('expected ApiException');
        } on ApiException catch (e) {
          _expectNoSecret(e, 'ApiException $status');
          _expectNoSecret(e.body, 'ApiException.body $status');
          _expectNoSecret(e.message, 'ApiException.message $status');
        }
      }
      final cap = _Capture(failFirst: 99);
      try {
        await _client(cap, maxRetries: 1).transfers.retrieve('tx_1');
        fail('expected TransportException');
      } on TransportException catch (e) {
        _expectNoSecret(e, 'TransportException');
        _expectNoSecret(e.cause, 'TransportException.cause');
      }
    });
  });

  // -----------------------------------------------------------------------
  group('idempotency keys', () {
    test('10k generated keys are unique UUIDv4s', () {
      final client = _client(_Capture());
      final v4 = RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
      final seen = <String>{};
      for (var i = 0; i < 10000; i++) {
        final k = client.transfers.newIdempotencyKey();
        expect(v4.hasMatch(k), isTrue, reason: k);
        seen.add(k);
      }
      expect(seen, hasLength(10000));
    });

    test(
        'keys stay unpredictable when another package swaps the global '
        'uuid RNG (SW-05)', () {
      final saved = V4State.random;
      addTearDown(() => V4State.random = saved);
      // A dependency (or a test helper) sets a seeded, non-cryptographic
      // generator globally. Anyone with the seed can predict its output.
      V4State.random = MathRNG(seed: 42);
      final predicted =
          const Uuid().v4(config: V4Options(null, MathRNG(seed: 42)));
      final client = _client(_Capture());
      expect(client.transfers.newIdempotencyKey(), isNot(predicted));
    });

    test('distinct requests get distinct keys; a retry reuses its key',
        () async {
      final cap = _Capture(failFirst: 1, responseBody: '{"data":[]}');
      final client = _client(cap, maxRetries: 2);
      try {
        await client.transfers.cancel('tx_1');
      } on PuenteException {
        // body decode is irrelevant
      }
      try {
        await client.transfers.cancel('tx_1');
      } on PuenteException {
        // body decode is irrelevant
      }
      final keys =
          cap.requests.map((r) => r.headers['Idempotency-Key']).toList();
      expect(keys, hasLength(3));
      expect(keys[0], isNotNull);
      expect(keys[0], keys[1], reason: 'retry of the same request');
      expect(keys[2], isNot(keys[0]), reason: 'a new call is a new key');
    });
  });

  // -----------------------------------------------------------------------
  group('a TransportException never names the request path or query', () {
    // Fake values only: an 18-digit CLABE-shaped string and a user id.
    const clabe = '012180012345678901';
    const userId = 'usr_fake_4242';

    void expectRedacted(TransportException e, String method, String host) {
      final texts = {
        'message': e.message,
        'toString': e.toString(),
        'cause': e.cause.toString(),
      };
      texts.forEach((what, text) {
        expect(text, isNot(contains(clabe)), reason: '$what: $text');
        expect(text, isNot(contains(userId)), reason: '$what: $text');
        expect(text, isNot(contains('/clabe')), reason: '$what: $text');
        expect(text, isNot(contains('/deposits')), reason: '$what: $text');
        expect(text, isNot(contains('user_id=')), reason: '$what: $text');
      });
      expect(e.message, contains(method));
      expect(e.message, contains(host));
    }

    test('a refused connection during a CLABE lookup (real socket)', () async {
      // Bind and close at once: the port now refuses connections.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      final client = PuenteClient(
        config: _cfg(base: Uri.parse('http://127.0.0.1:$port/v1')),
      );
      addTearDown(client.close);
      try {
        await client.clabe.lookup(clabe);
        fail('expected TransportException');
      } on TransportException catch (e) {
        expectRedacted(e, 'GET', '127.0.0.1:$port');
        expect(e.cause, isA<http.ClientException>());
        final uri = (e.cause! as http.ClientException).uri!;
        expect(uri.host, '127.0.0.1');
        expect(uri.toString(), isNot(contains(clabe)));
      }
    });

    test('a client error whose message quotes the URL (user_id query)',
        () async {
      final client = PuenteClient(
        config: _cfg(base: Uri.parse('https://api.example.test/v1')),
        innerHttpClient: MockClient((req) async {
          throw http.ClientException(
              'connection reset while fetching ${req.url} '
              '(path ${req.url.path}, user ${req.url.queryParameters['user_id']})',
              req.url);
        }),
      );
      addTearDown(client.close);
      try {
        await client.deposits.list(userId: userId);
        fail('expected TransportException');
      } on TransportException catch (e) {
        expectRedacted(e, 'GET', 'api.example.test');
        expect(e.toString(), contains('connection reset'));
      }
    });

    test('any other error type is reduced to its type and redacted text',
        () async {
      final client = PuenteClient(
        config: _cfg(base: Uri.parse('https://api.example.test/v1')),
        innerHttpClient: MockClient((req) async {
          throw StateError('boom at ${req.url}');
        }),
      );
      addTearDown(client.close);
      try {
        await client.clabe.lookup(clabe);
        fail('expected TransportException');
      } on TransportException catch (e) {
        expectRedacted(e, 'GET', 'api.example.test');
        expect(e.cause.toString(), contains('StateError'));
      }
    });

    test('redactUrlText removes the URL, its segments and query values', () {
      final url = Uri.parse(
          'https://api.example.test/v1/clabe/$clabe?user_id=$userId&limit=20');
      final out = HttpTransport.redactUrlText(
          'a $url b /v1/clabe/$clabe c $clabe d $userId e '
          '${Uri.encodeQueryComponent(userId)}',
          url);
      expect(out, isNot(contains(clabe)));
      expect(out, isNot(contains(userId)));
      expect(out, startsWith('a '));
    });
  });

  // -----------------------------------------------------------------------
  group('timeouts and retries build a fresh, abortable request', () {
    test('each attempt is a new AbortableRequest with the same key', () async {
      final seen = <http.BaseRequest>[];
      final bodies = <String>[];
      final inner = _RawClient((req) async {
        seen.add(req);
        bodies.add(utf8.decode(await req.finalize().toBytes()));
        if (seen.length == 1) {
          throw http.ClientException('simulated reset', req.url);
        }
        return http.StreamedResponse(Stream.value(utf8.encode('{}')), 200,
            headers: const {'content-type': 'application/json'});
      });
      final transport = HttpTransport(
        config:
            _cfg(base: Uri.parse('https://api.example.test/v1'), maxRetries: 1),
        inner: inner,
      );
      addTearDown(transport.close);
      final res = await transport.send(const PuenteRequest(
          method: 'POST',
          path: '/quotes',
          body: {'a': 1},
          idempotencyKey: 'idem-fresh-1'));
      expect(res.statusCode, 200);
      expect(seen, hasLength(2));
      expect(identical(seen[0], seen[1]), isFalse);
      for (final r in seen) {
        expect(r, isA<http.AbortableRequest>());
        expect((r as http.AbortableRequest).abortTrigger, isNotNull);
        expect(r.followRedirects, isFalse);
        expect(r.headers['Idempotency-Key'], 'idem-fresh-1');
      }
      expect(
          identical((seen[0] as http.AbortableRequest).abortTrigger,
              (seen[1] as http.AbortableRequest).abortTrigger),
          isFalse);
      expect(bodies[0], bodies[1]);
    });

    test('a timed-out attempt fires its abort trigger', () async {
      final triggers = <Future<void>>[];
      final transport = HttpTransport(
        config: _cfg(
          base: Uri.parse('https://api.example.test/v1'),
          timeout: const Duration(milliseconds: 100),
        ),
        inner: _RawClient((req) async {
          triggers.add((req as http.AbortableRequest).abortTrigger!);
          // Never answers, and ignores the abort: the SDK's own timer must
          // still end the call.
          return Completer<http.StreamedResponse>().future;
        }),
      );
      addTearDown(transport.close);
      await expectLater(
        transport.send(const PuenteRequest(method: 'GET', path: '/transfers')),
        throwsA(isA<TransportException>()
            .having((e) => e.cause, 'cause', isA<TimeoutException>())),
      );
      expect(triggers, hasLength(1));
      await expectLater(
          triggers.single.timeout(const Duration(seconds: 1)), completes);
    });
  });
}

const _slack = Duration(seconds: 3);

class _Recorder extends PuenteObserver {
  _Recorder(this.events);
  final List<Object> events;

  @override
  void onRequest(PuenteRequestEvent event) => events.add(event);

  @override
  void onResponse(PuenteResponseEvent event) => events.add(event);

  @override
  void onRetry(PuenteRetryEvent event) => events.add(event);

  @override
  void onError(PuenteErrorEvent event) => events.add(event);
}

/// An [http.BaseClient] that hands the handler the SDK's own request
/// object ([MockClient] copies it, losing its type).
class _RawClient extends http.BaseClient {
  _RawClient(this.handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      handler(request);
}
