/// Live wire test of **moves between a person's own balances** against a
/// REAL running Puente backend (`VENDOR_MODE=mock`: only mock vendors have a
/// rate for a move).
///
/// It moves US$1.00 to pesos and back, a few times, and reads the balances
/// after each step. Every figure it checks comes from the backend's own
/// ledger. The mock transport's tests prove nothing about that.
///
/// ## Gating
///
/// Runs ONLY when both `PUENTE_LIVE_URL` and `PUENTE_LIVE_API_KEY` are set,
/// as environment variables or `-D` defines. Skipped otherwise, so
/// `dart test` needs no backend.
///
/// ## How to run
///
/// 1. Start the Puente stack from the Puente repo (`docker compose up`, with
///    mock vendors) and seed it. The seed gives the person `alice` US$100.00;
///    its local test key is the one `deposits_live_backend_test.dart` names.
/// 2. In this repo:
///
/// ```sh
/// PUENTE_LIVE_URL=http://127.0.0.1:8080/v1 \
///   PUENTE_LIVE_API_KEY=<the local test key> \
///   dart test test/integration/moves_live_backend_test.dart
/// ```
///
/// Another person: `PUENTE_LIVE_USER_ID`. They need US$5.00 or more, and
/// nobody else may use their balances while the test runs.
///
/// `PUENTE_LIVE_WAIT_FOR_EXPIRY=1` also checks the answers after a quote's
/// expiry. It waits a little over two minutes for that.
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

import '../support/move_contract.dart';

const String _kSkipReason =
    'PUENTE_LIVE_URL and PUENTE_LIVE_API_KEY are not both set: live moves '
    'skipped. See the top of moves_live_backend_test.dart.';

String _env(String name) =>
    Platform.environment[name] ??
    String.fromEnvironment(name, defaultValue: '');

/// The real network, but the answer to the next move can be lost after the
/// server gave it.
class _LossyClient extends http.BaseClient {
  final http.Client _inner = http.Client();
  bool loseNextMove = false;
  final List<int> moveAnswers = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = await _inner.send(request);
    if (!request.url.path.endsWith('/balance-moves')) return answer;
    moveAnswers.add(answer.statusCode);
    if (!loseNextMove) return answer;
    loseNextMove = false;
    await answer.stream.drain<void>();
    throw http.ClientException('the answer was lost', request.url);
  }

  @override
  void close() => _inner.close();
}

void main() {
  final liveUrl = _env('PUENTE_LIVE_URL');
  final apiKey = _env('PUENTE_LIVE_API_KEY');
  final named = _env('PUENTE_LIVE_USER_ID');
  final me = named.isEmpty ? 'alice' : named;
  final waitForExpiry = _env('PUENTE_LIVE_WAIT_FOR_EXPIRY').isNotEmpty;
  const dollar = Money.fromMinor(100, Currency.usd);

  group('Live backend moves', () {
    late _LossyClient network;
    late PuenteClient client;

    setUpAll(() {
      network = _LossyClient();
      client = PuenteClient(
        config: PuenteConfig(
          apiKey: apiKey,
          environment: PuenteEnvironment.testnet,
          baseUrlOverride: Uri.parse(liveUrl),
          // A move is sent once whatever this says: see the lost answer
          // below.
          maxRetries: 1,
        ),
        innerHttpClient: network,
      );
    });

    tearDownAll(() => client.close());

    /// What the person holds, in minor units; 0 for a currency never used.
    Future<int> held(Currency currency) async {
      for (final b in await client.balances.list(userId: me)) {
        if (b.currency == currency) return b.availableMinor;
      }
      return 0;
    }

    Future<Quote> price(Money amount, Currency into) =>
        client.balances.quoteMove(userId: me, amount: amount, into: into);

    /// Move what [quote] brought back into dollars.
    Future<Money> moveBack(Quote quote) async {
      final back = await price(quote.targetAmount, Currency.usd);
      await client.balances.move(userId: me, quoteId: back.id);
      return back.targetAmount;
    }

    Matcher refused(int status, String code) => throwsA(isA<ApiException>()
        .having((e) => e.statusCode, 'statusCode', status)
        .having((e) => e.code, 'code', code));

    test('there, asked again, and back', () async {
      final dollars = await held(Currency.usd);
      final pesos = await held(Currency.mxn);
      expect(dollars, greaterThanOrEqualTo(500),
          reason: 'seed the stack first: the person needs US\$5.00');

      final quote = await price(dollar, Currency.mxn);
      expect(quote.transferType, 'balance_move');
      expect(quote.sourceAmount, dollar);
      expect(quote.fee.isZero, isTrue, reason: 'a move is free');
      expect(quote.totalCost, dollar);
      expect(quote.targetAmount.minorUnits, greaterThan(0));
      expect(await held(Currency.usd), dollars,
          reason: 'a price moves nothing');

      final moved = await client.balances.move(userId: me, quoteId: quote.id);
      expect(moved.status, TransferStatus.settled);
      expect(moved.transferType, 'balance_move');
      expect(moved.quoteId, quote.id);
      expect(moved.sourceAmount, dollar);
      expect(moved.targetAmount, quote.targetAmount);
      expect(moved.feeBreakdown?.totalFee.isZero, isTrue);
      final arrived = quote.targetAmount.minorUnits;

      // The same call again is the same move.
      final again = await client.balances.move(userId: me, quoteId: quote.id);
      expect(again.id, moved.id);
      // So is another key, in other words.
      await expectLater(
        client.balances.move(
          userId: me,
          quoteId: quote.id,
          idempotencyKey: 'live-second-key-${quote.id}',
        ),
        throwsA(isA<ApiException>()
            .having((e) => e.statusCode, 'statusCode', 409)
            .having((e) => e.code, 'code', 'quote_already_used')
            .having((e) => e.body?['outcome'], 'outcome', 'done')
            .having((e) => e.body?['transfer_id'], 'transfer_id', moved.id)),
      );
      expect(await held(Currency.usd), dollars - 100);
      expect(await held(Currency.mxn), pesos + arrived);

      final read = await client.transfers.retrieve(moved.id);
      expect(read.transferType, 'balance_move');
      expect(read.status, TransferStatus.settled);

      final back = (await moveBack(quote)).minorUnits;
      expect(back, lessThanOrEqualTo(100),
          reason: 'there and back never gives more');
      expect(await held(Currency.usd), dollars - 100 + back);
      expect(await held(Currency.mxn), pesos);
    });

    test('a lost answer moves the money once', () async {
      final dollars = await held(Currency.usd);
      final pesos = await held(Currency.mxn);
      final quote = await price(dollar, Currency.mxn);
      network
        ..moveAnswers.clear()
        ..loseNextMove = true;
      // The SDK does not repeat a move by itself: the caller hears of the
      // loss, and makes the same call again.
      await expectLater(
        client.balances.move(userId: me, quoteId: quote.id),
        throwsA(isA<TransportException>().having(
            (e) => e.idempotencyKey, 'idempotencyKey', 'move-${quote.id}')),
      );
      expect(network.moveAnswers, [201], reason: 'made, and sent once');
      final moved = await client.balances.move(userId: me, quoteId: quote.id);
      expect(moved.quoteId, quote.id);
      expect(network.moveAnswers, [201, 201],
          reason: 'made, then the same answer again');
      expect(await held(Currency.usd), dollars - 100);
      expect(await held(Currency.mxn), pesos + quote.targetAmount.minorUnits);
      await moveBack(quote);
    });

    test('two calls at once on one quote move it once', () async {
      final dollars = await held(Currency.usd);
      final quote = await price(dollar, Currency.mxn);
      final answers = await Future.wait([
        for (final key in ['a', 'b'])
          client.balances
              .move(
                userId: me,
                quoteId: quote.id,
                idempotencyKey: 'live-$key-${quote.id}',
              )
              .then<Object?>((t) => t.id)
              .catchError(
                  (Object e) => (e as ApiException).body?['transfer_id'],
                  test: (e) =>
                      e is ApiException && e.code == 'quote_already_used'),
      ]);
      expect(answers.first, isNotNull);
      expect(answers.last, answers.first, reason: 'both name one transfer');
      expect(await held(Currency.usd), dollars - 100);
      await moveBack(quote);
    });

    // The same cases as `mock_moves_contract_test.dart`: what keeps the mock
    // honest. Raw HTTP, so that nothing of the SDK can hide a difference.
    test('it answers word for word as the mock does', () async {
      await checkMoveContract(
        (method, path, {headers = const {}, body, key}) async {
          final request = http.Request(method, Uri.parse('$liveUrl$path'))
            ..headers.addAll({
              'Authorization': 'Bearer $apiKey',
              if (key != null) 'Idempotency-Key': key,
              ...headers,
            });
          if (body != null) {
            request
              ..headers['Content-Type'] = 'application/json'
              ..body = jsonEncode(body);
          }
          final answer =
              await http.Response.fromStream(await network.send(request));
          return PuenteResponse(
            statusCode: answer.statusCode,
            headers: answer.headers,
            body: answer.body,
          );
        },
        me: me,
        other: 'sdk_live_nobody',
        run: 'live-${DateTime.now().microsecondsSinceEpoch}',
        // A quote is good for two minutes; there is no clock to move here.
        afterExpiry: waitForExpiry
            ? <T>(call) async {
                await Future<void>.delayed(
                    const Duration(minutes: 2, seconds: 10));
                return call();
              }
            : null,
      );
    }, timeout: const Timeout(Duration(minutes: 6)));

    test('refusals change nothing', () async {
      final dollars = await held(Currency.usd);
      final tooMuch =
          await price(Money.fromMinor(dollars + 1, Currency.usd), Currency.mxn);
      await expectLater(
        client.balances.move(userId: me, quoteId: tooMuch.id),
        refused(422, 'insufficient_funds'),
      );
      // Nothing of that refusal stays under the key.
      await expectLater(
        client.balances.move(userId: me, quoteId: tooMuch.id),
        refused(422, 'insufficient_funds'),
      );

      await expectLater(
        price(const Money.fromMinor(1000000, Currency.usdc), Currency.mxn),
        refused(422, 'unsupported currency'),
      );
      await expectLater(
        client.balances.move(
          userId: me,
          quoteId: '00000000-0000-4000-8000-000000000000',
        ),
        refused(404, 'quote_not_found'),
      );

      final mine = await price(dollar, Currency.mxn);
      // Another person's quote is answered as an id that nobody has.
      await expectLater(
        client.balances.move(userId: 'sdk_live_nobody', quoteId: mine.id),
        refused(404, 'quote_not_found'),
      );
      await expectLater(
        client.transfers.create(
          quoteId: mine.id,
          receiverClabe: '012180012345678901',
          receiverName: 'Nobody',
          senderUserId: me,
          receiverUserId: 'sdk_live_nobody',
        ),
        refused(422, 'quote_purpose_mismatch'),
      );
      expect(await held(Currency.usd), dollars);
    });
  },
      skip: liveUrl.isEmpty || apiKey.isEmpty ? _kSkipReason : false,
      timeout: const Timeout(Duration(minutes: 2)));
}
