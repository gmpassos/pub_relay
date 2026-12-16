/// Keeps the README's "Configuration examples" honest: every relay
/// configuration in that section must load, and every pubspec snippet must
/// be valid YAML with dependencies.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  // Windows checkouts may convert line endings to CRLF.
  final readme = File('README.md').readAsStringSync().replaceAll('\r\n', '\n');
  final start = readme.indexOf('## Configuration examples');
  final end = readme.indexOf('\n## ', start + 1);
  final section = readme.substring(start, end);
  final blocks = RegExp(
    r'```yaml\n([\s\S]*?)```',
  ).allMatches(section).map((m) => m.group(1)!).toList();

  // A relay configuration has relay top-level keys; a pubspec snippet has
  // `dependencies:`.
  bool isRelayConfig(String yaml) => RegExp(
    r'^(server|cache|upstreams|git|routes|auth|security):',
    multiLine: true,
  ).hasMatch(yaml);

  final relayConfigs = blocks.where(isRelayConfig).toList();
  final pubspecs = blocks.where((b) => !isRelayConfig(b)).toList();

  test('the section has examples', () {
    expect(start, greaterThanOrEqualTo(0));
    expect(relayConfigs.length, greaterThanOrEqualTo(7));
    expect(pubspecs.length, greaterThanOrEqualTo(6));
  });

  test('every relay configuration example loads', () async {
    final dir = await Directory.systemTemp.createTemp('readme_examples_');
    addTearDown(() => dir.delete(recursive: true));
    final tokenFile = File(p.join(dir.path, 'token'))
      ..writeAsStringSync('file-token-0123456789abcdef\n');
    const environment = {
      'ONEPUB_TOKEN': 'onepub-token-0123456789',
      'GITHUB_TOKEN': 'github-token-0123456789',
      'PUB_RELAY_CI_TOKEN': 'ci-token-0123456789abcdef',
      'PUB_RELAY_ADMIN_TOKEN': 'admin-token-0123456789abcdef',
    };
    for (final (index, yaml) in relayConfigs.indexed) {
      // Token files point at deployment paths; use a real temporary one.
      final text = yaml.replaceAll(
        RegExp(r'token_file: \S+'),
        'token_file: ${tokenFile.path}',
      );
      try {
        parseRelayConfig(
          text,
          environment: environment,
          overrides: ConfigOverrides(cacheDirectory: dir.path),
        );
      } on ConfigException catch (e) {
        fail('README relay example #${index + 1} is invalid:\n$e\n---\n$yaml');
      }
    }
  });

  test('every pubspec example is valid YAML with dependencies', () {
    for (final yaml in pubspecs) {
      final doc = loadYaml(yaml);
      expect(doc, isA<Map<Object?, Object?>>(), reason: yaml);
      expect(
        (doc as Map<Object?, Object?>)['dependencies'],
        isA<Map<Object?, Object?>>(),
        reason: yaml,
      );
    }
  });
}
