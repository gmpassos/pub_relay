import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';
import 'package:test/test.dart';

/// Parses [yaml], expecting failure, and returns the reported problems.
List<String> problemsOf(String yaml, {Map<String, String> env = const {}}) {
  try {
    parseRelayConfig(yaml, environment: env);
  } on ConfigException catch (e) {
    return e.problems;
  }
  fail('expected a ConfigException');
}

void main() {
  group('defaults', () {
    test('an empty config relays pub.dev on /', () {
      final config = parseRelayConfig('', environment: const {});
      expect(config.upstreams.keys, [defaultPubDevUpstreamId]);
      final upstream = config.upstreams.values.single;
      expect(upstream.baseUrl.toString(), 'https://pub.dev/');
      expect(upstream.allowedHosts, containsAll(pubDevHosts));
      expect(config.routes.single.prefix, '/');
      expect(config.server.port, 8080);
      expect(config.cache.defaults.metadataTtl, const Duration(minutes: 10));
      expect(config.cache.defaults.staleIfError, Duration.zero);
      expect(config.security.authRequired, isFalse);
      expect(config.logLevel, Level.INFO);
    });

    test('non-default upstreams get /<id>/ routes, longest prefix first', () {
      final config = parseRelayConfig('''
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: onepub
    url: https://onepub.dev/api/abc
''', environment: const {});
      expect(config.routes.map((r) => r.prefix), ['/onepub/', '/']);
      expect(
        config.upstreams['onepub']!.baseUrl.toString(),
        'https://onepub.dev/api/abc/',
      );
    });
  });

  group('full configuration', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('pub_relay_config_');
      addTearDown(() => dir.delete(recursive: true));
    });

    test('the example configuration loads with its secrets available', () {
      File(p.join(dir.path, 'secrets', 'public_only.token'))
        ..createSync(recursive: true)
        ..writeAsStringSync('public-only-token-1234567\n');
      final example = File('example/pub_relay.yaml').readAsStringSync();
      final file = File(p.join(dir.path, 'pub_relay.yaml'))
        ..writeAsStringSync(example);

      final config = loadRelayConfig(
        file,
        environment: {
          'ONEPUB_TOKEN': 'onepub-secret',
          'GITHUB_TOKEN': 'github-secret',
          'PUB_RELAY_CI_TOKEN': 'ci-token-0123456789',
          'PUB_RELAY_ADMIN_TOKEN': 'admin-token-0123456789',
        },
      );
      expect(config.upstreams.keys, ['pub-dev', 'onepub', 'internal']);
      expect(config.gitViews.keys, ['acme-packages']);
      expect(
        config.gitSources['github-acme']!.auth.token!.value,
        'github-secret',
      );
      expect(config.gitViews['acme-packages']!.owns('acme_ui'), isTrue);
      expect(config.upstreams['onepub']!.auth.mode, UpstreamAuthMode.token);
      expect(config.upstreams['onepub']!.auth.token!.value, 'onepub-secret');
      expect(
        config.upstreams['onepub']!.cache.metadataTtl,
        const Duration(minutes: 2),
      );
      expect(
        config.upstreams['internal']!.auth.mode,
        UpstreamAuthMode.passthrough,
      );
      expect(
        config.upstreams['internal']!.allowedHosts,
        containsAll([
          'pub.internal.example.com',
          'artifacts.internal.example.com',
        ]),
      );
      expect(config.routes.map((r) => r.prefix), [
        '/internal/',
        '/onepub/',
        '/acme/',
        '/',
      ]);
      expect(config.routes.last.upstreamIds, ['acme-packages', 'pub-dev']);
      expect(config.security.tokens, hasLength(3));
      expect(
        config.security.tokens[1].token.value,
        'public-only-token-1234567',
      );
      expect(config.security.tokens[1].allows('onepub'), isFalse);
      expect(config.security.tokens[2].admin, isTrue);
      expect(config.security.allowedNetworks, hasLength(5));
      // The example sets no cache.directory and no default was passed: the
      // cache goes next to the config file.
      // (p.equals: Windows paths compare case-insensitively.)
      expect(
        p.equals(config.cache.directory, p.join(dir.path, '.pub_relay_cache')),
        isTrue,
        reason: config.cache.directory,
      );
    });

    test('command-line overrides win over the file', () {
      final config = parseRelayConfig(
        '''
server:
  host: 0.0.0.0
  port: 9000
logging:
  level: error
auth:
  required: false   # the public_url override makes it reachable by others
''',
        overrides: const ConfigOverrides(
          host: '127.0.0.1',
          port: 1234,
          logLevel: 'debug',
          publicUrl: 'https://relay.example.com/sub',
          cacheDirectory: '/tmp/x',
        ),
        environment: const {},
      );
      expect(config.server.host, '127.0.0.1');
      expect(config.server.port, 1234);
      expect(config.logLevel, Level.FINE);
      expect(
        config.server.publicUrl.toString(),
        'https://relay.example.com/sub/',
      );
      // Absolute on every platform (on Windows "/tmp/x" gains the current
      // drive).
      expect(config.cache.directory, p.normalize(p.absolute('/tmp/x')));
    });

    test('defaultCacheDirectory applies only when nothing sets one', () {
      final fallback = p.join(dir.path, 'home-cache');
      expect(
        parseRelayConfig(
          '',
          environment: const {},
          defaultCacheDirectory: fallback,
        ).cache.directory,
        p.normalize(p.absolute(fallback)),
      );
      expect(
        parseRelayConfig(
          'cache:\n  directory: ${p.join(dir.path, 'explicit')}\n',
          environment: const {},
          defaultCacheDirectory: fallback,
        ).cache.directory,
        p.normalize(p.join(dir.path, 'explicit')),
      );
      expect(
        parseRelayConfig(
          '',
          environment: const {},
          defaultCacheDirectory: fallback,
          overrides: ConfigOverrides(
            cacheDirectory: p.join(dir.path, 'from-cli'),
          ),
        ).cache.directory,
        p.normalize(p.join(dir.path, 'from-cli')),
      );
    });

    test('durations and sizes are parsed', () {
      final config = parseRelayConfig('''
cache:
  metadata_ttl: 90s
  stale_if_error: 1h
  max_archive_size: 10MiB
upstreams:
  - id: main
    url: https://pub.dev
    timeouts:
      connect: 500ms
    cache:
      metadata_ttl: 1d
''', environment: const {});
      expect(config.cache.defaults.metadataTtl, const Duration(seconds: 90));
      final upstream = config.upstreams['main']!;
      expect(upstream.cache.metadataTtl, const Duration(days: 1));
      // Not overridden: inherited from cache defaults.
      expect(upstream.cache.staleIfError, const Duration(hours: 1));
      expect(upstream.cache.maxArchiveBytes, 10 * 1024 * 1024);
      expect(upstream.timeouts.connect, const Duration(milliseconds: 500));
    });
  });

  group('secure by default', () {
    const tokenYaml = '''
auth:
  tokens:
    - name: ci
      token_env: CI_TOKEN
''';
    const tokenEnv = {'CI_TOKEN': 'a-ci-token-0123456789'};

    test('the default relay is local-only and open', () {
      final config = parseRelayConfig('');
      expect(config.server.host, '127.0.0.1');
      expect(config.server.localOnly, isTrue);
      expect(config.security.authRequired, isFalse);
    });

    test('isLoopbackHost', () {
      for (final host in [
        '127.0.0.1',
        '127.9.9.9',
        '::1',
        '[::1]',
        'LOCALHOST',
      ]) {
        expect(isLoopbackHost(host), isTrue, reason: host);
      }
      for (final host in ['0.0.0.0', '::', '10.0.0.1', '[::]', 'relay.lan']) {
        expect(isLoopbackHost(host), isFalse, reason: host);
      }
    });

    test('local-only relays stay open without tokens', () {
      for (final server in [
        'host: 127.0.0.1',
        'host: 127.0.0.2',
        'host: "::1"',
        'host: localhost',
        'public_url: http://localhost:8080',
        'public_url: http://127.0.0.1:8080/relay',
      ]) {
        final config = parseRelayConfig('server:\n  $server\n');
        expect(config.server.localOnly, isTrue, reason: server);
        expect(config.security.authRequired, isFalse, reason: server);
      }
    });

    test('a relay others can reach needs a token', () {
      for (final (server, exposure) in [
        ('host: 0.0.0.0', 'server.host 0.0.0.0'),
        ('host: "::"', 'server.host ::'),
        ('host: 192.168.1.10', 'server.host 192.168.1.10'),
        ('host: relay.lan', 'server.host relay.lan'),
        ('trust_proxy_headers: true', 'server.trust_proxy_headers'),
        ('public_url: https://x.example', 'server.public_url https://x'),
      ]) {
        expect(problemsOf('server:\n  $server\n'), [
          allOf(
            startsWith('auth.tokens: $exposure'),
            contains('set auth.required: false'),
          ),
        ], reason: server);
      }
      // --host counts like the file.
      expect(
        () => parseRelayConfig(
          '',
          overrides: const ConfigOverrides(host: '0.0.0.0'),
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('a token makes it required on any host', () {
      for (final host in ['127.0.0.1', '0.0.0.0']) {
        final config = parseRelayConfig(
          'server:\n  host: $host\n$tokenYaml',
          environment: tokenEnv,
        );
        expect(config.security.authRequired, isTrue, reason: host);
      }
    });

    test('auth.required: false opens a non-local relay on purpose', () {
      final config = parseRelayConfig(
        'server:\n  host: 0.0.0.0\nauth:\n  required: false\n',
      );
      expect(config.server.localOnly, isFalse);
      expect(config.security.authRequired, isFalse);
    });

    test('a passthrough-only relay needs no relay token', () {
      final config = parseRelayConfig('''
server:
  host: 0.0.0.0
upstreams:
  - id: private
    url: https://pub.example.com/
    auth:
      mode: passthrough
''');
      // Its upstream decides: relay tokens it has none of are not demanded
      // (that would also lock everyone out of /-/client-config).
      expect(config.security.authRequired, isFalse);
      expect(config.security.tokens, isEmpty);

      // A token-mode git source is not passthrough: it needs relay tokens.
      expect(
        problemsOf(
          '''
server:
  host: 0.0.0.0
upstreams:
  - id: private
    url: https://pub.example.com/
    auth:
      mode: passthrough
git:
  sources:
    - id: gh
      url: https://github.com
      repositories: [acme/*]
      auth:
        token_env: GITHUB_TOKEN
''',
          env: const {'GITHUB_TOKEN': 'gh-token-0123456789'},
        ),
        [startsWith('auth.tokens: server.host 0.0.0.0')],
      );
    });

    test('the cache commands load such a configuration anyway', () {
      final config = parseRelayConfig(
        'server:\n  host: 0.0.0.0\n',
        resolveSecrets: false,
      );
      expect(config.server.host, '0.0.0.0');
    });
  });

  group('validation', () {
    test('server.host must be an address or a host name', () {
      for (final host in ['0.0.0.0', '127.0.0.1', '::', '::1', 'relay.lan']) {
        expect(
          parseRelayConfig(
            'server:\n  host: "$host"\nauth:\n  required: false\n',
          ).server.host,
          host,
        );
      }
      for (final host in ['127.0.0.1:9000', 'http://x', 'a b', '-x']) {
        expect(problemsOf('server:\n  host: "$host"\n'), [
          contains('server.host: "$host" is not an IP address or host name'),
        ], reason: host);
      }
      expect(
        () => parseRelayConfig(
          '',
          overrides: const ConfigOverrides(host: '127.0.0.1:9000'),
        ),
        throwsA(
          isA<ConfigException>().having((e) => e.problems, 'problems', [
            startsWith('--host:'),
          ]),
        ),
      );
    });

    test('reports every problem with its path', () {
      final problems = problemsOf('''
server:
  port: 99999
  colour: blue
upstreams:
  - id: Bad Id
    url: ftp://example.com
  - id: ok
    url: https://example.com
    retry:
      max_attempts: 0
    cache:
      metadata_ttl: soon
''');
      expect(problems, contains(startsWith('server.port:')));
      expect(problems, contains(startsWith('server.colour: unknown setting')));
      expect(problems, contains(startsWith('upstreams[0].id:')));
      expect(problems, contains(startsWith('upstreams[0].url:')));
      expect(
        problems,
        contains(startsWith('upstreams[1].retry.max_attempts:')),
      );
      expect(
        problems,
        contains(startsWith('upstreams[1].cache.metadata_ttl:')),
      );
    });

    test('plain http upstreams need allow_http', () {
      expect(
        problemsOf('''
upstreams:
  - id: main
    url: http://pub.internal
'''),
        [contains('plain http is refused')],
      );
    });

    test('credentials in URLs are refused', () {
      expect(
        problemsOf('''
upstreams:
  - id: main
    url: https://user:secret@pub.internal
'''),
        [contains('must not embed credentials')],
      );
    });

    test('inline secrets are refused unless allowed', () {
      const yaml = '''
upstreams:
  - id: main
    url: https://pub.internal
    auth:
      token: abc
''';
      expect(problemsOf(yaml), [contains('inline secrets are refused')]);
      final allowed = parseRelayConfig(
        '$yaml\nsecurity:\n  allow_inline_secrets: true\n',
        environment: const {},
      );
      expect(allowed.upstreams['main']!.auth.token!.value, 'abc');
    });

    test('missing token environment variables are reported, once', () {
      final problems = problemsOf('''
upstreams:
  - id: main
    url: https://pub.dev
  - id: private
    url: https://pub.internal
    auth:
      token_env: PRIVATE_TOKEN
routes:
  - prefix: /private/
    upstream: private
''');
      expect(problems, [contains('PRIVATE_TOKEN is not set')]);
    });

    test('secrets never appear in toString', () {
      final config = parseRelayConfig(
        '''
upstreams:
  - id: main
    url: https://pub.internal
    auth:
      token_env: TOKEN
''',
        environment: {'TOKEN': 'super-secret-value'},
      );
      final secret = config.upstreams['main']!.auth.token!;
      expect('$secret', isNot(contains('super-secret-value')));
      expect('$secret', contains('env:TOKEN'));
    });

    test('route prefixes may not shadow the Pub API or admin paths', () {
      for (final prefix in ['/api/', '/packages/x/', '/-/']) {
        expect(
          problemsOf('''
upstreams:
  - id: main
    url: https://pub.dev
routes:
  - prefix: $prefix
    upstream: main
'''),
          [anyOf(contains('is reserved'), contains('invalid route prefix'))],
          reason: prefix,
        );
      }
      expect(
        problemsOf('''
upstreams:
  - id: main
    url: https://pub.dev
routes:
  - prefix: /a/../b/
    upstream: main
'''),
        [contains('invalid route prefix')],
      );
    });

    test('routes must name existing upstreams; ids must be unique', () {
      final problems = problemsOf('''
upstreams:
  - id: main
    url: https://pub.dev
  - id: main
    url: https://pub.dev
routes:
  - prefix: /x/
    upstream: nope
''');
      expect(problems, contains(contains('duplicate upstream id')));
      expect(problems, contains(contains('no upstream has id "nope"')));
    });

    group('reports', () {
      const pubDev = '''
upstreams:
  - id: pub-dev
    url: https://pub.dev
''';
      const gitSource = '''
git:
  sources:
    - id: hub
      url: https://github.com/
      repositories: [acme/*]
''';
      // Each case: a broken configuration and a fragment of the problem it
      // must report.
      final cases = <String, String>{
        '<root>: must be a mapping': '[1, 2]',
        'must be a list': 'upstreams: {a: 1}',
        'upstreams[0].id: is required': 'upstreams:\n  - url: https://pub.dev',
        'upstreams[0].url: is required': 'upstreams:\n  - id: main',
        'must not have a query':
            'upstreams:\n  - id: main\n    url: https://pub.dev/?x=1',
        'must be a list of host names':
            'upstreams:\n  - id: main\n    url: https://pub.dev\n    allowed_hosts: x',
        'invalid host':
            'upstreams:\n  - id: main\n    url: https://pub.dev\n    allowed_hosts: ["a/b"]',
        'unknown mode':
            'upstreams:\n  - id: main\n    url: https://pub.dev\n    auth: {mode: magic}',
        'only used with mode: token':
            'upstreams:\n  - id: main\n    url: https://pub.dev\n    auth: {mode: none, token_env: X}',
        'use only one of':
            'upstreams:\n  - id: main\n    url: https://pub.dev\n    auth: {token_env: X, token_file: f}',
        'needs one of token_env or token_file':
            'auth:\n  tokens:\n    - name: a',
        'cannot read': 'auth:\n  tokens:\n    - token_file: /nonexistent/token',
        'duplicate token name':
            'auth:\n  tokens:\n    - {name: a, token_env: T}\n    - {name: a, token_env: T}',
        'no upstream or git source has id':
            'auth:\n  tokens:\n    - {token_env: T, upstreams: [nope]}',
        'must be a list of upstream ids':
            'auth:\n  tokens:\n    - {token_env: T, upstreams: x}',
        'auth.tokens: must be a list': 'auth:\n  tokens: x',
        'must be a list of CIDRs': 'security:\n  allowed_networks: x',
        'default_upstream: no upstream': '${pubDev}default_upstream: nope',
        'routes: must be a list': '${pubDev}routes: x',
        'prefix: is required': '${pubDev}routes:\n  - upstream: pub-dev',
        'exactly one of upstream or upstreams':
            '${pubDev}routes:\n  - {prefix: /a/, upstream: pub-dev, upstreams: [pub-dev]}',
        'non-empty list of ids':
            '${pubDev}routes:\n  - {prefix: /a/, upstreams: []}',
        'lists an id twice':
            '${pubDev}routes:\n  - {prefix: /a/, upstreams: [pub-dev, pub-dev]}',
        'duplicate route prefix':
            '${pubDev}routes:\n  - {prefix: /a/, upstream: pub-dev}\n  - {prefix: a, upstream: pub-dev}',
        'public_url: must not have a query':
            'server:\n  public_url: https://r.example.com/?q',
        'must be a string': 'server:\n  host: [1]',
        'must be true or false': 'server:\n  trust_proxy_headers: maybe',
        'is not a size': 'cache:\n  max_archive_size: huge',
        'unknown level': 'logging:\n  level: loud',
        'git.sources: must be a list': 'git:\n  sources: x',
        'git.sources[0].id: is required':
            'git:\n  sources:\n    - {url: https://github.com/, repositories: [a/*]}',
        'git.sources[0].url: is required':
            'git:\n  sources:\n    - {id: hub, repositories: [a/*]}',
        'must be a plain base URL':
            'git:\n  sources:\n    - {id: hub, url: "https://github.com/?x", repositories: [a/*]}',
        'must list at least one repository pattern':
            'git:\n  sources:\n    - {id: hub, url: https://github.com/}',
        'duplicate git source id':
            'git:\n  sources:\n    - {id: hub, url: https://github.com/, repositories: [a/*]}\n'
            '    - {id: hub, url: https://github.com/, repositories: [a/*]}',
        'also an upstream id':
            '${gitSource}upstreams:\n  - id: hub\n    url: https://pub.dev',
        'source: is required':
            '${gitSource}upstreams:\n  - id: v\n    git: {packages: {a: acme/a}}',
        'must map package names':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: [x]}',
        'invalid package name':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: {Bad: acme/a}}',
        'repository: is required':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: {a: {path: x}}}',
        'invalid repository':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: {a: "acme/../x"}}',
        'invalid path':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: {a: {repository: acme/a, path: "../x"}}}',
        'must be a list of branch names':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: {a: acme/a}, snapshot_branches: main}',
        'invalid branch':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: {a: acme/a}, snapshot_branches: ["a..b"]}',
        'must be a template with {{package}}':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, convention: {repository: acme/x, names: [a]}}',
        'duplicate upstream id':
            '${gitSource}upstreams:\n  - id: v\n    git: {source: hub, packages: {a: acme/a}}\n'
            '  - id: v\n    git: {source: hub, packages: {b: acme/b}}',
      };
      for (final MapEntry(key: fragment, value: yaml) in cases.entries) {
        test(fragment, () {
          expect(problemsOf(yaml), contains(contains(fragment)), reason: yaml);
        });
      }

      test('--port out of range', () {
        expect(
          () => parseRelayConfig(
            '',
            environment: const {},
            overrides: const ConfigOverrides(port: 70000),
          ),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.problems,
              'problems',
              contains(contains('--port')),
            ),
          ),
        );
      });

      test('an empty token file', () async {
        final dir = await Directory.systemTemp.createTemp('token_');
        addTearDown(() => dir.delete(recursive: true));
        final file = File(p.join(dir.path, 'empty'))..writeAsStringSync('\n');
        expect(
          problemsOf('auth:\n  tokens:\n    - token_file: ${file.path}'),
          contains(contains('is empty')),
        );
      });
    });

    test('log level names', () {
      expect(parseLogLevel('error'), Level.SEVERE);
      expect(parseLogLevel('off'), Level.OFF);
      expect(parseLogLevel('warn'), Level.WARNING);
      expect(parseLogLevel('nope'), isNull);
    });

    test('auth.required without tokens is refused', () {
      expect(
        problemsOf('''
auth:
  required: true
'''),
        [contains('no client could use the relay')],
      );
    });

    test('short client tokens are refused', () {
      expect(
        problemsOf(
          '''
auth:
  tokens:
    - token_env: T
''',
          env: {'T': 'short'},
        ),
        [contains('too short')],
      );
    });

    test('invalid CIDRs are reported', () {
      expect(
        problemsOf('''
security:
  allowed_networks: [10.0.0.0/33, not-an-ip]
'''),
        hasLength(2),
      );
    });

    test('YAML syntax errors are reported', () {
      expect(problemsOf('server: [unclosed'), [
        startsWith('YAML syntax error'),
      ]);
    });

    test('a missing configuration file is reported', () {
      expect(
        () => loadRelayConfig(File('/nonexistent/pub_relay.yaml')),
        throwsA(isA<ConfigException>()),
      );
    });
  });
}
