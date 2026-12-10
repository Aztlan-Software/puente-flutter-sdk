@TestOn('vm')
library;

import 'dart:math';

import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

/// The 64-bit [Money] edges from the second security wave. They need
/// integer literals past 2^53, which JavaScript cannot represent, so they
/// run on the Dart VM only; `wave2_webhook_money_test.dart` covers the
/// web's 2^53 boundary on both platforms.

final _int64Max = BigInt.parse('9223372036854775807');
final _int64Min = BigInt.parse('-9223372036854775808');

bool _fitsInt64(BigInt v) => v >= _int64Min && v <= _int64Max;

void main() {
  group('Money: 64-bit edges (VM)', () {
    const usd = Currency.usd;

    test('int64 edges on add, sub and negate', () {
      const max = 9223372036854775807;
      const min = -9223372036854775807 - 1;
      const mx = Money.fromMinor(max, usd);
      const mn = Money.fromMinor(min, usd);
      const one = Money.fromMinor(1, usd);
      final zero = Money.zero(usd);
      expect(() => mx + one, throwsRangeError);
      expect(() => mn - one, throwsRangeError);
      expect(() => mx - const Money.fromMinor(-1, usd), throwsRangeError);
      expect(() => mn + const Money.fromMinor(-1, usd), throwsRangeError);
      expect(() => zero - mn, throwsRangeError);
      expect(() => -mn, throwsRangeError);
      expect((mx + zero).minorUnits, max);
      expect((mn + zero).minorUnits, min);
      expect((mn - zero).minorUnits, min);
      expect((mx + mn).minorUnits, -1);
      expect((-mx).minorUnits, -max);
      expect((zero - mx).minorUnits, -max);
      expect((-zero).minorUnits, 0);
      expect(() => Money.major(max ~/ 100 + 1, usd), throwsRangeError);
      expect(Money.major(max ~/ 100, usd).minorUnits, max ~/ 100 * 100);
      expect(() => Money.major(-(max ~/ 100) - 1, usd), throwsRangeError);
    });

    test('2^63 as a decimal string is refused, not wrapped', () {
      for (final s in [
        '9223372036854775808',
        '92233720368547758.08',
        '-92233720368547758.09',
        '99999999999999999999999',
        '9223372036854775807',
      ]) {
        expect(
          () => Money.fromDecimal(s, usd),
          throwsA(anyOf(isA<RangeError>(), isA<FormatException>())),
          reason: s,
        );
      }
      expect(Money.fromDecimal('92233720368547758.07', usd).minorUnits,
          9223372036854775807);
    });

    test('property: add/sub match BigInt or throw RangeError, and round-trip',
        () {
      final rnd = Random(20261210);
      int any64() {
        // Mix full-range values with values near the edges and near zero.
        switch (rnd.nextInt(4)) {
          case 0:
            return rnd.nextInt(1000) - 500;
          case 1:
            return 9223372036854775807 - rnd.nextInt(1000);
          case 2:
            return -9223372036854775807 - 1 + rnd.nextInt(1000);
          default:
            final hi = rnd.nextInt(1 << 32);
            final lo = rnd.nextInt(1 << 32);
            return (hi << 32) | lo; // any bit pattern, sign included
        }
      }

      for (var i = 0; i < 20000; i++) {
        final a = any64();
        final b = any64();
        final ma = Money.fromMinor(a, Currency.mxn);
        final mb = Money.fromMinor(b, Currency.mxn);
        final sum = BigInt.from(a) + BigInt.from(b);
        final diff = BigInt.from(a) - BigInt.from(b);
        if (_fitsInt64(sum)) {
          final s = ma + mb;
          expect(s.minorUnits.toString(), sum.toString());
          expect((s - mb).minorUnits, a, reason: 'round-trip $a $b');
        } else {
          expect(() => ma + mb, throwsRangeError, reason: '$a + $b');
        }
        if (_fitsInt64(diff)) {
          final d = ma - mb;
          expect(d.minorUnits.toString(), diff.toString());
          expect((d + mb).minorUnits, a, reason: 'round-trip $a $b');
        } else {
          expect(() => ma - mb, throwsRangeError, reason: '$a - $b');
        }
      }
    });

    test('fromJson decodes the int64 edges exactly', () {
      expect(
        Money.fromJson(<String, dynamic>{
          'amount': 9223372036854775807,
          'currency': 'USD',
        }).minorUnits,
        9223372036854775807,
      );
      expect(
        Money.fromJson(<String, dynamic>{
          'amount': -9223372036854775807 - 1,
          'currency': 'USD',
        }).minorUnits,
        -9223372036854775807 - 1,
      );
    });
  });
}
