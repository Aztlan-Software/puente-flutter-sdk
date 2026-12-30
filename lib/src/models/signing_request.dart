import 'package:equatable/equatable.dart';

/// Provider-neutral signing request handed to the user's external wallet.
///
/// The Puente backend builds these server-side (validating destination,
/// spender, and amounts against its allowlists). The SDK reads them and
/// hands them over — it never constructs, mutates, or signs transactions.
/// For an EVM request the caller still encodes the quantity fields for the
/// wallet: see [EvmTransactionSigningRequest].
///
/// Discriminated on the wire by `"type"`:
///
/// * `evm_transaction` → [EvmTransactionSigningRequest]
/// * `evm_erc20_approval` → [EvmErc20ApprovalSigningRequest]
/// * `solana_transaction` → [SolanaTransactionSigningRequest]
/// * anything else → [UnknownSigningRequest] (never throws — a new
///   backend variant must not crash a deployed app)
///
/// Being a Dart 3 `sealed` class, a `switch` over the union is
/// exhaustively checked at compile time.
sealed class PuenteSigningRequest extends Equatable {
  /// Const base constructor for subclasses.
  const PuenteSigningRequest();

  /// The wire discriminator (`"evm_transaction"`, …). For
  /// [UnknownSigningRequest] this is whatever the server sent.
  String get type;

  /// Decode a signing request, dispatching on `"type"`. Unrecognized
  /// types decode to [UnknownSigningRequest] — this factory never throws
  /// on a new variant.
  ///
  /// Throws [FormatException] for an EVM request with a field that cannot
  /// be read: see [EvmTransactionSigningRequest.fromJson].
  factory PuenteSigningRequest.fromJson(Map<String, dynamic> json) {
    switch (json['type']) {
      case 'evm_transaction':
        return EvmTransactionSigningRequest.fromJson(json);
      case 'evm_erc20_approval':
        return EvmErc20ApprovalSigningRequest.fromJson(json);
      case 'solana_transaction':
        return SolanaTransactionSigningRequest.fromJson(json);
      default:
        return UnknownSigningRequest.fromJson(json);
    }
  }

  /// Encode back to the wire shape (includes `"type"`).
  Map<String, dynamic> toJson();
}

/// An unsigned EVM transaction the wallet should sign and broadcast
/// (`"type": "evm_transaction"`).
///
/// The quantity fields ([value], [gasLimit] and the two fee caps) are
/// **unsigned decimal strings**, as the backend built them. They can exceed
/// 2^63, and the SDK does no math on them.
///
/// **They are not what a wallet takes.** A wallet's `eth_sendTransaction`
/// expects `0x` hex quantities, so the caller must encode each one at the
/// wallet boundary: `"250000"` goes to the wallet as `"0x3d090"`. A value
/// that starts with `0x` is hex already, and is kept as it came.
///
/// [toString] gives the type and the chain id only.
final class EvmTransactionSigningRequest extends PuenteSigningRequest {
  /// EVM chain id (e.g. `8453` for Base). Above 0.
  final int chainId;

  /// Sender address — must be the connected wallet's address. `0x` and 40
  /// hex digits, in the letter case the backend sent.
  final String from;

  /// Contract (or recipient) address to call. `0x` and 40 hex digits.
  final String to;

  /// ABI-encoded calldata: `0x` and whole bytes of hex. `0x` alone is a
  /// transaction with no call data.
  final String data;

  /// Native value to attach, in wei: an unsigned decimal string (usually
  /// `"0"`). Encode it as a `0x` hex quantity for the wallet.
  final String value;

  /// Optional gas limit: an unsigned decimal string. `null` → the wallet
  /// estimates. Encode it as a `0x` hex quantity for the wallet.
  final String? gasLimit;

  /// Optional EIP-1559 max fee per gas, in wei: an unsigned decimal string.
  /// Encode it as a `0x` hex quantity for the wallet.
  final String? maxFeePerGas;

  /// Optional EIP-1559 max priority fee per gas, in wei: an unsigned
  /// decimal string. Encode it as a `0x` hex quantity for the wallet.
  final String? maxPriorityFeePerGas;

  /// Build an [EvmTransactionSigningRequest].
  const EvmTransactionSigningRequest({
    required this.chainId,
    required this.from,
    required this.to,
    required this.data,
    required this.value,
    this.gasLimit,
    this.maxFeePerGas,
    this.maxPriorityFeePerGas,
  });

  @override
  String get type => 'evm_transaction';

  /// Decode from the wire shape.
  ///
  /// Throws [FormatException] when:
  ///
  /// * `from` or `to` is not `0x` and 40 hex digits;
  /// * `data` is not `0x` and whole bytes of hex;
  /// * `chain_id` is not a whole number above 0 (a JSON number, or its
  ///   digits as a string);
  /// * a quantity that is present (`value`, `gas_limit`, a fee cap) is not
  ///   an unsigned decimal string or a `0x` hex string.
  ///
  /// An absent `value` is `"0"`. The request is not compared with its
  /// deposit session: that the chain and the sender are the wallet's own is
  /// for the caller to check.
  factory EvmTransactionSigningRequest.fromJson(Map<String, dynamic> json) {
    const type = 'evm_transaction';
    return EvmTransactionSigningRequest(
      chainId: _evmChainId(json, type),
      from: _evmAddress(json, 'from', type),
      to: _evmAddress(json, 'to', type),
      data: _evmData(json, type, canBeEmpty: true),
      value: _evmQuantity(json, 'value', type) ?? '0',
      gasLimit: _evmQuantity(json, 'gas_limit', type),
      maxFeePerGas: _evmQuantity(json, 'max_fee_per_gas', type),
      maxPriorityFeePerGas:
          _evmQuantity(json, 'max_priority_fee_per_gas', type),
    );
  }

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        'chain_id': chainId,
        'from': from,
        'to': to,
        'data': data,
        'value': value,
        'gas_limit': gasLimit,
        'max_fee_per_gas': maxFeePerGas,
        'max_priority_fee_per_gas': maxPriorityFeePerGas,
      };

  // An address, call data or an amount never goes into toString: debug
  // output ends up in crash reports and logs. Equatable's stringify would
  // print every prop.
  @override
  String toString() =>
      'EvmTransactionSigningRequest(chain $chainId, <redacted>)';

  @override
  List<Object?> get props => [
        chainId,
        from,
        to,
        data,
        value,
        gasLimit,
        maxFeePerGas,
        maxPriorityFeePerGas,
      ];
}

/// An exact-amount ERC-20 `approve` the wallet must sign before the route
/// transaction can pull the tokens (`"type": "evm_erc20_approval"`).
///
/// The backend builds the calldata server-side after validating [spender]
/// against the provider's returned route contract; approvals are
/// exact-amount by policy, never unlimited.
///
/// [amountMinor] and [value] are unsigned decimal strings, as the backend
/// built them (one that starts with `0x` is hex, and is kept as it came).
/// For the wallet, encode [value] as a `0x` hex quantity: see
/// [EvmTransactionSigningRequest].
///
/// [toString] gives the type and the chain id only.
final class EvmErc20ApprovalSigningRequest extends PuenteSigningRequest {
  /// EVM chain id (e.g. `8453` for Base). Above 0.
  final int chainId;

  /// ERC-20 token contract being approved.
  final String token;

  /// The route provider's contract that will spend the tokens.
  final String spender;

  /// Exact approval amount in token minor units, as an **unsigned decimal
  /// string**, as the backend built it (can exceed 2^63; never computed
  /// on).
  final String amountMinor;

  /// Sender address — must be the connected wallet's address. `0x` and 40
  /// hex digits, in the letter case the backend sent.
  final String from;

  /// Transaction target — the [token] contract. `0x` and 40 hex digits.
  final String to;

  /// ABI-encoded `approve(spender, amount)` calldata: `0x` and whole bytes
  /// of hex, never empty.
  final String data;

  /// Native value to attach, in wei: an unsigned decimal string (always
  /// `"0"`). Encode it as a `0x` hex quantity for the wallet.
  final String value;

  /// Build an [EvmErc20ApprovalSigningRequest].
  const EvmErc20ApprovalSigningRequest({
    required this.chainId,
    required this.token,
    required this.spender,
    required this.amountMinor,
    required this.from,
    required this.to,
    required this.data,
    required this.value,
  });

  @override
  String get type => 'evm_erc20_approval';

  /// Decode from the wire shape.
  ///
  /// Throws [FormatException] as [EvmTransactionSigningRequest.fromJson]
  /// does, for `from`, `to`, `data`, `chain_id`, `amount_minor` and
  /// `value`. Here `data` cannot be `0x` alone: an approval is a call.
  factory EvmErc20ApprovalSigningRequest.fromJson(Map<String, dynamic> json) {
    const type = 'evm_erc20_approval';
    return EvmErc20ApprovalSigningRequest(
      chainId: _evmChainId(json, type),
      token: json['token'] as String? ?? '',
      spender: json['spender'] as String? ?? '',
      amountMinor: _evmQuantity(json, 'amount_minor', type) ?? '0',
      from: _evmAddress(json, 'from', type),
      to: _evmAddress(json, 'to', type),
      data: _evmData(json, type, canBeEmpty: false),
      value: _evmQuantity(json, 'value', type) ?? '0',
    );
  }

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        'chain_id': chainId,
        'token': token,
        'spender': spender,
        'amount_minor': amountMinor,
        'from': from,
        'to': to,
        'data': data,
        'value': value,
      };

  // An address, call data or an amount never goes into toString: debug
  // output ends up in crash reports and logs. Equatable's stringify would
  // print every prop.
  @override
  String toString() =>
      'EvmErc20ApprovalSigningRequest(chain $chainId, <redacted>)';

  @override
  List<Object?> get props =>
      [chainId, token, spender, amountMinor, from, to, data, value];
}

/// A pre-serialized Solana transaction the wallet should sign and send
/// (`"type": "solana_transaction"`).
///
/// [toString] gives the type and the network only.
final class SolanaTransactionSigningRequest extends PuenteSigningRequest {
  /// Solana cluster (`"mainnet-beta"`, `"devnet"`, …).
  final String network;

  /// Serialization encoding of [serializedTransaction] (`"base64"`).
  final String encoding;

  /// The unsigned transaction, serialized per [encoding]. Opaque to the
  /// SDK — handed to the wallet verbatim.
  final String serializedTransaction;

  /// Public keys whose signatures the transaction requires.
  final List<String> requiredSigners;

  /// Build a [SolanaTransactionSigningRequest].
  const SolanaTransactionSigningRequest({
    required this.network,
    required this.encoding,
    required this.serializedTransaction,
    required this.requiredSigners,
  });

  @override
  String get type => 'solana_transaction';

  /// Decode from the wire shape.
  factory SolanaTransactionSigningRequest.fromJson(Map<String, dynamic> json) =>
      SolanaTransactionSigningRequest(
        network: json['network'] as String? ?? '',
        encoding: json['encoding'] as String? ?? 'base64',
        serializedTransaction: json['serialized_transaction'] as String? ?? '',
        requiredSigners:
            (json['required_signers'] as List<dynamic>? ?? const <dynamic>[])
                .whereType<String>()
                .toList(growable: false),
      );

  @override
  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        'network': network,
        'encoding': encoding,
        'serialized_transaction': serializedTransaction,
        'required_signers': requiredSigners,
      };

  // The transaction and its signers never go into toString: debug output
  // ends up in crash reports and logs. Equatable's stringify would print
  // every prop.
  @override
  String toString() => 'SolanaTransactionSigningRequest($network, <redacted>)';

  @override
  List<Object?> get props =>
      [network, encoding, serializedTransaction, requiredSigners];
}

/// Forward-compatibility fallback for signing-request types this SDK
/// build doesn't know. The raw payload is preserved in [payload] so a
/// newer wallet integration layer can still act on it if it chooses;
/// UIs should treat it as "please update the app".
///
/// A session read (`DepositSession.fromJson`) also gives one for an EVM
/// request that cannot be read. Its [type] is then `evm_transaction` or
/// `evm_erc20_approval`: do not sign such a payload.
final class UnknownSigningRequest extends PuenteSigningRequest {
  @override
  final String type;

  /// The raw wire payload, verbatim (including `"type"`).
  final Map<String, dynamic> payload;

  /// Build an [UnknownSigningRequest].
  const UnknownSigningRequest({required this.type, required this.payload});

  /// Decode from any wire shape; never throws.
  factory UnknownSigningRequest.fromJson(Map<String, dynamic> json) =>
      UnknownSigningRequest(
        type: json['type']?.toString() ?? 'unknown',
        payload: json,
      );

  @override
  Map<String, dynamic> toJson() => Map<String, dynamic>.from(payload);

  // The payload never goes into toString: it can hold what the known
  // request types keep out of theirs.
  @override
  String toString() => 'UnknownSigningRequest($type, <redacted>)';

  @override
  List<Object?> get props => [type, payload];
}

final RegExp _evmAddressShape = RegExp(r'^0x[0-9a-fA-F]{40}$');
final RegExp _evmDataShape = RegExp(r'^0x(?:[0-9a-fA-F]{2})*$');
final RegExp _decimalDigits = RegExp(r'^[0-9]+$');
final RegExp _hexQuantity = RegExp(r'^0x[0-9a-fA-F]+$');

/// The largest chain id that is read: 2^53 - 1, the largest whole number
/// that the VM and a browser both hold exactly.
const int _maxChainId = 9007199254740991;

/// The error for [field] of a request of [type]. It names the field and
/// never its value, which can be an address.
FormatException _malformed(String type, String field) =>
    FormatException('$type: missing/invalid "$field"');

/// The address under [field]: `0x` and 40 hex digits, in any letter case.
String _evmAddress(Map<String, dynamic> json, String field, String type) {
  final raw = json[field];
  if (raw is String && _evmAddressShape.hasMatch(raw)) return raw;
  throw _malformed(type, field);
}

/// The call data under `data`: `0x` and whole bytes of hex. `0x` alone is
/// read only when [canBeEmpty].
String _evmData(
  Map<String, dynamic> json,
  String type, {
  required bool canBeEmpty,
}) {
  final raw = json['data'];
  if (raw is String &&
      _evmDataShape.hasMatch(raw) &&
      (canBeEmpty || raw.length > 2)) {
    return raw;
  }
  throw _malformed(type, 'data');
}

/// The quantity under [field], as it came: an unsigned decimal string, or a
/// `0x` hex string. `null` when the field is absent.
///
/// A JSON number is refused: it can have lost digits before the SDK sees
/// it.
String? _evmQuantity(Map<String, dynamic> json, String field, String type) {
  final raw = json[field];
  if (raw == null) return null;
  if (raw is String &&
      (_decimalDigits.hasMatch(raw) || _hexQuantity.hasMatch(raw))) {
    return raw;
  }
  throw _malformed(type, field);
}

/// The chain id under `chain_id`: a whole number above 0. It arrives as a
/// JSON number (`8453`), and its digits as a string (`"8453"`) are read
/// too — providers are inconsistent.
int _evmChainId(Map<String, dynamic> json, String type) {
  final id = switch (json['chain_id']) {
    final int number => number,
    final String digits when _decimalDigits.hasMatch(digits) =>
      int.tryParse(digits),
    _ => null,
  };
  if (id != null && id > 0 && id <= _maxChainId) return id;
  throw _malformed(type, 'chain_id');
}
