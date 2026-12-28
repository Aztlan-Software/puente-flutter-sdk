import 'package:equatable/equatable.dart';

import 'deposit_session.dart';
import 'signing_request.dart';

/// Result of `POST /v1/deposit-sessions/{id}/prepare` — the session plus
/// the typed signing handoff for the external wallet.
///
/// Signing order: sign+broadcast [approval] first when non-null (exact
/// allowance for the route [spender]), then [transaction]. Both payloads
/// are built and validated server-side; the SDK changes nothing in them.
/// The quantity fields of an EVM request are unsigned decimal strings: the
/// caller encodes them for the wallet (see [EvmTransactionSigningRequest]).
class PreparedDeposit extends Equatable {
  /// The full post-prepare session (status `prepared`, route locked).
  final DepositSession session;

  /// ERC-20 approval to sign first, or `null` when the existing
  /// allowance already covers the route.
  final PuenteSigningRequest? approval;

  /// The route transaction to sign and broadcast after [approval].
  final PuenteSigningRequest transaction;

  /// The route provider's contract approved to spend the source tokens.
  /// Validated server-side against the provider's returned route before
  /// the approval calldata was built.
  final String? spender;

  /// Provider route id assigned at prepare time. Opaque.
  final String? providerRouteId;

  /// Build a [PreparedDeposit].
  const PreparedDeposit({
    required this.session,
    required this.transaction,
    this.approval,
    this.spender,
    this.providerRouteId,
  });

  /// Decode from the prepare response (a session doc with `approval`,
  /// `transaction`, `spender`, `provider_route_id` added). Throws
  /// [FormatException] when `transaction` is missing — a prepare response
  /// without a transaction to sign is malformed. Throws it too when an EVM
  /// signing request has an address, call data, a chain id or a quantity
  /// that cannot be read (see [EvmTransactionSigningRequest.fromJson]).
  ///
  /// These are the requests that are signed, so they are read here by the
  /// full rules. [DepositSession.fromJson] alone would hand a request that
  /// cannot be read over as an [UnknownSigningRequest].
  factory PreparedDeposit.fromJson(Map<String, dynamic> json) {
    final session = DepositSession.fromJson(json);
    final approval = _signingRequest(json['approval']);
    final transaction = _signingRequest(json['transaction']);
    if (transaction == null) {
      throw const FormatException(
        'PreparedDeposit.fromJson: missing "transaction" signing request',
      );
    }
    return PreparedDeposit(
      session: session,
      approval: approval,
      transaction: transaction,
      spender: session.spender,
      providerRouteId: session.providerRouteId,
    );
  }

  /// The signing request in [raw], or `null` when there is none. Throws
  /// [FormatException] for one that the rules of its type refuse.
  static PuenteSigningRequest? _signingRequest(Object? raw) => raw is Map
      ? PuenteSigningRequest.fromJson(raw.cast<String, dynamic>())
      : null;

  /// Encode back to the wire shape (delegates to the session, which
  /// already carries the prepare fields).
  Map<String, dynamic> toJson() => session.toJson();

  // Personal data (names, phones, emails, CLABEs, addresses, wallet
  // addresses, free text) never goes into toString: debug output ends up in
  // crash reports and logs. Equatable's stringify would print every prop.
  @override
  String toString() => 'PreparedDeposit(${session.id}, <redacted>)';

  @override
  List<Object?> get props =>
      [session, approval, transaction, spender, providerRouteId];
}
