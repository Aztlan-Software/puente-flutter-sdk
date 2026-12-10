import 'package:equatable/equatable.dart';

import 'currency.dart';

/// A signed monetary amount in a single [Currency], stored as an integer
/// count of minor units.
///
/// Why integers? Floating-point arithmetic loses cents at the boundary
/// (`0.1 + 0.2 != 0.3`); a payment system that loses cents goes out of
/// business. Every amount in the Puente Railway SDK is an integer.
///
/// Why a tagged currency? Currency mismatches at the ledger boundary
/// produce the most expensive bugs in fintech. [Money] arithmetic throws
/// on a mismatch instead of silently producing garbage.
///
/// Example:
/// ```dart
/// final twentyBucks = Money.fromMinor(2000, Currency.usd);
/// final fifty = Money.major(50, Currency.usd);
/// final fee = Money.fromDecimal('1.99', Currency.usd);
/// twentyBucks + fifty; // OK
/// twentyBucks + Money.major(50, Currency.mxn); // throws StateError
/// ```
///
/// Arithmetic never wraps: a result outside the range the platform
/// represents exactly (64-bit on the VM and in Flutter apps, 2^53 on the
/// web) throws [RangeError].
class Money extends Equatable {
  /// Signed minor-unit amount. e.g. `cents` for USD, `centavos` for MXN,
  /// `lamports` for SOL.
  final int minorUnits;

  /// The currency this amount is denominated in.
  final Currency currency;

  /// Build from an explicit minor-unit integer.
  const Money.fromMinor(this.minorUnits, this.currency);

  /// Build from a "natural" major-unit count.
  ///
  /// Example: `Money.major(50, Currency.usd)` → 50.00 USD (5000 cents).
  /// Note that this only accepts whole-major-unit amounts; for fractional
  /// values (`12.34`) use [Money.fromDecimal].
  ///
  /// Throws [RangeError] when the minor-unit amount would overflow.
  factory Money.major(int major, Currency currency) =>
      Money.fromMinor(_checkedMul(major, currency.scale, 'major'), currency);

  /// Build from a decimal string (`"12.34"`).
  ///
  /// Parsed exactly via integer arithmetic on the digits — no
  /// `double.parse`, so no floating-point loss. The fractional portion is
  /// padded or truncated to match [Currency.decimals].
  ///
  /// Throws [FormatException] on malformed input (multiple dots, non-digit
  /// characters, missing integer part).
  factory Money.fromDecimal(String value, Currency currency) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Money.fromDecimal: empty string');
    }

    var sign = 1;
    var body = trimmed;
    if (body.startsWith('-')) {
      sign = -1;
      body = body.substring(1);
    } else if (body.startsWith('+')) {
      body = body.substring(1);
    }

    final dot = body.indexOf('.');
    final intPart = dot < 0 ? body : body.substring(0, dot);
    final fracRaw = dot < 0 ? '' : body.substring(dot + 1);
    if (intPart.isEmpty || !_isAllDigits(intPart)) {
      throw FormatException(
        'Money.fromDecimal: bad integer part in "$value"',
      );
    }
    if (fracRaw.contains('.') ||
        (fracRaw.isNotEmpty && !_isAllDigits(fracRaw))) {
      throw FormatException(
        'Money.fromDecimal: bad fractional part in "$value"',
      );
    }

    final decimals = currency.decimals;
    final fracPadded = fracRaw.padRight(decimals, '0').substring(
          0,
          fracRaw.length > decimals ? decimals : fracRaw.length,
        );
    // After padding/truncating, frac is exactly `decimals` characters.
    final fracFull = (fracPadded + ('0' * (decimals - fracPadded.length)))
        .substring(0, decimals);

    // A digit string too long for an int is a FormatException from
    // int.parse on the VM; on the web it would silently round, so check.
    final whole = int.parse(intPart);
    final frac = decimals == 0 ? 0 : int.parse(fracFull);
    _checkSafe(whole, 'fromDecimal');
    final minor = _checkedAdd(
      _checkedMul(whole, currency.scale, 'fromDecimal'),
      frac,
      'fromDecimal',
    );
    // Not `sign * minor`: in JavaScript -1 * 0 is negative zero, which
    // prints and JSON-encodes as "-0.0".
    return Money.fromMinor(sign < 0 && minor != 0 ? -minor : minor, currency);
  }

  /// Zero in [currency].
  factory Money.zero(Currency currency) => Money.fromMinor(0, currency);

  static bool _isAllDigits(String s) {
    for (final r in s.codeUnits) {
      if (r < 0x30 || r > 0x39) return false;
    }
    return true;
  }

  /// Major-unit form as a `double`. **Display only** — never round-trip
  /// money through doubles.
  double get majorUnits => minorUnits / currency.scale;

  /// True when the amount is zero, ignoring sign.
  bool get isZero => minorUnits == 0;

  /// True when the amount is strictly less than zero.
  bool get isNegative => minorUnits < 0;

  /// Same-currency addition.
  ///
  /// Throws [StateError] when [other] has a different currency, to keep
  /// mismatch bugs loud.
  /// Throws [RangeError] when the sum overflows.
  Money operator +(Money other) {
    _assertSameCurrency(other, '+');
    return Money.fromMinor(
        _checkedAdd(minorUnits, other.minorUnits, '+'), currency);
  }

  /// Same-currency subtraction.
  ///
  /// Throws [RangeError] when the difference overflows.
  Money operator -(Money other) {
    _assertSameCurrency(other, '-');
    return Money.fromMinor(
        _checkedSub(minorUnits, other.minorUnits, '-'), currency);
  }

  /// Negate in place.
  ///
  /// Throws [RangeError] for the one int64 value that has no negation.
  Money operator -() {
    // Negating zero in JavaScript gives negative zero; keep it plain 0.
    if (minorUnits == 0) return Money.fromMinor(0, currency);
    _checkSafe(minorUnits, 'negate');
    final r = -minorUnits;
    // On the VM, -(-2^63) wraps back to -2^63.
    if (minorUnits != 0 && r == minorUnits) _overflow('negate');
    return Money.fromMinor(r, currency);
  }

  // ---- Overflow-checked integer arithmetic ---------------------------
  //
  // Dart's `int` wraps silently on the VM (64-bit two's complement), and on
  // the web it is a JavaScript double that silently loses precision past
  // 2^53. Either way a money amount would become a different amount with no
  // error. These helpers throw instead. They use comparisons, not bit
  // tricks, because bitwise operators truncate to 32 bits on the web.

  /// True when compiled to JavaScript, where an int is a double.
  static const bool _isWeb = identical(0, 0.0);

  /// Largest integer a double represents exactly: 2^53 - 1.
  static const int _maxSafeWebInt = 9007199254740991;

  static Never _overflow(String op) => throw RangeError(
      'Money $op: the amount is outside the range this platform '
      'represents exactly');

  static void _checkSafe(int v, String op) {
    if (_isWeb && (v > _maxSafeWebInt || v < -_maxSafeWebInt)) _overflow(op);
  }

  static int _checkedAdd(int a, int b, String op) {
    _checkSafe(a, op);
    _checkSafe(b, op);
    final r = a + b;
    if (_isWeb) {
      _checkSafe(r, op);
    } else if ((a > 0 && b > 0 && r < 0) || (a < 0 && b < 0 && r >= 0)) {
      _overflow(op);
    }
    return r;
  }

  static int _checkedSub(int a, int b, String op) {
    _checkSafe(a, op);
    _checkSafe(b, op);
    final r = a - b;
    if (_isWeb) {
      _checkSafe(r, op);
    } else if ((a >= 0 && b < 0 && r < 0) || (a < 0 && b > 0 && r >= 0)) {
      _overflow(op);
    }
    return r;
  }

  static int _checkedMul(int a, int b, String op) {
    _checkSafe(a, op);
    _checkSafe(b, op);
    if (a == 0 || b == 0) return 0;
    final r = a * b;
    if (_isWeb) {
      _checkSafe(r, op);
    } else if (r ~/ b != a || (b == -1 && -a == a)) {
      // The second test: int64 min times -1 wraps to itself, and the
      // division check alone cannot see it.
      _overflow(op);
    }
    return r;
  }

  void _assertSameCurrency(Money other, String op) {
    if (other.currency != currency) {
      throw StateError(
        'Money $op: currency mismatch ${currency.code} vs ${other.currency.code}',
      );
    }
  }

  /// Render as a decimal string with the currency's natural precision.
  ///
  /// Example: `Money.fromMinor(1234, Currency.usd).format()` → `"12.34 USD"`.
  /// Pass `withCode: false` to skip the trailing currency code.
  String format({bool withCode = true}) {
    final decimals = currency.decimals;
    final sign = minorUnits < 0 ? '-' : '';
    final abs = minorUnits.abs();
    if (decimals == 0) {
      return withCode ? '$sign$abs ${currency.code}' : '$sign$abs';
    }
    final scale = currency.scale;
    final whole = abs ~/ scale;
    final frac = (abs % scale).toString().padLeft(decimals, '0');
    final body = '$sign$whole.$frac';
    return withCode ? '$body ${currency.code}' : body;
  }

  @override
  String toString() => format();

  /// JSON shape used by Puente: `{ "amount": <minor>, "currency": "USD" }`.
  /// The legacy `"cents"` key from earlier SDK versions is still accepted by
  /// [fromJson] for compatibility but is not emitted by [toJson].
  factory Money.fromJson(Map<String, dynamic> json) {
    final raw = json['amount'] ?? json['cents'] ?? json['minor_units'];
    if (raw is! int) {
      throw FormatException(
        'Money.fromJson: missing/invalid "amount" — got ${raw.runtimeType}',
      );
    }
    final code = json['currency'];
    if (code is! String) {
      throw const FormatException(
        'Money.fromJson: missing/invalid "currency"',
      );
    }
    // On the web a JSON number past 2^53 has already lost precision.
    if (_isWeb && (raw > _maxSafeWebInt || raw < -_maxSafeWebInt)) {
      throw const FormatException(
        'Money.fromJson: "amount" is outside the exactly representable range',
      );
    }
    return Money.fromMinor(raw, Currency.fromCode(code));
  }

  /// Serialize as the wire shape `{ "amount": <minor>, "currency": "USD" }`.
  Map<String, dynamic> toJson() => <String, dynamic>{
        'amount': minorUnits,
        'currency': currency.code,
      };

  @override
  List<Object?> get props => [minorUnits, currency];
}
