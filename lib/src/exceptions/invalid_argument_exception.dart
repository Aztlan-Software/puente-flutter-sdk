import 'puente_exception.dart';

/// A client-side argument guard rejected a value **before** it reached the
/// wire.
///
/// Distinct from [ValidationException] (HTTP 422 — the *server* rejected a
/// payload): nothing was sent when this is thrown, so no money moved and no
/// idempotency key was consumed. Retrying with the same argument will always
/// fail; fix the input instead.
///
/// The SDK raises this for arguments that are unsafe to place on the wire —
/// most importantly path identifiers containing separators or dot segments,
/// which would silently redirect an authenticated request to a different
/// endpoint (see `ResourceBase.pathSegment`).
class InvalidArgumentException extends PuenteException {
  /// Name of the offending parameter (`'clabe'`, `'id'`, …).
  final String parameter;

  /// The rejected value, kept for debugging. It is caller input (usually a
  /// path identifier), so it is not part of [toString].
  final String value;

  /// Build an [InvalidArgumentException].
  const InvalidArgumentException(
    super.message, {
    required this.parameter,
    required this.value,
  });

  /// Leaves [value] out: a rejected identifier can be personal data or a
  /// credential pasted into the wrong field, and this string ends up in
  /// logs. Read [value] directly when debugging.
  @override
  String toString() => 'InvalidArgumentException($parameter): $message';
}
