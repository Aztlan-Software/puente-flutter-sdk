import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:puente_railway/puente_railway.dart';
import 'package:puente_railway/testing.dart';
import 'package:test/test.dart';

/// Answers every request with the same [body], and keeps the requests.
class _Canned implements PuenteTransport {
  _Canned(Object body, {this.status = 200, this.headers = const {}})
      : body = body is String ? body : jsonEncode(body);

  final String body;
  final int status;
  final Map<String, String> headers;
  final List<PuenteRequest> sent = [];

  @override
  Future<PuenteResponse> send(PuenteRequest request) async {
    sent.add(request);
    return PuenteResponse(statusCode: status, headers: headers, body: body);
  }

  @override
  void close() {}
}

/// Keeps every event the SDK reports.
class _Seen extends PuenteObserver {
  _Seen();

  final List<Uri?> urls = [];
  final List<Object> errors = [];

  @override
  void onRequest(PuenteRequestEvent event) => urls.add(event.url);

  @override
  void onResponse(PuenteResponseEvent event) => urls.add(event.url);

  @override
  void onRetry(PuenteRetryEvent event) => urls.add(event.url);

  @override
  void onError(PuenteErrorEvent event) {
    urls.add(event.url);
    errors.add(event.error);
  }
}

const Money _usd25 = Money.fromMinor(2500, Currency.usd);

Map<String, dynamic> _quote({
  String type = 'balance_move',
  String from = 'USD',
  int minor = 2500,
  String into = 'MXN',
  int? total = 2500,
}) =>
    <String, dynamic>{
      'quote_id': 'q-1',
      'source_amount_minor': minor,
      'source_currency': from,
      'destination_amount_minor': 44625,
      'destination_currency': into,
      'fx_rate': '17.85',
      'total_fee_minor': 0,
      if (total != null) 'total_cost_minor': total,
      'expires_at': '2026-12-27T01:02:03Z',
      'transfer_type': type,
      'currency_leg': 'USDC',
    };

Map<String, dynamic> _transfer({String? quoteId = 'q-1'}) => <String, dynamic>{
      'id': 't-1',
      'status': 'settled',
      'source_amount': {'amount': 2500, 'currency': 'USD'},
      'target_amount': {'amount': 44625, 'currency': 'MXN'},
      'receiver_clabe': null,
      'receiver_name': null,
      'memo': null,
      'reference': null,
      'created_at': '2026-12-27T01:01:00Z',
      'updated_at': '2026-12-27T01:01:00Z',
      if (quoteId != null) 'quote_id': quoteId,
      'transfer_type': 'balance_move',
    };

/// An answer that refuses a move, and what the SDK makes of it.
class _Refusal {
  const _Refusal(
    this.status,
    this.code,
    this.type, {
    this.more = const {},
    this.retryAfter,
    this.text,
  });

  final int status;

  /// `null` for an answer that names none.
  final String? code;
  final TypeMatcher<PuenteException> type;
  final Map<String, Object> more;
  final Duration? retryAfter;

  /// The body, when it is not JSON.
  final String? text;

  _Canned get wire => _Canned(
        text ?? {'error': code, 'code': code, ...more},
        status: status,
        headers: {
          if (retryAfter != null) 'retry-after': '${retryAfter!.inSeconds}',
        },
      );

  Matcher get thrown {
    var type = this.type.having(
        (e) => '${e.idempotencyKey}', 'idempotencyKey', startsWith('move-'));
    if (code != 'quote_expired') {
      type = type
          .having((e) => (e as ApiException).statusCode, 'status', status)
          .having((e) => (e as ApiException).code, 'code', code);
      for (final MapEntry(:key, :value) in more.entries) {
        type = type.having((e) => (e as ApiException).body?[key], key, value);
      }
    }
    if (retryAfter != null) {
      type = type.having(
          (e) => (e as RateLimitException).retryAfter, 'retry', retryAfter);
    }
    return throwsA(type);
  }
}

const _api = TypeMatcher<ApiException>();
const _auth = TypeMatcher<AuthException>();
const _invalid = TypeMatcher<ValidationException>();
const _limited = TypeMatcher<RateLimitException>();

/// The refusals the mock can be told to give.
const List<_Refusal> _coded = [
  _Refusal(409, 'quote_expired', TypeMatcher<StaleQuoteException>()),
  _Refusal(404, 'quote_not_found', _api),
  _Refusal(422, 'insufficient_funds', _invalid),
  _Refusal(
    429,
    'limit_reached',
    _limited,
    more: {
      'limit': 'balance_move_max_per_user_day',
      'retry_after_seconds': 3600,
    },
    retryAfter: Duration(hours: 1),
  ),
  _Refusal(429, 'payment_in_progress', _limited,
      retryAfter: Duration(seconds: 1)),
  _Refusal(403, 'kyc_required', _auth),
  _Refusal(451, 'compliance_review', _api),
  _Refusal(451, 'location_restricted', _api),
  _Refusal(422, 'location_required', _invalid),
  _Refusal(422, 'location_limit_exceeded', _invalid,
      more: {'limit_minor': 100000, 'currency': 'USD'}),
  _Refusal(422, 'quote_purpose_mismatch', _invalid),
  _Refusal(422, 'quote_party_mismatch', _invalid),
  _Refusal(422, 'invalid_request', _invalid, more: {'field': 'quote_id'}),
  _Refusal(400, 'user_required', _api),
  _Refusal(401, 'authentication_required', _auth),
  _Refusal(403, 'user_mismatch', _auth),
  _Refusal(403, 'missing scope', _auth),
  _Refusal(500, 'internal_error', _api),
];

/// The refusals that come from elsewhere in the backend, or name no code.
const List<_Refusal> _others = [
  _Refusal(409, 'quote_already_used', _api,
      more: {'outcome': 'done', 'transfer_id': 't-1'}),
  _Refusal(409, 'idempotency_key_reused', _api),
  _Refusal(409, null, _api,
      text: 'A request with this Idempotency-Key is already in progress'),
  _Refusal(400, null, _api, text: 'Missing Idempotency-Key'),
  _Refusal(502, null, _api, text: '<html>Bad gateway</html>'),
];

Matcher _refused(int status, String code) => throwsA(
      isA<ApiException>()
          .having((e) => e.statusCode, 'statusCode', status)
          .having((e) => e.code, 'code', code),
    );

/// "It moved already", naming [transfer].
Matcher _alreadyMoved(Transfer transfer) => throwsA(
      isA<ApiException>()
          .having((e) => e.statusCode, 'statusCode', 409)
          .having((e) => e.code, 'code', 'quote_already_used')
          .having((e) => e.body?['outcome'], 'outcome', 'done')
          .having((e) => e.body?['transfer_id'], 'transfer_id', transfer.id),
    );

void main() {
  group('the mock backend', () {
    late MockTransport mock;
    late BalancesResource balances;

    setUp(() {
      // Its default settlement latency stays: a move must not wait for it.
      mock = MockTransport(networkLatency: Duration.zero);
      balances = BalancesResource(mock);
    });

    tearDown(() => mock.close());

    void credit(int minor, Currency currency, {String to = 'ana'}) =>
        mock.creditBalance(to, Money.fromMinor(minor, currency));

    Future<Map<String, int>> held([String user = 'ana']) async => {
          for (final b in await balances.list(userId: user))
            b.currencyCode: b.availableMinor,
        };

    Future<Quote> price(int minor, Currency from, Currency into,
            {String by = 'ana'}) =>
        balances.quoteMove(
          userId: by,
          amount: Money.fromMinor(minor, from),
          into: into,
        );

    Future<Transfer> move(Quote quote, {String by = 'ana', String? key}) =>
        balances.move(userId: by, quoteId: quote.id, idempotencyKey: key);

    test('a new person has none, and the rows keep one order', () async {
      expect(await balances.list(userId: 'ana'), isEmpty);
      credit(100, Currency.brl);
      credit(200, Currency.mxn);
      credit(3000000, Currency.usdc);
      credit(400, Currency.usd);
      expect(await balances.list(userId: 'ana'), const [
        PuenteBalance(currencyCode: 'USD', availableMinor: 400, decimals: 2),
        PuenteBalance(
            currencyCode: 'USDC', availableMinor: 3000000, decimals: 6),
        PuenteBalance(currencyCode: 'MXN', availableMinor: 200, decimals: 2),
        PuenteBalance(currencyCode: 'BRL', availableMinor: 100, decimals: 2),
      ]);
      expect(await balances.list(userId: 'luis'), isEmpty);
    });

    test('a move is priced, made at once, and both balances change', () async {
      credit(10000, Currency.usd);
      final now = DateTime.utc(2026, 12, 27, 12);
      final quote = await withClock(
        Clock.fixed(now),
        () => price(2500, Currency.usd, Currency.mxn),
      );
      expect(quote.transferType, 'balance_move');
      expect(quote.sourceAmount, _usd25);
      expect(quote.targetAmount, const Money.fromMinor(49325, Currency.mxn));
      expect(quote.fee.isZero, isTrue);
      expect(quote.totalCost, _usd25);
      expect(quote.expiresAt, now.add(const Duration(minutes: 2)));
      expect(quote.arrival, 'immediate');
      expect(quote.cancellable, isFalse);
      // A price moves nothing.
      expect(await held(), {'USD': 10000});

      final moved = await withClock(Clock.fixed(now), () => move(quote));
      expect(moved.status, TransferStatus.settled);
      expect(moved.transferType, 'balance_move');
      expect(moved.quoteId, quote.id);
      expect(moved.sourceAmount, quote.sourceAmount);
      expect(moved.targetAmount, quote.targetAmount);
      expect(moved.feeBreakdown?.totalFee.isZero, isTrue);
      expect(moved.receiverName, isNull);
      // The new balance is in the very next answer.
      expect(await held(), {'USD': 7500, 'MXN': 49325});
      expect(mock.balanceOf('ana', Currency.mxn), 49325);
      expect(mock.balanceOf('ana', Currency.brl), isNull);
    });

    test('a whole balance moves to exactly 0, and stays listed', () async {
      const all = [Currency.usd, Currency.mxn, Currency.brl];
      for (final from in all) {
        for (final into in all.where((c) => c != from)) {
          final user = 'ana.${from.code}.${into.code}';
          credit(98765, from, to: user);
          final quote = await price(98765, from, into, by: user);
          expect(quote.totalCost, Money.fromMinor(98765, from));
          await move(quote, by: user);
          expect(await held(user), {
            from.code: 0,
            into.code: quote.targetAmount.minorUnits,
          });
        }
      }
    });

    test('there and back never gives more', () async {
      const all = [Currency.usd, Currency.mxn, Currency.brl];
      for (final from in all) {
        for (final into in all.where((c) => c != from)) {
          for (final minor in [35, 99, 100, 101, 1973, 12345, 100000]) {
            final out = (await price(minor, from, into)).targetAmount;
            final back = await balances.quoteMove(
              userId: 'ana',
              amount: out,
              into: from,
            );
            expect(back.targetAmount.minorUnits, lessThanOrEqualTo(minor),
                reason: '$minor ${from.code} through ${into.code}');
          }
        }
      }
    });

    test('too little money changes nothing, and the same call works later',
        () async {
      credit(2499, Currency.usd);
      final quote = await price(2500, Currency.usd, Currency.mxn);
      await expectLater(move(quote), _refused(422, 'insufficient_funds'));
      expect(await held(), {'USD': 2499});
      credit(1, Currency.usd);
      await move(quote);
      expect(await held(), {'USD': 0, 'MXN': 49325});
    });

    test('one quote moves once, whatever the key', () async {
      credit(10000, Currency.usd);
      final quote = await price(2500, Currency.usd, Currency.mxn);
      final moved = await move(quote);
      // The same call is the same answer.
      expect(await move(quote), moved);
      await expectLater(move(quote, key: 'another'), _alreadyMoved(moved));
      expect(await held(), {'USD': 7500, 'MXN': 49325});
    });

    test('ten calls at once move once', () async {
      credit(10000, Currency.usd);
      final quote = await price(2500, Currency.usd, Currency.mxn);
      final answers = await Future.wait([
        for (var i = 0; i < 10; i++)
          move(quote, key: 'k$i').then<Object>((t) => t).catchError(
              (Object e) => (e as ApiException).code!,
              test: (e) => e is ApiException),
      ]);
      expect(answers.whereType<Transfer>(), hasLength(1));
      expect(answers.where((a) => a == 'quote_already_used'), hasLength(9));
      expect(await held(), {'USD': 7500, 'MXN': 49325});
    });

    test('an expired price moves nothing; a spent one still says it moved',
        () async {
      credit(10000, Currency.usd);
      final start = DateTime.utc(2026, 12, 27, 12);
      Future<T> at<T>(Duration later, Future<T> Function() call) =>
          withClock(Clock.fixed(start.add(later)), call);
      Future<Quote> priced() =>
          at(Duration.zero, () => price(2500, Currency.usd, Currency.mxn));

      final late = await priced();
      await expectLater(
        at(const Duration(minutes: 2), () => move(late)),
        throwsA(isA<StaleQuoteException>()
            .having((e) => e.serverEmitted, 'serverEmitted', isTrue)),
      );
      expect(await held(), {'USD': 10000});

      final spent = await priced();
      final moved = await at(Duration.zero, () => move(spent));
      const days = Duration(days: 3);
      expect(await at(days, () => move(spent)), moved);
      await expectLater(
        at(days, () => move(spent, key: 'another')),
        _alreadyMoved(moved),
      );
      expect(await held(), {'USD': 7500, 'MXN': 49325});
    });

    test('a lost answer, then the same call: one move', () async {
      credit(10000, Currency.usd);
      final quote = await price(2500, Currency.usd, Currency.mxn);
      final lost = throwsA(isA<TransportException>().having(
          (e) => e.idempotencyKey, 'idempotencyKey', 'move-${quote.id}'));
      mock.loseNextMoveAnswer = true;
      await expectLater(move(quote), lost);
      expect(await held(), {'USD': 7500, 'MXN': 49325});
      // The answer to the repeat can be lost as well.
      mock.loseNextMoveAnswer = true;
      await expectLater(move(quote), lost);

      final moved = await move(quote);
      expect(moved.quoteId, quote.id);
      await expectLater(move(quote, key: 'another'), _alreadyMoved(moved));
      expect(await held(), {'USD': 7500, 'MXN': 49325});
    });

    test('a refused move does not use up a lost answer', () async {
      final quote = await price(2500, Currency.usd, Currency.mxn);
      mock.loseNextMoveAnswer = true;
      await expectLater(move(quote), _refused(422, 'insufficient_funds'));
      expect(mock.loseNextMoveAnswer, isTrue);
    });

    test("another person's quote cannot be spent, nor its answer read",
        () async {
      credit(10000, Currency.usd);
      credit(10000, Currency.usd, to: 'luis');
      final quote = await price(2500, Currency.usd, Currency.mxn);
      final mismatch = _refused(422, 'quote_party_mismatch');
      await expectLater(move(quote, by: 'luis'), mismatch);
      await move(quote);
      // The same key, quote and body, from somebody else.
      await expectLater(move(quote, by: 'luis'), mismatch);
      expect(await held('luis'), {'USD': 10000});
    });

    test('a signed-in person reaches only their own balances', () async {
      credit(10000, Currency.usd);
      final quote = await price(2500, Currency.usd, Currency.mxn);
      mock.actingUserId = 'luis';
      for (final call in [
        () => balances.list(userId: 'ana'),
        () => price(100, Currency.usd, Currency.mxn),
        () => move(quote),
      ]) {
        await expectLater(call(), _refused(403, 'user_mismatch'));
      }
      mock.actingUserId = 'ana';
      await move(quote);
      expect(await held(), {'USD': 7500, 'MXN': 49325});
      // The path is held to the header too.
      final crossed = await mock.send(const PuenteRequest(
        method: 'GET',
        path: '/users/luis/balances',
        headers: {'X-Puente-User-Id': 'ana'},
      ));
      expect(crossed.statusCode, 403);
    });

    test('what cannot be priced is refused', () async {
      await expectLater(
        price(2500000, Currency.usdc, Currency.mxn),
        _refused(422, 'unsupported currency'),
      );
      await expectLater(
        price(2500, Currency.usd, Currency.usdc),
        _refused(422, 'unsupported currency'),
      );
      // MX$0.01 is less than one cent.
      await expectLater(
        price(1, Currency.mxn, Currency.usd),
        _refused(422, 'source_amount_minor is too small to convert'),
      );
      final live = MockTransport(
        networkLatency: Duration.zero,
        exchangeRates: const {},
      );
      addTearDown(live.close);
      await expectLater(
        BalancesResource(live)
            .quoteMove(userId: 'ana', amount: _usd25, into: Currency.mxn),
        _refused(422, 'unsupported corridor'),
      );
    });

    test('a move is free even where a bank payout is not', () async {
      final costly = MockTransport(
        networkLatency: Duration.zero,
        crossBorderFlatFeeUsdMinor: 100,
      );
      addTearDown(costly.close);
      final payout = await QuotesResource(costly)
          .create(sourceAmount: _usd25, targetCurrency: Currency.mxn);
      expect(payout.fee, const Money.fromMinor(100, Currency.usd));
      final own = await BalancesResource(costly)
          .quoteMove(userId: 'ana', amount: _usd25, into: Currency.mxn);
      expect(own.fee.isZero, isTrue);
      expect(own.totalCost, _usd25);
    });

    test('a move and a payment do not take each other\'s quote', () async {
      credit(10000, Currency.usd);
      final transfers = TransfersResource(mock);
      final own = await price(2500, Currency.usd, Currency.mxn);
      await expectLater(
        transfers.create(
          quoteId: own.id,
          receiverClabe: '012180012345678901',
          receiverName: 'Luis',
          senderUserId: 'ana',
          receiverUserId: 'luis',
        ),
        _refused(422, 'quote_purpose_mismatch'),
      );
      final quotes = QuotesResource(mock);
      for (final target in [Currency.usd, Currency.mxn]) {
        final payment =
            await quotes.create(sourceAmount: _usd25, targetCurrency: target);
        await expectLater(
            move(payment), _refused(422, 'quote_purpose_mismatch'));
      }
      await expectLater(
        balances.move(
            userId: 'ana', quoteId: '00000000-0000-4000-8000-000000000000'),
        _refused(404, 'quote_not_found'),
      );
      // The API's quote ids are UUIDs, and it reads nothing else as one.
      await expectLater(
        balances.move(userId: 'ana', quoteId: 'nobody-knows'),
        _refused(422, 'invalid_request'),
      );
      expect(await held(), {'USD': 10000});
      // The refused move quote is still good for its move.
      await move(own);
      expect(await held(), {'USD': 7500, 'MXN': 49325});
    });

    test('a payment on an old price of a move hears "expired" first', () async {
      final now = DateTime.utc(2026, 12, 27, 12);
      final own = await withClock(
          Clock.fixed(now), () => price(2500, Currency.usd, Currency.mxn));
      await expectLater(
        withClock(
          Clock.fixed(now.add(const Duration(minutes: 2))),
          () => TransfersResource(mock).create(
            quoteId: own.id,
            receiverClabe: '012180012345678901',
            receiverName: 'Luis',
            senderUserId: 'ana',
            receiverUserId: 'luis',
          ),
        ),
        throwsA(isA<StaleQuoteException>()),
      );
    });

    test('a move is a transfer: read, with a receipt, too late to cancel',
        () async {
      credit(10000, Currency.usd);
      final moved = await move(await price(2500, Currency.usd, Currency.mxn));
      final transfers = TransfersResource(mock);
      expect(await transfers.retrieve(moved.id), moved);
      final receipt = await transfers.receipt(moved.id);
      expect(receipt.transferType, 'balance_move');
      expect(receipt.sourceAmount, _usd25);
      expect(receipt.receiverName, isNull);
      await expectLater(
        transfers.cancel(moved.id),
        _refused(409, 'terminal_state'),
      );
    });

    test('a limit holds one person, one currency, one day', () async {
      final start = DateTime.utc(2026, 12, 27, 12);
      Future<Transfer> go(int minor, Currency from,
              {Duration later = Duration.zero, String by = 'ana'}) =>
          withClock(Clock.fixed(start.add(later)), () async {
            final into = from == Currency.usd ? Currency.mxn : Currency.usd;
            return move(await price(minor, from, into, by: by), by: by);
          });
      credit(100000, Currency.usd);
      credit(100000, Currency.mxn);
      credit(100000, Currency.usd, to: 'luis');
      mock.moveLimitMinor = 5000;
      await go(3000, Currency.usd);
      await go(2000, Currency.usd);
      await expectLater(
        go(1, Currency.usd),
        throwsA(isA<RateLimitException>()
            .having((e) => e.code, 'code', 'limit_reached')
            .having((e) => e.body?['limit'], 'limit',
                'balance_move_max_per_user_day')
            .having(
                (e) => e.retryAfter, 'retryAfter', const Duration(hours: 1))),
      );
      await go(5000, Currency.mxn);
      await go(5000, Currency.usd, by: 'luis');
      await go(5000, Currency.usd, later: const Duration(hours: 24));
    });

    for (final refusal in _coded) {
      test('it can refuse with ${refusal.status} ${refusal.code}', () async {
        credit(10000, Currency.usd);
        final quote = await price(2500, Currency.usd, Currency.mxn);
        mock.refuseNextMoveWith = refusal.code;
        await expectLater(move(quote), refusal.thrown);
        expect(await held(), {'USD': 10000});
        // Once, and nothing of it stays under the key.
        expect(mock.refuseNextMoveWith, isNull);
        expect((await move(quote)).status, TransferStatus.settled);
      });
    }

    test('it never says that it moved when it did not', () async {
      for (final code in ['quote_already_used', 'no_such_code', '']) {
        expect(() => mock.refuseNextMoveWith = code, throwsArgumentError);
      }
      credit(10000, Currency.usd);
      final quote = await price(2500, Currency.usd, Currency.mxn);
      final moved = await move(quote);
      // And it does not deny a move that was made.
      mock.refuseNextMoveWith = 'limit_reached';
      expect(await move(quote), moved);
      await expectLater(move(quote, key: 'another'), _alreadyMoved(moved));
      expect(mock.refuseNextMoveWith, 'limit_reached');
    });

    test('only a wallet currency can be credited, and never below 0', () {
      for (final amount in const [
        Money.fromMinor(-1, Currency.usd),
        Money.fromMinor(1, Currency.sol),
      ]) {
        expect(() => mock.creditBalance('ana', amount), throwsArgumentError);
      }
      credit(0, Currency.mxn);
      expect(mock.balanceOf('ana', Currency.mxn), 0);
    });

    test('a body or a header the SDK never sends is refused', () async {
      Future<String?> answer(
        String path,
        Map<String, dynamic> body, {
        Map<String, String> headers = const {'X-Puente-User-Id': 'ana'},
        String? key = 'k',
      }) async {
        final response = await mock.send(PuenteRequest(
          method: 'POST',
          path: path,
          headers: headers,
          body: body,
          idempotencyKey: key,
        ));
        expect(response.statusCode, inInclusiveRange(400, 422));
        return (response.jsonObject['error'] as String?) ?? response.body;
      }

      Map<String, dynamic> pricing([Map<String, dynamic> more = const {}]) => {
            'source_currency': 'USD',
            'source_amount_minor': 2500,
            'destination_currency': 'MXN',
            'delivery': 'own_balance',
            'sender_user_id': 'ana',
            ...more,
          };
      expect(
        await answer('/quotes', pricing()..remove('sender_user_id')),
        'invalid_request: sender_user_id is required for a balance move',
      );
      expect(
        await answer('/quotes', pricing({'receiver_user_id': 'ana'})),
        'invalid_request: a balance move names no receiver',
      );
      expect(
        await answer('/quotes', pricing({'destination_currency': 'USD'})),
        'invalid_request: a balance move needs two currencies',
      );
      expect(
        await answer('/quotes', pricing({'source_amount_minor': 0})),
        'source_amount_minor must be positive',
      );

      const path = '/balance-moves';
      const body = {'quote_id': 'q'};
      expect(await answer(path, const {}), 'invalid_request');
      const oneUser = 'exactly one valid X-Puente-User-Id header is required';
      expect(await answer(path, body, headers: const {}), oneUser);
      expect(
        await answer(path, body, headers: const {
          'X-Puente-User-Id': 'ana',
          'x-puente-user-id': 'luis',
        }),
        oneUser,
      );
      expect(await answer(path, body, key: null), 'Missing Idempotency-Key');
      // The header is needed even when the mock knows who is signed in.
      mock.actingUserId = 'ana';
      expect(await answer(path, body, headers: const {}), oneUser);
    });
  });

  group('the wire', () {
    test('each call is the one the contract names', () async {
      final list = _Canned({'user_id': 'ana', 'balances': <Object>[]});
      await BalancesResource(list).list(userId: 'ana');
      final read = list.sent.single;
      expect('${read.method} ${read.path}', 'GET /users/ana/balances');
      expect(read.headers, {'X-Puente-User-Id': 'ana'});
      expect(read.body, isNull);
      expect(read.idempotencyKey, isNull);

      final quotes = _Canned(_quote());
      final pricing = BalancesResource(quotes);
      await pricing.quoteMove(
          userId: 'ana', amount: _usd25, into: Currency.mxn);
      await pricing.quoteMove(
          userId: 'ana', amount: _usd25, into: Currency.mxn);
      await pricing.quoteMove(
        userId: 'ana',
        amount: _usd25,
        into: Currency.mxn,
        idempotencyKey: 'mine',
      );
      final [first, second, third] = quotes.sent;
      expect('${first.method} ${first.path}', 'POST /quotes');
      expect(first.headers, {'X-Puente-User-Id': 'ana'});
      expect(first.body, {
        'source_currency': 'USD',
        'source_amount_minor': 2500,
        'destination_currency': 'MXN',
        'delivery': 'own_balance',
        'sender_user_id': 'ana',
      });
      expect(first.idempotencyKey, isNotEmpty);
      expect(second.idempotencyKey, isNot(first.idempotencyKey));
      expect(third.idempotencyKey, 'mine');

      final moves = _Canned(_transfer(), status: 201);
      final moving = BalancesResource(moves);
      await moving.move(userId: 'ana', quoteId: 'q-1');
      await moving.move(userId: 'ana', quoteId: 'q-1', idempotencyKey: 'mine');
      final [made, keyed] = moves.sent;
      expect('${made.method} ${made.path}', 'POST /balance-moves');
      expect(made.headers, {'X-Puente-User-Id': 'ana'});
      expect(made.body, {'quote_id': 'q-1'});
      expect(made.idempotencyKey, 'move-q-1');
      expect(keyed.idempotencyKey, 'mine');
    });

    test('what cannot be right is refused before anything is sent', () async {
      final wire = _Canned(_quote());
      final balances = BalancesResource(wire);
      final wrong = <String, Future<Object> Function()>{
        for (final user in [
          '',
          '..',
          'a b',
          'ana\r\nX-Evil: 1',
          'a' * 129
        ]) ...{
          'list "$user"': () => balances.list(userId: user),
          'quoteMove "$user"': () => balances.quoteMove(
              userId: user, amount: _usd25, into: Currency.mxn),
          'move "$user"': () => balances.move(userId: user, quoteId: 'q-1'),
        },
        for (final quoteId in ['', 'q\r\nX-Evil: 1', '../transfers'])
          'move of "$quoteId"': () =>
              balances.move(userId: 'ana', quoteId: quoteId),
        for (final minor in [0, -1])
          'quoteMove of $minor': () => balances.quoteMove(
                userId: 'ana',
                amount: Money.fromMinor(minor, Currency.usd),
                into: Currency.mxn,
              ),
        'quoteMove into itself': () => balances.quoteMove(
            userId: 'ana', amount: _usd25, into: Currency.usd),
      };
      for (final MapEntry(key: name, value: call) in wrong.entries) {
        await expectLater(
          call(),
          throwsA(isA<InvalidArgumentException>()),
          reason: name,
        );
      }
      expect(wire.sent, isEmpty);
    });

    test('a price of something else is not handed over', () async {
      for (final (name, body) in [
        ('a bank payout', _quote(type: 'cross_border')),
        ('another amount', _quote(minor: 2400)),
        ('another source currency', _quote(from: 'BRL')),
        ('another destination', _quote(into: 'BRL')),
        ('no total', _quote(total: null)),
        ('no type', _quote()..remove('transfer_type')),
      ]) {
        await expectLater(
          BalancesResource(_Canned(body))
              .quoteMove(userId: 'ana', amount: _usd25, into: Currency.mxn),
          throwsA(isA<DecodeException>()
              .having((e) => e.idempotencyKey, 'key', isNotEmpty)),
          reason: name,
        );
      }
    });

    test('the transfer of another quote is not taken for this one', () async {
      await expectLater(
        BalancesResource(_Canned(_transfer(quoteId: 'q-2'), status: 201))
            .move(userId: 'ana', quoteId: 'q-1'),
        throwsA(isA<DecodeException>()
            .having((e) => e.idempotencyKey, 'key', 'move-q-1')),
      );
      final silent =
          await BalancesResource(_Canned(_transfer(quoteId: null), status: 201))
              .move(userId: 'ana', quoteId: 'q-1');
      expect(silent.id, 't-1');
    });

    test('an unknown currency is kept, a wrong unit is an error', () async {
      Map<String, dynamic> row(String currency, int decimals) => {
            'currency': currency,
            'available_minor': 5,
            'decimals': decimals,
          };
      Future<List<PuenteBalance>> read(Object body) =>
          BalancesResource(_Canned(body)).list(userId: 'ana');
      final [jpy, usd] = await read({
        'balances': [row('JPY', 0), row('USD', 2)],
      });
      expect(jpy.currencyCode, 'JPY');
      expect(jpy.currency, isNull);
      expect(usd.available, const Money.fromMinor(5, Currency.usd));
      for (final body in <Object>[
        {
          'balances': [row('USD', 6)],
        },
        // An answer with no list is an error, not "no balances".
        {'data': <Object>[]},
        {'balances': null},
        {
          'balances': [null],
        },
      ]) {
        await expectLater(read(body), throwsA(isA<DecodeException>()),
            reason: '$body');
      }
    });

    test('an expired price is still sent: only the server knows', () async {
      final wire = _Canned(_transfer(), status: 201);
      // The quote in these fixtures ended years before this clock.
      await withClock(
        Clock.fixed(DateTime.utc(2030)),
        () => BalancesResource(wire).move(userId: 'ana', quoteId: 'q-1'),
      );
      expect(wire.sent, hasLength(1));
    });

    for (final refusal in [..._coded, ..._others]) {
      test('a move reads ${refusal.status} ${refusal.code ?? refusal.text}',
          () async {
        await expectLater(
          BalancesResource(refusal.wire).move(userId: 'ana', quoteId: 'q-1'),
          refusal.thrown,
        );
      });
    }

    test('a scope the key lacks is named without a code field', () async {
      await expectLater(
        BalancesResource(
          _Canned({'error': 'missing scope: transfers:write'}, status: 403),
        ).move(userId: 'ana', quoteId: 'q-1'),
        throwsA(isA<AuthException>()
            .having((e) => e.code, 'code', 'missing scope')),
      );
    });
  });

  group('over HTTP', () {
    // Digits of a phone number kept for fiction.
    const person = 'u12025550143';

    test('a lost answer is asked for again, word for word', () async {
      final mock = MockTransport(networkLatency: Duration.zero)
        ..creditBalance(person, const Money.fromMinor(10000, Currency.usd));
      addTearDown(mock.close);
      final moves = <http.Request>[];
      final client = PuenteClient(
        config: PuenteConfig(
          environment: PuenteEnvironment.testnet,
          tokenProvider: () async => 'id-token',
          maxRetries: 2,
          baseRetryDelay: Duration.zero,
        ),
        innerHttpClient: MockClient((request) async {
          final answer = await mock.send(PuenteRequest(
            method: request.method,
            path: request.url.path.replaceFirst('/v1', ''),
            headers: {
              'X-Puente-User-Id': request.headers['x-puente-user-id']!,
            },
            body: request.body.isEmpty ? null : jsonDecode(request.body),
            idempotencyKey: request.headers['idempotency-key'],
          ));
          if (request.url.path.endsWith('/balance-moves')) {
            moves.add(request);
            // The money has moved; the answer never reaches the phone.
            if (moves.length == 1) {
              throw http.ClientException('connection reset', request.url);
            }
          }
          return http.Response(answer.body, answer.statusCode);
        }),
      );
      addTearDown(client.close);

      final quote = await client.balances
          .quoteMove(userId: person, amount: _usd25, into: Currency.mxn);
      final moved =
          await client.balances.move(userId: person, quoteId: quote.id);
      expect(moved.status, TransferStatus.settled);
      final [first, second] = moves;
      expect(second.body, first.body);
      for (final header in ['idempotency-key', 'x-puente-user-id']) {
        expect(first.headers[header], isNotEmpty);
        expect(second.headers[header], first.headers[header]);
      }
      expect(first.headers['idempotency-key'], 'move-${quote.id}');
      expect(
        [
          for (final b in await client.balances.list(userId: person))
            b.availableMinor,
        ],
        [7500, 49325],
      );
    });

    test("no event and no error names the person", () async {
      for (final (name, answer) in <(String, http.Response Function(Uri))>[
        ('200', (_) => http.Response('{"balances":[]}', 200)),
        ('503', (_) => http.Response('{"code":"down"}', 503)),
        ('no answer', (url) => throw http.ClientException('reset $url', url)),
      ]) {
        final seen = _Seen();
        final asked = <String>[];
        final client = PuenteClient(
          config: PuenteConfig(
            environment: PuenteEnvironment.testnet,
            tokenProvider: () async => 'id-token',
            maxRetries: 1,
            baseRetryDelay: Duration.zero,
          ),
          observer: seen,
          innerHttpClient: MockClient((request) async {
            asked.add('${request.url.path}?${request.url.query}');
            return answer(request.url);
          }),
        );
        addTearDown(client.close);
        // The person is in the path of one and in the query of the other.
        for (final (call, sent, shown) in [
          (
            () => client.balances.list(userId: person),
            '/v1/users/$person/balances?',
            '/v1/users/***/balances?',
          ),
          (
            () => client.deposits.list(userId: person),
            '/v1/deposits?user_id=$person&limit=20',
            '/v1/deposits?user_id=***&limit=20',
          ),
        ]) {
          asked.clear();
          seen.urls.clear();
          Object? error;
          try {
            await call();
          } on PuenteException catch (e) {
            error = e;
          }
          // The server is asked for the person; nobody else is told.
          expect(asked, everyElement(sent));
          expect(asked, hasLength(name == '200' ? 1 : 2));
          expect(seen.urls, isNotEmpty);
          expect(
            seen.urls
                .map((url) => Uri.decodeFull('${url?.path}?${url?.query}')),
            everyElement(shown),
            reason: name,
          );
          expect('$error ${seen.errors}', isNot(contains(person)));
        }
      }
    });
  },
      // On the web the SDK does not repeat a request that got no answer: the
      // browser does not say why (see `HttpTransport.retriesTransportError`).
      testOn: 'vm');
}
