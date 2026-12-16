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

  group('validation', () {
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
