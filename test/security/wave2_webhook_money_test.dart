import 'dart:convert';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:puente_railway/puente_railway.dart';
import 'package:puente_railway/server.dart';
import 'package:test/test.dart';

/// Second security wave (2026-12-10): webhook verifier and Money edges the
/// first wave did not pin. Tests marked with an SW id failed before the
/// matching fix.

final _int64Max = BigInt.parse('9223372036854775807');
final _int64Min = BigInt.parse('-9223372036854775808');

bool _fitsInt64(BigInt v) => v >= _int64Min && v <= _int64Max;

void main() {
  // -----------------------------------------------------------------------
  group('webhook verifier: timestamps, header variants, bodies', () {
    // A per-run secret: nothing here may look like a committed credential.
    final secret =
        'whsec_${List.generate(16, (_) => Random.secure().nextInt(16).toRadixString(16)).join()}';
    final verifier = WebhookVerifier(secret: secret);
    final now = DateTime.parse('2026-12-10T12:00:00Z');
    final nowS = now.millisecondsSinceEpoch ~/ 1000;
    const payload =
        '{"type":"transfer.settled","data":{"id":"tx_1","amount":100},"created_at":"2026-12-10T12:00:00Z"}';

    String hmacHex(String body) =>
        Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(body)).toString();
    String sigFor(int ts, [String body = payload]) => hmacHex('$ts.$body');

    Matcher reason(WebhookFailureReason r) =>
        throwsA(isA<WebhookException>().having((e) => e.reason, 'reason', r));

    void at(DateTime t, void Function() body) =>
        withClock(Clock.fixed(t), body);

    test('tolerance edges: exactly at the edge passes, one second past fails',
        () {
      at(now, () {
        final tol = verifier.tolerance.inSeconds;
        for (final ts in [nowS - tol, nowS + tol, nowS]) {
          expect(
            () => verifier.constructEvent(
                payload: payload, signature: 't=$ts,v1=${sigFor(ts)}'),
            returnsNormally,
            reason: 'ts offset ${ts - nowS}',
          );
        }
        for (final ts in [nowS - tol - 1, nowS + tol + 1, 0, nowS + 86400]) {
          expect(
            () => verifier.constructEvent(
                payload: payload, signature: 't=$ts,v1=${sigFor(ts)}'),
            reason(WebhookFailureReason.staleTimestamp),
            reason: 'ts offset ${ts - nowS}',
          );
        }
      });
    });

    test('replay: the same delivery is refused once the window has passed', () {
      final header = 't=$nowS,v1=${sigFor(nowS)}';
      at(now, () {
        verifier.constructEvent(payload: payload, signature: header);
      });
      at(now.add(verifier.tolerance + const Duration(seconds: 1)), () {
        expect(
          () => verifier.constructEvent(payload: payload, signature: header),
          reason(WebhookFailureReason.staleTimestamp),
        );
      });
    });

    test('a valid signature cannot be moved onto another timestamp', () {
      at(now, () {
        final oldTs = nowS - 3600;
        expect(
          () => verifier.constructEvent(
              payload: payload, signature: 't=$nowS,v1=${sigFor(oldTs)}'),
          reason(WebhookFailureReason.signatureMismatch),
        );
      });
    });

    test('header variants', () {
      at(now, () {
        final good = sigFor(nowS);
        // Accepted: upper-case hex, spaces around the comma, unknown extra
        // schemes, the parts in either order.
        for (final h in [
          't=$nowS,v1=${good.toUpperCase()}',
          't=$nowS, v1=$good',
          ' t=$nowS ,  v1=$good ',
          'v1=$good,t=$nowS',
          't=$nowS,v1=$good,v0=deadbeef',
        ]) {
          expect(
            () => verifier.constructEvent(payload: payload, signature: h),
            returnsNormally,
            reason: h,
          );
        }
        // Refused: spaces around '=', upper-case keys, other prefixes,
        // empty values, a lone part.
        for (final h in [
          't = $nowS,v1 = $good',
          't=$nowS,v1 =$good',
          'T=$nowS,V1=$good',
          't=$nowS,v2=$good',
          't=$nowS,sha256=$good',
          't=,v1=$good',
          't=$nowS,v1=',
          't=$nowS',
          'v1=$good',
          ',',
          '=',
          '   ',
          '',
        ]) {
          expect(
            () => verifier.constructEvent(payload: payload, signature: h),
            throwsA(isA<WebhookException>()),
            reason: '"$h"',
          );
        }
      });
    });

    test('several v1 values: only the last counts (no any-of acceptance)', () {
      at(now, () {
        final good = sigFor(nowS);
        final bad = '0' * 64;
        expect(
          () => verifier.constructEvent(
              payload: payload, signature: 't=$nowS,v1=$bad,v1=$good'),
          returnsNormally,
        );
        expect(
          () => verifier.constructEvent(
              payload: payload, signature: 't=$nowS,v1=$good,v1=$bad'),
          reason(WebhookFailureReason.signatureMismatch),
        );
      });
    });

    test('duplicated t= cannot split freshness from the signed timestamp', () {
      at(now, () {
        final oldTs = nowS - 3600;
        // Fresh t first, old t last, signature over the old t: the last t
        // is used for both checks, so it is stale.
        expect(
          () => verifier.constructEvent(
              payload: payload,
              signature: 't=$nowS,t=$oldTs,v1=${sigFor(oldTs)}'),
          reason(WebhookFailureReason.staleTimestamp),
        );
        // Old t first, fresh t last, signature over the old t: mismatch.
        expect(
          () => verifier.constructEvent(
              payload: payload,
              signature: 't=$oldTs,t=$nowS,v1=${sigFor(oldTs)}'),
          reason(WebhookFailureReason.signatureMismatch),
        );
      });
    });

    test('a re-serialised body (key order, whitespace) fails', () {
      at(now, () {
        final header = 't=$nowS,v1=${sigFor(nowS)}';
        final decoded = jsonDecode(payload) as Map<String, dynamic>;
        final reordered = jsonEncode(<String, dynamic>{
          for (final k in decoded.keys.toList().reversed) k: decoded[k],
        });
        final pretty = const JsonEncoder.withIndent('  ').convert(decoded);
        for (final body in [
          reordered,
          pretty,
          jsonEncode(decoded).replaceAll(',', ', '),
          '$payload\n',
          ' $payload',
          payload.replaceAll('100', '100.0'),
        ]) {
          expect(body, isNot(payload));
          expect(
            () => verifier.constructEvent(payload: body, signature: header),
            reason(WebhookFailureReason.signatureMismatch),
            reason: body,
          );
        }
      });
    });

    test(
        'equal-length wrong signatures fail whether the first or last byte '
        'differs (and the compare has no early exit)', () {
      at(now, () {
        final good = sigFor(nowS);
        String flip(String hex, int nibble) {
          final c = int.parse(hex[nibble], radix: 16) ^ 0x1;
          return hex.replaceRange(nibble, nibble + 1, c.toRadixString(16));
        }

        for (final wrong in [
          flip(good, 0),
          flip(good, 1),
          flip(good, good.length - 1),
          flip(good, good.length ~/ 2),
        ]) {
          expect(wrong.length, good.length);
          expect(
            () => verifier.constructEvent(
                payload: payload, signature: 't=$nowS,v1=$wrong'),
            reason(WebhookFailureReason.signatureMismatch),
          );
        }
      });
    });

    test(
        'an empty or whitespace-only secret is refused before any HMAC '
        '(SW-04)', () {
      at(now, () {
        for (final s in ['', ' ', '\t', '\n', '  \r\n ']) {
          final v = WebhookVerifier(secret: s);
          // Signed with the same (blank) secret: it must still be refused.
          final sig = Hmac(sha256, utf8.encode(s))
              .convert(utf8.encode('$nowS.$payload'))
              .toString();
          expect(
            () => v.constructEvent(
                payload: payload, signature: 't=$nowS,v1=$sig'),
            reason(WebhookFailureReason.misconfigured),
            reason: jsonEncode(s),
          );
        }
      });
    });

    test('no failure message echoes the secret or the expected digest', () {
      at(now, () {
        final expected = sigFor(nowS);
        for (final h in [
          't=$nowS,v1=${'ab' * 32}',
          't=${nowS - 9999},v1=$expected',
          't=$nowS,v1=zz',
        ]) {
          try {
            verifier.constructEvent(payload: payload, signature: h);
            fail('expected a WebhookException for $h');
          } on WebhookException catch (e) {
            expect(e.toString(), isNot(contains(secret)));
            expect(e.toString().toLowerCase(), isNot(contains(expected)));
          }
        }
      });
    });
  });

  // -----------------------------------------------------------------------
  group('Money: parser and arithmetic edges', () {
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

    test('negative, zero and fractional-minor inputs', () {
      expect(Money.fromDecimal('-0', usd).minorUnits, 0);
      expect(Money.fromDecimal('-0.00', usd).isNegative, isFalse);
      expect(Money.fromDecimal('0', usd).isZero, isTrue);
      expect(Money.fromDecimal('-1.5', usd).minorUnits, -150);
      // Sub-minor digits are truncated toward zero (documented behaviour;
      // see the owner decision in the wave-2 report).
      expect(Money.fromDecimal('0.009', usd).minorUnits, 0);
      expect(Money.fromDecimal('-0.019', usd).minorUnits, -1);
      expect(Money.fromDecimal('1.', usd).minorUnits, 100);
      expect(Money.fromDecimal('+5', usd).minorUnits, 500);
      expect(Money.fromDecimal(' 12 ', usd).minorUnits, 1200);
    });

    test('foreign number syntaxes are FormatExceptions', () {
      for (final s in [
        '1e3',
        '1E3',
        '1,000.00',
        '1.000,00',
        '1 000',
        '1_000',
        '0x10',
        '0b1',
        'NaN',
        'nan',
        'Infinity',
        '-Infinity',
        '∞',
        '.5',
        '-.5',
        '-',
        '+',
        '+-1',
        '--1',
        '1..2',
        '1.2.3',
        '\$5',
        '5 USD',
        '١٢', // Arabic-Indic digits
        '１２', // full-width digits
        '12\u0000',
        '',
        '   ',
      ]) {
        expect(
          () => Money.fromDecimal(s, usd),
          throwsFormatException,
          reason: jsonEncode(s),
        );
      }
    });

    test('property: fromDecimal agrees with an exact BigInt reference', () {
      final rnd = Random(20261210);
      const alphabet = '0123456789000999.-+ e,x';
      final shape = RegExp(r'^[+-]?[0-9]+(\.[0-9]*)?$');
      String randomInput() {
        switch (rnd.nextInt(3)) {
          case 0: // well-formed, any length up to 24 digits
            final whole = List.generate(
                1 + rnd.nextInt(24), (_) => rnd.nextInt(10).toString()).join();
            final frac = List.generate(
                rnd.nextInt(12), (_) => rnd.nextInt(10).toString()).join();
            final sign = ['', '-', '+'][rnd.nextInt(3)];
            return rnd.nextBool() ? '$sign$whole.$frac' : '$sign$whole';
          default: // noise from a hostile alphabet
            return List.generate(1 + rnd.nextInt(12),
                (_) => alphabet[rnd.nextInt(alphabet.length)]).join();
        }
      }

      var parsed = 0;
      for (var i = 0; i < 5000; i++) {
        final input = randomInput();
        final currency = Currency.values[rnd.nextInt(Currency.values.length)];
        final t = input.trim();
        if (!shape.hasMatch(t)) {
          expect(
              () => Money.fromDecimal(input, currency), throwsFormatException,
              reason: jsonEncode(input));
          continue;
        }
        final negative = t.startsWith('-');
        final body = t.replaceFirst(RegExp(r'^[+-]'), '');
        final dot = body.indexOf('.');
        final whole = BigInt.parse(dot < 0 ? body : body.substring(0, dot));
        var frac = dot < 0 ? '' : body.substring(dot + 1);
        frac = frac.length > currency.decimals
            ? frac.substring(0, currency.decimals)
            : frac.padRight(currency.decimals, '0');
        final magnitude = whole * BigInt.from(currency.scale) +
            (frac.isEmpty ? BigInt.zero : BigInt.parse(frac));
        final expected = negative ? -magnitude : magnitude;
        if (magnitude <= _int64Max) {
          expect(Money.fromDecimal(input, currency).minorUnits.toString(),
              expected.toString(),
              reason: '$input $currency');
          parsed++;
        } else {
          expect(
            () => Money.fromDecimal(input, currency),
            throwsA(anyOf(isA<RangeError>(), isA<FormatException>())),
            reason: '$input $currency',
          );
        }
      }
      expect(parsed, greaterThan(500), reason: 'the generator is too noisy');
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

    test('cross-currency arithmetic throws; cross-currency values differ', () {
      const a = Money.fromMinor(100, Currency.usd);
      const b = Money.fromMinor(100, Currency.usdc);
      const c = Money.fromMinor(100, Currency.mxn);
      expect(() => a + b, throwsStateError);
      expect(() => a - c, throwsStateError);
      expect(() => b + c, throwsStateError);
      expect(a == b, isFalse);
      expect(a == c, isFalse);
      expect(a.hashCode == c.hashCode && a == c, isFalse);
      // Even zero is currency-tagged.
      expect(() => Money.zero(Currency.usd) + Money.zero(Currency.mxn),
          throwsStateError);
    });

    test('currency codes of the wrong shape are refused (SW-03)', () {
      for (final code in [
        '',
        ' ',
        'US',
        'U',
        'USDD',
        'USDCC',
        'US1',
        '123',
        'U\$D',
        ' USD',
        'USD ',
        'USD\u0000',
        'ＵＳＤ', // full-width
        'UЅD', // Cyrillic DZE
        'uſd', // long s: upper-cases to S
        'ſol',
        'ceteſ',
        'ᴜsd',
      ]) {
        expect(() => Currency.fromCode(code), throwsArgumentError,
            reason: jsonEncode(code));
        expect(Currency.tryFromCode(code), isNull, reason: jsonEncode(code));
        expect(
          () =>
              Money.fromJson(<String, dynamic>{'amount': 1, 'currency': code}),
          throwsA(anyOf(isA<ArgumentError>(), isA<FormatException>())),
          reason: jsonEncode(code),
        );
      }
      // Case-insensitive ASCII stays accepted (documented).
      expect(Currency.fromCode('usd'), Currency.usd);
      expect(Currency.fromCode('Usdc'), Currency.usdc);
    });

    test('fromJson refuses strings, doubles, NaN, huge and non-integer amounts',
        () {
      for (final raw in <String>[
        '{"amount":"100","currency":"USD"}',
        '{"amount":100.0,"currency":"USD"}',
        '{"amount":100.5,"currency":"USD"}',
        '{"amount":1e3,"currency":"USD"}',
        '{"amount":9223372036854775808,"currency":"USD"}',
        '{"amount":-9223372036854775809,"currency":"USD"}',
        '{"amount":99999999999999999999999999,"currency":"USD"}',
        '{"amount":1e400,"currency":"USD"}',
        '{"amount":null,"currency":"USD"}',
        '{"amount":true,"currency":"USD"}',
        '{"amount":[1],"currency":"USD"}',
        '{"amount":{"v":1},"currency":"USD"}',
        '{"amount":1,"currency":1}',
        '{"amount":1,"currency":null}',
        '{"amount":1}',
        '{}',
      ]) {
        final json = jsonDecode(raw) as Map<String, dynamic>;
        expect(
          () => Money.fromJson(json),
          throwsA(anyOf(isA<FormatException>(), isA<ArgumentError>())),
          reason: raw,
        );
      }
      expect(
        () => Money.fromJson(<String, dynamic>{
          'amount': double.nan,
          'currency': 'USD',
        }),
        throwsFormatException,
      );
      expect(
        () => Money.fromJson(<String, dynamic>{
          'amount': double.infinity,
          'currency': 'USD',
        }),
        throwsFormatException,
      );
      // int64 edges themselves decode exactly.
      expect(
        Money.fromJson(
                jsonDecode('{"amount":9223372036854775807,"currency":"USD"}')
                    as Map<String, dynamic>)
            .minorUnits,
        9223372036854775807,
      );
    });
  });
}
