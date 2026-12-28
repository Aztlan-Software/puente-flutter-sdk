/// Currencies the Puente Railway ledger tracks.
///
/// Mirrors `puente_core::Currency` in the Rust workspace. Values are wired
/// as UPPERCASE strings (`"USD"`, `"MXN"`, `"BRL"`, `"USDC"`, `"OUSD"`,
/// `"CETES"`, `"SOL"`) on the JSON boundary so the Dart SDK and Rust server
/// stay in sync without a schema translation layer.
///
/// [brl] is a balance a person can hold, pay from and move money into. No
/// bank rail or treasury leg carries it yet, and the backend has a rate for
/// it only when it runs with its mock vendors (local and devnet). Anywhere
/// else a quote to or from reais is refused (422).
///
/// **Minor units.** Every monetary amount in this SDK is an integer count of
/// minor units. The number of decimal places per currency lives on the enum
/// itself ([decimals]) so a `Money` value is always self-describing — no
/// outside table required to format it.
enum Currency {
  /// US dollars. 2 decimals (cents).
  usd('USD', 2),

  /// Mexican pesos. 2 decimals (centavos).
  mxn('MXN', 2),

  /// Brazilian reais. 2 decimals (centavos). A wallet balance only — see the
  /// enum docs.
  brl('BRL', 2),

  /// SPL USDC on Solana. 6 decimals.
  usdc('USDC', 6),

  /// Ondo US Dollar Yield token on Solana. 6 decimals, yield-bearing.
  /// Used by the treasury as a same-region settlement leg.
  ousd('OUSD', 6),

  /// Etherfuse-issued CETES stablebond on Solana. 6 decimals, yield-bearing.
  cetes('CETES', 6),

  /// Native SOL. 9 decimals (lamports).
  sol('SOL', 9);

  /// Wire-format ISO/ticker string sent over the JSON boundary.
  final String code;

  /// Number of decimal places used by the **minor unit** the ledger stores.
  final int decimals;

  const Currency(this.code, this.decimals);

  /// Parse a wire-format currency code into the enum. Case-insensitive.
  ///
  /// Throws [ArgumentError] if the code is not recognized. Callers that
  /// need a soft-fail path should catch and map to their own fallback.
  static Currency fromCode(String code) {
    // ASCII only: Unicode upper-casing maps look-alikes onto real codes
    // ('uſd' -> 'USD', with U+017F LATIN SMALL LETTER LONG S), so a string
    // that a plain comparison says is not "USD" would still parse as USD.
    for (final unit in code.codeUnits) {
      if (unit > 0x7f) {
        throw ArgumentError.value(code, 'code', 'unknown currency');
      }
    }
    final upper = code.toUpperCase();
    for (final c in Currency.values) {
      if (c.code == upper) return c;
    }
    throw ArgumentError.value(code, 'code', 'unknown currency');
  }

  /// Parse a wire-format currency code, returning `null` on miss.
  static Currency? tryFromCode(String? code) {
    if (code == null) return null;
    try {
      return Currency.fromCode(code);
    } on ArgumentError {
      return null;
    }
  }

  /// 10^[decimals] — the scale factor between minor and major units.
  ///
  /// Returned as `int` (safe for every supported currency — max is 10^9
  /// which fits comfortably in a signed 64-bit int).
  int get scale {
    var s = 1;
    for (var i = 0; i < decimals; i++) {
      s *= 10;
    }
    return s;
  }
}
