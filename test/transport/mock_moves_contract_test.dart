import 'package:clock/clock.dart';
import 'package:puente_railway/puente_railway.dart';
import 'package:puente_railway/testing.dart';
import 'package:test/test.dart';

import '../support/move_contract.dart';

void main() {
  late MockTransport mock;

  setUp(() {
    mock = MockTransport(networkLatency: Duration.zero)
      ..creditBalance('ana', const Money.fromMinor(10000, Currency.usd));
  });

  tearDown(() => mock.close());

  test('the mock answers a move as the API does, word for word', () async {
    await checkMoveContract(
      (method, path, {headers = const {}, body, key}) =>
          mock.send(PuenteRequest(
        method: method,
        path: path,
        headers: headers,
        body: body,
        idempotencyKey: key,
      )),
      me: 'ana',
      other: 'luis',
      run: 'mock',
      // The mock reads the time from `package:clock`: three minutes on,
      // every quote priced before has ended.
      afterExpiry: <T>(call) => withClock(
        Clock(() => DateTime.now().add(const Duration(minutes: 3))),
        call,
      ),
    );
  });
}
