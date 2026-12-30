import 'package:http/http.dart' as http;

import '../observability/puente_observer.dart';
import '../resources/accounts_resource.dart';
import '../resources/balances_resource.dart';
import '../resources/cards_resource.dart';
import '../resources/clabe_resource.dart';
import '../resources/deposits_resource.dart';
import '../resources/kyc_resource.dart';
import '../resources/onboarding_resource.dart';
import '../resources/personal_info_resource.dart';
import '../resources/quotes_resource.dart';
import '../resources/transfers_resource.dart';
import '../transport/http_transport.dart';
import '../transport/mock_transport.dart';
import '../transport/puente_transport.dart';
import 'puente_config.dart';
import 'puente_remittance.dart';

/// The Puente Railway SDK front door.
///
/// A [PuenteClient] holds a [PuenteTransport] (real HTTP or mock) and
/// exposes one resource per backend domain object, plus the high-level
/// [remittance] facade for the common "quote → send → watch" path
/// Pesito follows.
///
/// Construct via:
/// * `PuenteClient(config: ...)` for the canonical path.
/// * `PuenteClient.mock()` for an in-memory client with no network.
/// * `PuenteClient.withTransport(...)` when you want to inject a
///   custom [PuenteTransport] (e.g. record/replay in golden tests).
///
/// All public methods are async. The client is reentrant — safe to
/// share a single instance across an entire Flutter app.
///
/// Example:
/// ```dart
/// // In an app: the signed-in user's own ID token, never a merchant key.
/// final puente = PuenteClient(
///   config: PuenteConfig.testnet(
///     tokenProvider: () async => (await currentUser.getIdToken())!,
///     merchantId: 'merchant_pesito',
///   ),
/// );
///
/// final result = await puente.remittance.send(
///   sourceAmount: Money.fromMinor(100_00, Currency.usd),
///   targetCurrency: Currency.mxn,
///   receiverClabe: '012180012345678901',
///   receiverName: 'María García López',
/// );
/// await for (final tx in puente.remittance.watch(result.transfer.id)) {
///   print('${tx.id}: ${tx.status.wire}');
/// }
/// ```
class PuenteClient {
  /// Build a [PuenteClient] with a config.
  ///
  /// When [PuenteConfig.environment] is [PuenteEnvironment.mock], the
  /// SDK installs a [MockTransport] automatically — no HTTP traffic.
  /// Otherwise an [HttpTransport] is constructed. Pass [innerHttpClient]
  /// to inject a custom `http.Client` (e.g. one that pins TLS roots).
  factory PuenteClient({
    required PuenteConfig config,
    PuenteObserver? observer,
    http.Client? innerHttpClient,
  }) {
    final transport = config.environment == PuenteEnvironment.mock
        ? MockTransport()
        : HttpTransport(
            config: config,
            observer: observer,
            inner: innerHttpClient,
          );
    return PuenteClient.withTransport(
      config: config,
      transport: transport,
      observer: observer,
      ownsTransport: true,
    );
  }

  /// Convenience constructor for an in-memory mock client.
  ///
  /// Equivalent to `PuenteClient(config: PuenteConfig.mock())`.
  factory PuenteClient.mock({
    String apiKey = 'sk_mock',
    String? merchantId,
    int seed = 0,
    Duration settlementLatency = const Duration(seconds: 2),
    Duration networkLatency = const Duration(milliseconds: 80),
  }) {
    final config = PuenteConfig.mock(apiKey: apiKey, merchantId: merchantId);
    final transport = MockTransport(
      seed: seed,
      settlementLatency: settlementLatency,
      networkLatency: networkLatency,
    );
    return PuenteClient.withTransport(
      config: config,
      transport: transport,
      ownsTransport: true,
    );
  }

  /// Build with an explicit [PuenteTransport] — for tests, golden
  /// suites, or any consumer that wants to plug in a custom backend.
  ///
  /// Throws [StateError] for a [MockTransport] behind a production config,
  /// or behind any config in a release build.
  PuenteClient.withTransport({
    required this.config,
    required PuenteTransport transport,
    PuenteObserver? observer,
    bool ownsTransport = false,
  })  : _transport = transport,
        observer = observer ?? const PuenteObserver.silent(),
        _ownsTransport = ownsTransport,
        quotes = QuotesResource(transport),
        transfers = TransfersResource(transport),
        accounts = AccountsResource(transport),
        balances = BalancesResource(transport),
        clabe = ClabeResource(transport),
        onboarding = OnboardingResource(transport),
        kyc = KycResource(transport, environment: config.environment),
        personalInfo = PersonalInfoResource(transport),
        deposits = DepositsResource(transport, environment: config.environment),
        cards = CardsResource(transport),
        remittance = PuenteRemittance(
          quotes: QuotesResource(transport),
          transfers: TransfersResource(transport),
        ) {
    // The mock backend serves dev fixtures (fake fees, fake FX). Shipping
    // it in a release build would show users invented money math — refuse.
    if (config.environment == PuenteEnvironment.mock &&
        const bool.fromEnvironment('dart.vm.product')) {
      throw StateError(
        'PuenteEnvironment.mock is dev/test-only and cannot be used in '
        'release builds',
      );
    }
    // The same fixtures behind a non-mock config are worse: the config says
    // production, so every check that trusts `config.environment` believes
    // the money is real while the transport invents it. Refuse a
    // MockTransport for production in any build, and in a release build
    // for every environment.
    if (transport is MockTransport) {
      if (config.environment == PuenteEnvironment.production) {
        throw StateError(
          'MockTransport cannot back a production PuenteConfig: the mock '
          'serves invented fees and balances',
        );
      }
      if (const bool.fromEnvironment('dart.vm.product')) {
        throw StateError(
          'MockTransport is dev/test-only and cannot be used in release '
          'builds',
        );
      }
    }
  }

  /// The configuration this client was built with.
  final PuenteConfig config;

  /// The observer attached to this client. Defaults to a silent no-op.
  final PuenteObserver observer;

  final PuenteTransport _transport;
  final bool _ownsTransport;

  /// Quote management.
  final QuotesResource quotes;

  /// Transfer lifecycle.
  final TransfersResource transfers;

  /// Account / KYC management.
  final AccountsResource accounts;

  /// What a person holds in each currency, and moves between two of their
  /// own balances.
  final BalancesResource balances;

  /// A person's virtual card: issue, read, freeze, unfreeze, cancel, and
  /// what it may pay for.
  final CardsResource cards;

  /// CLABE lookup.
  final ClabeResource clabe;

  /// Onboarding: applicant creation, region policy, profile, consents.
  /// Applicant-scoped calls authenticate with the `pat_…` token via
  /// `PuenteConfig.tokenProvider` (see [OnboardingResource] docs).
  final OnboardingResource onboarding;

  /// Identity-verification sessions + the wallet-readiness gate.
  final KycResource kyc;

  /// Masked, region-aware Personal Information view.
  final PersonalInfoResource personalInfo;

  /// External-wallet deposits: supported assets, deposit sessions,
  /// route quotes, signing handoff, and lifecycle polling.
  final DepositsResource deposits;

  /// High-level `quote → send → watch` facade. Most apps should use
  /// this; the lower-level [quotes] / [transfers] are available for
  /// explicit control.
  final PuenteRemittance remittance;

  /// Release the underlying transport. Safe to call multiple times.
  void close() {
    if (_ownsTransport) _transport.close();
  }
}
