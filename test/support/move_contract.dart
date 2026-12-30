/// What `POST /v1/quotes` with `delivery: "own_balance"` and
/// `POST /v1/balance-moves` answer, case by case, written once and held
/// against **both** backends:
///
/// * the mock, by `test/transport/mock_moves_contract_test.dart` on every run;
/// * a real one, by `test/integration/moves_live_backend_test.dart`.
///
/// So the mock cannot drift from the API without one of the two going red.
/// The words and bodies here were taken from a real backend on 2026-12-28,
/// but for two changes of the backend's next release, which the live test
/// has still to confirm: a quote of another person is `quote_not_found`,
/// and the answers after a quote's expiry.
///
/// Not here, because no request can make a real backend give them: the
/// limits (`limit_reached`) and a request that is still running (the 409 in
/// plain text). The mock plays them with `moveLimitMinor` and
/// `refuseNextMoveWith`; `balances_resource_test.dart` holds what the SDK
/// makes of them.
library;

import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

/// Sends one request and returns the raw answer, a refusal included.
typedef MoveWire = Future<PuenteResponse> Function(
  String method,
  String path, {
  Map<String, String> headers,
  Map<String, Object?>? body,
  String? key,
});

/// Runs [call] at a time when every quote priced before it has ended. The
/// mock moves its clock; a real backend has to be waited for.
typedef AfterExpiry = Future<T> Function<T>(Future<T> Function() call);

/// Runs every case as [me], who needs 1 dollar or more, and moves US$1.00 of
/// theirs to pesos. [other] is somebody else. [run] makes the keys new.
///
/// With [afterExpiry], the answers after a quote's expiry are checked too.
Future<void> checkMoveContract(
  MoveWire wire, {
  required String me,
  required String other,
  required String run,
  AfterExpiry? afterExpiry,
}) async {
  var keys = 0;
  final asMe = {'X-Puente-User-Id': me};

  Future<PuenteResponse> price(Map<String, Object?> body) => wire(
        'POST',
        '/quotes',
        headers: asMe,
        body: body,
        key: '$run-price-${keys++}',
      );

  Map<String, Object?> own(
    String from,
    String into, {
    Object? minor = 100,
    Map<String, Object?> more = const {},
    bool sender = true,
  }) =>
      {
        'source_currency': from,
        'destination_currency': into,
        'delivery': 'own_balance',
        if (minor != null) 'source_amount_minor': minor,
        if (sender) 'sender_user_id': me,
        ...more,
      };

  Future<String> quoteId(Map<String, Object?> body) async {
    final answer = await price(body);
    expect(answer.statusCode, 200, reason: answer.body);
    return answer.jsonObject['quote_id'] as String;
  }

  Future<PuenteResponse> move(
    Object? quote, {
    Map<String, String>? headers,
    String? key,
    bool keyed = true,
  }) =>
      wire(
        'POST',
        '/balance-moves',
        headers: headers ?? asMe,
        body: {if (quote != null) 'quote_id': quote},
        key: keyed ? key ?? '$run-move-${keys++}' : null,
      );

  void same(PuenteResponse answer, int status, Object body, String reason) {
    expect(answer.statusCode, status, reason: '$reason: ${answer.body}');
    expect(body is String ? answer.body : answer.jsonObject, body,
        reason: reason);
  }

  Map<String, Object?> coded(String code,
          [Map<String, Object?> more = const {}]) =>
      {'error': code, 'code': code, ...more};

  Future<Map<String, int>> held() async {
    final answer = await wire('GET', '/users/$me/balances', headers: asMe);
    expect(answer.statusCode, 200, reason: answer.body);
    expect(answer.jsonObject['user_id'], me);
    return {
      for (final row in answer.jsonObject['balances'] as List)
        (row as Map)['currency'] as String: row['available_minor'] as int,
    };
  }

  // ---- the price: of two mistakes, the one the API names first
  const twoCurrencies = 'invalid_request: a balance move needs two currencies';
  const noReceiver = 'invalid_request: a balance move names no receiver';
  const noSender =
      'invalid_request: sender_user_id is required for a balance move';
  final toOther = {'receiver_user_id': other};
  for (final (what, body, error) in <(String, Map<String, Object?>, String)>[
    ('USDC out', own('USDC', 'MXN'), 'unsupported currency: USDC'),
    ('USDC in', own('USD', 'USDC'), 'unsupported currency: USDC'),
    ('USDC both', own('USDC', 'USDC'), 'unsupported currency: USDC'),
    ('euros', own('EUR', 'USD'), 'unsupported currency: EUR'),
    ('one currency', own('USD', 'USD'), twoCurrencies),
    ('one currency, and 0', own('USD', 'USD', minor: 0), twoCurrencies),
    (
      'one currency, and a receiver',
      own('USD', 'USD', more: toOther),
      twoCurrencies
    ),
    (
      'one currency, and no sender',
      own('USD', 'USD', sender: false),
      twoCurrencies
    ),
    ('0', own('USD', 'MXN', minor: 0), 'source_amount_minor must be positive'),
    (
      '-5, and a receiver',
      own('USD', 'MXN', minor: -5, more: toOther),
      'source_amount_minor must be positive'
    ),
    (
      'no amount',
      own('USD', 'MXN', minor: null),
      'invalid_request: source_amount_minor or destination_amount_minor is '
          'required'
    ),
    (
      'MX\$0.01, and no sender',
      own('MXN', 'USD', minor: 1, sender: false),
      'source_amount_minor is too small to convert'
    ),
    ('a receiver', own('USD', 'MXN', more: toOther), noReceiver),
    (
      'the person as receiver',
      own('USD', 'MXN', more: {'receiver_user_id': me}),
      noReceiver
    ),
    (
      'a receiver, and no sender',
      own('USD', 'MXN', sender: false, more: toOther),
      noReceiver
    ),
    ('no sender', own('USD', 'MXN', sender: false), noSender),
    (
      'an empty sender',
      own('USD', 'MXN', sender: false, more: {'sender_user_id': ''}),
      noSender
    ),
  ]) {
    same(await price(body), 422, {'error': error}, 'price: $what');
  }

  final priced = (await price(own('USD', 'MXN'))).jsonObject;
  for (final MapEntry(:key, :value) in <String, Object?>{
    'source_amount_minor': 100,
    'source_currency': 'USD',
    'destination_currency': 'MXN',
    'destination_amount_minor': greaterThan(0),
    'fx_rate': isA<String>(),
    'total_fee_minor': 0,
    'total_cost_minor': 100,
    'expires_at': isA<String>(),
    'transfer_type': 'balance_move',
    'currency_leg': 'USDC',
    'fee_breakdown': {
      'flat_fee_minor': 0,
      'fx_spread_fee_minor': 0,
      'vendor_fee_minor': 0,
      'total_fee_minor': 0,
      'currency': 'USD',
    },
    'amount_basis': 'source',
    'kitty_id': null,
    'payment_request_id': null,
    'arrival': 'immediate',
    'cancellable': false,
  }.entries) {
    expect(priced, contains(key));
    expect(priced[key], value, reason: 'price: $key');
  }
  final fromPesos = (await price(own('MXN', 'BRL', minor: 10000))).jsonObject;
  expect(fromPesos['currency_leg'], 'CETES');
  expect(fromPesos['fx_rate'], matches(r'^0\.\d{1,8}$'));

  final bank = (await price({
    'source_currency': 'USD',
    'destination_currency': 'MXN',
    'source_amount_minor': 1000,
    'sender_user_id': me,
  }))
      .jsonObject;
  expect(bank['transfer_type'], 'cross_border');
  expect(bank, contains('arrival'));
  expect(bank['arrival'], isNull);
  expect(bank['cancellable'], isTrue);

  // ---- the move: refusals first
  final quote = priced['quote_id'] as String;
  expect(quote, matches(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'));
  final before = await held();
  const nobodys = '00000000-0000-4000-8000-000000000000';
  const oneUser = {
    'error': 'exactly one valid X-Puente-User-Id header is required',
    'code': 'user_required',
  };
  final badId = coded('invalid_request', {'field': 'quote_id'});
  same(await move(quote, keyed: false), 400, 'Missing Idempotency-Key',
      'no key');
  same(await move(quote, headers: const {}), 400, oneUser, 'no person');
  same(await move(quote, headers: const {'X-Puente-User-Id': 'a b'}), 400,
      oneUser, 'no user id');
  same(await move(null, headers: const {}), 400, oneUser,
      'no person, and no quote');
  same(await move(null), 422, badId, 'no quote');
  same(await move('qt_1'), 422, badId, 'no UUID');
  final notFound = coded('quote_not_found');
  final asOther = {'X-Puente-User-Id': other};
  same(await move(nobodys), 404, notFound, 'nobody\'s quote');
  // Another person's quote is answered as an id that nobody has, whatever
  // its kind: the answer does not say that the quote exists.
  same(await move(quote, headers: asOther), 404, notFound, 'another person');
  same(await move(bank['quote_id']), 422, coded('quote_purpose_mismatch'),
      'the price of a payout');
  same(await move(bank['quote_id'], headers: asOther), 404, notFound,
      'the price of a payout, by another person');
  final tooMuch =
      await quoteId(own('USD', 'MXN', minor: (before['USD'] ?? 0) + 1));
  final broke = coded('insufficient_funds');
  same(await move(tooMuch, key: '$run-broke'), 422, broke, 'too much');
  same(await move(tooMuch, key: '$run-broke'), 422, broke, 'and again');
  final paid = await wire(
    'POST',
    '/transfers',
    headers: asMe,
    body: {
      'quote_id': quote,
      'receiver_name': 'Somebody',
      'sender_user_id': me,
      'receiver_user_id': other,
    },
    key: '$run-pay',
  );
  same(paid, 422, coded('quote_purpose_mismatch'), 'paid to somebody');
  expect(await held(), before, reason: 'a refusal changes nothing');

  // ---- the move: made, once
  final made = await move(quote, key: '$run-made');
  expect(made.statusCode, 201, reason: made.body);
  final row = made.jsonObject;
  final id = row['id'];
  expect(made.headers['idempotency-replayed'], isNull);
  expect(row, {
    'id': isA<String>(),
    'status': 'settled',
    'source_amount': {'amount': 100, 'currency': 'USD'},
    'target_amount': {
      'amount': priced['destination_amount_minor'],
      'currency': 'MXN',
    },
    'receiver_clabe': null,
    'receiver_name': null,
    'memo': null,
    'reference': null,
    'created_at': isA<String>(),
    'updated_at': isA<String>(),
    'quote_id': quote,
    'transfer_type': 'balance_move',
    'fee_breakdown': priced['fee_breakdown'],
  });
  final again = await move(quote, key: '$run-made');
  same(again, 201, row, 'the same key');
  expect(again.headers['idempotency-replayed'], 'true');
  final spent =
      coded('quote_already_used', {'outcome': 'done', 'transfer_id': id});
  same(await move(quote), 409, spent, 'another key');
  same(
      await move(nobodys, key: '$run-made'),
      409,
      {
        'error': 'this idempotency key was used for another request',
        'code': 'idempotency_key_reused',
      },
      'the same key for another quote');
  same(await move(quote, headers: asOther), 404, notFound,
      'spent, and another person');
  final after = {
    ...before,
    'USD': before['USD']! - 100,
    'MXN': (before['MXN'] ?? 0) + (priced['destination_amount_minor'] as int),
  };
  expect(await held(), after);

  final receipt = await wire('GET', '/transfers/$id/receipt', headers: asMe);
  expect(receipt.statusCode, 200, reason: receipt.body);
  for (final MapEntry(:key, :value) in <String, Object?>{
    'transaction_id': id,
    'transfer_type': 'balance_move',
    'currency_leg': 'USDC',
    'fx_rate': priced['fx_rate'],
    'reference': null,
    'receiver_name': null,
    'cnft': null,
  }.entries) {
    expect(receipt.jsonObject, contains(key));
    expect(receipt.jsonObject[key], value, reason: 'receipt: $key');
  }

  // ---- after the expiry: a final answer stays final
  if (afterExpiry == null) return;
  final unspent = await quoteId(own('USD', 'MXN'));
  await afterExpiry(() async {
    final expired = coded('quote_expired');
    same(await move(unspent, key: '$run-late'), 409, expired,
        'unspent, after its expiry');
    same(await move(unspent, key: '$run-late'), 409, expired,
        'and again with the same key');
    same(await move(unspent), 409, expired, 'and with another key');
    same(await move(unspent, headers: asOther), 404, notFound,
        'expired, and another person');
    // The quote that moved is older still. It never answers "expired".
    final replayed = await move(quote, key: '$run-made');
    same(replayed, 201, row, 'spent, the same key, after its expiry');
    expect(replayed.headers['idempotency-replayed'], 'true');
    same(await move(quote), 409, spent, 'spent, another key, after its expiry');
    same(await move(quote), 409, spent, 'and again');
    expect(await held(), after, reason: 'nothing more moved');
  });
}
