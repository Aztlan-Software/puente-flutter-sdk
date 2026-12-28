import 'puente_request.dart';

/// The user id that [request] acts for: the value of its
/// `X-Puente-User-Id` header, or `null`.
String? userIdOf(PuenteRequest request) {
  for (final header in request.headers.entries) {
    if (header.key.toLowerCase() == 'x-puente-user-id') return header.value;
  }
  return null;
}

/// [text] with the user id [userId] replaced by `***`.
///
/// For text that a person reads: the message of an error, a field error,
/// the cause of a decode error. A server, or a proxy on the way, can repeat
/// there the id of the person a call acts for. The SDK puts such text into
/// exceptions, and from there it goes into logs. The id can be the digits
/// of a phone number.
///
/// Only a whole id is replaced: one with no letter, digit or `_` right
/// before or after it. So a short id is not cut out of longer words. The id
/// in another case, or encoded, is not found.
///
/// Never for an error code: callers branch on a code, and it must stay as
/// the server sent it.
String hideUserId(String text, String? userId) {
  if (userId == null || userId.isEmpty) return text;
  StringBuffer? out;
  var copied = 0;
  var from = 0;
  while (true) {
    final at = text.indexOf(userId, from);
    if (at < 0) break;
    final end = at + userId.length;
    final whole = (at == 0 || !_inWord(text.codeUnitAt(at - 1))) &&
        (end == text.length || !_inWord(text.codeUnitAt(end)));
    if (whole) {
      (out ??= StringBuffer())
        ..write(text.substring(copied, at))
        ..write('***');
      copied = end;
      from = end;
    } else {
      from = at + 1;
    }
  }
  if (out == null) return text;
  out.write(text.substring(copied));
  return out.toString();
}

/// [requestId] with the user id [userId] replaced by `***`, wherever its
/// characters stand.
///
/// A request id is not a word and not a code, so the id is replaced inside
/// a longer word too: `req_<id>` becomes `req_***`. The id in another case,
/// or encoded, is not found.
String hideUserIdInRequestId(String requestId, String? userId) {
  if (userId == null || userId.isEmpty) return requestId;
  return requestId.replaceAll(userId, '***');
}

/// Whether [unit] is a letter, a digit or `_`, in ASCII.
bool _inWord(int unit) =>
    (unit >= 0x30 && unit <= 0x39) ||
    (unit >= 0x41 && unit <= 0x5a) ||
    (unit >= 0x61 && unit <= 0x7a) ||
    unit == 0x5f;
