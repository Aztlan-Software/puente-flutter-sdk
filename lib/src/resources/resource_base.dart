import 'package:meta/meta.dart';
import 'package:uuid/data.dart';
import 'package:uuid/rng.dart';
import 'package:uuid/uuid.dart';

import '../client/puente_config.dart';
import '../exceptions/api_exception.dart';
import '../exceptions/auth_exception.dart';
import '../exceptions/decode_exception.dart';
import '../exceptions/invalid_argument_exception.dart';
import '../exceptions/puente_exception.dart';
import '../exceptions/rate_limit_exception.dart';
import '../exceptions/stale_quote_exception.dart';
import '../exceptions/validation_exception.dart';
import '../transport/http_transport.dart';
import '../transport/mock_transport.dart';
import '../transport/puente_request.dart';
import '../transport/puente_response.dart';
import '../transport/puente_transport.dart';
import '../transport/user_id_text.dart';

/// Shared plumbing every resource (`QuotesResource`, `TransfersResource`,
/// …) builds on top of. Handles:
///
/// * Sending the request through the transport.
/// * Translating non-2xx responses into the typed exception hierarchy.
/// * Generating idempotency keys for the calls that take one when the
///   caller didn't provide it, and echoing the key back on every failure
///   so an ambiguous outcome stays safely retryable. A change to a card
///   takes none: see `CardsResource`.
/// * Validating caller-supplied path identifiers ([pathSegment]) before
///   they are interpolated into a URL, and the user id a call acts for
///   ([actingAs]).
/// * Decoding response bodies through [decode] / [decodeList] so a wire
///   mismatch surfaces as a typed [DecodeException] instead of a raw
///   `FormatException`.
/// * For a call that sends `X-Puente-User-Id` ([actingAs]): keeping that
///   id out of the message, the field errors and the request id of an
///   exception, when the server repeats it there. `ApiException.code` and
///   `ApiException.body` stay as the server sent them. A call that names a
///   person in its body or its query is not covered.
abstract class ResourceBase {
  /// Build a resource against a [PuenteTransport].
  ///
  /// Without [uuid], keys come from `Random.secure()` through an RNG bound
  /// to this instance, so a package that swaps the uuid package's global
  /// generator for a seeded one cannot make the keys predictable.
  ResourceBase(this.transport, {Uuid? uuid})
      : _uuid = uuid ?? const Uuid(goptions: GlobalOptions(CryptoRNG()));

  /// Underlying transport. Tests may pass a [MockTransport].
  final PuenteTransport transport;

  final Uuid _uuid;

  /// Refuse a mock-event call unless the target is a test environment.
  ///
  /// Mock events drive a KYC session or a deposit through its test
  /// lifecycle. They have no place in a production client, and leaving
  /// them callable there invites a debug button that ships. A
  /// [MockTransport] is always allowed: it serves fixtures and cannot move
  /// money, whatever the config says. Otherwise the environment comes
  /// from [environment] when the caller named one, or from the transport
  /// ([HttpTransport] carries its config). Any other transport cannot
  /// prove it is a test one, so the call is refused (fail closed).
  ///
  /// Allowed: a [MockTransport], or [PuenteEnvironment.mock] and
  /// [PuenteEnvironment.testnet].
  @protected
  void assertMockEventsAllowed(PuenteEnvironment? environment) {
    final t = transport;
    if (t is MockTransport) return;
    final env = environment ??
        (t is MockTransport
            ? PuenteEnvironment.mock
            : t is HttpTransport
                ? t.config.environment
                : null);
    if (env == PuenteEnvironment.mock || env == PuenteEnvironment.testnet) {
      return;
    }
    throw StateError(
      'sendMockEvent is for test environments only (mock or testnet); '
      'this client targets ${env?.name ?? 'an unknown environment'}',
    );
  }

  /// Generate a fresh UUIDv4 — the SDK's default idempotency key for
  /// money-moving requests that don't supply one.
  String newIdempotencyKey() => _uuid.v4();

  /// Reject a caller-supplied value that is about to be interpolated into
  /// a URL path.
  ///
  /// **This guard is load-bearing, not cosmetic.** Dart's `Uri` resolves
  /// dot segments when a path is assembled, so an identifier containing
  /// `..` silently *retargets the request while keeping the `Authorization`
  /// header attached*. Before this check existed,
  /// `clabe.lookup('../../v1/transfers')` issued an authenticated
  /// `GET /v1/transfers` — a form field could redirect a lookup onto an
  /// unrelated endpoint — and `transfers.retrieve('../../../balances')`
  /// escaped the `/v1` prefix entirely.
  ///
  /// Identifiers the backend issues (`tx_…`, `dep_…`, an 18-digit CLABE)
  /// never contain a separator, a percent escape, or a dot segment, so
  /// rejecting them costs nothing and closes the hole. Pre-encoded values
  /// are rejected too: `%2e%2e` normalizes back to `..`.
  ///
  /// Throws [InvalidArgumentException] — a [PuenteException], raised before
  /// anything reaches the wire, so no request was sent and no idempotency
  /// key was consumed.
  @protected
  String pathSegment(String value, String parameter) {
    if (value.isEmpty) {
      throw InvalidArgumentException(
        'must not be empty',
        parameter: parameter,
        value: value,
      );
    }
    if (value == '.' || value == '..') {
      throw InvalidArgumentException(
        'must not be a dot segment',
        parameter: parameter,
        value: value,
      );
    }
    for (final unit in value.codeUnits) {
      // Separators, the percent escape, the query/fragment delimiters, and
      // any control character (which would also enable header and log
      // injection downstream).
      if (unit == 0x2f || // solidus
          unit == 0x5c || // reverse solidus
          unit == 0x25 || // percent
          unit == 0x3f || // question mark
          unit == 0x23 || // number sign
          unit <= 0x1f ||
          unit == 0x7f) {
        throw InvalidArgumentException(
          'must not contain a path separator, a percent escape, a query or '
          'fragment delimiter, or a control character',
          parameter: parameter,
          value: value,
        );
      }
    }
    return value;
  }

  /// The server's characters and length for a user id, checked before
  /// anything is sent. One letter or digit at least: `..` names nobody.
  static final RegExp _userId =
      RegExp(r'^(?=.*[A-Za-z0-9])[A-Za-z0-9_.-]{1,128}$');

  /// The header that names the person a call acts for.
  ///
  /// The server reads an idempotency key together with this header, so a
  /// repeat without it is a different request.
  ///
  /// Throws [InvalidArgumentException] when [userId] is not a user id.
  @protected
  Map<String, String> actingAs(String userId) {
    if (!_userId.hasMatch(userId)) {
      throw InvalidArgumentException(
        'must be 1 to 128 letters, digits, "_", "-" or ".", '
        'with a letter or a digit',
        parameter: 'userId',
        value: userId,
      );
    }
    return <String, String>{'X-Puente-User-Id': userId};
  }

  /// Build a model from a successful [response], converting any decode
  /// failure into a typed [DecodeException].
  ///
  /// Model constructors throw raw `FormatException` / `TypeError` /
  /// `ArgumentError` on an unexpected wire shape. Those are not
  /// [PuenteException]s, so callers following the documented
  /// `on PuenteException` contract used to crash on a backend wire change.
  ///
  /// With [userId], the id of the person the call acts for, a cause that
  /// repeats the id is kept as its text, with `***` in place of the id. A
  /// decode error can quote a value of the body, and the server can put the
  /// id there.
  @protected
  T decode<T>(
    PuenteResponse response,
    T Function(Map<String, dynamic>) parse, {
    required String target,
    String? idempotencyKey,
    String? userId,
  }) {
    try {
      return parse(response.jsonObject);
    } on PuenteException {
      rethrow;
    } catch (e) {
      throw DecodeException(
        'could not decode a $target from the response body',
        target: target,
        cause: _withoutUserId(e, userId),
        requestId: response.requestId,
        idempotencyKey: idempotencyKey,
      );
    }
  }

  /// [cause], or its text without [userId] when the text names it.
  static Object _withoutUserId(Object cause, String? userId) {
    if (userId == null) return cause;
    final text = cause.toString();
    final shown = hideUserId(text, userId);
    return shown == text ? cause : _CauseText(shown);
  }

  /// [decode] for an envelope of the form `{"data": [ … ]}`.
  ///
  /// A non-list (or absent) `data` yields an empty list — that shape is a
  /// legitimate empty page. Only a malformed *element* is an error.
  @protected
  List<T> decodeList<T>(
    PuenteResponse response,
    T Function(Map<String, dynamic>) parse, {
    required String target,
  }) {
    final data = response.jsonObject['data'];
    if (data is! List) return const [];
    try {
      return data
          .whereType<Map<String, dynamic>>()
          .map(parse)
          .toList(growable: false);
    } on PuenteException {
      rethrow;
    } catch (e) {
      throw DecodeException(
        'could not decode a list of $target from the response body',
        target: target,
        cause: e,
        requestId: response.requestId,
      );
    }
  }

  /// Send [request] and assert a successful response. Translates
  /// non-2xx into typed exceptions before returning.
  ///
  /// When [request] acts for a person (it carries `X-Puente-User-Id`), the
  /// person's id is kept out of the request id of the response, and out of
  /// the message and the field errors of the exception. The server can
  /// repeat the id in any of them, and they are what an app writes to its
  /// log. An id that is only in the body or the query is not looked for.
  ///
  /// The code of the exception is never changed, and neither is its body:
  /// callers branch on the code to learn whether money moved.
  Future<PuenteResponse> request(PuenteRequest request) async {
    final userId = userIdOf(request);
    final response = _withQuietRequestId(await transport.send(request), userId);
    if (response.isSuccessful) return response;
    throw _exceptionFor(response, request.idempotencyKey, userId);
  }

  /// [response], with a request id that does not name [userId].
  static PuenteResponse _withQuietRequestId(
    PuenteResponse response,
    String? userId,
  ) {
    if (userId == null) return response;
    final id = response.requestId;
    if (id == null) return response;
    final shown = hideUserIdInRequestId(id, userId);
    if (shown == id) return response;
    // The header is read before the body's `request_id`.
    return PuenteResponse(
      statusCode: response.statusCode,
      headers: {...response.headers, 'x-request-id': shown},
      body: response.body,
    );
  }

  Exception _exceptionFor(
    PuenteResponse response,
    String? idempotencyKey,
    String? userId,
  ) {
    final body = response.jsonObject;
    // Error bodies come in more than one shape, and a proxy or a future
    // backend may send yet another: `{"error": "code: detail"}`,
    // `{"error": "<sentence>", "code": "<code>"}`, or a nested
    // `{"error": {"code": ..., "message": ...}}`. A cast such as
    // `body['message'] as String?` threw a raw TypeError on the nested
    // shape, which escaped the documented `on PuenteException` contract and
    // hid the server's refusal. Read every field defensively instead.
    final error = body['error'];
    final nested = error is Map ? error : const <Object?, Object?>{};
    final said = _stringOrNull(body['message']) ??
        _stringOrNull(error) ??
        _stringOrNull(nested['message']);
    // The SDK's own text for a silent answer names nobody: it stays as it is.
    final message =
        said == null ? 'HTTP ${response.statusCode}' : hideUserId(said, userId);
    // Backend `error` strings for money-critical rejections are stable
    // token-prefixed identifiers (`quote_expired`, `quote_already_used`,
    // `beneficiary_not_registered: …`, `insufficient_funds`, …). Strip
    // the trailing ": <detail>" so `ApiException.code` is the stable
    // machine-readable identifier callers can branch on. An explicit
    // top-level or nested `code` wins when the server sends one.
    final explicitCode =
        _stringOrNull(body['code']) ?? _stringOrNull(nested['code']);
    final rawCode = explicitCode ?? _stringOrNull(error);
    // The code is the server's own, always. The caller reads it to learn
    // whether money moved, so the person's id is never taken out of it.
    final code = rawCode == null
        ? null
        : (rawCode.contains(':')
            ? rawCode.substring(0, rawCode.indexOf(':'))
            : rawCode);
    final requestId = response.requestId;

    // Server-emitted quote_expired 409 maps to the same typed exception
    // the client-side createFromQuote guard raises — callers catch one
    // type regardless of which side detected the staleness.
    if (response.statusCode == 409 && code == 'quote_expired') {
      return StaleQuoteException(
        message,
        requestId: requestId,
        idempotencyKey: idempotencyKey,
      );
    }

    switch (response.statusCode) {
      case 401:
      case 403:
        return AuthException(
          message,
          statusCode: response.statusCode,
          code: code,
          body: body,
          requestId: requestId,
          idempotencyKey: idempotencyKey,
        );
      case 422:
        final raw = body['errors'] ?? body['field_errors'];
        final fieldErrors = <String, String>{};
        if (raw is Map) {
          raw.forEach((k, v) {
            if (k is String) {
              fieldErrors[k] = hideUserId(v?.toString() ?? '', userId);
            }
          });
        }
        return ValidationException(
          message,
          statusCode: response.statusCode,
          fieldErrors: fieldErrors,
          code: code,
          body: body,
          requestId: requestId,
          idempotencyKey: idempotencyKey,
        );
      case 429:
        final retryAfter = _parseRetryAfter(response.headers['retry-after']);
        return RateLimitException(
          message,
          statusCode: response.statusCode,
          retryAfter: retryAfter,
          code: code,
          body: body,
          requestId: requestId,
          idempotencyKey: idempotencyKey,
        );
      default:
        return ApiException(
          message,
          statusCode: response.statusCode,
          code: code,
          body: body,
          requestId: requestId,
          idempotencyKey: idempotencyKey,
        );
    }
  }

  static String? _stringOrNull(Object? value) =>
      value is String && value.isNotEmpty ? value : null;

  Duration? _parseRetryAfter(String? header) {
    if (header == null) return null;
    final seconds = int.tryParse(header.trim());
    if (seconds == null || seconds < 0) return null;
    return Duration(seconds: seconds);
  }
}

/// What a decode error said, with `***` in place of the person's id.
class _CauseText {
  const _CauseText(this.text);

  final String text;

  @override
  String toString() => text;
}
