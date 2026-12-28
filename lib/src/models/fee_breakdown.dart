import 'package:equatable/equatable.dart';

import 'currency.dart';
import 'money.dart';

/// Itemized fees the backend charged (or quoted) for a transfer, exactly as
/// computed server-side.
///
/// Wire shape (all amounts are minor-unit integers in a single shared
/// `currency`):
///
/// ```json
/// {
///   "flat_fee_minor": 100,
///   "fx_spread_fee_minor": 0,
///   "vendor_fee_minor": 0,
///   "total_fee_minor": 100,
///   "currency": "USD"
/// }
/// ```
///
/// This is a **decode-only value type**: the SDK never calculates fees.
/// In particular [totalFee] is taken verbatim from the wire — it is never
/// summed locally from the components. If the backend's total disagrees
/// with the components, the backend's total is what the user is shown.
class FeeBreakdown extends Equatable {
  /// Flat (per-transfer) fee component.
  final Money flatFee;

  /// FX-spread fee component.
  final Money fxSpreadFee;

  /// Pass-through vendor fee component (e.g. Etherfuse, network).
  final Money vendorFee;

  /// Total fee **as reported by the backend** — never computed client-side.
  final Money totalFee;

  /// Build a [FeeBreakdown].
  const FeeBreakdown({
    required this.flatFee,
    required this.fxSpreadFee,
    required this.vendorFee,
    required this.totalFee,
  });

  /// Decode from the backend's `fee_breakdown` wire shape.
  ///
  /// Throws [FormatException] on the web for an amount past 2^53.
  factory FeeBreakdown.fromJson(Map<String, dynamic> json) {
    final currency = Currency.fromCode(json['currency'] as String);
    return FeeBreakdown(
      flatFee: Money.fromMinor(_minor(json, 'flat_fee_minor'), currency),
      fxSpreadFee:
          Money.fromMinor(_minor(json, 'fx_spread_fee_minor'), currency),
      vendorFee: Money.fromMinor(_minor(json, 'vendor_fee_minor'), currency),
      totalFee: Money.fromMinor(_minor(json, 'total_fee_minor'), currency),
    );
  }

  /// True when compiled to JavaScript, where an int is a double.
  static const bool _isWeb = identical(0, 0.0);

  /// Largest integer a double represents exactly: 2^53 - 1.
  static const int _maxSafeWebInt = 9007199254740991;

  /// The amount under [key], in minor units. On the web a JSON number past
  /// 2^53 has already lost precision, so it is refused, as `Quote.fromJson`
  /// refuses it.
  static int _minor(Map<String, dynamic> json, String key) {
    final raw = json[key] as int;
    if (_isWeb && (raw > _maxSafeWebInt || raw < -_maxSafeWebInt)) {
      throw FormatException(
        'FeeBreakdown: "$key" is outside the exactly representable range',
      );
    }
    return raw;
  }

  /// Encode back to the wire shape (used when re-serializing quotes and
  /// transfers; the SDK never mutates the values).
  Map<String, dynamic> toJson() => <String, dynamic>{
        'flat_fee_minor': flatFee.minorUnits,
        'fx_spread_fee_minor': fxSpreadFee.minorUnits,
        'vendor_fee_minor': vendorFee.minorUnits,
        'total_fee_minor': totalFee.minorUnits,
        'currency': totalFee.currency.code,
      };

  @override
  List<Object?> get props => [flatFee, fxSpreadFee, vendorFee, totalFee];
}
