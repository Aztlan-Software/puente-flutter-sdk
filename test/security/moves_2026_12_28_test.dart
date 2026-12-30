import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

/// Security tests of balances and moves (2026-12-28).
///
/// A fake transport plays a server that is hostile or broken. Every case
/// must end in a typed exception or in a correct value, never in a wrong
/// amount handed over as good.
///
/// This file runs on the Dart VM and in a browser (`dart test -p chrome`),
/// so it holds no integer literal that JavaScript cannot represent exactly.

/// Answers every request with one prepared answer, and keeps the requests.
class _Server implements PuenteTransport {
  _Server(Object? body, {this.status = 200})
      : body = body is String ? body : jsonEncode(body);

  final String body;
  final int status;
  final List<PuenteRequest> sent = [];

  @override
  Future<PuenteResponse> send(PuenteRequest request) async {
    sent.add(request);
    return PuenteResponse(
      statusCode: status,
      headers: const {'content-type': 'application/json'},
      body: body,
    );
  }

  @override
  void close() {}
}

/// Answers every request with [body], [status] and [headers].
class _Answer implements PuenteTransport {
  _Answer(Object? body, this.status, this.headers)
      : body = body is String ? body : jsonEncode(body);

  final String body;
  final int status;
  final Map<String, String> headers;

  @override
  Future<PuenteResponse> send(PuenteRequest request) async =>
      PuenteResponse(statusCode: status, headers: headers, body: body);

  @override
  void close() {}
}

/// Writes one line for every event, as an app's logger would.
class _Log extends PuenteObserver {
  final List<String> lines = [];

  @override
  void onRequest(PuenteRequestEvent event) => lines.add(
        'request ${event.method} ${event.url} ${event.headers} '
        '${event.idempotencyKey} ${event.attempt}',
      );

  @override
  void onResponse(PuenteResponseEvent event) => lines.add(
        'response ${event.method} ${event.url} ${event.statusCode} '
        '${event.requestId} ${event.attempt}',
      );

  @override
  void onRetry(PuenteRetryEvent event) => lines.add(
        'retry ${event.method} ${event.url} ${event.reason} ${event.attempt}',
      );

  @override
  void onError(PuenteErrorEvent event) =>
      lines.add('error ${event.method} ${event.url} ${event.error}');
}

const String _html = '<!doctype html><html><body>It works!</body></html>';

const Money _usd25 = Money.fromMinor(2500, Currency.usd);

Map<String, Object?> _row(
  Object? currency,
  Object? minor,
  Object? decimals,
) =>
    {'currency': currency, 'available_minor': minor, 'decimals': decimals};

/// The price of moving US$25.00 into pesos, as the API answers it.
Map<String, Object?> _quote([Map<String, Object?> change = const {}]) => {
      'quote_id': 'q-1',
      'source_amount_minor': 2500,
      'source_currency': 'USD',
      'destination_amount_minor': 49325,
      'destination_currency': 'MXN',
      'fx_rate': '19.73',
      'total_fee_minor': 0,
      'total_cost_minor': 2500,
      // A time that no clock of a test has passed.
      'expires_at': '2999-12-31T23:59:59Z',
      'transfer_type': 'balance_move',
      'currency_leg': 'USDC',
      'fee_breakdown': {
        'flat_fee_minor': 0,
        'fx_spread_fee_minor': 0,
        'vendor_fee_minor': 0,
        'total_fee_minor': 0,
        'currency': 'USD',
      },
      'arrival': 'immediate',
      'cancellable': false,
      ...change,
    };

/// The move of quote `q-1`, made, as the API answers it.
Map<String, Object?> _transfer([Map<String, Object?> change = const {}]) => {
      'id': 't-1',
      'status': 'settled',
      'source_amount': {'amount': 2500, 'currency': 'USD'},
      'target_amount': {'amount': 49325, 'currency': 'MXN'},
      'receiver_clabe': null,
      'receiver_name': null,
      'memo': null,
      'reference': null,
      'created_at': '2026-12-28T01:01:00Z',
      'updated_at': '2026-12-28T01:01:00Z',
      'quote_id': 'q-1',
      'transfer_type': 'balance_move',
      ...change,
    };

/// A [DecodeException], which is a [PuenteException], with [key].
Matcher _unreadable([Object? key = anything]) => throwsA(
      isA<DecodeException>()
          .having((e) => e, 'a PuenteException', isA<PuenteException>())
          .having((e) => e.idempotencyKey, 'idempotencyKey', key),
    );

void main() {
  group('balances.list against a hostile or broken server', () {
    Future<List<PuenteBalance>> list(Object? body, {int status = 200}) =>
        BalancesResource(_Server(body, status: status)).list(userId: 'ana');

    test('a good answer is read to the cent', () async {
      final balances = await list({
        'user_id': 'ana',
        'balances': [_row('USD', 7500, 2), _row('MXN', 0, 2)],
      });
      expect(balances.map((b) => b.available), const [
        Money.fromMinor(7500, Currency.usd),
        Money.fromMinor(0, Currency.mxn),
      ]);
    });

    test('a body with no list is an error, never "no balances"', () async {
      for (final body in <Object?>[
        <String, Object?>{},
        {'user_id': 'ana'},
        {'balances': null},
        {'balances': 'none'},
        {'balances': 0},
        {'balances': <String, Object?>{}},
        {'data': <Object?>[]},
        <Object?>[],
        [_row('USD', 7500, 2)],
        'null',
        '"balances"',
        '{"balances": [',
      ]) {
        await expectLater(list(body), _unreadable(), reason: '$body');
      }
    });

    test('an amount below 0 is handed over as it came', () async {
      // One such row does not cost the person the rest of the list.
      final balances = await list({
        'balances': [
          _row('USD', -1, 2),
          _row('MXN', -7500, 2),
          _row('BRL', 100, 2),
          _row('JPY', -3, 0),
        ],
      });
      expect(balances.map((b) => b.availableMinor), [-1, -7500, 100, -3]);
      expect(balances.map((b) => b.available), const [
        Money.fromMinor(-1, Currency.usd),
        Money.fromMinor(-7500, Currency.mxn),
        Money.fromMinor(100, Currency.brl),
        null,
      ]);
    });

    test('the answer must be about the person who was asked for', () async {
      final rows = [_row('USD', 7500, 2)];
      for (final other in ['luis', 'Ana', 'ana ', 'ana2', 'an', '']) {
        await expectLater(
          list({'user_id': other, 'balances': rows}),
          throwsA(isA<DecodeException>()
              .having((e) => e.target, 'target', 'list of PuenteBalance')
              // The text does not name the other person.
              .having((e) => '$e ${e.cause}', 'text', isNot(contains('luis')))),
          reason: '"$other"',
        );
      }
      // An answer that names nobody is read as before.
      for (final body in [
        {'balances': rows},
        {'user_id': null, 'balances': rows},
        {'user_id': 'ana', 'balances': rows},
      ]) {
        expect(
          (await list(body)).single.available,
          const Money.fromMinor(7500, Currency.usd),
          reason: '$body',
        );
      }
    });

    test('an amount with a fraction is refused', () async {
      for (final minor in <Object?>[12.5, -12.5, 0.1]) {
        await expectLater(
          list({
            'balances': [_row('USD', minor, 2)],
          }),
          _unreadable(),
          reason: '$minor',
        );
      }
      // A number too large for any type, written as JSON allows.
      for (final minor in ['1e400', '-1e400', '7500.5e0']) {
        await expectLater(
          list('{"balances":[{"currency":"USD","available_minor":$minor,'
              '"decimals":2}]}'),
          _unreadable(),
          reason: minor,
        );
      }
    });

    test('a number as a string is refused, not parsed', () async {
      for (final row in [
        _row('USD', '7500', 2),
        _row('USD', '75.00', 2),
        _row('USD', 7500, '2'),
        _row('USD', true, 2),
        _row('USD', null, 2),
        _row('USD', [7500], 2),
        _row(840, 7500, 2),
        _row(null, 7500, 2),
        _row('', 7500, 2),
      ]) {
        await expectLater(
          list({
            'balances': [row],
          }),
          _unreadable(),
          reason: '$row',
        );
      }
    });

    test('a known currency with the wrong decimals is refused', () async {
      // Each would show an amount wrong by a power of ten.
      for (final row in [
        _row('USD', 7500, 6),
        _row('USD', 7500, 0),
        _row('usd', 7500, 3),
        _row('MXN', 7500, 0),
        _row('BRL', 7500, 4),
        _row('USDC', 7500000, 2),
        _row('USD', 7500, -2),
        _row('USD', 7500, 2.5),
      ]) {
        await expectLater(
          list({
            'balances': [row],
          }),
          _unreadable(),
          reason: '$row',
        );
      }
    });

    test('an unknown currency is kept, not dropped', () async {
      final balances = await list({
        'balances': [
          _row('XAU', 3, 3),
          _row('USD', 7500, 2),
          _row('JPY', 120000, 0),
        ],
      });
      expect(balances.map((b) => b.currencyCode), ['XAU', 'USD', 'JPY']);
      final [gold, dollars, yen] = balances;
      expect(gold.currency, isNull);
      // No amount is made up for it: the figures are the server's own.
      expect(gold.available, isNull);
      expect(gold.availableMinor, 3);
      expect(gold.decimals, 3);
      expect(gold.isEmpty, isFalse);
      expect(dollars.available, const Money.fromMinor(7500, Currency.usd));
      expect(yen.availableMinor, 120000);
      expect(yen.decimals, 0);
    });

    test('one bad row fails the whole list: no part of it is shown', () async {
      for (final bad in <Object?>[
        _row('MXN', 0.5, 2),
        _row('MXN', '100', 2),
        null,
        'a row',
        7,
        <Object?>[],
      ]) {
        await expectLater(
          list({
            'balances': [_row('USD', 7500, 2), bad],
          }),
          _unreadable(),
          reason: '$bad',
        );
      }
    });

    test('an HTML page with status 200 is an error', () async {
      await expectLater(list(_html), _unreadable());
      await expectLater(list(_html, status: 203), _unreadable());
    });

    test('an empty body is an error', () async {
      for (final status in [200, 204]) {
        await expectLater(list('', status: status), _unreadable());
        await expectLater(list('  \n', status: status), _unreadable());
      }
    });
  });

  group('balances.quoteMove against a hostile or broken server', () {
    Future<Quote> price(Object? body, {int status = 200}) =>
        BalancesResource(_Server(body, status: status)).quoteMove(
          userId: 'ana',
          amount: _usd25,
          into: Currency.mxn,
          idempotencyKey: 'price-1',
        );

    /// Every refused price keeps the key, so the request can be made again.
    Future<void> refused(String name, Object? body) =>
        expectLater(price(body), _unreadable('price-1'), reason: name);

    test('a good answer is the price that was asked for', () async {
      final quote = await price(_quote());
      expect(quote.id, 'q-1');
      expect(quote.sourceAmount, _usd25);
      expect(quote.targetAmount, const Money.fromMinor(49325, Currency.mxn));
      expect(quote.fee.isZero, isTrue);
      expect(quote.totalCost, _usd25);
      expect(quote.transferType, 'balance_move');
    });

    test('a price of another kind is refused', () async {
      await refused('a bank payout', _quote({'transfer_type': 'cross_border'}));
      await refused('a payment', _quote({'transfer_type': 'p2p_same_region'}));
      await refused('a look-alike', _quote({'transfer_type': 'Balance_Move'}));
      await refused('no kind', _quote()..remove('transfer_type'));
      await refused('a null kind', _quote({'transfer_type': null}));
      await refused('a kind that is no word', _quote({'transfer_type': 1}));
    });

    test('a price of another amount is refused', () async {
      await refused('less', _quote({'source_amount_minor': 2499}));
      await refused('more', _quote({'source_amount_minor': 250000}));
      await refused('nothing', _quote({'source_amount_minor': 0}));
      await refused('below 0', _quote({'source_amount_minor': -2500}));
      await refused('a string', _quote({'source_amount_minor': '2500'}));
      await refused('a fraction', _quote({'source_amount_minor': 2500.5}));
      await refused('another currency', _quote({'source_currency': 'BRL'}));
      await refused('no currency', _quote({'source_currency': 'XXX'}));
    });

    test('a price into another currency is refused', () async {
      for (final code in ['BRL', 'USD', 'USDC', 'XXX', '', null]) {
        await refused('$code', _quote({'destination_currency': code}));
      }
    });

    test('a price with a fee is handed over as it came', () async {
      // The SDK decides no fee: the caller shows what the server priced.
      final fees = (_quote()['fee_breakdown']! as Map).cast<String, Object?>();
      for (final (name, change, fee, total) in [
        (
          'on top',
          {'total_fee_minor': 100, 'total_cost_minor': 2600},
          100,
          2600,
        ),
        ('inside', {'total_fee_minor': 100}, 100, 2500),
        ('in the total only', {'total_cost_minor': 2600}, 0, 2600),
        (
          'in the breakdown only',
          {
            'fee_breakdown': {...fees, 'vendor_fee_minor': 100},
          },
          0,
          2500,
        ),
        (
          'with its breakdown',
          {
            'total_fee_minor': 100,
            'total_cost_minor': 2600,
            'fee_breakdown': {
              ...fees,
              'flat_fee_minor': 100,
              'total_fee_minor': 100,
            },
          },
          100,
          2600,
        ),
      ]) {
        final quote = await price(_quote(change));
        expect(quote.fee, Money.fromMinor(fee, Currency.usd), reason: name);
        expect(quote.totalCost, Money.fromMinor(total, Currency.usd),
            reason: name);
        expect(quote.sourceAmount, _usd25, reason: name);
        expect(quote.targetAmount, const Money.fromMinor(49325, Currency.mxn),
            reason: name);
      }
    });

    test('what cannot be a price is refused', () async {
      final fees = (_quote()['fee_breakdown']! as Map).cast<String, Object?>();
      await refused('a fee below 0', _quote({'total_fee_minor': -100}));
      await refused(
        'a fee below 0 with its total',
        _quote({'total_fee_minor': -100, 'total_cost_minor': 2400}),
      );
      for (final item in fees.keys.where((key) => key != 'currency')) {
        await refused(
          'a $item below 0',
          _quote({
            'fee_breakdown': {...fees, item: -1},
          }),
        );
      }
      await refused('a total below', _quote({'total_cost_minor': 2400}));
      await refused('a total of 0', _quote({'total_cost_minor': 0}));
      await refused('a total below 0', _quote({'total_cost_minor': -2500}));
      await refused('no total', _quote()..remove('total_cost_minor'));
      await refused('a null total', _quote({'total_cost_minor': null}));
      await refused('a string', _quote({'total_fee_minor': '0'}));
      await refused('no fee field', _quote()..remove('total_fee_minor'));
    });

    test('a price with nothing arriving is refused', () async {
      for (final arrives in <Object?>[0, -1, -49325, null, '49325', 0.5]) {
        await refused(
          '$arrives',
          _quote({'destination_amount_minor': arrives}),
        );
      }
    });

    test('a price already expired is handed over as what it is', () async {
      // The clock of a phone is not the judge: the server is, at the move.
      final quote = await price(_quote({'expires_at': '2020-01-01T00:00:00Z'}));
      expect(quote.expiresAt, DateTime.utc(2020));
      expect(quote.isExpired(DateTime.now().toUtc()), isTrue);
      // Its amounts are still the ones that were asked for.
      expect(quote.sourceAmount, _usd25);
      expect(quote.totalCost, _usd25);
      // And the server's "expired" is a typed answer: nothing moved.
      final server = _Server(
        {'error': 'quote_expired', 'code': 'quote_expired'},
        status: 409,
      );
      await expectLater(
        BalancesResource(server).move(userId: 'ana', quoteId: quote.id),
        throwsA(isA<StaleQuoteException>()),
      );
      expect(server.sent, hasLength(1));
    });

    test('a price with no time that can be read is refused', () async {
      for (final at in <Object?>[null, '', 'soon', 0, '28/12/2026 01:02']) {
        await refused('$at', _quote({'expires_at': at}));
      }
      await refused('no field', _quote()..remove('expires_at'));
    });

    test('a price with no id is refused', () async {
      await refused('no field', _quote()..remove('quote_id'));
      for (final id in <Object?>[null, '', 7, true, <Object?>[]]) {
        await refused('$id', _quote({'quote_id': id}));
      }
      // Nor one that `move` could not send.
      for (final id in ['q 1', 'q-1\r\nX-Evil: 1', '../transfers', 'qué']) {
        await refused(id, _quote({'quote_id': id}));
      }
    });

    test('an HTML page, an empty body and a list are refused', () async {
      await refused('html', _html);
      await refused('empty', '');
      await refused('a list', [_quote()]);
      await refused('a wrapper', {'quote': _quote()});
      await refused('an error body with 200', {'error': 'insufficient_funds'});
    });
  });

  group('balances.move against a hostile or broken server', () {
    Future<Transfer> move(Object? body, {int status = 201}) =>
        BalancesResource(_Server(body, status: status))
            .move(userId: 'ana', quoteId: 'q-1');

    /// Every refused answer keeps the key: the same call again tells what
    /// happened.
    Future<void> refused(String name, Object? body, {int status = 201}) =>
        expectLater(
          move(body, status: status),
          _unreadable('move-q-1'),
          reason: '$status $name',
        );

    test('a good answer is the move, settled', () async {
      final moved = await move(_transfer());
      expect(moved.status, TransferStatus.settled);
      expect(moved.quoteId, 'q-1');
      expect(moved.sourceAmount, _usd25);
      expect(moved.targetAmount, const Money.fromMinor(49325, Currency.mxn));
    });

    test('a 201 for another quote is refused', () async {
      await refused('another id', _transfer({'quote_id': 'q-2'}));
      await refused('a look-alike', _transfer({'quote_id': 'Q-1'}));
      await refused('an id with a space', _transfer({'quote_id': 'q-1 '}));
      await refused('an empty id', _transfer({'quote_id': ''}));
      await refused('an id that is no word', _transfer({'quote_id': 1}));
    });

    test('a transfer that is pending or failed is refused', () async {
      for (final status in [
        'pending',
        'processing',
        'failed',
        'cancelled',
        'SETTLED',
        'settled ',
        '',
        null,
      ]) {
        for (final http in [200, 201, 202]) {
          await refused('$status', _transfer({'status': status}), status: http);
        }
      }
      await refused('no status', _transfer()..remove('status'));
    });

    test('a transfer that is not a move is refused', () async {
      for (final type in ['cross_border', 'p2p_same_region', 'p2p_fx', '']) {
        await refused(type, _transfer({'transfer_type': type}));
      }
    });

    test('a 200 HTML page and an empty 201 are refused', () async {
      await refused('html', _html, status: 200);
      await refused('html', _html);
      await refused('empty', '');
      await refused('empty', '', status: 204);
      await refused('an empty object', <String, Object?>{});
      await refused('a list', [_transfer()]);
      await refused('a wrapper', {'transfer': _transfer()});
    });

    test('amounts that cannot be read are refused', () async {
      await refused(
        'a string',
        _transfer({
          'source_amount': {'amount': '2500', 'currency': 'USD'},
        }),
      );
      await refused(
        'a fraction',
        _transfer({
          'target_amount': {'amount': 493.25, 'currency': 'MXN'},
        }),
      );
      await refused(
        'a currency nobody knows',
        _transfer({
          'target_amount': {'amount': 49325, 'currency': 'XXX'},
        }),
      );
      await refused('no amount', _transfer({'source_amount': null}));
    });
  });

  group('the person is named to the server, and to nobody else', () {
    // Digits of a phone number kept for fiction.
    const person = 'u12025550143';

    /// What the server does with a request, by the last part of its path.
    final answers = <String, FutureOr<http.Response> Function(http.Request)>{
      'good answers': (request) => switch (request.url.pathSegments.last) {
            'balances' => http.Response(
                jsonEncode({
                  'user_id': person,
                  'balances': [_row('USD', 7500, 2)],
                }),
                200),
            'quotes' => http.Response(jsonEncode(_quote()), 200),
            _ => http.Response(jsonEncode(_transfer()), 201),
          },
      // The person is in these bodies where the API has them, or could.
      'answers that cannot be right': (request) =>
          switch (request.url.pathSegments.last) {
            'balances' => http.Response(
                jsonEncode({
                  'user_id': person,
                  'balances': [_row('USD', 7500, 6)],
                }),
                200),
            'quotes' => http.Response(
                jsonEncode(_quote({
                  'sender_user_id': person,
                  'transfer_type': 'cross_border',
                })),
                200),
            _ => http.Response(
                jsonEncode(_transfer({
                  'sender_user_id': person,
                  'status': 'pending',
                })),
                201),
          },
      'a refusal': (_) => http.Response(
          jsonEncode({
            'error': 'insufficient_funds',
            'code': 'insufficient_funds',
          }),
          422),
      'a 503': (_) =>
          http.Response(jsonEncode({'error': 'down', 'code': 'down'}), 503),
      'an HTML page with 200': (_) => http.Response(_html, 200),
      'an empty 200': (_) => http.Response('', 200),
      'a lost connection that names the URL': (request) =>
          throw http.ClientException(
              'reset on the way to ${request.url}', request.url),
      'no answer in time': (_) => Completer<http.Response>().future,
      // A server that repeats who asked, in what an app would log.
      'a refusal that repeats the id': (_) => http.Response(
          jsonEncode({
            'error': 'user $person has no such balance',
            'code': 'no_such_balance',
            'errors': {'user_id': '$person is not allowed'},
          }),
          422),
      'a refusal that repeats the id after its code': (_) => http.Response(
          jsonEncode({'error': 'insufficient_funds: $person has 0.00'}), 422),
      'a nested refusal that repeats the id': (_) => http.Response(
          jsonEncode({
            'error': {'code': 'blocked', 'message': 'User $person is blocked.'},
          }),
          403),
      'a message that repeats the id': (_) => http.Response(
          jsonEncode({'code': 'down', 'message': 'no node for $person'}), 500),
      'a request id that repeats the id, on a refusal': (_) => http.Response(
          jsonEncode({'error': 'payment_in_progress'}), 429,
          headers: {'x-request-id': 'req-$person'}),
      'a request id that repeats the id, on a 2xx': (_) =>
          http.Response('{}', 200, headers: {'x-request-id': person}),
      // Inside a longer word: a request id is nothing that anybody reads.
      'a request id that holds the id in a word, on a refusal': (_) =>
          http.Response(jsonEncode({'error': 'payment_in_progress'}), 429,
              headers: {'x-request-id': 'req_${person}_7'}),
      'a request id that holds the id in a word, on a 2xx': (_) =>
          http.Response('{}', 200, headers: {'x-request-id': 'req_$person'}),
      'a request id in the body that holds the id in a word': (_) =>
          http.Response(jsonEncode({'request_id': 'req_$person'}), 200),
      'a request id in the body that repeats the id': (_) =>
          http.Response(jsonEncode({'request_id': person}), 200),
      'a 2xx that repeats the id where a currency belongs': (request) =>
          switch (request.url.pathSegments.last) {
            'balances' => http.Response(
                jsonEncode({
                  'balances': [_row(person, 1.5, 2)],
                }),
                200),
            'quotes' => http.Response(
                jsonEncode(_quote({'source_currency': person})), 200),
            _ => http.Response(
                jsonEncode(_transfer({
                  'target_amount': {'amount': 49325, 'currency': person},
                })),
                201),
          },
      'a 2xx that repeats the id where a time belongs': (request) =>
          switch (request.url.pathSegments.last) {
            'quotes' =>
              http.Response(jsonEncode(_quote({'expires_at': person})), 200),
            _ => http.Response(
                jsonEncode(_transfer({'created_at': 'at $person'})), 201),
          },
    };

    for (final MapEntry(key: name, value: answer) in answers.entries) {
      test(name, () async {
        final log = _Log();
        final told = <String?>[];
        final client = PuenteClient(
          config: PuenteConfig(
            environment: PuenteEnvironment.testnet,
            tokenProvider: () async => 'id-token',
            // One repeat, so that a retry is logged too.
            maxRetries: 1,
            baseRetryDelay: Duration.zero,
            timeout: name == 'no answer in time'
                ? const Duration(milliseconds: 20)
                : const Duration(seconds: 30),
          ),
          observer: log,
          innerHttpClient: MockClient((request) async {
            told.add(request.headers['x-puente-user-id']);
            return answer(request);
          }),
        );
        addTearDown(client.close);

        for (final call in <Future<Object> Function()>[
          () => client.balances.list(userId: person),
          () => client.balances
              .quoteMove(userId: person, amount: _usd25, into: Currency.mxn),
          () => client.balances.move(userId: person, quoteId: 'q-1'),
        ]) {
          PuenteException? thrown;
          try {
            await call();
          } on PuenteException catch (e) {
            thrown = e;
          }
          final texts = [
            ...log.lines,
            if (thrown != null) ...[
              '$thrown',
              thrown.message,
              '${thrown.requestId}',
              if (thrown is TransportException) '${thrown.cause}',
              if (thrown is DecodeException) '${thrown.cause}',
              if (thrown is ApiException) '${thrown.code}',
              if (thrown is ValidationException) '${thrown.fieldErrors}',
            ],
          ];
          for (final text in texts) {
            expect(text, isNot(contains(person)));
          }
        }
        // The test is worth something: the server was told who, each time,
        // and the log has a line for it.
        expect(told, isNotEmpty);
        expect(told, everyElement(person));
        expect(log.lines.where((line) => line.startsWith('request')),
            hasLength(told.length));
        expect(log.lines.join('\n'), contains('X-Puente-User-Id: ***'));
        expect(log.lines.join('\n'), contains('/users/***/balances'));
      });
    }

    test('a refusal that repeats the id keeps its code and its type', () async {
      Future<Transfer> move(int status, Object? body, {String as = person}) =>
          BalancesResource(_Server(body, status: status))
              .move(userId: as, quoteId: 'q-1');

      await expectLater(
        move(422, {'error': 'insufficient_funds: $person has 0.00'}),
        throwsA(isA<ValidationException>()
            .having((e) => e.code, 'code', 'insufficient_funds')
            .having((e) => e.message, 'message',
                'insufficient_funds: *** has 0.00')),
      );
      // "Expired" is still the typed answer.
      await expectLater(
        move(409, {
          'error': 'quote_expired: asked by $person.',
          'code': 'quote_expired',
        }),
        throwsA(isA<StaleQuoteException>().having(
            (e) => e.message, 'message', 'quote_expired: asked by ***.')),
      );
      // "It moved" is still read, with its transfer. The body is the
      // server's own, as it came: it is not part of the text.
      await expectLater(
        move(409, {
          'error': 'quote_already_used',
          'code': 'quote_already_used',
          'transfer_id': 't-1',
          'user_id': person,
        }),
        throwsA(isA<ApiException>()
            .having((e) => e.code, 'code', 'quote_already_used')
            .having((e) => e.body?['transfer_id'], 'transfer_id', 't-1')
            .having((e) => e.body?['user_id'], 'user_id', person)
            .having((e) => '$e', 'text', isNot(contains(person)))),
      );
      // A person can be named as a code is. The code never changes: it
      // says whether the money moved.
      for (final code in ['quote_already_used', 'insufficient_funds']) {
        await expectLater(
          move(409, {'error': code, 'code': code}, as: code),
          throwsA(isA<ApiException>().having((e) => e.code, 'code', code)),
          reason: code,
        );
      }
      await expectLater(
        move(409, {'error': 'quote_expired'}, as: 'quote_expired'),
        throwsA(isA<StaleQuoteException>()),
      );
      // A short id is not cut out of longer words.
      await expectLater(
        move(
          429,
          {'error': 'limit_reached: management said no to ana'},
          as: 'ana',
        ),
        throwsA(isA<RateLimitException>()
            .having((e) => e.code, 'code', 'limit_reached')
            .having((e) => e.message, 'message',
                'limit_reached: management said no to ***')),
      );
    });

    test('hiding the id never changes a code', () async {
      Future<Transfer> move(
        int status,
        Object? body, {
        required String as,
        Map<String, String> headers = const {},
      }) =>
          BalancesResource(_Answer(body, status, headers))
              .move(userId: as, quoteId: 'q-1');

      // A person can be named as one word of a code of several words.
      await expectLater(
        move(403, {'error': 'missing scope: transfers:write'}, as: 'scope'),
        throwsA(isA<AuthException>()
            .having((e) => e.code, 'code', 'missing scope')
            .having(
                (e) => e.message, 'message', 'missing ***: transfers:write')),
      );
      for (final (id, code) in [
        ('scope', 'missing scope'),
        ('missing', 'missing scope'),
        ('user', 'no such user'),
        ('a.b', 'a.b c'),
      ]) {
        await expectLater(
          move(403, {'error': 'refused', 'code': code}, as: id),
          throwsA(isA<AuthException>().having((e) => e.code, 'code', code)),
          reason: '$id in "$code"',
        );
        await expectLater(
          move(
              409,
              {
                'error': {'code': code, 'message': 'refused'},
              },
              as: id),
          throwsA(isA<ApiException>().having((e) => e.code, 'code', code)),
          reason: '$id in a nested "$code"',
        );
      }
      // Text that the server sends in place of a code is the code, as it
      // came. The message is the same text, without the person.
      await expectLater(
        move(403, {'error': 'user ana is blocked'}, as: 'ana'),
        throwsA(isA<AuthException>()
            .having((e) => e.code, 'code', 'user ana is blocked')
            .having((e) => e.message, 'message', 'user *** is blocked')),
      );
      // "Expired" stays the typed answer for a person named as its words.
      await expectLater(
        move(409, {'error': 'quote_expired: expired'}, as: 'expired'),
        throwsA(isA<StaleQuoteException>()
            .having((e) => e.message, 'message', 'quote_expired: ***')),
      );

      // The SDK's own text for an answer that says nothing is not the
      // server's: it is left alone.
      for (final (status, id) in [(451, '451'), (451, 'HTTP'), (500, '500')]) {
        for (final body in <Object?>[<String, Object?>{}, '<html></html>']) {
          await expectLater(
            move(status, body, as: id),
            throwsA(isA<ApiException>()
                .having((e) => e.message, 'message', 'HTTP $status')
                .having((e) => e.code, 'code', isNull)),
            reason: '$status as $id',
          );
        }
      }

      // A request id: the id is cut out wherever its characters stand.
      for (final (sent, shown) in [
        ('req_$person', 'req_***'),
        ('req_${person}_7', 'req_***_7'),
        ('r${person}x$person', 'r***x***'),
        (person, '***'),
        ('req-7', 'req-7'),
      ]) {
        await expectLater(
          move(500, {'error': 'internal_error'},
              as: person, headers: {'x-request-id': sent}),
          throwsA(isA<ApiException>()
              .having((e) => e.requestId, 'requestId', shown)
              .having((e) => e.code, 'code', 'internal_error')),
          reason: sent,
        );
        // In the body, and on a 2xx that cannot be read.
        await expectLater(
          move(201, {'request_id': sent}, as: person),
          throwsA(isA<DecodeException>()
              .having((e) => e.requestId, 'requestId', shown)),
          reason: sent,
        );
      }
    });

    test('only a call that sends X-Puente-User-Id is covered', () async {
      // One refusal that repeats the id, for every call.
      final answer = _Answer(
        {
          'error': 'no_wallet',
          'message': 'user $person has no wallet',
          'errors': {'user_id': '$person is not allowed'},
        },
        422,
        const {'x-request-id': 'req_$person'},
      );
      Matcher refusal(String shown) => throwsA(
            isA<ValidationException>()
                .having((e) => e.code, 'code', 'no_wallet')
                .having(
                    (e) => e.message, 'message', 'user $shown has no wallet')
                .having((e) => e.fieldErrors, 'fieldErrors', {
              'user_id': '$shown is not allowed'
            }).having((e) => e.requestId, 'requestId', 'req_$shown'),
          );

      // The person is in the header: the id is hidden.
      final balances = BalancesResource(answer);
      final cards = CardsResource(answer);
      for (final call in <Future<Object> Function()>[
        () => balances.list(userId: person),
        () => balances.quoteMove(
            userId: person, amount: _usd25, into: Currency.mxn),
        () => balances.move(userId: person, quoteId: 'q-1'),
        () => cards.list(userId: person),
        () => cards.issue(userId: person),
      ]) {
        await expectLater(call(), refusal('***'));
      }

      // The person is in the body or the query: the text is the server's,
      // as it came. The README says so.
      final deposits = DepositsResource(answer);
      for (final call in <Future<Object> Function()>[
        () => deposits.createSession(
              userId: person,
              sourceNetwork: 'base',
              sourceAssetId: 'base:0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913',
              sourceWalletAddress: '0x2222222222222222222222222222222222222222',
              sourceAmountMinor: 100000000,
            ),
        () => deposits.list(userId: person),
        () => TransfersResource(answer).create(
              quoteId: 'q-1',
              receiverClabe: '012180012345678901',
              receiverName: 'Ana',
              senderUserId: person,
              receiverUserId: 'u2',
            ),
        () => OnboardingResource(answer).createApplicant(
              externalUserId: person,
              email: 'ana@example.com',
            ),
      ]) {
        await expectLater(call(), refusal(person));
      }
    });

    test('a user id that is refused is not printed either', () async {
      final wire = _Server(_transfer(), status: 201);
      final balances = BalancesResource(wire);
      // A space is not part of a user id.
      const mistyped = '$person 2';
      for (final call in <Future<Object> Function()>[
        () => balances.list(userId: mistyped),
        () => balances.quoteMove(
            userId: mistyped, amount: _usd25, into: Currency.mxn),
        () => balances.move(userId: mistyped, quoteId: 'q-1'),
      ]) {
        await expectLater(
          call(),
          throwsA(isA<InvalidArgumentException>()
              .having((e) => '$e', 'text', isNot(contains(person)))
              .having((e) => e.message, 'message', isNot(contains(person)))),
        );
      }
      expect(wire.sent, isEmpty);
    });
  });

  group('the key and the quote id of a move', () {
    test('the default key is move-<quoteId>, on every call for one quote',
        () async {
      const first = '0f9d2c1e-6a4b-4c3d-9e8f-7a6b5c4d3e2f';
      const second = 'qt_1a2b3c4d5e6f';
      final keys = <String, Set<String?>>{first: {}, second: {}};
      for (var run = 0; run < 3; run++) {
        // A new object each time, as after a restart of the app.
        for (final quoteId in [first, second]) {
          final wire = _Server(_transfer({'quote_id': quoteId}), status: 201);
          final balances = BalancesResource(wire);
          await balances.move(userId: 'ana', quoteId: quoteId);
          await balances.move(userId: 'luis', quoteId: quoteId);
          keys[quoteId]!.addAll(wire.sent.map((r) => r.idempotencyKey));
          expect(wire.sent.map((r) => r.body),
              everyElement({'quote_id': quoteId}));
        }
      }
      expect(keys, {
        first: {'move-$first'},
        second: {'move-$second'},
      });
    });

    test('the key goes out as the Idempotency-Key header, as it is', () async {
      final sent = <http.Request>[];
      final client = PuenteClient(
        config: PuenteConfig(
          environment: PuenteEnvironment.testnet,
          tokenProvider: () async => 'id-token',
        ),
        innerHttpClient: MockClient((request) async {
          sent.add(request);
          return http.Response(jsonEncode(_transfer()), 201);
        }),
      );
      addTearDown(client.close);
      await client.balances.move(userId: 'ana', quoteId: 'q-1');
      await client.balances.move(userId: 'ana', quoteId: 'q-1');
      expect(sent.map((r) => r.headers['idempotency-key']),
          ['move-q-1', 'move-q-1']);
      expect(sent.map((r) => r.body), everyElement('{"quote_id":"q-1"}'));
    });

    test('a quote id that cannot go into a header is refused, unsent',
        () async {
      final wire = _Server(_transfer(), status: 201);
      final balances = BalancesResource(wire);
      for (final quoteId in [
        'q-1\r',
        'q-1\n',
        'q-1\r\nX-Puente-User-Id: luis',
        '\nq-1',
        'q 1',
        ' q-1',
        'q-1 ',
        'q\t1',
        'q/1',
        '../balance-moves',
        '..',
        r'q\1',
        'q%0d%0a1',
        'q?1',
        'q#1',
        'qué',
        'q-1\u00a0',
        'q-\u202e1',
        '\u{1F4B8}',
        'q-1\u0000',
        'q-1\u007f',
        '',
      ]) {
        // With the default key, and with one of the caller's.
        for (final key in [null, 'mine']) {
          await expectLater(
            balances.move(userId: 'ana', quoteId: quoteId, idempotencyKey: key),
            throwsA(isA<InvalidArgumentException>()
                .having((e) => e.parameter, 'parameter', 'quoteId')
                // The id may be somebody's paste: it is not printed.
                .having(
                  (e) => quoteId.isEmpty || !'$e'.contains(quoteId),
                  'text without the id',
                  isTrue,
                )),
            reason: jsonEncode(quoteId),
          );
        }
      }
      expect(wire.sent, isEmpty);
    });

    test('the ids the API gives are sent', () async {
      for (final quoteId in [
        '0f9d2c1e-6a4b-4c3d-9e8f-7a6b5c4d3e2f',
        'qt_1a2b3c4d5e6f',
        'q-1',
        'Q.1~x',
      ]) {
        final wire = _Server(_transfer({'quote_id': quoteId}), status: 201);
        await BalancesResource(wire).move(userId: 'ana', quoteId: quoteId);
        expect(wire.sent.single.idempotencyKey, 'move-$quoteId');
      }
    });
  });
}
