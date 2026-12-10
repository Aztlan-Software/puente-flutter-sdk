@TestOn('vm')
library;

import 'dart:io';

// packageVersion is not exported from the public barrel; the test reads it
// from its source library.
import 'package:puente_railway/src/client/puente_config.dart';
import 'package:test/test.dart';

/// F9 (2026-12 pen test): `packageVersion` said 0.6.0 while pubspec.yaml
/// said 0.9.0, so every `User-Agent` and `X-SDK-Version` header lied about
/// the SDK build, and server-side version gates could not trust it.
void main() {
  test('packageVersion matches the version in pubspec.yaml', () {
    final pubspec = File('pubspec.yaml').readAsLinesSync();
    final line = pubspec.firstWhere(
      (l) => l.startsWith('version:'),
      orElse: () => fail('pubspec.yaml has no top-level version'),
    );
    final version = line.substring('version:'.length).trim();
    expect(packageVersion, version);
  });

  test('the default User-Agent carries the same version', () {
    final config = PuenteConfig.testnet(tokenProvider: () async => 'id');
    expect(config.userAgent, 'puente_railway/$packageVersion');
  });
}
