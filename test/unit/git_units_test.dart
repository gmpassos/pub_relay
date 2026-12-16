import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart' hide TarFile;
import 'package:pub_relay/pub_relay.dart';
import 'package:pub_relay/src/cli/cli.dart' show insteadOfPrefix;
import 'package:pub_relay/src/git/deterministic_tar_gz.dart';
import 'package:pub_relay/src/git/git_http_handler.dart';
import 'package:pub_relay/src/git/git_package_view.dart' show snapshotVersion;
import 'package:pub_relay/src/git/git_runner.dart';
import 'package:pub_relay/src/git/pub_ignore.dart';
import 'package:pub_relay/src/pub/semver.dart';
import 'package:test/test.dart';

void main() {
  group('pub file selection', () {
    PubFileSelector selector(Map<String, List<String>> files) =>
        PubFileSelector([
          for (final e in files.entries)
            IgnoreRuleSet(e.key, parseIgnoreRules(e.value)),
        ]);

    test("pub's basic rules", () {
      final s = selector({'': pubBasicIgnoreRules});
      expect(s.includes('lib/a.dart'), isTrue);
      expect(s.includes('.github/workflows/ci.yml'), isFalse);
      expect(s.includes('lib/.hidden'), isFalse);
      expect(s.includes('pubspec.lock'), isFalse);
      expect(s.includes('example/pubspec.lock'), isFalse);
      expect(s.includes('pubspec_overrides.yaml'), isFalse);
      expect(s.includes('example/pubspec_overrides.yaml'), isTrue);
      expect(s.includes('web/.htaccess'), isTrue);
    });

    test('anchoring, directories, globs and negation', () {
      final s = selector({
        '': [...pubBasicIgnoreRules, '/build', 'docs/', '*.log', '!keep.log'],
        'lib': ['generated/**', 'secret?.txt'],
      });
      expect(s.includes('build/x'), isFalse);
      expect(s.includes('lib/build/x'), isTrue, reason: '/build is anchored');
      expect(s.includes('docs/a.md'), isFalse);
      expect(s.includes('lib/docs/a.md'), isFalse, reason: 'unanchored dir');
      expect(s.includes('a.log'), isFalse);
      expect(s.includes('keep.log'), isTrue);
      expect(s.includes('lib/generated/deep/x.dart'), isFalse);
      expect(s.includes('lib/secret1.txt'), isFalse);
      expect(s.includes('lib/secret10.txt'), isTrue);
    });

    test('nothing below an ignored directory is re-included', () {
      final s = selector({
        '': ['out/', '!out/keep.txt'],
      });
      expect(s.includes('out/keep.txt'), isFalse);
    });

    test('deeper rule sets win; ** matches zero or more directories', () {
      final s = selector({
        '': ['*.txt'],
        'pkg': ['!*.txt'],
        'pkg/a': ['**/tmp'],
      });
      expect(s.includes('x.txt'), isFalse);
      expect(s.includes('pkg/x.txt'), isTrue);
      expect(s.includes('pkg/a/tmp/f'), isFalse);
      expect(s.includes('pkg/a/b/tmp/f'), isFalse);
    });
  });

  group('deterministic tar.gz', () {
    test('identical input gives identical, valid bytes', () {
      final files = [
        TarFile('pubspec.yaml', utf8.encode('name: x\n')),
        TarFile('bin/run', utf8.encode('#!/bin/sh\n'), executable: true),
        TarFile('${'deep/' * 30}file.dart', utf8.encode('//\n')),
      ];
      final a = buildDeterministicTarGz(files);
      final b = buildDeterministicTarGz(files.reversed);
      expect(a, b);
      expect(a.sublist(4, 8), [0, 0, 0, 0], reason: 'gzip mtime');
      expect(a[9], 255, reason: 'gzip OS byte');

      final decoded = TarDecoder().decodeBytes(GZipDecoder().decodeBytes(a));
      final byName = {for (final f in decoded.files) f.name: f};
      expect(
        byName.keys,
        containsAll(['pubspec.yaml', 'bin/run', '${'deep/' * 30}file.dart']),
      );
      expect(utf8.decode(byName['pubspec.yaml']!.content), 'name: x\n');
      expect(byName['bin/run']!.mode & 0x49, isNonZero, reason: 'executable');
      expect(byName['pubspec.yaml']!.mode & 0x49, 0);
    });

    test('very long single-segment names use a PAX header', () {
      final name = '${'n' * 150}.dart';
      final bytes = buildDeterministicTarGz([
        TarFile(name, [1, 2, 3]),
      ]);
      final decoded = TarDecoder().decodeBytes(
        GZipDecoder().decodeBytes(bytes),
      );
      expect(decoded.files.where((f) => f.isFile).single.name, name);
    });

    test('dart:io can read it', () {
      expect(
        gzip
                .decode(
                  buildDeterministicTarGz([
                    TarFile('a', [1]),
                  ]),
                )
                .length %
            512,
        0,
      );
    });
  });

  test('semver precedence', () {
    final versions = [
      '1.0.0',
      '1.0.0-alpha',
      '1.0.0-alpha.1',
      '1.0.0-beta.2',
      '1.0.0-beta.11',
      '1.0.0-rc.1',
      '0.9.0',
      '1.1.0-dev.main.20261202100000.gabc1234',
      '1.1.0',
    ]..sort(compareVersions);
    expect(versions, [
      '0.9.0',
      '1.0.0-alpha',
      '1.0.0-alpha.1',
      '1.0.0-beta.2',
      '1.0.0-beta.11',
      '1.0.0-rc.1',
      '1.0.0',
      '1.1.0-dev.main.20261202100000.gabc1234',
      '1.1.0',
    ]);
    expect(isPrerelease('1.0.0-dev'), isTrue);
    expect(isPrerelease('1.0.0+build'), isFalse);
  });

  test('snapshot versions', () {
    final t = DateTime.utc(2026, 12, 16, 22, 10, 30);
    const sha = 'a1b2c3d4e5f60718293a4b5c6d7e8f9012345678';
    expect(
      snapshotVersion('1.5.0', 'main', t, sha),
      '1.5.0-dev.main.20261216221030.ga1b2c3d',
    );
    expect(
      snapshotVersion('1.5.0-beta.1', 'feature/x_y', t, sha),
      '1.5.0-beta.1.feature-x-y.20261216221030.ga1b2c3d',
    );
    expect(
      snapshotVersion('1.5.0+7', '007', t, sha),
      '1.5.0-dev.b007.20261216221030.ga1b2c3d+7',
    );
  });

  test('repository and name patterns', () {
    expect(matchRepositoryPattern('acme/*', 'acme/tools'), isTrue);
    expect(matchRepositoryPattern('acme/*', 'Acme/Tools'), isTrue);
    expect(matchRepositoryPattern('acme/*', 'acme/a/b'), isFalse);
    expect(matchRepositoryPattern('acme/**', 'acme/a/b'), isTrue);
    expect(matchRepositoryPattern('acme/tools', 'acme/tools2'), isFalse);
    expect(matchRepositoryPattern('*', 'acme'), isTrue);
    expect(matchNamePattern('acme_*', 'acme_core'), isTrue);
    expect(matchNamePattern('acme_*', 'http'), isFalse);
  });

  test('git request paths', () {
    GitRequestPath? parse(String path) =>
        parseGitRequestPath(Uri.parse(path).pathSegments);
    final refs = parse('/git/github.com/acme/tools.git/info/refs')!;
    expect(refs.host, 'github.com');
    expect(refs.repository, 'acme/tools');
    expect(refs.service, 'info/refs');
    expect(
      parse('/git/gitlab.com/group/sub/repo/git-upload-pack')!.repository,
      'group/sub/repo',
    );
    expect(
      parse('/git/h:8080/a/b/git-receive-pack')!.service,
      'git-receive-pack',
    );
    expect(parse('/git/github.com/acme/tools.git/HEAD'), isNull);
    expect(parse('/git/github.com/acme/..%2Fx/info/refs'), isNull);
    expect(parse('/git/github.com/info/refs'), isNull);
  });

  test('want lines are parsed from upload-pack requests', () {
    String pkt(String s) =>
        '${(s.length + 4).toRadixString(16).padLeft(4, '0')}$s';
    const a = '1111111111111111111111111111111111111111';
    const b = '2222222222222222222222222222222222222222';
    // v0: capabilities after the first want; v2: command, delim, args.
    final v0 =
        '${pkt('want $a multi_ack side-band-64k\n')}${pkt('want $b\n')}0000${pkt('done\n')}';
    expect(parseWants(utf8.encode(v0)), [a, b]);
    final v2 =
        '${pkt('command=fetch\n')}0001${pkt('thin-pack\n')}${pkt('want $a\n')}${pkt('have $b\n')}0000';
    expect(parseWants(utf8.encode(v2)), [a]);
  });

  test('git error classification', () {
    expect(
      classifyGitError("fatal: Authentication failed for 'x'"),
      GitFailure.authDenied,
    );
    expect(
      classifyGitError('remote: Repository not found.'),
      GitFailure.notFound,
    );
    expect(
      classifyGitError('fatal: unable to access: Could not resolve host: x'),
      GitFailure.network,
    );
    expect(classifyGitError('fatal: something else'), GitFailure.other);
  });

  test('insteadOf prefixes from repository patterns', () {
    expect(insteadOfPrefix('acme/*'), 'acme/');
    expect(insteadOfPrefix('group/**'), 'group/');
    // Exact repositories map only the `.git` URL, so `acme/tools-extra` is
    // not captured.
    expect(insteadOfPrefix('acme/tools'), 'acme/tools.git');
    expect(insteadOfPrefix('*'), '');
  });

  group('git configuration', () {
    List<String> problemsOf(String yaml) {
      try {
        parseRelayConfig(yaml, environment: const {'GH': 'token-value-1234'});
      } on ConfigException catch (e) {
        return e.problems;
      }
      fail('expected a ConfigException');
    }

    const source = '''
git:
  sources:
    - id: hub
      url: https://github.com/
      repositories: [acme/*]
      auth: {token_env: GH, username: oauth2}
''';

    test('parses sources, views and merged routes', () {
      final config = parseRelayConfig(
        '''
$source
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: acme
    git:
      source: hub
      snapshot_branches: [main]
      packages:
        acme_core: acme/acme_core
        acme_ui: {repository: acme/mono, path: packages/acme_ui/, tag_pattern: "acme_ui-v{{version}}"}
      convention: {repository: "acme/{{package}}", names: ["acme_*"]}
routes:
  - prefix: /
    upstreams: [acme, pub-dev]
''',
        environment: const {'GH': 'token-value-1234'},
      );
      final hub = config.gitSources['hub']!;
      expect(hub.auth.mode, UpstreamAuthMode.token);
      expect(hub.auth.username, 'oauth2');
      expect(hub.branchTtl, const Duration(minutes: 1));
      expect(hub.tagPolicy, TagPolicy.follow);
      final view = config.gitViews['acme']!;
      expect(view.packages['acme_ui']!.path, 'packages/acme_ui');
      expect(view.owns('acme_core'), isTrue);
      expect(view.owns('acme_other'), isTrue, reason: 'convention');
      expect(view.owns('http'), isFalse);
      expect(view.specFor('acme_other')!.repository, 'acme/acme_other');
      final root = config.routes.last;
      expect(root.upstreamIds, ['acme', 'pub-dev']);
      expect(config.sourceFor(root, 'acme_core'), 'acme');
      expect(config.sourceFor(root, 'http'), 'pub-dev');
      // The git source token is redacted like any secret.
      expect(config.secrets.map((s) => s.value), contains('token-value-1234'));
    });

    test('reports invalid git settings', () {
      final problems = problemsOf('''
git:
  sources:
    - id: hub
      url: http://github.com/
      repositories: ["acme/../x"]
      tag_policy: maybe
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: acme
    git:
      source: nowhere
      tag_pattern: "v-no-placeholder"
routes:
  - prefix: /
    upstreams: [pub-dev, acme]
''');
      expect(problems, contains(contains('plain http is refused')));
      expect(problems, contains(contains('invalid pattern')));
      expect(problems, contains(contains('unknown policy')));
      expect(problems, contains(contains('no git source has id "nowhere"')));
      expect(problems, contains(contains('{{version}}')));
      expect(problems, contains(contains('must come last')));
    });

    test('view repositories must be allowed by the source', () {
      expect(
        problemsOf('''
$source
upstreams:
  - id: acme
    git:
      source: hub
      packages:
        other: other/repo
'''),
        contains(contains('not allowed by git source')),
      );
    });

    test('a convention needs name patterns', () {
      expect(
        problemsOf('''
$source
upstreams:
  - id: acme
    git:
      source: hub
      convention: {repository: "acme/{{package}}"}
'''),
        contains(contains('names')),
      );
    });

    test('/git/ is a reserved route prefix', () {
      expect(
        problemsOf('''
upstreams:
  - id: pub-dev
    url: https://pub.dev
routes:
  - prefix: /git/
    upstream: pub-dev
'''),
        contains(contains('reserved')),
      );
    });
  });
}
