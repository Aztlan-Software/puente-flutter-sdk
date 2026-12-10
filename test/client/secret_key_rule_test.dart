import 'package:puente_railway/puente_railway.dart';
import 'package:test/test.dart';

/// The merchant-key rule. Runs on the Dart VM (`dart test`) and in a
/// browser (`dart test -p chrome`), so the real runtime detection is
/// checked on both, and the decision function is checked for every
/// combination of runtime, build kind, key and opt-in.
///
/// Keys are obviously fake: 'sk_live_x' is the audit-allowlisted
/// placeholder, the others are too short to look real.

const _live = 'sk_live_x';

const bool _compiledForWeb = bool.fromEnvironment('dart.library.js_interop');

void main() {
  group('secretKeyRefusal: every combination', () {
    const runtimes = <String, ({bool isFlutter, bool isWeb})>{
      'server-side Dart VM': (isFlutter: false, isWeb: false),
      'Flutter (any build mode)': (isFlutter: true, isWeb: false),
      'plain-Dart web build': (isFlutter: false, isWeb: true),
      'Flutter web': (isFlutter: true, isWeb: true),
    };

    String? decide(
      String key,
      PuenteEnvironment env,
      bool optIn,
      ({bool isFlutter, bool isWeb}) rt,
    ) =>
        PuenteConfig.secretKeyRefusal(
          apiKey: key,
          environment: env,
          allowSecretKeyInThisProcess: optIn,
          isFlutter: rt.isFlutter,
          isWeb: rt.isWeb,
        );

    test('a live key: refused in every client runtime, opt-in or not', () {
      for (final rt in runtimes.entries) {
        final client = rt.value.isFlutter || rt.value.isWeb;
        for (final env in PuenteEnvironment.values) {
          for (final optIn in [false, true]) {
            for (final key in [
              _live,
              _live.toUpperCase(),
              ' $_live',
              '$_live\n',
            ]) {
              final refusal = decide(key, env, optIn, rt.value);
              final expectRefused = client || !optIn;
              expect(
                refusal,
                expectRefused ? isNotNull : isNull,
                reason: '${rt.key}, ${env.name}, optIn=$optIn, '
                    '${key.trim()}',
              );
              if (refusal != null) {
                expect(refusal, isNot(contains('sk_live_x')));
                expect(refusal, contains('tokenProvider'));
              }
            }
          }
        }
      }
    });

    test('any sk_ key for production: same rule as a live key', () {
      for (final rt in runtimes.entries) {
        final client = rt.value.isFlutter || rt.value.isWeb;
        for (final optIn in [false, true]) {
          for (final key in ['sk_test_x', 'sk_testnet_x', 'Sk_Mock']) {
            expect(
              decide(key, PuenteEnvironment.production, optIn, rt.value),
              client || !optIn ? isNotNull : isNull,
              reason: '${rt.key}, optIn=$optIn, $key',
            );
          }
        }
      }
    });

    test('test and sandbox keys outside production keep working everywhere',
        () {
      for (final rt in runtimes.values) {
        for (final env in [
          PuenteEnvironment.mock,
          PuenteEnvironment.testnet,
          PuenteEnvironment.sandbox,
        ]) {
          for (final optIn in [false, true]) {
            for (final key in ['sk_testnet_x', 'sk_test_x', 'sk_mock', '']) {
              expect(decide(key, env, optIn, rt), isNull,
                  reason: '$rt ${env.name} $key');
            }
          }
        }
      }
    });

    test('a non-sk_ string is not a merchant key', () {
      for (final rt in runtimes.values) {
        expect(
            decide('pat_x', PuenteEnvironment.production, false, rt), isNull);
      }
    });
  });

  group('the real runtime detection (${_compiledForWeb ? 'web' : 'vm'})', () {
    test('runtimeIsClient matches the platform this test runs on', () {
      // `dart test` runs on the plain VM (no dart:ui): a server runtime.
      // `dart test -p chrome` compiles to JavaScript: a client runtime.
      expect(PuenteConfig.runtimeIsClient, _compiledForWeb);
    });

    test('the constructor applies the rule for this runtime', () {
      PuenteConfig build() => PuenteConfig.production(
            apiKey: 'sk_live_x',
            allowSecretKeyInThisProcess: true,
          );
      if (_compiledForWeb) {
        expect(build, throwsArgumentError);
      } else {
        expect(build, returnsNormally);
      }
      // Unaffected everywhere.
      expect(
          () => PuenteConfig.testnet(apiKey: 'sk_testnet_x'), returnsNormally);
      expect(
        () => PuenteConfig.production(tokenProvider: () async => 'id-token'),
        returnsNormally,
      );
    });
  });
}
