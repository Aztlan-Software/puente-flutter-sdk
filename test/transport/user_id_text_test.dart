import 'package:puente_railway/puente_railway.dart';
import 'package:puente_railway/src/transport/user_id_text.dart';
import 'package:test/test.dart';

void main() {
  group('hideUserId', () {
    test('a whole id is replaced, wherever it stands', () {
      const id = 'u12025550143';
      expect(hideUserId(id, id), '***');
      expect(hideUserId('user $id', id), 'user ***');
      expect(hideUserId('$id is blocked.', id), '*** is blocked.');
      expect(hideUserId('No account for $id.', id), 'No account for ***.');
      expect(hideUserId('user=$id&x=1', id), 'user=***&x=1');
      expect(hideUserId('/users/$id/balances', id), '/users/***/balances');
      expect(hideUserId('req-$id', id), 'req-***');
      expect(hideUserId('"$id"', id), '"***"');
      expect(hideUserId('+$id', id), '+***');
      expect(hideUserId('$id, $id and\n$id', id), '***, *** and\n***');
    });

    test('an id inside a longer word is left alone', () {
      expect(hideUserId('management', 'ana'), 'management');
      expect(hideUserId('HTTP 451', '1'), 'HTTP 451');
      expect(hideUserId('quote_expired', 'quote'), 'quote_expired');
      expect(hideUserId('u1u1', 'u1'), 'u1u1');
      expect(hideUserId('aaa', 'aa'), 'aaa');
      // But it is found next to such a word.
      expect(hideUserId('management said no to ana', 'ana'),
          'management said no to ***');
      expect(hideUserId('code 1 of 451', '1'), 'code *** of 451');
      expect(hideUserId('aa aaa aa', 'aa'), '*** aaa ***');
    });

    test('an id of marks only is found too', () {
      expect(hideUserId('user a.b-c.', 'a.b-c'), 'user ***.');
      expect(hideUserId('x -a- y', '-a-'), 'x *** y');
    });

    test('nothing to hide gives the same text back', () {
      const text = 'insufficient_funds';
      expect(identical(hideUserId(text, null), text), isTrue);
      expect(identical(hideUserId(text, ''), text), isTrue);
      expect(identical(hideUserId(text, 'u1'), text), isTrue);
      expect(hideUserId('', 'u1'), '');
      // Another case is another id.
      expect(hideUserId('user U1', 'u1'), 'user U1');
    });
  });

  group('hideUserIdInRequestId', () {
    test('the id is replaced wherever its characters stand', () {
      const id = 'u12025550143';
      expect(hideUserIdInRequestId(id, id), '***');
      expect(hideUserIdInRequestId('req-$id', id), 'req-***');
      // Inside a longer word too: a request id is not a word to read.
      expect(hideUserIdInRequestId('req_$id', id), 'req_***');
      expect(hideUserIdInRequestId('req_${id}_7', id), 'req_***_7');
      expect(hideUserIdInRequestId('r${id}x$id', id), 'r***x***');
      expect(hideUserIdInRequestId('a1b2-ana-c3', 'ana'), 'a1b2-***-c3');
      expect(hideUserIdInRequestId('banana', 'ana'), 'b***na');
    });

    test('nothing to hide gives the same text back', () {
      const text = 'req_7f3a';
      expect(identical(hideUserIdInRequestId(text, null), text), isTrue);
      expect(identical(hideUserIdInRequestId(text, ''), text), isTrue);
      expect(hideUserIdInRequestId(text, 'u1'), text);
      expect(hideUserIdInRequestId('', 'u1'), '');
      // Another case is another id.
      expect(hideUserIdInRequestId('req_U1', 'u1'), 'req_U1');
    });
  });

  group('userIdOf', () {
    PuenteRequest request(Map<String, String> headers) =>
        PuenteRequest(method: 'GET', path: '/x', headers: headers);

    test('reads the header, in any case', () {
      expect(userIdOf(request({'X-Puente-User-Id': 'u1'})), 'u1');
      expect(userIdOf(request({'x-puente-user-id': 'u1'})), 'u1');
    });

    test('is null when no person is named', () {
      expect(userIdOf(request(const {})), isNull);
      expect(userIdOf(request({'X-Request-Id': 'u1'})), isNull);
    });
  });
}
