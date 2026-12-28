import '../exceptions/decode_exception.dart';
import '../exceptions/invalid_argument_exception.dart';
import '../models/currency.dart';
import '../models/money.dart';
import '../models/puente_balance.dart';
import '../models/quote.dart';
import '../models/transfer.dart';
import '../transport/puente_request.dart';
import 'resource_base.dart';

/// What a person holds, and moves between two of their own balances.
///
/// * [list]: `GET /v1/users/{user_id}/balances`.
/// * [quoteMove]: `POST /v1/quotes` with `delivery: "own_balance"`.
/// * [move]: `POST /v1/balance-moves`.
///
/// Every call names the person as `userId` (their wallet's user id), sent as
/// `X-Puente-User-Id`. With a user's own ID token it must be one of that
/// user's ids.
///
/// ```dart
/// final quote = await puente.balances.quoteMove(
///   userId: me,
///   amount: Money.major(25, Currency.usd),
///   into: Currency.mxn,
/// );
/// // Show quote.sourceAmount, quote.fee and quote.targetAmount, then:
/// final moved = await puente.balances.move(userId: me, quoteId: quote.id);
/// ```
class BalancesResource extends ResourceBase {
  /// Build a [BalancesResource]. Normally accessed as `client.balances`.
  BalancesResource(super.transport);

  /// What the person holds: one row for each currency that ever had money,
  /// always in the same order.
  ///
  /// An emptied balance is listed at 0, and a currency never used is absent.
  /// A failed call is not "no balances": keep the last known figures.
  Future<List<PuenteBalance>> list({required String userId}) async {
    final response = await request(PuenteRequest(
      method: 'GET',
      path: '/users/${pathSegment(userId, 'userId')}/balances',
      headers: actingAs(userId),
    ));
    // Strict on purpose: an answer with no list is an error, or an app would
    // tell a person that their money is gone.
    return decode(
      response,
      (json) => [
        for (final balance in json['balances'] as List)
          PuenteBalance.fromJson((balance as Map).cast<String, dynamic>()),
      ],
      target: 'list of PuenteBalance',
    );
  }

  /// Price a move of [amount] into the person's balance in [into].
  ///
  /// [amount] is what leaves, always: the server rounds what arrives, so a
  /// whole balance can be moved to exactly 0. The quote does not check that
  /// the person has the money; [move] does. It is good for two minutes and
  /// for one move.
  ///
  /// This is the only way to price a move. `QuotesResource.create` between
  /// two currencies prices a bank payout, with its fee.
  ///
  /// Throws [InvalidArgumentException], before anything is sent, when
  /// [amount] is not above 0 or [into] is its own currency. Throws
  /// [DecodeException] when the server priced something else than what was
  /// asked for, as one that does not know `own_balance` would.
  Future<Quote> quoteMove({
    required String userId,
    required Money amount,
    required Currency into,
    String? idempotencyKey,
  }) async {
    if (amount.minorUnits <= 0) {
      throw InvalidArgumentException(
        'must be above 0',
        parameter: 'amount',
        value: amount.format(),
      );
    }
    if (into == amount.currency) {
      throw InvalidArgumentException(
        'must be another currency than the amount',
        parameter: 'into',
        value: into.code,
      );
    }
    final key = idempotencyKey ?? newIdempotencyKey();
    final response = await request(PuenteRequest(
      method: 'POST',
      path: '/quotes',
      headers: actingAs(userId),
      body: <String, dynamic>{
        'source_currency': amount.currency.code,
        'source_amount_minor': amount.minorUnits,
        'destination_currency': into.code,
        'delivery': 'own_balance',
        'sender_user_id': userId,
      },
      idempotencyKey: key,
    ));
    final quote =
        decode(response, Quote.fromJson, target: 'Quote', idempotencyKey: key);
    // The server ignores fields it does not know, so an older one could
    // answer this body with the price of another kind of payment.
    final wrong = quote.transferType != 'balance_move'
        ? 'transfer_type'
        : quote.sourceAmount != amount
            ? 'source amount'
            : quote.targetAmount.currency != into
                ? 'destination currency'
                : quote.totalCost == null
                    ? 'total_cost_minor'
                    : null;
    if (wrong != null) {
      throw DecodeException(
        'the server did not price the move that was asked for ($wrong)',
        target: 'Quote',
        requestId: response.requestId,
        idempotencyKey: key,
      );
    }
    return quote;
  }

  /// Make the move that [quoteId] prices. It settles at once: the
  /// [Transfer] comes back `settled`, with `transferType` `balance_move`.
  ///
  /// **One quote moves money once, whatever the key.** So when no answer
  /// came, or one that says nothing (a `TransportException`, a 5xx, `429
  /// payment_in_progress`, a 409 with no `code`), send the same call again:
  /// same [quoteId], same key. That is safe at any age, days later too, and
  /// this method never refuses an expired quote by itself: only the server
  /// knows whether the first call used it. Do not price again before the
  /// first quote has ended, or the money can move twice.
  ///
  /// The default [idempotencyKey] is `move-<quoteId>`, so there is none to
  /// remember. Leave it alone: a second key for one quote loses the "still
  /// running" answer.
  ///
  /// These answers end the matter, on a first call and on a repeat:
  ///
  /// * a [Transfer], or an `ApiException` with code `quote_already_used`
  ///   (`body['outcome']` is `done`, `body['transfer_id']` names the
  ///   transfer to read with `TransfersResource.retrieve`): the money moved.
  /// * `StaleQuoteException` (`quote_expired`), or an `ApiException` with
  ///   code `quote_not_found`: it did not, and never will on this quote.
  ///
  /// Any other refusal (`insufficient_funds`, `limit_reached`,
  /// `kyc_required`, a location one, …) proves that nothing moved **only
  /// when no answer was lost before it**. After a lost answer the first
  /// request can still arrive and move the money while the quote is alive:
  /// show the refusal, and ask once more when the quote's two minutes are
  /// over.
  ///
  /// The SDK repeats a lost answer, a 429 and a 5xx by itself
  /// (`PuenteConfig.maxRetries`), and does not say so in the result. It also
  /// waits for `Retry-After`, up to `PuenteConfig.maxRetryDelay` each time,
  /// and a `limit_reached` sends an hour. A caller that must tell the first
  /// answer from a later one sets `maxRetries: 0` and asks again itself.
  Future<Transfer> move({
    required String userId,
    required String quoteId,
    String? idempotencyKey,
  }) async {
    // The id goes into a header, so it is held to the same rule as one that
    // goes into a path.
    final key = idempotencyKey ?? 'move-${pathSegment(quoteId, 'quoteId')}';
    final response = await request(PuenteRequest(
      method: 'POST',
      path: '/balance-moves',
      headers: actingAs(userId),
      body: <String, dynamic>{'quote_id': quoteId},
      idempotencyKey: key,
    ));
    final transfer = decode(response, Transfer.fromJson,
        target: 'Transfer', idempotencyKey: key);
    if (transfer.quoteId != null && transfer.quoteId != quoteId) {
      throw DecodeException(
        'the server answered with the transfer of another quote',
        target: 'Transfer.quoteId',
        requestId: response.requestId,
        idempotencyKey: key,
      );
    }
    return transfer;
  }
}
