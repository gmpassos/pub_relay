@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';
import 'package:pub_relay/src/cli/cli.dart';
import 'package:test/test.dart';

import '../support/mock_upstream.dart';

/// Runs the CLI in-process and captures its output.
Future<(int, String, String)> run(
  List<String> args, {
  Map<String, String> environment = const {},
  void Function(PubRelayServer)? onServerStarted,
  Future<void>? stopSignal,
}) async {
  final out = StringBuffer();
  final err = StringBuffer();
  final code = await runCli(
    args,
    out: out,
    err: err,
    environment: environment,
    onServerStarted: onServerStarted,
    stopSignal: stopSignal,
  );
  return (code, '$out', '$err');
}

void main() {
  late Directory dir;
  late MockUpstream upstream;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pub_relay_cli_');
    addTearDown(() => dir.delete(recursive: true));
    upstream = await MockUpstream.start();
    addTearDown(upstream.close);
  });

  File writeConfig(String yaml) =>
      File(p.join(dir.path, 'pub_relay.yaml'))..writeAsStringSync(yaml);

  test('--version', () async {
    final (code, out, _) = await run(['--version']);
    expect(code, 0);
    expect(out.trim(), 'pub_relay $pubRelayVersion');
  });

  group('default configuration location', () {
    late Directory home;

    setUp(() {
      home = Directory(p.join(dir.path, 'user'))..createSync();
    });

    test(
      'uses ~/.pub_relay/pub_relay.yaml with its cache next to it',
      () async {
        // Windows uses %USERPROFILE%\pub_relay; the resolver is unit-tested
        // for both layouts, this checks the CLI end to end.
        final relayHome = Directory(
          p.join(home.path, Platform.isWindows ? 'pub_relay' : '.pub_relay'),
        )..createSync();
        File(p.join(relayHome.path, 'pub_relay.yaml')).writeAsStringSync('''
upstreams:
  - id: from-home
    url: ${upstream.url}
    allow_http: true
''');
        final (code, out, err) = await run(
          ['config', 'check'],
          environment: {'HOME': home.path, 'USERPROFILE': home.path},
        );
        expect(code, ExitCodes.ok, reason: err);
        expect(out, contains('→ from-home'));
        expect(out, contains('(default location)'));
        expect(out, contains(p.join(relayHome.path, 'cache')));
      },
    );

    test('the home config uses the home cache however it is found', () async {
      final custom = Directory(p.join(dir.path, 'custom'))..createSync();
      final file = File(p.join(custom.path, 'pub_relay.yaml'))
        ..writeAsStringSync('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
''');
      final env = {pubRelayHomeEnvVar: custom.path};
      final (byFlag, flagOut, _) = await run([
        'config',
        'check',
        '-c',
        file.path,
      ], environment: env);
      final (byEnv, envOut, _) = await run(
        ['config', 'check'],
        environment: {...env, 'PUB_RELAY_CONFIG': file.path},
      );
      expect([byFlag, byEnv], everyElement(ExitCodes.ok));
      final homeCache = p.join(custom.path, 'cache');
      expect(flagOut, contains(homeCache));
      expect(envOut, contains(homeCache));
    });

    test('PUB_RELAY_HOME overrides the directory', () async {
      final custom = Directory(p.join(dir.path, 'custom'))..createSync();
      File(p.join(custom.path, 'pub_relay.yaml')).writeAsStringSync('''
upstreams:
  - id: custom
    url: ${upstream.url}
    allow_http: true
''');
      final (code, out, _) = await run(
        ['config', 'check'],
        environment: {'HOME': home.path, pubRelayHomeEnvVar: custom.path},
      );
      expect(code, ExitCodes.ok);
      expect(out, contains('→ custom'));
      expect(out, contains(p.join(custom.path, 'cache')));
    });

    test('without a config file the cache still goes to the home', () async {
      final custom = p.join(dir.path, 'empty-home');
      final (code, out, _) = await run(
        ['config', 'check'],
        environment: {pubRelayHomeEnvVar: custom},
      );
      expect(code, ExitCodes.ok);
      expect(out, contains('built-in defaults'));
      expect(out, contains(p.join(custom, 'cache')));
    });

    test('--config and an explicit cache.directory still win', () async {
      final custom = Directory(p.join(dir.path, 'custom'))..createSync();
      File(
        p.join(custom.path, 'pub_relay.yaml'),
      ).writeAsStringSync('upstreams: [{id: ignored, url: https://x.dev}]');
      final config = writeConfig('''
cache:
  directory: my-cache
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
''');
      final (code, out, _) = await run(
        ['config', 'check', '-c', config.path],
        environment: {pubRelayHomeEnvVar: custom.path},
      );
      expect(code, ExitCodes.ok);
      expect(out, contains('→ main'));
      expect(out, contains(p.join(dir.path, 'my-cache')));
    });
  });

  test('config check accepts a valid file and summarizes it', () async {
    final config = writeConfig('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
''');
    final (code, out, _) = await run(['config', 'check', '-c', config.path]);
    expect(code, ExitCodes.ok);
    expect(out, contains('Configuration is valid'));
    expect(out, contains('→ main'));
  });

  test('config check reports problems with exit code 78', () async {
    final config = writeConfig('''
upstreams:
  - id: main
    url: http://insecure.example
''');
    final (code, _, err) = await run(['config', 'check', '-c', config.path]);
    expect(code, ExitCodes.config);
    expect(err, contains('upstreams[0].url'));
  });

  test('invalid options are usage errors', () async {
    final (code, _, err) = await run(['serve', '--log-level', 'loud']);
    expect(code, ExitCodes.usage);
    expect(err, contains('log-level'));
  });

  test('serve, health and stats work end to end', () async {
    final v = upstream.publish('alpha', '1.0.0');
    final config = writeConfig('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
''');
    final stop = Completer<void>();
    final started = Completer<PubRelayServer>();
    final serving = run(
      [
        '-c',
        config.path,
        '--host',
        '127.0.0.1',
        '--port',
        '0',
        '--cache-dir',
        p.join(dir.path, 'cache'),
        '--log-level',
        'warning',
      ],
      onServerStarted: started.complete,
      stopSignal: stop.future,
    );
    final server = await started.future;
    final url = server.localUrl.toString();

    final archive = await HttpClient()
        .getUrl(server.localUrl.resolve('packages/alpha/versions/1.0.0.tar.gz'))
        .then((r) => r.close())
        .then((r) => r.fold<List<int>>([], (a, b) => a..addAll(b)));
    expect(archive, v.archive);

    final (healthCode, healthOut, _) = await run(['health', '--url', url]);
    expect(healthCode, 0);
    expect(healthOut, contains('healthy'));

    final (statsCode, statsOut, _) = await run(['stats', '--url', url]);
    expect(statsCode, 0);
    expect(statsOut, contains('Bandwidth saved'));
    expect(statsOut, contains('[main]'));

    final (jsonCode, jsonOut, _) = await run(
      ['stats', '--json'],
      environment: {urlEnvVar: url},
    );
    expect(jsonCode, 0);
    expect(jsonOut, contains('"cache_misses": 1'));

    stop.complete();
    final (serveCode, serveOut, _) = await serving;
    expect(serveCode, 0);
    expect(serveOut, contains('pub_relay $pubRelayVersion'));
    expect(serveOut, contains('export PUB_HOSTED_URL='));
  });

  group('setup-client', () {
    const token = 'ci-token-0123456789abcdef';
    late PubRelayServer server;

    setUp(() async {
      final config = writeConfig('''
git:
  sources:
    - id: hub
      url: https://github.com/
      repositories: [acme/*, tools/cli]
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
auth:
  tokens:
    - name: ci
      token_env: RELAY_CI_TOKEN
''');
      final stop = Completer<void>();
      final started = Completer<PubRelayServer>();
      final serving = run(
        [
          '-c',
          config.path,
          '--host',
          '127.0.0.1',
          '--port',
          '0',
          '--cache-dir',
          p.join(dir.path, 'cache'),
        ],
        environment: {'RELAY_CI_TOKEN': token},
        onServerStarted: started.complete,
        stopSignal: stop.future,
      );
      server = await started.future;
      addTearDown(() async {
        stop.complete();
        await serving;
      });
    });

    test('--dry-run prints the pub and git settings', () async {
      final url = server.localUrl.toString();
      final (code, out, err) = await run(
        ['setup-client', '--url', url, '--dry-run'],
        environment: {tokenEnvVar: token},
      );
      expect(code, 0, reason: err);
      final relayGit = '${url}git/github.com/';
      expect(out, contains('dart pub token add $url --env-var $tokenEnvVar'));
      expect(
        out,
        contains('url.${relayGit}acme/.insteadOf https://github.com/acme/'),
      );
      expect(
        out,
        contains('url.${relayGit}acme/.insteadOf git@github.com:acme/'),
      );
      expect(
        out,
        contains(
          'url.${relayGit}tools/cli.git.insteadOf https://github.com/tools/cli.git',
        ),
      );
      expect(out, contains('credential.$url.helper'));
      expect(out, contains('password=\${$tokenEnvVar}'));
      expect(out, isNot(contains(token)), reason: 'the token is never stored');
      expect(out, contains('export PUB_HOSTED_URL='));
    });

    test('applies git settings (isolated git config)', () async {
      if (Process.runSync('git', ['--version']).exitCode != 0) return;
      final gitConfig = File(p.join(dir.path, 'gitconfig'))..createSync();
      final env = {
        tokenEnvVar: token,
        'GIT_CONFIG_GLOBAL': gitConfig.path,
        'GIT_CONFIG_NOSYSTEM': '1',
      };
      final url = server.localUrl.toString();
      final (code, _, err) = await run([
        'setup-client',
        '--url',
        url,
        '--no-pub',
      ], environment: env);
      expect(code, 0, reason: err);
      // Running it twice does not duplicate entries.
      await run(['setup-client', '--url', url, '--no-pub'], environment: env);
      final values = Process.runSync('git', [
        'config',
        '--file',
        gitConfig.path,
        '--get-all',
        'url.${url}git/github.com/acme/.insteadOf',
      ]);
      expect('${values.stdout}'.trim().split('\n'), [
        'https://github.com/acme/',
        'git@github.com:acme/',
      ]);
      expect(gitConfig.readAsStringSync(), isNot(contains(token)));

      // git resolves the relay credential from the environment.
      final fill = await Process.start('git', [
        'credential',
        'fill',
      ], environment: env);
      fill.stdin.write('protocol=http\nhost=${server.localUrl.authority}\n\n');
      await fill.stdin.close();
      final output = await utf8.decodeStream(fill.stdout);
      await fill.exitCode;
      expect(output, contains('password=$token'));
    });

    test('without a token: hosted URL only, nothing stored', () async {
      final (code, out, _) = await run([
        'setup-client',
        '--url',
        server.localUrl.toString(),
        '--dry-run',
      ]);
      // auth is required, so client-config refuses without a token.
      expect(code, ExitCodes.failure);
      expect(out, isEmpty);
    });
  });

  group('secure by default', () {
    test('config check refuses a reachable relay without a token', () async {
      final config = writeConfig('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
''');
      var (code, out, err) = await run(['config', 'check', '-c', config.path]);
      expect(code, 0, reason: err);
      expect(out, contains('Listening:   http://127.0.0.1:8080/'));
      expect(out, contains('Client auth: none (local only)'));

      (code, _, err) = await run([
        'config',
        'check',
        '-c',
        config.path,
        '--host',
        '0.0.0.0',
      ]);
      expect(code, ExitCodes.config);
      expect(err, contains('server.host 0.0.0.0 makes this relay reachable'));
    });

    test('an opted-out relay warns that anyone can use it', () async {
      final config = writeConfig('''
server:
  host: 0.0.0.0
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
auth:
  required: false
''');
      final (code, out, err) = await run([
        'config',
        'check',
        '-c',
        config.path,
      ]);
      expect(code, 0, reason: err);
      expect(
        out,
        contains(
          'Client auth: NONE: anyone who can reach any address of this '
          'machine on port 8080 can use it',
        ),
      );
    });

    test('the warning names where the relay is reached', () async {
      for (final (server, reach) in [
        ('host: relay.lan', 'http://relay.lan:8080/'),
        (
          'public_url: https://pub-relay.example.com',
          'https://pub-relay.example.com/',
        ),
      ]) {
        final config = writeConfig('''
server:
  $server
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
auth:
  required: false
  tokens:
    - name: dev
      token_env: DEV_TOKEN
security:
  allowed_networks: [10.0.0.0/8]
''');
        final (code, out, err) = await run(
          ['config', 'check', '-c', config.path],
          environment: {'DEV_TOKEN': 'a-dev-token-0123456789'},
        );
        expect(code, 0, reason: err);
        // Tokens listed but optional: still open to whoever reaches it.
        expect(
          out,
          contains(
            'Client auth: optional, 1 token(s); NONE: anyone who can reach '
            '$reach can use it, networks 10.0.0.0/8',
          ),
        );
      }
    });

    test(
      'a reachable relay with a token refuses requests without it',
      () async {
        upstream.publish('alpha', '1.0.0');
        final config = writeConfig('''
server:
  host: 0.0.0.0
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
auth:
  tokens:
    - name: dev
      token_env: DEV_TOKEN
''');
        final stop = Completer<void>();
        final started = Completer<PubRelayServer>();
        final serving = run(
          [
            '-c',
            config.path,
            '--port',
            '0',
            '--cache-dir',
            p.join(dir.path, 'cache'),
            '--log-level',
            'off',
          ],
          environment: {'DEV_TOKEN': 'a-dev-token-0123456789'},
          onServerStarted: started.complete,
          stopSignal: stop.future,
        );
        final server = await started.future;
        final url = Uri.parse(
          'http://127.0.0.1:${server.port}/api/packages/alpha',
        );
        Future<int> status([String? token]) async {
          final client = HttpClient();
          try {
            final request = await client.getUrl(url);
            if (token != null) {
              request.headers.set('authorization', 'Bearer $token');
            }
            final response = await request.close();
            await response.drain<void>();
            return response.statusCode;
          } finally {
            client.close(force: true);
          }
        }

        expect(await status(), 401);
        expect(await status('wrong-token-0123456789'), 401);
        expect(await status('a-dev-token-0123456789'), 200);
        stop.complete();
        final (code, out, _) = await serving;
        expect(code, 0);
        expect(out, contains('Client auth: required, 1 token(s)'));
      },
    );
  });

  group('error paths', () {
    test('invalid --port, --url, --timeout and --token-env', () async {
      expect(
        (await run(['config', 'check', '--port', 'abc'])).$1,
        ExitCodes.config,
      );
      for (final command in ['stats', 'health', 'setup-client']) {
        expect(
          (await run([command, '--url', 'not a url'])).$1,
          ExitCodes.usage,
          reason: command,
        );
        expect(
          (await run([command, '--timeout', 'soon'])).$1,
          ExitCodes.usage,
          reason: command,
        );
      }
      expect(
        (await run(['setup-client', '--token-env', 'BAD-NAME'])).$1,
        ExitCodes.usage,
      );
    });

    test('commands report an unreachable relay', () async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final url = 'http://127.0.0.1:${socket.port}/';
      await socket.close();
      for (final command in ['stats', 'setup-client']) {
        final (code, _, err) = await run([
          command,
          '--url',
          url,
          '--timeout',
          '2s',
        ]);
        expect(code, ExitCodes.unavailable, reason: command);
        expect(err, contains('Cannot reach'));
      }
    });

    test('serve reports a busy port and a cache identity conflict', () async {
      final busy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(busy.close);
      // Open on purpose: one run binds a non-local address (192.0.2.1).
      final config = writeConfig('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
auth:
  required: false
''');
      final cacheDir = p.join(dir.path, 'cache');
      final (busyCode, busyOut, busyErr) = await run([
        '-c',
        config.path,
        '--host',
        '127.0.0.1',
        '--port',
        '${busy.port}',
        '--cache-dir',
        cacheDir,
      ]);
      expect(busyCode, ExitCodes.unavailable);
      // The configuration is shown before the attempt, with the failure.
      expect(busyOut, contains('pub_relay $pubRelayVersion'));
      expect(busyOut, contains('Listening:   http://127.0.0.1:${busy.port}/'));
      expect(busyOut, contains('Routes:'));
      expect(busyOut, isNot(contains('Point clients')));
      expect(busyErr, contains('Cannot listen on 127.0.0.1:${busy.port}'));
      expect(busyErr, contains('choose another port with --port'));

      // An address that is not this machine's (TEST-NET-1, RFC 5737).
      final (foreignCode, _, foreignErr) = await run([
        '-c',
        config.path,
        '--host',
        '192.0.2.1',
        '--port',
        '0',
        '--cache-dir',
        cacheDir,
      ]);
      expect(foreignCode, ExitCodes.unavailable);
      expect(foreignErr, contains('Cannot listen on 192.0.2.1:0'));
      expect(foreignErr, contains('is an address of this machine'));

      // The cache now records "main" as this upstream; point it elsewhere.
      final moved = writeConfig('''
upstreams:
  - id: main
    url: https://elsewhere.example.com/
''');
      final (code, _, err) = await run([
        '-c',
        moved.path,
        '--port',
        '0',
        '--cache-dir',
        cacheDir,
      ]);
      expect(code, ExitCodes.config);
      expect(err, contains('new id'));
    });

    test('stats needing an admin token, and an unhealthy relay', () async {
      final fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fake.close(force: true));
      fake.listen((request) {
        final health = request.uri.path.endsWith('health');
        request.response
          ..statusCode = health ? 503 : 401
          ..headers.contentType = ContentType.json
          ..write(
            health
                ? '{"status": "degraded", "cache_writable": false}'
                : '{"error": {"code": "MissingAuthentication", "message": "token please"}}',
          )
          ..close();
      });
      final url = 'http://127.0.0.1:${fake.port}/';
      final (statsCode, _, statsErr) = await run(['stats', '--url', url]);
      expect(statsCode, ExitCodes.failure);
      expect(statsErr, contains('token please'));
      final (healthCode, _, healthErr) = await run(['health', '--url', url]);
      expect(healthCode, ExitCodes.failure);
      expect(healthErr, contains('cache not writable'));
    });

    test('serve logs requests at debug level, with secrets redacted', () async {
      upstream.publish('alpha', '1.0.0');
      final config = writeConfig('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
    auth:
      token_env: SECRET_UPSTREAM_TOKEN
''');
      final stop = Completer<void>();
      final started = Completer<PubRelayServer>();
      final out = StringBuffer();
      final err = StringBuffer();
      final serving = runCli(
        [
          '-c',
          config.path,
          '--host',
          '127.0.0.1',
          '--port',
          '0',
          '--cache-dir',
          p.join(dir.path, 'cache'),
          '--log-level',
          'debug',
        ],
        out: out,
        err: err,
        environment: {'SECRET_UPSTREAM_TOKEN': 'super-secret-upstream'},
        onServerStarted: started.complete,
        stopSignal: stop.future,
      );
      final server = await started.future;
      await HttpClient()
          .getUrl(server.localUrl.resolve('api/packages/alpha'))
          .then((r) => r.close())
          .then((r) => r.drain<void>());
      stop.complete();
      expect(await serving, ExitCodes.ok);
      expect('$err', contains('/api/packages/alpha 200 MISS'));
      expect('$out$err', isNot(contains('super-secret-upstream')));
      expect('$out', contains('token from env:SECRET_UPSTREAM_TOKEN'));
    });

    test('config check describes git sources, views and passthrough', () async {
      final config = writeConfig('''
git:
  sources:
    - id: hub
      url: https://github.com/
      repositories: [acme/*]
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: private
    url: https://pub.internal.example.com/
    auth: {mode: passthrough}
  - id: acme
    git:
      source: hub
      packages: {acme_core: acme/acme_core}
      convention: {repository: "acme/{{package}}", names: ["acme_*"]}
routes:
  - prefix: /
    upstreams: [acme, pub-dev]
  - prefix: /private/
    upstream: private
''');
      final (code, out, _) = await run(['config', 'check', '-c', config.path]);
      expect(code, ExitCodes.ok);
      expect(
        out,
        contains('git packages from "hub" (owns: acme_core, acme_*)'),
      );
      expect(out, contains('client token passthrough'));
      expect(out, contains('Git sources'));
    });
  });

  test('health fails when nothing is listening', () async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    final (code, _, err) = await run([
      'health',
      '--url',
      'http://127.0.0.1:$port/',
      '--timeout',
      '2s',
    ]);
    expect(code, ExitCodes.unavailable);
    expect(err, contains('unhealthy'));
  });
}
