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
  /// An amount can be below 0: it is handed over as it came. A failed call
  /// is not "no balances": keep the last known figures.
  ///
  /// Throws [DecodeException] when the answer has no list, has a row that
  /// cannot be read, or names another person than [userId] in its `user_id`.
  /// An answer with no `user_id` is accepted.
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
      (json) {
        // The answer says whose balances these are. The text of the error
        // does not repeat the id.
        final owner = json['user_id'];
        if (owner is String && owner != userId) {
          throw const FormatException('the answer is about another person');
        }
        return [
          for (final balance in json['balances'] as List)
            PuenteBalance.fromJson((balance as Map).cast<String, dynamic>()),
        ];
      },
      target: 'list of PuenteBalance',
      userId: userId,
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
  /// The price is the server's. The SDK decides no fee: a quote with a fee
  /// above 0 is handed over as it came. Show `fee` and `totalCost` of the
  /// quote, and never assume that a move costs nothing.
  ///
  /// Throws [InvalidArgumentException], before anything is sent, when
  /// [amount] is not above 0 or [into] is its own currency. Throws
  /// [DecodeException] when the server priced something else than what was
  /// asked for, as one that does not know `own_balance` would: another kind
  /// of payment, another amount or currency. Throws it too for an answer
  /// that cannot be a price: nothing that arrives, a fee below 0 (the total
  /// fee, or an item of the fee breakdown), a total cost that is absent or
  /// below the amount that leaves, or an id that [move] could not send. The
  /// exception keeps the idempotency key.
  ///
  /// The quote is handed over even when its `expiresAt` has passed on this
  /// device's clock: only the server knows the time, and [move] hears it.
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
    final quote = decode(
      response,
      Quote.fromJson,
      target: 'Quote',
      idempotencyKey: key,
      userId: userId,
    );
    final wrong = _notThisMove(quote, amount, into);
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
  /// came, or one that says nothing, make the same call again: same
  /// [quoteId], same key. That is safe at any age, days later too, and
  /// this method never refuses an expired quote by itself: only the server
  /// knows whether the first call used it. Do not price again before the
  /// first quote has ended, or the money can move twice.
  ///
  /// **The request is sent once.** The SDK never repeats a move by itself,
  /// whatever `PuenteConfig.maxRetries` says: not after a lost answer, a 429
  /// or a 5xx. A refusal of a repeat would look like the answer to the first
  /// request, which can still arrive and move the money. So the answer is
  /// always the one to the request this call sent, and the repeat is the
  /// caller's. After a `RateLimitException`, wait for its `retryAfter` first.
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
  ///   `quote_not_found` is also the answer for a quote of another person.
  ///
  /// These say nothing about the money. Make the same call again:
  ///
  /// * a `TransportException`, a 5xx, `429 payment_in_progress`.
  /// * an `ApiException` with no `code`, whatever its status. A repeat gets
  ///   one while the first request is still running: a 409 in plain text,
  ///   "A request with this Idempotency-Key is already in progress". The
  ///   page of a proxy is another.
  /// * a [DecodeException]: the server answered 2xx, but the answer could
  ///   not be read, or is not a settled move of this quote. If it stays,
  ///   read the balances and report its `requestId`.
  ///
  /// Any other refusal (`insufficient_funds`, `limit_reached`,
  /// `kyc_required`, a location one, …) proves that nothing moved **only
  /// when no answer was lost before it**. After a lost answer the first
  /// request can still arrive and move the money while the quote is alive:
  /// show the refusal, and ask once more when the quote's two minutes are
  /// over.
  ///
  /// Throws [InvalidArgumentException], before anything is sent, when
  /// [quoteId] is empty or holds a character that cannot go into a header: a
  /// space, a control character, `/`, `\`, `%`, `?`, `#`, or one that is not
  /// ASCII.
  Future<Transfer> move({
    required String userId,
    required String quoteId,
    String? idempotencyKey,
  }) async {
    // Checked whatever the key is: one rule for one id.
    final id = _quoteId(quoteId);
    final key = idempotencyKey ?? 'move-$id';
    final response = await request(PuenteRequest(
      method: 'POST',
      path: '/balance-moves',
      headers: actingAs(userId),
      body: <String, dynamic>{'quote_id': id},
      idempotencyKey: key,
      // Sent once: the caller must see the first answer (see the doc).
      autoRetry: false,
    ));
    final transfer = decode(
      response,
      Transfer.fromJson,
      target: 'Transfer',
      idempotencyKey: key,
      userId: userId,
    );
    // A 2xx is not proof: the answer must be this move, made.
    final (String, String)? wrong = switch (transfer) {
      Transfer(quoteId: final other?) when other != id => (
          'Transfer.quoteId',
          'the transfer of another quote',
        ),
      Transfer(:final status) when status != TransferStatus.settled => (
          'Transfer.status',
          'a transfer that is ${status.wire}, not settled',
        ),
      Transfer(transferType: final type?) when type != 'balance_move' => (
          'Transfer.transferType',
          'a transfer that is not a move',
        ),
      _ => null,
    };
    if (wrong != null) {
      throw DecodeException(
        'the server answered with ${wrong.$2}',
        target: wrong.$1,
        requestId: response.requestId,
        idempotencyKey: key,
      );
    }
    return transfer;
  }

  /// What is wrong with [quote] as the price of moving [amount] into
  /// [into], or `null`.
  ///
  /// The server ignores fields it does not know, so an older one could
  /// answer the request with the price of another kind of payment.
  ///
  /// The rest is what no price can be. How much a move costs is not checked:
  /// the SDK decides no fee.
  String? _notThisMove(Quote quote, Money amount, Currency into) {
    if (!_isQuoteId(quote.id)) return 'quote_id';
    if (quote.transferType != 'balance_move') return 'transfer_type';
    if (quote.sourceAmount != amount) return 'source amount';
    if (quote.targetAmount.currency != into) return 'destination currency';
    if (quote.targetAmount.minorUnits <= 0) return 'destination amount';
    final items = quote.feeBreakdown;
    final fees = [
      quote.fee,
      if (items != null) ...[
        items.flatFee,
        items.fxSpreadFee,
        items.vendorFee,
        items.totalFee,
      ],
    ];
    if (fees.any((fee) => fee.isNegative)) return 'fee';
    // A total in another currency cannot be compared: it is no total.
    final total = quote.totalCost;
    if (total == null ||
        total.currency != amount.currency ||
        total.minorUnits < amount.minorUnits) {
      return 'total_cost_minor';
    }
    return null;
  }

  /// [value] when it can be the id of a quote.
  ///
  /// The id goes into a header (the default key is `move-<id>`), so it is
  /// held to the rule of a path, and to visible ASCII with no space.
  ///
  /// Throws [InvalidArgumentException] otherwise.
  String _quoteId(String value) {
    pathSegment(value, 'quoteId');
    if (value.codeUnits.any((unit) => unit <= 0x20 || unit >= 0x7f)) {
      throw InvalidArgumentException(
        'must be visible ASCII characters with no space',
        parameter: 'quoteId',
        value: value,
      );
    }
    return value;
  }

  /// Whether [value] passes the rule of [_quoteId].
  bool _isQuoteId(String value) {
    try {
      _quoteId(value);
      return true;
    } on InvalidArgumentException {
      return false;
    }
  }
}
