import 'package:equatable/equatable.dart';

import 'currency.dart';
import 'currency_leg.dart';
import 'fee_breakdown.dart';
import 'money.dart';

/// A FX + fee snapshot good for a short window, returned from
/// `POST /v1/quotes`.
///
/// Quotes are stateless: the server may quote the same pair many times at
/// the same rate, but each [id] is single-use and may be passed to
/// `POST /v1/transfers` exactly once to convert into a real money
/// movement. (A quote of type `balance_move` is spent on
/// `POST /v1/balance-moves` instead: `BalancesResource.move`.)
///
/// Every monetary value on a quote is **backend truth** — the SDK never
/// computes fees, FX, totals, or margins; it deserializes what the
/// treasury decided.
class Quote extends Equatable {
  /// Server-side identifier (a UUID on the current backend; `qt_…` on
  /// legacy fixtures).
  final String id;

  /// Amount the sender will be debited (in the source currency).
  final Money sourceAmount;

  /// Amount the recipient will receive (in the target currency).
  final Money targetAmount;

  /// FX rate at quote time, returned for **display only**. Authoritative
  /// math is done server-side; [sourceAmount] / [targetAmount] / [fee] in
  /// minor units are the values to trust. On the current backend this is
  /// parsed from the decimal string `fx_rate` via `double.tryParse` (0 on
  /// unparseable input) — never round-trip it into money arithmetic.
  ///
  /// Convention: `targetAmount / sourceAmount` in major units, so a rate of
  /// `19.73` means $1 USD → 19.73 MXN.
  final double exchangeRate;

  /// Total backend fee in the source currency. Displayed to the user as
  /// "Pesito takes X cents." Comes verbatim from the wire
  /// (`total_fee_minor` on the current backend).
  final Money fee;

  /// Quote expiration time. Past [expiresAt] the server will reject the
  /// quote on `POST /v1/transfers` with `409 quote_expired`.
  final DateTime expiresAt;

  /// Server timestamp when the quote was created. The current backend
  /// doesn't echo one on quotes; the SDK falls back to [expiresAt].
  final DateTime createdAt;

  /// Itemized backend fees (`fee_breakdown`), when the server sent them.
  final FeeBreakdown? feeBreakdown;

  /// Treasury settlement leg (`currency_leg`), when the server sent it.
  final CurrencyLeg? currencyLeg;

  /// Backend transfer classification (`"p2p_same_region"`,
  /// `"cross_border"`, `"balance_move"`, …), when the server sent it. Raw
  /// string — the set is backend-defined.
  final String? transferType;

  /// Total cost to the sender (`total_cost_minor`, source currency), when
  /// the server sent it. Never derived locally from amount + fee.
  final Money? totalCost;

  /// When the money arrives (`arrival`), when the server says so.
  /// `"immediate"`: in the same step that takes it. Raw string — for a
  /// `null` (a bank payout has it) or a word you do not know, say nothing
  /// about the time; never guess it from [transferType].
  final String? arrival;

  /// Whether the payment can still be cancelled once it is made
  /// (`cancellable`). `true`, for a bank payout, holds **only while the
  /// transfer is `pending`**: say "until it is on its way to the bank", never
  /// "at any time". `null` when the server did not say: then say nothing.
  final bool? cancellable;

  /// Build a [Quote].
  const Quote({
    required this.id,
    required this.sourceAmount,
    required this.targetAmount,
    required this.exchangeRate,
    required this.fee,
    required this.expiresAt,
    required this.createdAt,
    this.feeBreakdown,
    this.currencyLeg,
    this.transferType,
    this.totalCost,
    this.arrival,
    this.cancellable,
  });

  /// True when the quote's [expiresAt] has passed *relative to [now]*. The
  /// caller passes its own clock so SDK behavior is deterministic in tests.
  bool isExpired(DateTime now) => !now.isBefore(expiresAt);

  /// Decode from either wire shape Puente uses:
  ///
  /// * **Current backend** — keyed by `quote_id`, with
  ///   `source_amount_minor` / `destination_amount_minor` integers,
  ///   `fx_rate` decimal string, `total_fee_minor`, `total_cost_minor`,
  ///   `transfer_type`, `currency_leg`, and `fee_breakdown`.
  /// * **Legacy** — keyed by `id`, with `source_amount` / `target_amount`
  ///   Money objects, numeric `exchange_rate`, and a `fee` Money object.
  factory Quote.fromJson(Map<String, dynamic> json) {
    if (json.containsKey('quote_id')) return Quote._fromBackendJson(json);
    return Quote._fromLegacyJson(json);
  }

  /// Current Rust-backend shape (`POST /v1/quotes` response).
  factory Quote._fromBackendJson(Map<String, dynamic> json) {
    final sourceCurrency = Currency.fromCode(json['source_currency'] as String);
    final destinationCurrency =
        Currency.fromCode(json['destination_currency'] as String);
    final expiresAt = DateTime.parse(json['expires_at'] as String).toUtc();
    return Quote(
      id: json['quote_id'] as String,
      sourceAmount:
          Money.fromMinor(_minor(json, 'source_amount_minor'), sourceCurrency),
      targetAmount: Money.fromMinor(
          _minor(json, 'destination_amount_minor'), destinationCurrency),
      // Display only — the string keeps full precision on the wire.
      exchangeRate: double.tryParse(json['fx_rate'] as String? ?? '') ?? 0,
      fee: Money.fromMinor(_minor(json, 'total_fee_minor'), sourceCurrency),
      expiresAt: expiresAt,
      createdAt: json['created_at'] is String
          ? DateTime.parse(json['created_at'] as String).toUtc()
          : expiresAt,
      feeBreakdown: json['fee_breakdown'] is Map
          ? FeeBreakdown.fromJson(
              (json['fee_breakdown'] as Map).cast<String, dynamic>())
          : null,
      currencyLeg: json['currency_leg'] is String
          ? CurrencyLeg.fromWire(json['currency_leg'] as String)
          : null,
      transferType: json['transfer_type'] as String?,
      totalCost: json['total_cost_minor'] is int
          ? Money.fromMinor(_minor(json, 'total_cost_minor'), sourceCurrency)
          : null,
      arrival: _arrival(json),
      cancellable: _cancellable(json),
    );
  }

  /// True when compiled to JavaScript, where an int is a double.
  static const bool _isWeb = identical(0, 0.0);

  /// Largest integer a double represents exactly: 2^53 - 1.
  static const int _maxSafeWebInt = 9007199254740991;

  /// The amount under [key], in minor units. On the web a JSON number past
  /// 2^53 has already lost precision, so it is refused, as `Money.fromJson`
  /// refuses it in the legacy shape.
  static int _minor(Map<String, dynamic> json, String key) {
    final raw = json[key] as int;
    if (_isWeb && (raw > _maxSafeWebInt || raw < -_maxSafeWebInt)) {
      throw FormatException(
        'Quote: "$key" is outside the exactly representable range',
      );
    }
    return raw;
  }

  /// Legacy SDK shape (kept so existing fixtures and stored quotes parse).
  factory Quote._fromLegacyJson(Map<String, dynamic> json) => Quote(
        id: json['id'] as String,
        sourceAmount: Money.fromJson(
            (json['source_amount'] as Map).cast<String, dynamic>()),
        targetAmount: Money.fromJson(
            (json['target_amount'] as Map).cast<String, dynamic>()),
        exchangeRate: (json['exchange_rate'] as num).toDouble(),
        fee: Money.fromJson((json['fee'] as Map).cast<String, dynamic>()),
        expiresAt: DateTime.parse(json['expires_at'] as String).toUtc(),
        createdAt: json['created_at'] is String
            ? DateTime.parse(json['created_at'] as String).toUtc()
            : DateTime.parse(json['expires_at'] as String).toUtc(),
        feeBreakdown: json['fee_breakdown'] is Map
            ? FeeBreakdown.fromJson(
                (json['fee_breakdown'] as Map).cast<String, dynamic>())
            : null,
        currencyLeg: json['currency_leg'] is String
            ? CurrencyLeg.fromWire(json['currency_leg'] as String)
            : null,
        transferType: json['transfer_type'] as String?,
        totalCost: json['total_cost'] is Map
            ? Money.fromJson(
                (json['total_cost'] as Map).cast<String, dynamic>())
            : null,
        arrival: _arrival(json),
        cancellable: _cancellable(json),
      );

  // Words about the payment, not money: one this build cannot read is left
  // out, and the price still stands.
  static String? _arrival(Map<String, dynamic> json) =>
      switch (json['arrival']) { final String arrival => arrival, _ => null };

  static bool? _cancellable(Map<String, dynamic> json) =>
      switch (json['cancellable']) { final bool can => can, _ => null };

  /// Encode to the legacy JSON shape (plus the treasury fields when
  /// present). Round-trips through [Quote.fromJson].
  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'source_amount': sourceAmount.toJson(),
        'target_amount': targetAmount.toJson(),
        'exchange_rate': exchangeRate,
        'fee': fee.toJson(),
        'expires_at': expiresAt.toUtc().toIso8601String(),
        'created_at': createdAt.toUtc().toIso8601String(),
        if (feeBreakdown != null) 'fee_breakdown': feeBreakdown!.toJson(),
        if (currencyLeg != null) 'currency_leg': currencyLeg!.wire,
        if (transferType != null) 'transfer_type': transferType,
        if (totalCost != null) 'total_cost': totalCost!.toJson(),
        if (arrival != null) 'arrival': arrival,
        if (cancellable != null) 'cancellable': cancellable,
      };

  @override
  List<Object?> get props => [
        id,
        sourceAmount,
        targetAmount,
        exchangeRate,
        fee,
        expiresAt,
        createdAt,
        feeBreakdown,
        currencyLeg,
        transferType,
        totalCost,
        arrival,
        cancellable,
      ];
}
