@Tags(['version'])
library;

import 'dart:io';

import 'package:pub_relay/pub_relay.dart' show pubRelayVersion;
import 'package:test/test.dart';

void main() {
  test('pubRelayVersion matches the version declared in pubspec.yaml', () {
    final pubspec = File('pubspec.yaml');
    expect(
      pubspec.existsSync(),
      isTrue,
      reason: 'run tests from the package root',
    );
    final match = RegExp(
      r'''^version:\s*['"]?([^'"\s]+)''',
      multiLine: true,
    ).firstMatch(pubspec.readAsStringSync());
    expect(match, isNotNull, reason: 'no version: line in pubspec.yaml');
    expect(
      pubRelayVersion,
      match!.group(1),
      reason:
          'pubRelayVersion (lib/src/version.dart) is out of sync with '
          'pubspec.yaml: update the constant when bumping the version',
    );
  });
}
