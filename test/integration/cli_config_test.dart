@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:dart_service_manager/dart_service_manager.dart' as svc;
import 'package:omnytui/testing.dart';
import 'package:path/path.dart' as p;
import 'package:pub_relay/src/cli/cli.dart';
import 'package:pub_relay/src/util/user_home.dart'
    show pubRelayHome, pubRelayHomeEnvVar;
import 'package:test/test.dart';

import '../support/fake_service_manager.dart';

void main() {
  late Directory dir;
  late Directory home;
  late Map<String, String> env;
  late svc.DartServiceManager manager;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pub_relay_config_');
    addTearDown(() => dir.delete(recursive: true));
    home = Directory(p.join(dir.path, 'home'))..createSync();
    env = {pubRelayHomeEnvVar: home.path};
    manager = fakeServiceManager(
      FakeServiceDriver(),
      p.join(dir.path, 'registry'),
    );
  });

  /// Runs the CLI in-process; [editor] replaces the process `config edit`
  /// starts, [terminal] the terminal of the full-screen commands.
  Future<(int, String, String)> run(
    List<String> args, {
    Map<String, String>? environment,
    Future<int> Function(List<String> argv)? editor,
    FakeTerminal? terminal,
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      args,
      out: out,
      err: err,
      environment: environment ?? env,
      terminal: terminal,
      serviceManager: ({required bool verbose}) => manager,
      systemServiceDefined: () => false,
      updateProcesses: UpdateProcesses(
        runInherited: editor ?? (_) async => 0,
        hasTerminal: () => false,
      ),
    );
    return (code, '$out', '$err');
  }

  String defaultConfig() => p.join(home.path, 'pub_relay.yaml');

  test('check-config is gone: config check replaces it', () async {
    final (code, _, err) = await run(['check-config']);
    expect(code, ExitCodes.usage);
    expect(err, contains('Could not find a command named "check-config"'));
  });

  group('config path', () {
    test('lists the lookup order and marks the file used', () async {
      File(defaultConfig()).writeAsStringSync('logging:\n  level: info\n');
      final (code, out, _) = await run(['config', 'path']);
      expect(code, 0);
      expect(out, contains('--config'));
      expect(out, contains('\$PUB_RELAY_CONFIG'));
      expect(out, contains('(not set)'));
      expect(out, contains('→ 4. default location'));
      expect(out, contains('Using:     ${defaultConfig()} (default location)'));
      expect(out, contains('Cache:     ${p.join(home.path, 'cache')}'));
      expect(
        out,
        contains('Env file:  ${p.join(home.path, 'pub_relay.env')} (none)'),
      );
    });

    test('an explicit file that is missing is still the one used', () async {
      final missing = p.join(dir.path, 'nope.yaml');
      final (code, out, _) = await run(['config', 'path', '-c', missing]);
      expect(code, 0);
      expect(out, contains('→ 1. --config'));
      expect(out, contains('$missing  missing'));
      expect(out, contains('config init'));
    });

    test('without any file: the built-in defaults', () async {
      final (code, out, _) = await run(['config', 'path']);
      expect(code, 0);
      expect(out, contains('none (built-in defaults'));
      expect(out, isNot(contains('→')));
    });
  });

  group('config show', () {
    test('summarizes without reading tokens', () async {
      File(defaultConfig()).writeAsStringSync('''
server:
  host: 0.0.0.0
auth:
  tokens:
    - name: ci
      token_env: UNSET_TOKEN_FOR_SHOW
''');
      // `config check` needs the token; `show` does not.
      expect((await run(['config', 'check'])).$1, ExitCodes.config);
      final (code, out, err) = await run(['config', 'show']);
      expect(code, 0, reason: err);
      expect(out, contains('Client auth: required, 1 token(s)'));
    });

    test('--raw prints the file', () async {
      File(
        defaultConfig(),
      ).writeAsStringSync('# hello\nlogging:\n  level: info\n');
      final (code, out, _) = await run(['config', 'show', '--raw']);
      expect(code, 0);
      expect(out, '# hello\nlogging:\n  level: info\n');
    });

    test('--raw needs a file', () async {
      expect((await run(['config', 'show', '--raw'])).$1, ExitCodes.config);
      final missing = p.join(dir.path, 'missing.yaml');
      final (code, _, err) = await run([
        'config',
        'show',
        '--raw',
        '-c',
        missing,
      ]);
      expect(code, ExitCodes.config);
      expect(err, contains('not found'));
    });

    test('reports an invalid file', () async {
      File(defaultConfig()).writeAsStringSync('server:\n  port: x\n');
      final (code, _, err) = await run(['config', 'show']);
      expect(code, ExitCodes.config);
      expect(err, contains('server.port'));
    });
  });

  group('config init', () {
    test('writes a valid starter at the default location', () async {
      final (code, out, err) = await run([
        'config',
        'init',
        '--port',
        '8888',
        '--upstream',
        'onepub=https://onepub.dev/api/your-org-id/',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('Wrote ${defaultConfig()}'));
      final text = File(defaultConfig()).readAsStringSync();
      expect(text, contains('port: 8888'));
      expect(text, contains('prefix: "/onepub/"'));
      expect((await run(['config', 'check'])).$1, 0);
    });

    test(
      'refuses to replace a file without --force, keeps a backup with it',
      () async {
        File(defaultConfig()).writeAsStringSync('# mine\n');
        var (code, _, err) = await run(['config', 'init']);
        expect(code, ExitCodes.failure);
        expect(err, contains('already exists'));
        (code, _, err) = await run(['config', 'init', '--force']);
        expect(code, 0, reason: err);
        expect(File('${defaultConfig()}.bak').readAsStringSync(), '# mine\n');
      },
    );

    test('warns when the relay would be reachable by others', () async {
      final (code, out, _) = await run(['config', 'init', '--host', '0.0.0.0']);
      expect(code, 0);
      expect(out, contains('clients need a token'));
    });

    test('rejects bad options and invalid upstreams before writing', () async {
      expect(
        (await run(['config', 'init', '--port', 'x'])).$1,
        ExitCodes.usage,
      );
      expect(
        (await run(['config', 'init', '--upstream', 'nourl'])).$1,
        ExitCodes.usage,
      );
      final (code, _, err) = await run([
        'config',
        'init',
        '--upstream',
        'Bad Id=https://x.example/',
      ]);
      expect(code, ExitCodes.config);
      expect(err, contains('must be lowercase'));
      expect(File(defaultConfig()).existsSync(), isFalse);
      // YAML syntax in an id is a bad id, not a crash.
      final (yamlCode, _, yamlErr) = await run([
        'config',
        'init',
        '--upstream',
        'a: b=https://x.example/',
      ]);
      expect(yamlCode, ExitCodes.config);
      expect(yamlErr, contains('must be lowercase'));
    });

    test(
      'needs somewhere to write',
      () async {
        // No home (no HOME, USERPROFILE or PUB_RELAY_HOME) and no --config.
        final (code, _, err) = await run([
          'config',
          'init',
        ], environment: const {});
        expect(code, ExitCodes.config);
        expect(err, contains('No configuration file'));
      },
      // On Linux the home is also found in /etc/passwd, so an empty
      // environment still has one, and init would write the real
      // ~/.pub_relay/pub_relay.yaml: run only where none can be found.
      skip: pubRelayHome(environment: const {}) != null
          ? 'this machine has a home without HOME (/etc/passwd)'
          : false,
    );
  });

  group('config edit', () {
    test('creates the file, runs the editor, then checks it', () async {
      List<String>? ran;
      final (code, out, err) = await run(
        ['config', 'edit'],
        environment: {...env, 'EDITOR': 'my-editor --wait'},
        editor: (argv) async {
          ran = argv;
          File(argv.last).writeAsStringSync('logging:\n  level: debug\n');
          return 0;
        },
      );
      expect(code, 0, reason: err);
      expect(ran, ['my-editor', '--wait', defaultConfig()]);
      expect(out, contains('Created ${defaultConfig()}'));
      expect(out, contains('is valid'));
    });

    test('an invalid result exits 78 (no terminal to ask again)', () async {
      final (code, _, err) = await run(
        ['config', 'edit'],
        environment: {...env, 'VISUAL': 'vis'},
        editor: (argv) async {
          File(argv.last).writeAsStringSync('server:\n  port: x\n');
          return 0;
        },
      );
      expect(code, ExitCodes.config);
      expect(err, contains('server.port'));
    });

    test('a failing editor is reported', () async {
      final (code, _, err) = await run([
        'config',
        'edit',
      ], editor: (_) async => 3);
      expect(code, ExitCodes.failure);
      expect(err, contains('exited with code 3'));
    });

    test('an editor that cannot start is reported', () async {
      final (code, _, err) = await run(
        ['config', 'edit'],
        environment: {...env, 'EDITOR': 'no-such-editor'},
        editor: (argv) =>
            throw ProcessException(argv.first, argv.skip(1).toList(), 'nope'),
      );
      expect(code, ExitCodes.failure);
      expect(err, contains('Cannot run no-such-editor'));
    });
  });

  group('full-screen commands', () {
    test('need an interactive terminal', () async {
      for (final args in [
        ['config', 'wizard'],
        ['dashboard', '--interval', '0'],
      ]) {
        final (code, _, err) = await run(args);
        expect(code, ExitCodes.usage, reason: '$args');
        expect(err, contains('interactive terminal'));
      }
    });

    test('the wizard refuses a file that is not YAML', () async {
      File(defaultConfig()).writeAsStringSync('a: [\n');
      final (code, _, err) = await run([
        'config',
        'wizard',
      ], terminal: FakeTerminal());
      expect(code, ExitCodes.config);
      expect(err, contains('not valid YAML'));
    });

    test('the wizard edits a key, keeps comments, and saves', () async {
      File(defaultConfig()).writeAsStringSync('''
# My relay.
server:
  host: 127.0.0.1 # local only
  port: 8080
''');
      final term = FakeTerminal(cols: 110, rows: 32);
      final running = run(['config', 'wizard'], terminal: term);
      await pump();
      expect(frameText(term.lastFrame), contains('Configuration wizard'));
      term.send(Keys.enter); // Server
      await pump();
      expect(frameText(term.lastFrame), contains('Port:'));
      term
        ..send(Keys.down) // port
        ..send(Keys.backspace)
        ..send(Keys.backspace)
        ..send(Keys.backspace)
        ..send(Keys.backspace)
        ..sendKeys('8888')
        ..send(Keys.up)
        ..send(Keys.up); // wraps to Submit
      await pump();
      term.send(Keys.enter);
      await pump();
      term.sendKeys('s'); // review
      await pump();
      expect(frameText(term.lastFrame), contains('+   port: 8888'));
      term.send(Keys.enter); // close the review
      await pump();
      expect(frameText(term.lastFrame), contains('Save pub_relay.yaml?'));
      term.sendKeys('y');
      final (code, out, err) = await running.timeout(
        const Duration(seconds: 5),
      );
      expect(code, 0, reason: err);
      expect(out, contains('Saved ${defaultConfig()}'));
      final text = File(defaultConfig()).readAsStringSync();
      expect(text, contains('# My relay.'));
      expect(text, contains('host: 127.0.0.1 # local only'));
      expect(text, contains('port: 8888'));
      expect(File('${defaultConfig()}.bak').existsSync(), isTrue);
    });

    test('quitting the wizard leaves the file untouched', () async {
      const original = 'logging:\n  level: info\n';
      File(defaultConfig()).writeAsStringSync(original);
      final term = FakeTerminal();
      final running = run(['config', 'wizard'], terminal: term);
      await pump();
      term.sendKeys('q');
      final (code, out, _) = await running.timeout(const Duration(seconds: 5));
      expect(code, 0);
      expect(out, isEmpty);
      expect(File(defaultConfig()).readAsStringSync(), original);
    });
  });

  group('dashboard', () {
    late HttpServer relay;
    late List<String> requests;

    setUp(() async {
      // A stand-in relay: /-/health always, /-/stats only with the token.
      requests = [];
      relay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => relay.close(force: true));
      relay.listen((request) async {
        requests.add(
          '${request.uri.path} ${request.headers.value('authorization')}',
        );
        final authorized =
            request.headers.value('authorization') == 'Bearer s3cret';
        final response = request.response
          ..headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/-/health':
            response.write(
              '{"status":"ok","version":"9.9.9","cache_writable":true,'
              '"uptime_seconds":5,"routes":{"/":"pub-dev"}}',
            );
          case '/-/stats' when authorized:
            response.write(
              '{"total_requests":7,"cache_hits":1,"cache_misses":1,'
              '"cache_hit_ratio":0.5,"upstreams":{}}',
            );
          // Broken relays, chosen by the token the dashboard sends.
          case '/-/stats'
              when request.headers.value('authorization') == 'Bearer boom':
            response.statusCode = 500;
          case '/-/stats'
              when request.headers.value('authorization') == 'Bearer junk':
            response.write('not json');
          default:
            response.statusCode = 401;
        }
        await response.close();
      });
    });

    test('shows the relay, the cache, the service and the config', () async {
      File(
        defaultConfig(),
      ).writeAsStringSync('server:\n  port: ${relay.port}\n');
      final term = FakeTerminal(cols: 120, rows: 30);
      final running = run([
        'dashboard',
        '--interval',
        '0',
        '--token',
        's3cret',
      ], terminal: term);
      await pump(40);
      // The relay the configuration describes, with the token for stats.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      term.sendKeys('r');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await pump(40);
      expect(frameText(term.lastFrame), contains('9.9.9'));
      expect(frameText(term.lastFrame), contains('1 hit / 1 miss (50.0%)'));
      expect(requests, contains('/-/stats Bearer s3cret'));

      term.sendKeys('2');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pump(40);
      expect(frameText(term.lastFrame), contains('0 upstream(s)'));

      term.sendKeys('3');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pump(40);
      expect(frameText(term.lastFrame), contains('relay: not installed'));
      term.sendKeys('l');
      await pump(40);
      expect(frameText(term.lastFrame), contains('Service log'));
      term.send(Keys.enter);

      term.sendKeys('4');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pump(40);
      expect(frameText(term.lastFrame), contains('Configuration is valid.'));
      term.sendKeys('w');
      await pump(40);
      expect(frameText(term.lastFrame), contains('Configuration wizard'));
      term.sendKeys('q');
      await pump(40);
      term.sendKeys('q');
      final (code, _, err) = await running.timeout(const Duration(seconds: 5));
      expect(code, 0, reason: err);
    });

    test('statistics without the token; --url wins over the config', () async {
      final term = FakeTerminal(cols: 120, rows: 30);
      final running = run([
        'dashboard',
        '--interval',
        '0',
        '--url',
        'http://127.0.0.1:${relay.port}/',
      ], terminal: term);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await pump(40);
      expect(frameText(term.lastFrame), contains('needs a token'));
      // No config file: the built-in defaults work in every tab.
      term.sendKeys('2');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pump(40);
      expect(frameText(term.lastFrame), contains('0 upstream(s)'));
      term.sendKeys('4');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await pump(40);
      expect(frameText(term.lastFrame), contains('Configuration is valid.'));
      expect(frameText(term.lastFrame), contains('built-in defaults'));
      term.sendKeys('q');
      expect((await running.timeout(const Duration(seconds: 5))).$1, 0);
    });

    test('rejects a bad interval or timeout', () async {
      var (code, _, err) = await run(['dashboard', '--interval', 'soon']);
      expect(code, ExitCodes.usage);
      expect(err, contains('--interval'));
      (code, _, err) = await run(['dashboard', '--timeout', 'soon']);
      expect(code, ExitCodes.usage);
      expect(err, contains('--timeout'));
    });

    /// Runs the dashboard on a fake terminal, sends [keys] (strings typed,
    /// lists raw) with a short pause after each, and returns each frame seen
    /// after a key, then quits.
    Future<List<String>> drive(
      List<String> args,
      List<Object> keys, {
      Future<int> Function(List<String> argv)? editor,
    }) async {
      // Wide, so long messages (with temp paths) fit on the status line.
      final term = FakeTerminal(cols: 240, rows: 30);
      // A short --timeout: on Windows a connection to a closed port takes
      // seconds to be refused.
      final running = run(
        ['dashboard', '--interval', '0', '--timeout', '1s', ...args],
        terminal: term,
        editor: editor,
      );
      final frames = <String>[];
      Future<void> settle() async {
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await pump(40);
      }

      // The first frame comes once the Relay tab has loaded.
      for (var i = 0; i < 100 && term.lastFrame == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await settle();
      frames.add(frameText(term.lastFrame));
      for (final key in keys) {
        key is String ? term.sendKeys(key) : term.send(key as List<int>);
        await settle();
        frames.add(frameText(term.lastFrame));
      }
      term.send(Keys.ctrl('q'));
      final (code, _, err) = await running.timeout(const Duration(seconds: 20));
      expect(code, 0, reason: err);
      return frames;
    }

    test('a relay that is down, or answers stats badly', () async {
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      var frames = await drive(['--url', 'http://127.0.0.1:$port/'], []);
      expect(frames.last, contains('not reachable'));

      final url = 'http://127.0.0.1:${relay.port}/';
      frames = await drive(['--url', url, '--token', 'boom'], []);
      expect(frames.last, contains('HTTP 500'));
      frames = await drive(['--url', url, '--token', 'junk'], []);
      expect(frames.last, contains('FormatException'));
    });

    test('a config that cannot be read', () async {
      File(defaultConfig()).writeAsStringSync('a: [\n');
      // --url: the unreadable config names no relay to watch.
      final frames = await drive(
        ['--url', 'http://127.0.0.1:${relay.port}/'],
        ['2', '4', 'w'],
      );
      expect(frames[1], contains('YAML syntax error')); // Cache tab
      expect(frames[2], contains('Check failed'));
      expect(frames[3], contains('not valid YAML'));
    });

    test('archives, the service log and the editor', () async {
      File(
        defaultConfig(),
      ).writeAsStringSync('server:\n  port: ${relay.port}\n');
      File(
          p.join(
            home.path,
            'cache',
            'pub-dev',
            'archives',
            'foo',
            '1.0.0.tar.gz',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsBytesSync([1, 2, 3]);
      File(p.join(home.path, 'logs', 'pub_relay.log'))
        ..createSync(recursive: true)
        ..writeAsStringSync('first log line\nlast log line\n');
      var edited = 0;
      final frames = await drive(
        [],
        ['2', Keys.enter, '3', 'l', Keys.enter, '4', 'e'],
        editor: (argv) async {
          edited++;
          return 0;
        },
      );
      expect(frames[2], contains('pub-dev: 1 archive(s)'));
      expect(frames[2], contains('foo'));
      expect(frames[4], contains('last log line'));
      expect(frames[7], contains('Edited.'));
      expect(edited, 1);

      final failing = await drive(
        [],
        ['4', 'e'],
        editor: (argv) =>
            throw ProcessException(argv.first, const [], 'not found'),
      );
      expect(failing.last, contains('cannot run'));
    });

    test('every config subcommand and the dashboard have help', () async {
      for (final args in [
        ['config', 'path', '--help'],
        ['config', 'check', '--help'],
        ['config', 'show', '--help'],
        ['config', 'init', '--help'],
        ['config', 'edit', '--help'],
        ['config', 'wizard', '--help'],
        ['dashboard', '--help'],
      ]) {
        // The usage text goes to print(), not the captured output.
        final (code, _, _) = await run(args);
        expect(code, 0, reason: '$args');
      }
    });
  });
}
