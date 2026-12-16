/// Runs the real `dart pub get` through the relay: the acceptance test that
/// the relay is compatible with Dart tooling, including an explicitly
/// hosted dependency routed through a relay prefix.
@Tags(['integration', 'dart-client'])
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

void main() {
  late MockUpstream public;
  late MockUpstream private;
  late RelayHarness relay;
  late Directory workDir;

  setUp(() async {
    public = await MockUpstream.start();
    private = await MockUpstream.start(basePath: '/api/acme/');
    addTearDown(public.close);
    addTearDown(private.close);

    public.publish('leaf', '1.0.0');
    public.publish('leaf', '1.2.0');
    public.publish('branch', '1.0.0', dependencies: {'leaf': '^1.0.0'});
    private.publish('secret', '2.0.1');
    private.requiredToken = 'acme-relay-token-0123';

    relay = await RelayHarness.start(
      '''
default_upstream: public
upstreams:
${upstreamYaml('public', public.url)}
${upstreamYaml('acme', private.url, extra: '''
    auth:
      token_env: ACME_TOKEN
''')}
''',
      environment: {'ACME_TOKEN': 'acme-relay-token-0123'},
    );
    workDir = await Directory.systemTemp.createTemp('pub_relay_client_');
    addTearDown(() => workDir.delete(recursive: true));
  });

  /// Base URL without the trailing slash, as users write PUB_HOSTED_URL.
  String relayUrl() => relay.url.toString().replaceFirst(RegExp(r'/$'), '');

  Future<Directory> createProject(String name) async {
    final dir = Directory(p.join(workDir.path, name))..createSync();
    File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('''
name: $name
publish_to: none
environment:
  sdk: ^3.0.0
dependencies:
  branch: ^1.0.0
  secret:
    hosted: ${relayUrl()}/acme/
    version: ^2.0.0
''');
    return dir;
  }

  Future<ProcessResult> pubGet(Directory project, Directory pubCache) =>
      Process.run(
        Platform.resolvedExecutable,
        ['pub', 'get'],
        workingDirectory: project.path,
        environment: {
          'PUB_HOSTED_URL': relayUrl(),
          'PUB_CACHE': pubCache.path,
          // Keep the test hermetic and quiet.
          'PUB_ENVIRONMENT': 'pub_relay_test',
          'CI': 'true',
        },
      );

  test('dart pub get resolves and downloads through the relay', () async {
    final project = await createProject('consumer');
    final cache1 = Directory(p.join(workDir.path, 'cache1'))..createSync();

    final first = await pubGet(project, cache1);
    expect(first.exitCode, 0, reason: '${first.stdout}\n${first.stderr}');

    final lock = File(p.join(project.path, 'pubspec.lock')).readAsStringSync();
    expect(lock, contains('leaf'));
    expect(lock, contains('version: "1.2.0"'));
    expect(lock, contains('branch'));
    expect(lock, contains('secret'));
    // Explicit hosted dependencies record the relay prefix URL.
    expect(lock, contains('${relayUrl()}/acme'));

    // Archives came from the mocks exactly once each.
    expect(public.archiveDownloads('leaf', '1.2.0'), 1);
    expect(public.archiveDownloads('branch', '1.0.0'), 1);
    expect(private.archiveDownloads('secret', '2.0.1'), 1);
    // pub never talked to the upstreams directly: every upstream request
    // came from the relay, with the relay's token for the private one.
    expect(
      private.authorizationHeaders,
      everyElement('Bearer acme-relay-token-0123'),
    );

    // A second CI runner: fresh pub cache, same lockfile.
    final cache2 = Directory(p.join(workDir.path, 'cache2'))..createSync();
    Directory(p.join(project.path, '.dart_tool')).deleteSync(recursive: true);
    final second = await pubGet(project, cache2);
    expect(second.exitCode, 0, reason: '${second.stdout}\n${second.stderr}');
    expect(public.archiveDownloads('leaf', '1.2.0'), 1);
    expect(public.archiveDownloads('branch', '1.0.0'), 1);
    expect(private.archiveDownloads('secret', '2.0.1'), 1);

    final stats = relay.upstreamStats('public');
    expect(stats.archiveHits, greaterThanOrEqualTo(2));
    expect(stats.bytesServedFromCache, greaterThan(0));

    // The packages really landed in the pub cache.
    final leafDir = Directory(p.join(cache2.path, 'hosted'))
        .listSync(recursive: true)
        .whereType<Directory>()
        .where((d) => p.basename(d.path) == 'leaf-1.2.0');
    expect(leafDir, isNotEmpty);

    // Record what the default-hosted lockfile URL looks like under
    // PUB_HOSTED_URL (documented in the README's troubleshooting section).
    printOnFailure(lock);
  });
}
