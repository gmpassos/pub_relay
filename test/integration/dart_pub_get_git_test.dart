/// Real `dart pub get` against git-backed packages through the relay:
/// - hosted packages built from git tags, on the merged default route and
///   on a separate prefix;
/// - a plain `git:` dependency redirected to the relay with git's insteadOf
///   (the pubspec and lockfile keep the original URL).
@Tags(['integration', 'dart-client', 'git'])
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/mock_git_host.dart';
import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

String pubspec(String name, String version, {String deps = ''}) =>
    '''
name: $name
version: $version
description: Test package $name.
environment:
  sdk: '>=3.0.0 <4.0.0'
${deps.isEmpty ? '' : 'dependencies:\n$deps'}''';

void main() {
  if (!gitAvailable) {
    test('dart pub get with git', () {}, skip: 'git is not installed');
    return;
  }

  late MockGitHost host;
  late MockUpstream public;
  late RelayHarness relay;
  late Directory work;

  setUp(() async {
    host = await MockGitHost.start();
    addTearDown(host.close);
    public = await MockUpstream.start();
    addTearDown(public.close);
    public.publish('leaf', '1.0.0');

    final core = await host.createRepo('acme/acme_core');
    await core.commit({
      'pubspec.yaml': pubspec('acme_core', '1.0.0', deps: '  leaf: ^1.0.0\n'),
      'lib/acme_core.dart': 'const core = 1;\n',
    });
    await core.tag('v1.0.0');
    await core.push();

    final ui = await host.createRepo('acme/acme_ui');
    await ui.commit({
      // Depends on acme_core with a plain constraint: resolved through the
      // merged default route, no hosted: URL in this pubspec.
      'pubspec.yaml': pubspec(
        'acme_ui',
        '2.0.0',
        deps: '  acme_core: ^1.0.0\n',
      ),
      'lib/acme_ui.dart': 'const ui = 2;\n',
    });
    await ui.tag('v2.0.0');
    await ui.push();

    final tools = await host.createRepo('acme/git_tools');
    await tools.commit({
      'pubspec.yaml': pubspec('git_tools', '0.1.0'),
      'lib/git_tools.dart': 'const tools = 0;\n',
    });
    await tools.push();

    relay = await RelayHarness.start('''
git:
  sources:
    - id: hub
      url: ${host.url}
      allow_http: true
      repositories: [acme/*]
upstreams:
${upstreamYaml('public', public.url)}
  - id: acme
    git:
      source: hub
      convention:
        repository: "acme/{{package}}"
        names: ["acme_*"]
routes:
  - prefix: /
    upstreams: [acme, public]
  - prefix: /acme/
    upstream: acme
''');
    work = await Directory.systemTemp.createTemp('pub_relay_git_client_');
    addTearDown(() => work.delete(recursive: true));
  });

  String relayUrl() => relay.url.toString().replaceFirst(RegExp(r'/$'), '');

  /// Global git config of the "CI runner": git deps on the mock host go
  /// through the relay.
  File gitConfig() =>
      File(p.join(work.path, 'gitconfig'))..writeAsStringSync('''
[url "${relay.url}git/${host.authority}/acme/"]
	insteadOf = ${host.url}acme/
''');

  Future<ProcessResult> pubGet(Directory project, Directory cache) =>
      Process.run(
        Platform.resolvedExecutable,
        ['pub', 'get'],
        workingDirectory: project.path,
        environment: {
          'PUB_HOSTED_URL': relayUrl(),
          'PUB_CACHE': cache.path,
          'GIT_CONFIG_GLOBAL': gitConfig().path,
          'GIT_CONFIG_NOSYSTEM': '1',
          'GIT_TERMINAL_PROMPT': '0',
          'CI': 'true',
        },
      );

  Directory project(String name, String dependencies) {
    final dir = Directory(p.join(work.path, name))..createSync();
    File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('''
name: $name
publish_to: none
environment:
  sdk: ^3.0.0
dependencies:
$dependencies''');
    return dir;
  }

  test('merged default route + git dependency through insteadOf', () async {
    final app = project('app', '''
  acme_ui: ^2.0.0
  leaf: ^1.0.0
  git_tools:
    git:
      url: ${host.url}acme/git_tools.git
''');
    final cache1 = Directory(p.join(work.path, 'cache1'))..createSync();
    final first = await pubGet(app, cache1);
    expect(first.exitCode, 0, reason: '${first.stdout}\n${first.stderr}');

    final lock = File(p.join(app.path, 'pubspec.lock')).readAsStringSync();
    expect(lock, contains('acme_ui'));
    expect(
      lock,
      contains('acme_core'),
      reason: 'transitive, via the merged route',
    );
    expect(lock, contains('leaf'));
    // The git dependency keeps its original URL.
    expect(lock, contains('url: "${host.url}acme/git_tools.git"'));

    final gitStats = relay.server.stats.gitSources['hub']!;
    expect(gitStats.mirrorsCreated, 3);
    final fetches = gitStats.fetches;

    // A second runner with an empty pub cache: everything from the relay.
    final cache2 = Directory(p.join(work.path, 'cache2'))..createSync();
    Directory(p.join(app.path, '.dart_tool')).deleteSync(recursive: true);
    final second = await pubGet(app, cache2);
    expect(second.exitCode, 0, reason: '${second.stdout}\n${second.stderr}');
    expect(gitStats.fetches, fetches, reason: 'no new upstream fetches');
    expect(relay.server.stats.gitViews['acme']!.archivesBuilt, 2);
  });

  test('separate prefix with hosted:', () async {
    final app = project('app2', '''
  acme_core:
    hosted: ${relayUrl()}/acme/
    version: ^1.0.0
''');
    final cache = Directory(p.join(work.path, 'cache3'))..createSync();
    final result = await pubGet(app, cache);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    final lock = File(p.join(app.path, 'pubspec.lock')).readAsStringSync();
    expect(lock, contains('${relayUrl()}/acme'));
  });
}
