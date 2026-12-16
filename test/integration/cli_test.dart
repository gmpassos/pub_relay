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
          ['check-config'],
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
        'check-config',
        '-c',
        file.path,
      ], environment: env);
      final (byEnv, envOut, _) = await run(
        ['check-config'],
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
        ['check-config'],
        environment: {'HOME': home.path, pubRelayHomeEnvVar: custom.path},
      );
      expect(code, ExitCodes.ok);
      expect(out, contains('→ custom'));
      expect(out, contains(p.join(custom.path, 'cache')));
    });

    test('without a config file the cache still goes to the home', () async {
      final custom = p.join(dir.path, 'empty-home');
      final (code, out, _) = await run(
        ['check-config'],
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
        ['check-config', '-c', config.path],
        environment: {pubRelayHomeEnvVar: custom.path},
      );
      expect(code, ExitCodes.ok);
      expect(out, contains('→ main'));
      expect(out, contains(p.join(dir.path, 'my-cache')));
    });
  });

  test('check-config accepts a valid file and summarizes it', () async {
    final config = writeConfig('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
''');
    final (code, out, _) = await run(['check-config', '-c', config.path]);
    expect(code, ExitCodes.ok);
    expect(out, contains('Configuration is valid'));
    expect(out, contains('→ main'));
  });

  test('check-config reports problems with exit code 78', () async {
    final config = writeConfig('''
upstreams:
  - id: main
    url: http://insecure.example
''');
    final (code, _, err) = await run(['check-config', '-c', config.path]);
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
