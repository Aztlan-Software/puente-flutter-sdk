import 'package:equatable/equatable.dart';

import 'currency.dart';
import 'money.dart';

/// What a person holds in one currency, as
/// `GET /v1/users/{user_id}/balances` answers it.
///
/// The amount can be below 0. It is handed over as the server sent it, and
/// the caller decides how to show it.
///
/// It does not carry the person's id.
class PuenteBalance extends Equatable {
  /// Build a [PuenteBalance].
  const PuenteBalance({
    required this.currencyCode,
    required this.availableMinor,
    required this.decimals,
  });

  /// Decode from the JSON shape Puente uses on the wire.
  ///
  /// Throws [FormatException] when a field is missing or is not what it
  /// should be (an amount with a fraction, a number given as a string), and
  /// when [decimals] is not the minor unit this SDK knows for the currency:
  /// the amount would be wrong by a power of ten. An amount below 0 is read
  /// as any other.
  factory PuenteBalance.fromJson(Map<String, dynamic> json) {
    final code = json['currency'];
    final minor = json['available_minor'];
    final decimals = json['decimals'];
    if (code is! String || code.isEmpty) {
      throw const FormatException('PuenteBalance: missing/invalid "currency"');
    }
    if (minor is! int) {
      throw const FormatException(
        'PuenteBalance: missing/invalid "available_minor"',
      );
    }
    if (decimals is! int || decimals < 0) {
      throw const FormatException('PuenteBalance: missing/invalid "decimals"');
    }
    final known = Currency.tryFromCode(code);
    if (known != null && known.decimals != decimals) {
      throw FormatException(
        'PuenteBalance: ${known.code} came with $decimals decimals, '
        'not ${known.decimals}',
      );
    }
    // On the web a JSON number past 2^53 has already lost precision.
    if (_isWeb && minor.abs() > _maxSafeWebInt) {
      throw const FormatException(
        'PuenteBalance: "available_minor" is outside the exactly '
        'representable range',
      );
    }
    return PuenteBalance(
      currencyCode: code,
      availableMinor: minor,
      decimals: decimals,
    );
  }

  /// True when compiled to JavaScript, where an int is a double.
  static const bool _isWeb = identical(0, 0.0);

  /// Largest integer a double represents exactly: 2^53 - 1.
  static const int _maxSafeWebInt = 9007199254740991;

  /// The currency code, as the server wrote it.
  final String currencyCode;

  /// What the person can spend, in minor units of the currency. It can be
  /// below 0.
  final int availableMinor;

  /// How many decimal places the server's minor unit has.
  final int decimals;

  /// The currency, or `null` for one this SDK build does not know. Such a
  /// balance is still money the person has: show it, or say that the app
  /// needs an update, but never leave it out in silence.
  Currency? get currency => Currency.tryFromCode(currencyCode);

  /// [availableMinor] as [Money], or `null` when [currency] is.
  Money? get available => switch (currency) {
        null => null,
        final known => Money.fromMinor(availableMinor, known),
      };

  /// True when there is nothing in this balance.
  bool get isEmpty => availableMinor == 0;

  @override
  String toString() =>
      'PuenteBalance($availableMinor minor units of $currencyCode)';

  @override
  List<Object?> get props => [currencyCode, availableMinor, decimals];
}
