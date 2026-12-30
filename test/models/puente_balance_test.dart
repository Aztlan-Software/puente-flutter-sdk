import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

Map<String, dynamic> _row({
  Object? currency = 'MXN',
  Object? minor = 44625,
  Object? decimals = 2,
}) =>
    <String, dynamic>{
      'currency': currency,
      'available_minor': minor,
      'decimals': decimals,
    };

void main() {
  group('PuenteBalance', () {
    test('reads a row', () {
      final balance = PuenteBalance.fromJson(_row());
      expect(balance.currencyCode, 'MXN');
      expect(balance.availableMinor, 44625);
      expect(balance.decimals, 2);
      expect(balance.currency, Currency.mxn);
      expect(balance.available, const Money.fromMinor(44625, Currency.mxn));
      expect(balance.isEmpty, isFalse);
      expect(
        balance,
        const PuenteBalance(
          currencyCode: 'MXN',
          availableMinor: 44625,
          decimals: 2,
        ),
      );
    });

    test('an emptied balance is a balance', () {
      final balance = PuenteBalance.fromJson(_row(minor: 0));
      expect(balance.isEmpty, isTrue);
      expect(balance.available, Money.zero(Currency.mxn));
    });

    test('each currency keeps its own minor unit', () {
      for (final currency in Currency.values) {
        final balance = PuenteBalance.fromJson(
          _row(currency: currency.code, decimals: currency.decimals),
        );
        expect(balance.available, Money.fromMinor(44625, currency));
      }
    });

    test('a currency this build does not know is kept, not dropped', () {
      final balance =
          PuenteBalance.fromJson(_row(currency: 'JPY', decimals: 0));
      expect(balance.currencyCode, 'JPY');
      expect(balance.availableMinor, 44625);
      expect(balance.decimals, 0);
      expect(balance.currency, isNull);
      expect(balance.available, isNull);
      expect(balance.isEmpty, isFalse);
    });

    test('a wrong minor unit is refused', () {
      expect(
        () => PuenteBalance.fromJson(_row(currency: 'USDC', decimals: 2)),
        throwsFormatException,
      );
      expect(
        () => PuenteBalance.fromJson(_row(decimals: 6)),
        throwsFormatException,
      );
    });

    test('a missing or malformed field is refused, never read as 0', () {
      for (final field in ['currency', 'available_minor', 'decimals']) {
        expect(
          () => PuenteBalance.fromJson(_row()..remove(field)),
          throwsFormatException,
          reason: 'no $field',
        );
      }
      for (final row in [
        _row(currency: ''),
        _row(currency: 7),
        _row(minor: '44625'),
        _row(minor: 446.25),
        _row(decimals: '2'),
        _row(currency: 'JPY', decimals: -1),
      ]) {
        expect(() => PuenteBalance.fromJson(row), throwsFormatException,
            reason: '$row');
      }
    });

    test('an amount below 0 is handed over as it came', () {
      final balance = PuenteBalance.fromJson(_row(minor: -44625));
      expect(balance.availableMinor, -44625);
      expect(balance.available, const Money.fromMinor(-44625, Currency.mxn));
      expect(balance.available!.isNegative, isTrue);
      expect(balance.isEmpty, isFalse);
      expect(PuenteBalance.fromJson(_row(minor: -1)).availableMinor, -1);
      // A currency this build does not know keeps its figure too.
      final yen =
          PuenteBalance.fromJson(_row(currency: 'JPY', minor: -1, decimals: 0));
      expect(yen.availableMinor, -1);
      expect(yen.available, isNull);
    });

    test('an amount below 0 is still held to the other rules', () {
      for (final row in [
        _row(minor: -446.25),
        _row(minor: '-44625'),
        _row(minor: -44625, decimals: 6),
      ]) {
        expect(() => PuenteBalance.fromJson(row), throwsFormatException,
            reason: '$row');
      }
    });
  });
}
