import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../client/puente_config.dart';
import '../exceptions/api_exception.dart';
import '../exceptions/invalid_argument_exception.dart';
import '../exceptions/transport_exception.dart';
import '../observability/puente_observer.dart';
import 'puente_request.dart';
import 'puente_response.dart';
import 'puente_transport.dart';
import 'user_id_text.dart';

/// Transport that talks to a real Puente Railway server over HTTPS.
///
/// Adds:
/// * `Authorization: Bearer <token>` — resolved fresh from
///   [PuenteConfig.tokenProvider] on **every attempt** when configured
///   (mobile-safe short-lived session tokens), otherwise the static
///   [PuenteConfig.apiKey] (server-side `sk_` keys only; omitted when
///   empty in mock mode). In an app, the token is the signed-in user's
///   own ID token; under the API contract such a request acts only for
///   that user.
/// * `Content-Type` + `Accept` (`application/json`).
/// * `User-Agent` + `X-SDK-Version` (from [PuenteConfig.userAgent]).
/// * `X-Puente-Merchant-Id` when [PuenteConfig.merchantId] is set.
/// * `Idempotency-Key` when the [PuenteRequest] carries one.
///
/// Handles:
/// * Exponential backoff with jitter on retryable status codes (429,
///   500–599) and transport errors. A request with `autoRetry: false` is
///   sent once: a move between balances, and a change that lets a card pay
///   again.
/// * `Retry-After` header — server-recommended wait wins when present.
/// * Distinct [TransportException] (no response) vs [PuenteResponse]
///   with a non-2xx status (server answered).
/// * Redirects are never followed (see [_sendOnce]), so credentials never
///   travel to a host the caller did not name. On the Dart VM a 3xx is
///   returned as-is; on the web the browser fails the request and the SDK
///   throws a [TransportException] without retrying.
/// * A timed-out attempt is aborted, releasing its connection.
/// * A [TransportException] never names the request's path or query.
/// * An observer sees `***` in place of a URL's user id (the segment after
///   `/users/`, a `user_id` in the query), which can be the digits of a phone
///   number. The same goes for a request id in which the server repeats the
///   id of the `X-Puente-User-Id` header.
///
/// Does NOT translate non-2xx into typed exceptions. That's the resource
/// layer's job; transport just delivers bytes.
class HttpTransport implements PuenteTransport {
  /// Build a real HTTP transport.
  HttpTransport({
    required this.config,
    PuenteObserver? observer,
    http.Client? inner,
    math.Random? random,
  })  : _client = inner ?? http.Client(),
        _observer = observer ?? const PuenteObserver.silent(),
        _random = random ?? math.Random();

  /// SDK config (base URL, headers, retry policy).
  final PuenteConfig config;

  final http.Client _client;
  final PuenteObserver _observer;
  final math.Random _random;

  @override
  Future<PuenteResponse> send(PuenteRequest request) async {
    final url = _buildUri(request);
    final observedUrl = _maskUserId(url);

    var attempt = 0;
    while (true) {
      attempt += 1;
      // Re-merged per attempt: a tokenProvider mints a fresh short-lived
      // token for every try, so a retry never replays an expired bearer.
      // A tokenProvider failure must not escape as a raw exception (the
      // SDK's contract is that transport errors surface as
      // TransportException) — wrap and rethrow.
      final Map<String, String> mergedHeaders;
      try {
        mergedHeaders = await _mergeHeaders(request);
      } catch (e) {
        // A tokenProvider failure must not escape as a raw exception:
        // the SDK's contract is that transport-time failures surface as
        // TransportException so callers only need one catch site. Only the
        // error's type is kept: a provider's message can quote the token it
        // failed to refresh, and this exception ends up in logs.
        throw TransportException(
          'tokenProvider failed (${e.runtimeType})',
          cause: _TokenProviderFailure(e.runtimeType),
          idempotencyKey: request.idempotencyKey,
        );
      }
      final started = clock.now();

      _observer.onRequest(PuenteRequestEvent(
        method: request.method,
        url: observedUrl,
        headers: _maskSensitive(mergedHeaders),
        attempt: attempt,
        idempotencyKey: request.idempotencyKey,
      ));

      PuenteResponse? response;
      Object? transportError;
      StackTrace? transportStack;

      try {
        final httpResponse = await _sendOnce(request, url, mergedHeaders);
        response = PuenteResponse(
          statusCode: httpResponse.statusCode,
          headers: _lowercaseKeys(httpResponse.headers),
          body: httpResponse.body,
        );
      } on TimeoutException catch (e, s) {
        transportError = e;
        transportStack = s;
      } on http.ClientException catch (e, s) {
        transportError = e;
        transportStack = s;
      } catch (e, s) {
        transportError = e;
        transportStack = s;
      }

      if (response != null) {
        // A server can repeat the person's id in its request id.
        final requestId = response.requestId;
        _observer.onResponse(PuenteResponseEvent(
          method: request.method,
          url: observedUrl,
          statusCode: response.statusCode,
          requestId: requestId == null
              ? null
              : hideUserIdInRequestId(requestId, userIdOf(request)),
          elapsed: clock.now().difference(started),
          attempt: attempt,
        ));
      }

      // Decide whether to retry.
      final retryable = transportError != null
          ? retriesTransportError(transportError, isWeb: _isWeb)
          : _isRetryableStatus(response?.statusCode);
      final shouldRetry =
          request.autoRetry && attempt <= config.maxRetries && retryable;
      if (!shouldRetry) {
        if (response != null) return response;
        // Out of retries on a transport error — translate now.
        final stack = transportStack ?? StackTrace.current;
        // The wrapped error is rebuilt without the request's path and
        // query: package:http prints the full URL, and SDK URLs can hold a
        // CLABE or a user id. Only the method and host stay.
        final cause = redactTransportCause(
          transportError ?? const _UnknownTransportError(),
          url,
        );
        final where = '${request.method.toUpperCase()} ${_hostOf(url)}';
        final browserRefusal = _isWeb && transportError is http.ClientException;
        // Echo the idempotency key back. This is the ambiguous-outcome
        // case: the request may have taken effect server-side even
        // though we never saw a response. Without the key the caller can
        // only retry with a freshly minted one, which the server reads as a
        // second, distinct operation — a double-send.
        final ex = TransportException(
          browserRefusal
              ? 'HTTP transport failed ($where): the browser refused or '
                  'could not complete the request. On the web a redirect, a '
                  'CORS refusal and a network failure look the same, so it '
                  'was not retried: $cause'
              : 'HTTP transport failed after $attempt '
                  'attempt${attempt == 1 ? '' : 's'} ($where): $cause',
          cause: cause,
          idempotencyKey: request.idempotencyKey,
        );
        _observer.onError(PuenteErrorEvent(
          method: request.method,
          url: observedUrl,
          error: ex,
          stackTrace: stack,
        ));
        throw ex;
      }

      // Compute backoff and notify observer.
      final delay = _backoff(
        attempt: attempt,
        retryAfterHeader: response?.headers['retry-after'],
      );
      _observer.onRetry(PuenteRetryEvent(
        method: request.method,
        url: observedUrl,
        reason: response != null
            ? 'status ${response.statusCode}'
            : 'transport ${transportError.runtimeType}',
        delay: delay,
        attempt: attempt,
      ));
      await Future<void>.delayed(delay);
    }
  }

  /// True when compiled for the web (dart2js, dart2wasm, DDC), where
  /// `package:http` sends through the browser's `fetch`.
  static const bool _isWeb = bool.fromEnvironment('dart.library.js_interop');

  /// Whether a failed attempt that got no response may be sent again.
  ///
  /// A timeout (the SDK's own [TimeoutException]) is retried everywhere.
  /// On the Dart VM, a connection-level failure is retried too. On the web
  /// a [http.ClientException] from `fetch` is not: the browser reports a
  /// refused redirect (see [_sendOnce]), a CORS refusal and a network
  /// failure with the same opaque error, and re-sending would repeat a
  /// request because of a redirect. The caller gets a [TransportException]
  /// at once and can retry with its `idempotencyKey`.
  @visibleForTesting
  static bool retriesTransportError(Object error, {required bool isWeb}) {
    if (error is TimeoutException) return true;
    if (isWeb && error is http.ClientException) return false;
    return true;
  }

  /// Send one attempt, never following a redirect.
  ///
  /// `package:http` follows redirects by default, and `dart:io` copies the
  /// request headers, `Authorization` included, onto the redirected
  /// request. A 3xx from anything between the app and the API (a
  /// misconfigured proxy, a captive portal, a hijacked DNS name) could then
  /// walk the user's token or a merchant key to another host. The Puente
  /// API does not answer with a redirect, so:
  ///
  /// * On the Dart VM (Flutter on iOS and Android, servers, CLIs) the 3xx
  ///   comes back as-is: the resource layer turns it into an
  ///   [ApiException], and it is not retried.
  /// * On the web, `package:http` maps `followRedirects = false` to
  ///   `fetch(redirect: 'error')`. The browser does not follow the
  ///   redirect and does not show the 3xx to the page; the request fails
  ///   with an opaque error. The SDK surfaces that as a
  ///   [TransportException] and does not retry it (see
  ///   [retriesTransportError]). Following instead would re-send the
  ///   request, body included for a 307 or 308, to the new location with
  ///   every custom header but `Authorization`.
  ///
  /// Each attempt builds a fresh [http.AbortableRequest]. When
  /// [PuenteConfig.timeout] passes, the attempt is aborted, so the
  /// connection and the partly read body are released instead of being
  /// read in the background after the caller has moved on. The SDK's own
  /// timer stays as a backstop for an injected client that ignores the
  /// abort.
  Future<http.Response> _sendOnce(
    PuenteRequest request,
    Uri url,
    Map<String, String> headers,
  ) async {
    final method = request.method.toUpperCase();
    final abort = Completer<void>();
    final http.Request req;
    switch (method) {
      case 'GET':
      case 'DELETE':
      case 'HEAD':
        req = http.AbortableRequest(method, url, abortTrigger: abort.future);
        req.headers.addAll(headers);
      case 'POST':
      case 'PUT':
      case 'PATCH':
        req = http.AbortableRequest(method, url, abortTrigger: abort.future);
        req.headers.addAll(headers);
        // Same body handling as `http.Client.post(body: String)`.
        req.body = request.encodedBody();
      default:
        throw InvalidArgumentException(
          'unsupported HTTP method',
          parameter: 'method',
          value: method,
        );
    }
    req
      ..followRedirects = false
      ..maxRedirects = 0;
    Future<http.Response> attempt() async =>
        http.Response.fromStream(await _client.send(req));
    return attempt().timeout(config.timeout, onTimeout: () {
      // Abort first, so the client drops the socket and the buffer; the
      // abort error that follows on the abandoned future is ignored.
      if (!abort.isCompleted) abort.complete();
      throw TimeoutException(
        'no complete response within the configured timeout',
        config.timeout,
      );
    });
  }

  static String _hostOf(Uri url) =>
      url.hasPort ? '${url.host}:${url.port}' : url.host;

  /// Rebuild [error] so that nothing in it names the request's path or
  /// query, which can carry a CLABE, a user id or other personal data.
  ///
  /// A [http.ClientException] stays a [http.ClientException] (its `uri`
  /// keeps only scheme, host and port), a [TimeoutException] is kept as is
  /// (the SDK wrote its message), and anything else becomes an opaque
  /// error that names its type and its redacted text.
  @visibleForTesting
  static Object redactTransportCause(Object error, Uri url) {
    if (error is TimeoutException) return error;
    if (error is _TokenProviderFailure || error is _UnknownTransportError) {
      return error;
    }
    if (error is http.ClientException) {
      return _RedactedClientException(
        redactUrlText(error.message, url),
        _originOnly(url),
      );
    }
    return _RedactedTransportError(
      error.runtimeType.toString(),
      redactUrlText(error.toString(), url),
    );
  }

  static Uri _originOnly(Uri url) => Uri(
        scheme: url.scheme,
        host: url.host,
        port: url.hasPort ? url.port : null,
        path: '/…',
      );

  /// Remove every trace of [url]'s path segments and query from [text].
  @visibleForTesting
  static String redactUrlText(String text, Uri url) {
    final pieces = <String>{
      url.toString(),
      url.replace(query: '').toString(),
      url.path,
      if (url.hasQuery) url.query,
      for (final s in url.pathSegments) ...[s, Uri.encodeComponent(s)],
      for (final e in url.queryParametersAll.entries)
        for (final v in e.value) ...[v, Uri.encodeQueryComponent(v)],
    }
      // A one- or two-character piece ("v1", "/") carries no personal data
      // and would shred unrelated words.
      ..removeWhere((p) => p.length < 3);
    // Longest first, so a full URL goes before the segments inside it.
    final ordered = pieces.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    var out = text;
    for (final p in ordered) {
      out = out.replaceAll(p, '…');
    }
    return out;
  }

  Uri _buildUri(PuenteRequest request) {
    final base = config.baseUrl;
    final path =
        request.path.startsWith('/') ? request.path : '/${request.path}';
    final basePath = base.path.endsWith('/')
        ? base.path.substring(0, base.path.length - 1)
        : base.path;
    final url = base.replace(
      path: '$basePath$path',
      queryParameters: request.query.isEmpty ? null : request.query,
    );
    return url;
  }

  /// [url] with the segment after `users`, and a `user_id` in the query,
  /// hidden.
  static Uri _maskUserId(Uri url) {
    var masked = url;
    final segments = url.pathSegments;
    if (segments.contains('users')) {
      masked = masked.replace(pathSegments: [
        for (var i = 0; i < segments.length; i++)
          i > 0 && segments[i - 1] == 'users' ? '***' : segments[i],
      ]);
    }
    final query = url.queryParameters;
    if (query.containsKey('user_id')) {
      masked = masked.replace(queryParameters: {...query, 'user_id': '***'});
    }
    return masked;
  }

  Future<Map<String, String>> _mergeHeaders(PuenteRequest request) async {
    final out = <String, String>{
      'Accept': 'application/json',
      'User-Agent': config.userAgent,
      'X-SDK-Version': packageVersion,
    };
    if (request.body != null) out['Content-Type'] = 'application/json';
    final tokenProvider = config.tokenProvider;
    if (tokenProvider != null) {
      // Mobile-safe path: a fresh user-session token per request. Errors
      // from the provider propagate to the caller — auth can't be
      // silently skipped.
      out['Authorization'] = 'Bearer ${await tokenProvider()}';
    } else if (config.apiKey.isNotEmpty) {
      out['Authorization'] = 'Bearer ${config.apiKey}';
    }
    if (config.merchantId != null && config.merchantId!.isNotEmpty) {
      out['X-Puente-Merchant-Id'] = config.merchantId!;
    }
    if (request.idempotencyKey != null) {
      out['Idempotency-Key'] = request.idempotencyKey!;
    }
    // Caller-supplied headers win — let merchants override anything for
    // testing without modifying the SDK.
    out.addAll(request.headers);
    return out;
  }

  Map<String, String> _maskSensitive(Map<String, String> headers) {
    final masked = <String, String>{};
    headers.forEach((k, v) {
      final lower = k.toLowerCase();
      if (lower == 'authorization') {
        masked[k] = _maskCredential(v);
      } else if (lower == 'idempotency-key') {
        masked[k] = _maskCorrelator(v);
      } else if (lower == 'x-puente-user-id') {
        // It can be the digits of a phone number.
        masked[k] = '***';
      } else {
        masked[k] = v;
      }
    });
    return masked;
  }

  /// Mask a credential so **no byte of the secret** reaches an observer.
  ///
  /// Observers commonly forward to Sentry or a log aggregator, so anything
  /// emitted here should be assumed to be retained. The previous masking
  /// kept the last four characters of the bearer value; that is a real (if
  /// small) leak of key material into a lower-trust sink for zero
  /// operational benefit — `Idempotency-Key` and `X-Request-Id` are the
  /// correlators, not the credential. The scheme is preserved because it
  /// distinguishes a missing header from a malformed one.
  String _maskCredential(String v) {
    final space = v.indexOf(' ');
    if (space > 0) return '${v.substring(0, space)} ***';
    return '***';
  }

  /// An idempotency key is a correlator, not a secret — keep enough of it
  /// to line a log line up with a server-side record.
  String _maskCorrelator(String v) {
    if (v.length <= 8) return '***';
    return '${v.substring(0, 4)}…${v.substring(v.length - 4)}';
  }

  Map<String, String> _lowercaseKeys(Map<String, String> headers) {
    final out = <String, String>{};
    headers.forEach((k, v) => out[k.toLowerCase()] = v);
    return out;
  }

  bool _isRetryableStatus(int? status) {
    if (status == null) return false;
    if (status == 429) return true;
    if (status >= 500 && status < 600) return true;
    return false;
  }

  Duration _backoff({required int attempt, String? retryAfterHeader}) {
    // Server-recommended wait wins.
    final fromHeader = _parseRetryAfter(retryAfterHeader);
    if (fromHeader != null) {
      return _capDelay(fromHeader);
    }
    final base = config.baseRetryDelay.inMilliseconds;
    final exp = base * math.pow(2, attempt - 1);
    final jitter = (_random.nextDouble() - 0.5) * 2 * base / 4;
    final ms = (exp + jitter).clamp(0, 1 << 30).toInt();
    return _capDelay(Duration(milliseconds: ms));
  }

  Duration _capDelay(Duration d) =>
      d > config.maxRetryDelay ? config.maxRetryDelay : d;

  Duration? _parseRetryAfter(String? header) {
    if (header == null) return null;
    final seconds = int.tryParse(header.trim());
    if (seconds != null && seconds >= 0) {
      return Duration(seconds: seconds);
    }
    // RFC 9110 also allows an HTTP-date. We'll parse later if needed.
    return null;
  }

  @override
  void close() => _client.close();
}

/// Sentinel for the rare case where retry loop exits with no recorded
/// error.
class _UnknownTransportError implements Exception {
  const _UnknownTransportError();

  @override
  String toString() => 'unknown transport error';
}

/// Cause of a [TransportException] raised when the tokenProvider threw.
/// Names the error type only; the original message may hold a token.
class _TokenProviderFailure implements Exception {
  const _TokenProviderFailure(this.errorType);

  final Type errorType;

  @override
  String toString() => 'tokenProvider threw $errorType';
}

/// A [http.ClientException] whose message and [uri] no longer name the
/// request's path or query (see [HttpTransport.redactTransportCause]).
class _RedactedClientException extends http.ClientException {
  _RedactedClientException(super.message, super.uri);
}

/// Any other transport-time error, reduced to its type and redacted text.
class _RedactedTransportError implements Exception {
  const _RedactedTransportError(this.errorType, this.text);

  final String errorType;
  final String text;

  @override
  String toString() => text.startsWith(errorType) ? text : '$errorType: $text';
}
