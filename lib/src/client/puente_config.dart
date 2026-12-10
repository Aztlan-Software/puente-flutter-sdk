import 'package:meta/meta.dart';

/// Which Puente Railway deployment the SDK should talk to.
///
/// * [mock] — no network. All requests are served by an in-memory
///   [MockTransport]. Use for unit tests and offline demos.
/// * [testnet] — Puente devnet target. The on-chain leg hits Solana devnet
///   via Helius; fiat off-ramp hits Etherfuse sandbox.
/// * [sandbox] — staging environment, hosted somewhere stable (no real
///   funds, but a real database + real Etherfuse sandbox).
/// * [production] — real money, real CETES, real SPEI.
enum PuenteEnvironment {
  /// In-memory mock. No HTTP traffic. Default for `PuenteClient.mock()`.
  /// Dev/test-only — `PuenteClient` refuses it in release builds.
  mock,

  /// Puente devnet (`https://api-testnet.puenterailway.com/v1`).
  testnet,

  /// Sandbox (`https://api-sandbox.puenterailway.com/v1`).
  sandbox,

  /// Production (`https://api.puenterailway.com/v1`).
  production,
}

/// Asynchronous per-request bearer-token source.
///
/// Return a fresh, short-lived user-session token minted by your backend.
/// See [PuenteConfig.tokenProvider].
typedef PuenteTokenProvider = Future<String> Function();

/// Immutable configuration for a [PuenteClient].
///
/// Construct via [PuenteConfig.new] when you want to set every option, or
/// the [PuenteConfig.testnet] / [PuenteConfig.sandbox] / [PuenteConfig.production]
/// helpers for the common cases.
///
/// ## Choosing an auth source
///
/// Exactly one credential source is expected:
///
/// * **Mobile / Flutter / web** — pass [tokenProvider] and return the
///   signed-in user's own ID token from it (for example
///   `FirebaseAuth.instance.currentUser!.getIdToken()`). The SDK asks for a
///   fresh token on every request attempt. The backend verifies the token
///   and refuses any request that names a different user than the one the
///   token belongs to (a sender, a payer, a `user_id`), so a client never
///   needs a merchant key and cannot act for someone else.
/// * **Server / CLI** — pass [apiKey]. `sk_` merchant keys are
///   **SERVER-SIDE ONLY**: anyone can extract a string from an app bundle,
///   and a merchant key can act for every user of the merchant.
///
/// Guard rails on [apiKey]: a live key (`sk_live_…`) in any environment,
/// and any `sk_` key in [PuenteEnvironment.production], is refused unless
/// the caller passes `allowSecretKeyInThisProcess: true`. A compiled
/// Flutter or web release build ignores that opt-in and refuses the key
/// anyway. The key itself never appears in an error message.
///
/// If both are supplied, [tokenProvider] wins — this eases migration from
/// key-based to token-based auth. Supplying neither (outside
/// [PuenteEnvironment.mock]) throws [ArgumentError].
class PuenteConfig {
  /// API key Puente issued to this merchant. Sent as
  /// `Authorization: Bearer <key>` on every authenticated request when no
  /// [tokenProvider] is configured.
  ///
  /// **`sk_` merchant keys are SERVER-SIDE ONLY** — never embed one in a
  /// mobile or web build; use [tokenProvider] with the user's ID token
  /// there instead. May be empty in [PuenteEnvironment.mock].
  ///
  /// See the class doc for the keys that are refused without
  /// [allowSecretKeyInThisProcess].
  final String apiKey;

  /// Server-side code only. Set `true` to accept a live merchant key
  /// (`sk_live_…`), or any `sk_` key against [PuenteEnvironment.production],
  /// in this process.
  ///
  /// Never set this in a Flutter or web app: a key in an app bundle is a
  /// key anyone can extract. A compiled Flutter or web release build
  /// ignores this flag and refuses the key, so setting it there only moves
  /// the failure from review time to launch time.
  final bool allowSecretKeyInThisProcess;

  /// Per-request bearer-token source for mobile-safe auth.
  ///
  /// When set, `HttpTransport` awaits it on **every request attempt** and
  /// sends `Authorization: Bearer <token>` — so short-lived user-session
  /// tokens (minted by your backend) stay fresh across retries. Takes
  /// precedence over [apiKey] when both are configured.
  final PuenteTokenProvider? tokenProvider;

  /// Optional merchant identifier. When set, sent as
  /// `X-Puente-Merchant-Id` so the server can scope rate limits and
  /// audit logs per merchant.
  final String? merchantId;

  /// Which deployment to target. Drives [baseUrl].
  final PuenteEnvironment environment;

  /// Override the resolved base URL. Useful for pointing at a local
  /// `puente-api` during development (`http://127.0.0.1:8080/v1`).
  ///
  /// When `null`, the URL is derived from [environment].
  final Uri? baseUrlOverride;

  /// Per-request timeout. Applied to the entire request — connect +
  /// send + receive.
  final Duration timeout;

  /// Maximum retry attempts on a transport error or `429` / `5xx`
  /// response. `0` disables retries. Defaults to 3.
  final int maxRetries;

  /// Base delay for exponential backoff between retries. Actual delay is
  /// `baseRetryDelay * 2^(attempt - 1) ± jitter`.
  final Duration baseRetryDelay;

  /// Maximum delay between retries (caps the exponential growth).
  final Duration maxRetryDelay;

  /// SDK identifier echoed in the `User-Agent` and `X-SDK-Version`
  /// headers. Defaults to the package version.
  final String userAgent;

  /// Build a [PuenteConfig] with explicit values.
  ///
  /// Throws [ArgumentError] when neither [apiKey] nor [tokenProvider] is
  /// provided for a non-mock environment — every real deployment needs
  /// exactly one auth source ([tokenProvider] wins when both are set).
  PuenteConfig({
    this.apiKey = '',
    this.allowSecretKeyInThisProcess = false,
    this.tokenProvider,
    required this.environment,
    this.merchantId,
    this.baseUrlOverride,
    this.timeout = const Duration(seconds: 30),
    this.maxRetries = 3,
    this.baseRetryDelay = const Duration(milliseconds: 500),
    this.maxRetryDelay = const Duration(seconds: 10),
    this.userAgent = 'puente_railway/$packageVersion',
  }) {
    if (environment != PuenteEnvironment.mock &&
        apiKey.isEmpty &&
        tokenProvider == null) {
      throw ArgumentError(
        'PuenteConfig: an auth source is required — pass apiKey '
        '(server-side sk_ keys only) or tokenProvider (mobile-safe '
        'short-lived session tokens).',
      );
    }
    _assertKeyBelongsInThisProcess();
    _assertTransportIsEncrypted();
  }

  /// True when this code runs inside a compiled Flutter or web release
  /// build: an app bundle on a user's device, where a merchant key can be
  /// extracted by anyone. `dart.library.ui` is defined by Flutter,
  /// `dart.library.js_interop` by the web compilers, and `dart.vm.product`
  /// by every release build (Flutter defines it for web release too).
  static const bool _compiledClientRelease =
      (bool.fromEnvironment('dart.library.ui') ||
              bool.fromEnvironment('dart.library.js_interop')) &&
          bool.fromEnvironment('dart.vm.product');

  /// Test hook: treat this process as a compiled client release build.
  ///
  /// It can only make the key check stricter, never weaker, so leaving it
  /// reachable outside tests opens nothing.
  @visibleForTesting
  static bool debugAssumeCompiledClientRelease = false;

  /// Refuse a merchant secret key where it does not belong.
  ///
  /// A mobile or web client authenticates with the user's own ID token
  /// through [tokenProvider]; a merchant key in an app bundle lets anyone
  /// who unpacks the app act for every user of the merchant. Live keys and
  /// production keys therefore need an explicit server-side opt-in, and a
  /// compiled client release build refuses them even with the opt-in.
  ///
  /// The error names only the key's prefix class, never the key.
  void _assertKeyBelongsInThisProcess() {
    final isLiveKey = apiKey.startsWith('sk_live_');
    final isProductionSecret =
        environment == PuenteEnvironment.production && apiKey.startsWith('sk_');
    if (!isLiveKey && !isProductionSecret) return;

    final what = isLiveKey
        ? 'a live merchant secret key (sk_live_...)'
        : 'a merchant secret key (sk_...) for the production environment';
    if (_compiledClientRelease || debugAssumeCompiledClientRelease) {
      throw ArgumentError(
        'PuenteConfig: refusing $what in a compiled Flutter or web release '
        'build. Merchant keys are server-side only; authenticate the app '
        'with tokenProvider and the signed-in user\'s ID token. '
        'allowSecretKeyInThisProcess is ignored in client builds.',
      );
    }
    if (!allowSecretKeyInThisProcess) {
      throw ArgumentError(
        'PuenteConfig: refusing $what. Merchant keys are server-side only. '
        'In an app, use tokenProvider with the signed-in user\'s ID token. '
        'In server-side code, pass allowSecretKeyInThisProcess: true.',
      );
    }
  }

  /// Refuse a base URL that could leak credentials or be misread.
  ///
  /// [baseUrlOverride] exists so a developer can point at a local
  /// `puente-api` over `http://127.0.0.1:8080/v1`. Nothing previously
  /// stopped that same override from carrying a production `sk_` key to an
  /// arbitrary `http://` host, where the bearer token, the CLABE, the
  /// beneficiary name, and the raw SSN/ITIN/CURP submitted through
  /// `onboarding.updateProfile` all travel in the clear and are trivially
  /// modifiable in transit.
  ///
  /// The rules, for every non-mock environment:
  /// * the scheme is `https`, or `http` for a loopback host only (it does
  ///   not leave the machine); any other scheme is refused;
  /// * there is a host;
  /// * there is no userinfo (`https://user:pass@host`): a password in a
  ///   URL ends up in logs, and `user@` can disguise the real host;
  /// * there is no query and no fragment: the SDK builds the query per
  ///   request, and a fixed one would ride along on every call.
  ///
  /// The error message never echoes the userinfo.
  void _assertTransportIsEncrypted() {
    if (environment == PuenteEnvironment.mock) return;
    final url = baseUrl;
    String? problem;
    final scheme = url.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') {
      problem = 'only https:// is accepted (http:// for a loopback host)';
    } else if (url.host.isEmpty) {
      problem = 'the URL has no host';
    } else if (url.userInfo.isNotEmpty) {
      problem = 'the URL carries userinfo (user:password@); put credentials '
          'in apiKey or tokenProvider, never in the URL';
    } else if (url.hasQuery) {
      problem = 'the URL carries a query string';
    } else if (url.hasFragment) {
      problem = 'the URL carries a fragment';
    } else if (scheme == 'http' && !_isLoopback(url.host)) {
      problem = 'refusing a cleartext http:// base URL for a non-loopback '
          'host — credentials and PII would be sent unencrypted. Use '
          'https://, or point at localhost for local development';
    }
    if (problem == null) return;
    throw ArgumentError.value(
      _redactedForError(url),
      'baseUrlOverride',
      problem,
    );
  }

  /// The URL with any userinfo, query and fragment removed, safe to put in
  /// an error message.
  static String _redactedForError(Uri url) {
    try {
      return Uri(
        scheme: url.scheme,
        host: url.host.isEmpty ? null : url.host,
        port: url.hasPort ? url.port : null,
        path: url.path,
      ).toString();
    } catch (_) {
      return '<unprintable URL>';
    }
  }

  static bool _isLoopback(String host) {
    final h = host.toLowerCase();
    if (h == 'localhost' || h == '::1' || h == '[::1]') return true;
    // Any 127.0.0.0/8 address.
    final v4 = h.split('.');
    if (v4.length == 4 && v4[0] == '127') {
      return v4.every((p) {
        final n = int.tryParse(p);
        return n != null && n >= 0 && n <= 255;
      });
    }
    return false;
  }

  /// Convenience for an in-memory mock client.
  factory PuenteConfig.mock({
    String apiKey = 'sk_mock',
    String? merchantId,
  }) =>
      PuenteConfig(
        apiKey: apiKey,
        merchantId: merchantId,
        environment: PuenteEnvironment.mock,
      );

  /// Convenience for the Puente devnet (testnet).
  ///
  /// Pass [tokenProvider] (the user's ID token) in apps, [apiKey] on servers.
  factory PuenteConfig.testnet({
    String apiKey = '',
    bool allowSecretKeyInThisProcess = false,
    PuenteTokenProvider? tokenProvider,
    String? merchantId,
    Uri? baseUrlOverride,
  }) =>
      PuenteConfig(
        apiKey: apiKey,
        allowSecretKeyInThisProcess: allowSecretKeyInThisProcess,
        tokenProvider: tokenProvider,
        merchantId: merchantId,
        environment: PuenteEnvironment.testnet,
        baseUrlOverride: baseUrlOverride,
      );

  /// Convenience for the sandbox environment.
  ///
  /// Pass [tokenProvider] (the user's ID token) in apps, [apiKey] on servers.
  factory PuenteConfig.sandbox({
    String apiKey = '',
    bool allowSecretKeyInThisProcess = false,
    PuenteTokenProvider? tokenProvider,
    String? merchantId,
  }) =>
      PuenteConfig(
        apiKey: apiKey,
        allowSecretKeyInThisProcess: allowSecretKeyInThisProcess,
        tokenProvider: tokenProvider,
        merchantId: merchantId,
        environment: PuenteEnvironment.sandbox,
      );

  /// Convenience for the production environment.
  ///
  /// Pass [tokenProvider] (the user's ID token) in apps, [apiKey] on servers.
  factory PuenteConfig.production({
    String apiKey = '',
    bool allowSecretKeyInThisProcess = false,
    PuenteTokenProvider? tokenProvider,
    String? merchantId,
  }) =>
      PuenteConfig(
        apiKey: apiKey,
        allowSecretKeyInThisProcess: allowSecretKeyInThisProcess,
        tokenProvider: tokenProvider,
        merchantId: merchantId,
        environment: PuenteEnvironment.production,
      );

  /// Never prints [apiKey] or anything from [tokenProvider]: a config is
  /// routinely logged, and a log is a lower-trust place than the key.
  @override
  String toString() => 'PuenteConfig(environment: ${environment.name}, '
      'baseUrl: ${_redactedForError(baseUrl)}, '
      'apiKey: ${apiKey.isEmpty ? '<none>' : '<redacted>'}, '
      'tokenProvider: ${tokenProvider == null ? '<none>' : '<set>'}, '
      'merchantId: $merchantId)';

  /// Effective base URL the HTTP transport should hit.
  ///
  /// Order of resolution: [baseUrlOverride] wins if set; otherwise we
  /// derive from [environment]. [PuenteEnvironment.mock] returns a
  /// sentinel value that the [HttpTransport] never uses (the mock
  /// transport doesn't hit the network).
  Uri get baseUrl {
    if (baseUrlOverride != null) return baseUrlOverride!;
    switch (environment) {
      case PuenteEnvironment.mock:
        return Uri.parse('mock://puente');
      case PuenteEnvironment.testnet:
        return Uri.parse('https://api-testnet.puenterailway.com/v1');
      case PuenteEnvironment.sandbox:
        return Uri.parse('https://api-sandbox.puenterailway.com/v1');
      case PuenteEnvironment.production:
        return Uri.parse('https://api.puenterailway.com/v1');
    }
  }
}

/// Current SDK package version, mirrored from pubspec.yaml. Bump on
/// release; `test/client/package_version_test.dart` fails when the two
/// differ.
const String packageVersion = '0.9.0';
