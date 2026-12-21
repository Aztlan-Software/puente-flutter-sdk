import 'puente_exception.dart';

/// The HTTP request never completed — timeout, DNS failure, TLS handshake
/// error, dropped connection.
///
/// Distinct from [ApiException] (which means the server answered with a
/// status code we didn't like). [TransportException] is the "we never heard
/// back" case — UX should distinguish "the server is unreachable" from
/// "the server said no."
///
/// [cause] describes the underlying error for debugging; never compare
/// against it for branching logic.
///
/// Neither [message], [cause] nor [toString] names the request's path
/// segments or query values (a CLABE, a user id): they keep the HTTP
/// method and the host only.
class TransportException extends PuenteException {
  /// Underlying error if available, with the request URL redacted: a
  /// `TimeoutException`, a `ClientException` whose `uri` keeps only the
  /// scheme, host and port, or an opaque error naming the original type.
  final Object? cause;

  /// Build a [TransportException].
  const TransportException(
    super.message, {
    this.cause,
    super.requestId,
    super.idempotencyKey,
  });

  @override
  String toString() => 'TransportException: $message'
      '${cause == null ? '' : ' (cause: $cause)'}';
}
