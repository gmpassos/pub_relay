@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:dart_service_manager/dart_service_manager.dart' as svc;
import 'package:path/path.dart' as p;
import 'package:pub_relay/src/cli/cli.dart';
import 'package:pub_relay/src/update/installation.dart';
import 'package:pub_relay/src/version.dart';
import 'package:test/test.dart';

import '../support/fake_service_manager.dart';

void main() {
  late Directory dir;
  late String home;
  late FakeServiceDriver driver;
  late svc.DartServiceManager manager;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pub_relay_service_');
    addTearDown(() => dir.delete(recursive: true));
    home = p.join(dir.path, 'home');
    driver = FakeServiceDriver();
    manager = fakeServiceManager(driver, p.join(dir.path, 'registry'));
  });

  /// Runs the CLI in-process against the fake service manager, with
  /// [environment] over a `PUB_RELAY_HOME` of [home].
  Future<(int, String, String)> run(
    List<String> args, {
    Map<String, String> environment = const {},
    InstallationDetector? detectInstall,
    LatestVersionLookup? latestVersion,
    UpdateProcesses? updateProcesses,
    bool systemServiceDefined = false,
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      args,
      out: out,
      err: err,
      environment: {'PUB_RELAY_HOME': home, ...environment},
      serviceManager: ({required bool verbose}) => manager,
      detectInstall: detectInstall ?? () => null,
      latestVersion: latestVersion ?? (_, _) async => null,
      updateProcesses:
          updateProcesses ??
          UpdateProcesses(
            runInherited: (argv) async =>
                fail('unexpected process: ${argv.join(' ')}'),
            versionOf: (_) async => null,
            isElevated: () async => false,
            hasTerminal: () => false,
          ),
      systemServiceDefined: () => systemServiceDefined,
    );
    return (code, '$out', '$err');
  }

  /// A configuration with an upstream whose token comes from
  /// `$ONEPUB_TOKEN`.
  File writeTokenConfig() =>
      File(p.join(dir.path, 'relay.yaml'))..writeAsStringSync('''
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: onepub
    url: https://onepub.example.com/api/org/
    auth:
      mode: token
      token_env: ONEPUB_TOKEN
routes:
  - prefix: /
    upstream: pub-dev
  - prefix: /onepub/
    upstream: onepub
''');

  String envFile() => p.join(home, 'pub_relay.env');

  group('service install', () {
    test('--dry-run renders the serve command with absolute paths', () async {
      final config = writeTokenConfig();
      final (code, out, err) = await run(
        [
          'service',
          'install',
          '--config',
          config.path,
          '--port',
          '9123',
          '--cache-dir',
          'relative-cache',
          '--env',
          'ONEPUB_TOKEN',
          '--dry-run',
        ],
        environment: {'ONEPUB_TOKEN': 's3cret-token'},
      );
      expect(code, 0, reason: err);
      expect(out, contains('serve --config ${config.absolute.path}'));
      expect(out, contains('--port 9123'));
      expect(out, contains('--cache-dir ${p.absolute('relative-cache')}'));
      expect(out, contains('env: PUB_RELAY_HOME=$home'));
      expect(out, contains('would store ONEPUB_TOKEN in ${envFile()}'));
      // The secret is in neither the definition nor the output, and a dry
      // run writes nothing.
      expect(out, isNot(contains('s3cret-token')));
      expect(File(envFile()).existsSync(), isFalse);
      expect(driver.calls, isEmpty);
    });

    test('fails when a token_env would be missing under the service', () async {
      final config = writeTokenConfig();
      // Set in the shell, but not captured: the service would not see it.
      final (code, _, err) = await run(
        ['service', 'install', '--config', config.path, '--wait', '0s'],
        environment: {'ONEPUB_TOKEN': 's3cret-token'},
      );
      expect(code, ExitCodes.config);
      expect(err, contains('ONEPUB_TOKEN'));
      expect(err, contains('--env NAME'));
      expect(driver.calls, isEmpty);
    });

    test('--env stores the value in the env file and installs', () async {
      final config = writeTokenConfig();
      final (code, out, err) = await run(
        [
          'service',
          'install',
          '--config',
          config.path,
          '--env',
          'ONEPUB_TOKEN',
          '--wait',
          '0s',
        ],
        environment: {'ONEPUB_TOKEN': 's3cret-token'},
      );
      expect(code, 0, reason: err);
      expect(out, contains('Stored ONEPUB_TOKEN in ${envFile()}'));
      expect(out, contains('Installed and started service "relay"'));
      expect(out, isNot(contains('s3cret-token')));
      expect(driver.calls, ['install relay', 'start relay']);
      expect(File(envFile()).readAsStringSync(), 'ONEPUB_TOKEN=s3cret-token\n');
      if (!Platform.isWindows) {
        final mode = File(envFile()).statSync().mode & 0x1ff;
        expect(mode, 0x180, reason: 'mode 600');
      }

      final (_, status, _) = await run(['service', 'status']);
      expect(status.trim(), 'relay: running');

      // `info` names the variable, never its value.
      final (_, info, _) = await run(['service', 'info']);
      expect(info, contains('env file:    ${envFile()} (ONEPUB_TOKEN)'));
      expect(info, contains('PUB_RELAY_HOME=$home'));
      expect(info, isNot(contains('s3cret-token')));
    });

    test('a variable already in the service env file satisfies it', () async {
      final config = writeTokenConfig();
      Directory(home).createSync(recursive: true);
      File(envFile()).writeAsStringSync('ONEPUB_TOKEN=from-file\n');
      final (code, _, err) = await run([
        'service',
        'install',
        '--config',
        config.path,
        '--wait',
        '0s',
      ]);
      expect(code, 0, reason: err);
      expect(driver.calls, ['install relay', 'start relay']);
    });

    test('--env rejects a NAME=value and an unset variable', () async {
      var (code, _, err) = await run([
        'service',
        'install',
        '--env',
        'TOKEN=abc',
        '--dry-run',
      ]);
      expect(code, ExitCodes.config);
      expect(err, contains('is not a variable name'));

      (code, _, err) = await run(
        ['service', 'install', '--env', 'MISSING_VAR', '--dry-run'],
        environment: {'SUDO_USER': 'alice'},
      );
      expect(code, ExitCodes.config);
      expect(err, contains(r'$MISSING_VAR is not set'));
      expect(err, contains('--preserve-env=MISSING_VAR'));
    });

    test('--env refuses a value with a line break', () async {
      final (code, _, err) = await run(
        ['service', 'install', '--env', 'PEM', '--dry-run'],
        environment: {'PEM': 'line1\nline2'},
      );
      expect(code, ExitCodes.config);
      expect(err, contains('contains a line break'));
      expect(err, isNot(contains('line1')));
    });

    test('a system service installed with sudo is pointed out', () async {
      var (code, out, err) = await run([
        'service',
        'status',
      ], systemServiceDefined: true);
      expect(code, 0);
      expect(out, contains('installed machine-wide (system scope)'));
      (code, out, _) = await run([
        'service',
        'info',
      ], systemServiceDefined: true);
      expect(out, contains('run with sudo'));
      (code, _, err) = await run([
        'service',
        'stop',
      ], systemServiceDefined: true);
      expect(code, ExitCodes.failure);
      expect(err, contains('run this command with sudo'));
      // A user service would run beside it, on the same port.
      (code, _, err) = await run([
        'service',
        'install',
        '--wait',
        '0s',
      ], systemServiceDefined: true);
      expect(code, ExitCodes.failure);
      expect(err, contains('already installed'));
      expect(driver.calls, isEmpty);
    });

    test('a second install needs --force', () async {
      final args = ['service', 'install', '--wait', '0s'];
      expect((await run(args)).$1, 0);
      final (code, _, err) = await run(args);
      expect(code, ExitCodes.failure);
      expect(err, contains('already installed'));
      final (forced, _, forcedErr) = await run([...args, '--force']);
      expect(forced, 0, reason: forcedErr);
    });

    test('--system defaults its home to /var/lib/pub_relay', () async {
      final (code, out, err) = await run([
        'service',
        'install',
        '--system',
        '--dry-run',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('[fake pub_relay:relay system]'));
      expect(out, contains('env: PUB_RELAY_HOME=/var/lib/pub_relay'));
    }, testOn: '!windows');

    test('a user service gets the user\'s location variables', () async {
      final environment = {
        'HOME': '/home/u',
        'XDG_CONFIG_HOME': '/home/u/.cfg',
        'ONEPUB_PATH': '/home/u/op',
        'SECRET_TOKEN': 'not-passed',
      };
      var (code, out, err) = await run([
        'service',
        'install',
        '--dry-run',
      ], environment: environment);
      expect(code, 0, reason: err);
      // So `token_from: onepub` finds the login and pub's token store.
      expect(out, contains('env: HOME=/home/u'));
      expect(out, contains('env: XDG_CONFIG_HOME=/home/u/.cfg'));
      expect(out, contains('env: ONEPUB_PATH=/home/u/op'));
      expect(out, isNot(contains('SECRET_TOKEN')));

      // A system service runs as root: the installing user's are not its.
      (code, out, err) = await run([
        'service',
        'install',
        '--system',
        '--data-dir',
        p.join(dir.path, 'system'),
        '--dry-run',
      ], environment: environment);
      expect(code, 0, reason: err);
      expect(out, isNot(contains('env: HOME=')));
      expect(out, isNot(contains('ONEPUB_PATH')));
    });

    test(
      'reinstall adds the location variables a 1.1.0 record lacks',
      () async {
        // As 1.1.0 recorded it: the home only.
        final (code, _, err) = await run([
          'service',
          'install',
          '--wait',
          '0s',
        ]);
        expect(code, 0, reason: err);
        expect(driver.installed['pub_relay:relay']!.environment.keys, [
          'PUB_RELAY_HOME',
        ]);
        final (again, _, againErr) = await run(
          ['service', 'reinstall'],
          environment: {'HOME': '/home/u', 'ONEPUB_PATH': '/home/u/op'},
        );
        expect(again, 0, reason: againErr);
        expect(driver.installed['pub_relay:relay']!.environment, {
          'HOME': '/home/u',
          'ONEPUB_PATH': '/home/u/op',
          'PUB_RELAY_HOME': home,
        });
      },
    );

    test('--data-dir sets the home', () async {
      final data = p.join(dir.path, 'data');
      final (code, out, err) = await run([
        'service',
        'install',
        '--data-dir',
        data,
        '--dry-run',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('env: PUB_RELAY_HOME=$data'));
    });

    test('warns when the service does not report healthy in time', () async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      final (code, _, err) = await run([
        'service',
        'install',
        '--host',
        '127.0.0.1',
        '--port',
        '$port',
        '--wait',
        '600ms',
      ]);
      expect(code, 0);
      expect(err, contains('did not report healthy'));
    });

    test('rejects positional arguments', () async {
      final (code, _, _) = await run(['service', 'install', 'hub']);
      expect(code, ExitCodes.usage);
    });
  });

  group('service lifecycle', () {
    Future<void> install([List<String> extra = const []]) async {
      final (code, _, err) = await run([
        'service',
        'install',
        '--wait',
        '0s',
        ...extra,
      ]);
      expect(code, 0, reason: err);
    }

    test('reinstall without options reuses the recorded ones', () async {
      await install(['--port', '9300']);
      driver.calls.clear();
      final (code, out, err) = await run(['service', 'reinstall']);
      expect(code, 0, reason: err);
      expect(out, contains('Reinstalled and started service "relay"'));
      expect(driver.calls, ['uninstall relay', 'install relay', 'start relay']);
      final descriptor = driver.installed['pub_relay:relay']!;
      expect(descriptor.arguments, containsAllInOrder(['--port', '9300']));
      expect(descriptor.environment['PUB_RELAY_HOME'], home);
    });

    test('reinstall with options replaces them', () async {
      await install(['--port', '9300']);
      final (code, _, err) = await run([
        'service',
        'reinstall',
        '--port',
        '9400',
        '--wait',
        '0s',
      ]);
      expect(code, 0, reason: err);
      final arguments = driver.installed['pub_relay:relay']!.arguments;
      expect(arguments, containsAllInOrder(['--port', '9400']));
      expect(arguments, isNot(contains('9300')));
    });

    test('reinstall --dry-run renders the recorded service', () async {
      await install(['--port', '9300']);
      driver.calls.clear();
      final (code, out, _) = await run(['service', 'reinstall', '--dry-run']);
      expect(code, 0);
      expect(out, contains('--port 9300'));
      expect(driver.calls, isEmpty);
    });

    test('install --force replaces a running service', () async {
      await install(['--port', '9300']);
      driver.calls.clear();
      final (code, _, err) = await run([
        'service',
        'install',
        '--force',
        '--port',
        '9301',
        '--wait',
        '0s',
      ]);
      expect(code, 0, reason: err);
      // Removed first: starting a running service would not apply it.
      expect(driver.calls, ['uninstall relay', 'install relay', 'start relay']);
      expect(
        driver.installed['pub_relay:relay']!.arguments,
        containsAllInOrder(['--port', '9301']),
      );
    });

    test('install --force can move the service to system scope', () async {
      await install();
      final (code, _, err) = await run([
        'service',
        'install',
        '--force',
        '--system',
        '--data-dir',
        p.join(dir.path, 'system'),
        '--wait',
        '0s',
      ]);
      expect(code, 0, reason: err);
      expect(driver.installed.values.single.scope, svc.ServiceScope.system);
    });

    test('reconfigure merges over the recorded options', () async {
      await install(['--port', '9300', '--log-level', 'warning']);
      final (code, _, err) = await run([
        'service',
        'reconfigure',
        '--host',
        '127.0.0.1',
      ]);
      expect(code, 0, reason: err);
      final arguments = driver.installed['pub_relay:relay']!.arguments;
      expect(arguments, containsAllInOrder(['--host', '127.0.0.1']));
      expect(arguments, containsAllInOrder(['--port', '9300']));
      expect(arguments, containsAllInOrder(['--log-level', 'warning']));
    });

    test('reconfigure keeps a system service\'s scope and home', () async {
      final data = p.join(dir.path, 'system');
      await install(['--system', '--data-dir', data, '--port', '9300']);
      final (code, _, err) = await run([
        'service',
        'reconfigure',
        '--port',
        '9400',
      ]);
      expect(code, 0, reason: err);
      final descriptor = driver.installed['pub_relay:relay']!;
      expect(descriptor.scope, svc.ServiceScope.system);
      expect(descriptor.environment['PUB_RELAY_HOME'], data);
      expect(descriptor.arguments, containsAllInOrder(['--port', '9400']));
    });

    test('reconfigure and reinstall refuse to change the scope', () async {
      await install();
      var (code, _, err) = await run(['service', 'reconfigure', '--system']);
      expect(code, ExitCodes.config);
      expect(err, contains('install --force --system'));
      (code, _, err) = await run(['service', 'reinstall', '--system']);
      expect(code, ExitCodes.config);
      expect(err, contains('installed in user scope'));
      (code, _, err) = await run([
        'service',
        'reinstall',
        '--system',
        '--port',
        '9500',
      ]);
      expect(code, ExitCodes.config);
    });

    test('reinstall --system or --env keeps the recorded options', () async {
      final data = p.join(dir.path, 'system');
      await install(['--system', '--data-dir', data, '--port', '9300']);
      var (code, _, err) = await run(['service', 'reinstall', '--system']);
      expect(code, 0, reason: err);
      expect(
        driver.installed['pub_relay:relay']!.arguments,
        containsAllInOrder(['--port', '9300']),
      );

      String out;
      (code, out, err) = await run(
        ['service', 'reinstall', '--env', 'NEW_TOKEN'],
        environment: {'NEW_TOKEN': 'n3w'},
      );
      expect(code, 0, reason: err);
      expect(
        out,
        contains('Stored NEW_TOKEN in ${p.join(data, 'pub_relay.env')}'),
      );
      expect(
        File(p.join(data, 'pub_relay.env')).readAsStringSync(),
        'NEW_TOKEN=n3w\n',
      );
      final descriptor = driver.installed['pub_relay:relay']!;
      expect(descriptor.arguments, containsAllInOrder(['--port', '9300']));
      expect(descriptor.scope, svc.ServiceScope.system);
    });

    test('reinstall --env --dry-run stores nothing', () async {
      await install();
      final (code, out, _) = await run(
        ['service', 'reinstall', '--env', 'NEW_TOKEN', '--dry-run'],
        environment: {'NEW_TOKEN': 'n3w'},
      );
      expect(code, 0);
      expect(out, contains('would store NEW_TOKEN'));
      expect(File(envFile()).existsSync(), isFalse);
    });

    test(
      'a recorded configuration this version refuses is not restarted',
      () async {
        // A relay recorded open on the network (as a 1.x service would be).
        final config = File(p.join(dir.path, 'open.yaml'))
          ..writeAsStringSync(
            'server:\n  host: 0.0.0.0\nauth:\n  required: false\n',
          );
        await install(['-c', config.path]);
        // The configuration loses its opt-out: it now needs tokens.
        config.writeAsStringSync('server:\n  host: 0.0.0.0\n');
        driver.calls.clear();

        var (code, _, err) = await run(['service', 'reinstall']);
        expect(code, ExitCodes.config);
        expect(err, contains('would fail to start'));
        expect(err, contains('makes this relay reachable'));

        String out;
        (code, out, _) = await run(['update', '--refresh-services']);
        expect(code, ExitCodes.config);
        expect(out, contains('Did not refresh'));
        expect(driver.calls, isEmpty);

        // A token supplied with --env makes it valid again.
        config.writeAsStringSync('''
server:
  host: 0.0.0.0
auth:
  tokens:
    - name: lan
      token_env: LAN_TOKEN
''');
        (code, _, err) = await run(
          ['service', 'reinstall', '--env', 'LAN_TOKEN'],
          environment: {'LAN_TOKEN': 'a-lan-token-0123456789'},
        );
        expect(code, 0, reason: err);
      },
    );

    test('reinstall of a service that is not installed fails', () async {
      final (code, _, err) = await run(['service', 'reinstall']);
      expect(code, ExitCodes.failure);
      expect(err, contains('not installed'));
    });

    test('reconfigure keeps a stopped service stopped', () async {
      await install(['--port', '9300']);
      expect((await run(['service', 'stop'])).$1, 0);
      driver.calls.clear();
      final (code, out, err) = await run([
        'service',
        'reconfigure',
        '--port',
        '9500',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('Reconfigured service "relay"'));
      expect(driver.calls, ['install relay']);
      expect(
        driver.installed['pub_relay:relay']!.arguments,
        containsAllInOrder(['--port', '9500']),
      );
      final (_, status, _) = await run(['service', 'status']);
      expect(status.trim(), 'relay: stopped');
    });

    test('start, stop, restart, uninstall', () async {
      await install();
      File(envFile())
        ..createSync(recursive: true)
        ..writeAsStringSync('A=1\n');

      var (code, out, _) = await run(['service', 'stop']);
      expect((code, out.trim()), (0, 'Stopped service "relay".'));
      (code, out, _) = await run(['service', 'start']);
      expect((code, out.trim()), (0, 'Started service "relay".'));
      (code, out, _) = await run(['service', 'restart']);
      expect((code, out.trim()), (0, 'Restarted service "relay".'));

      (code, out, _) = await run(['service', 'uninstall']);
      expect(code, 0);
      expect(out, contains('Uninstalled service "relay".'));
      expect(out, contains('Its env file was kept: ${envFile()}'));
      expect(File(envFile()).existsSync(), isTrue);

      (_, out, _) = await run(['service', 'status']);
      expect(out.trim(), 'relay: not installed');
      (_, out, _) = await run(['service', 'info']);
      expect(out.trim(), 'relay: not installed');
      final (stopCode, _, stopErr) = await run(['service', 'stop']);
      expect(stopCode, ExitCodes.failure);
      expect(stopErr, contains('not installed'));
    });
  });

  group('env file', () {
    test('serves token_env variables from the home env file', () async {
      final config = writeTokenConfig();
      Directory(home).createSync(recursive: true);
      File(envFile()).writeAsStringSync(
        '# secrets\nexport ONEPUB_TOKEN="from-file"\nbroken line\n',
      );
      final (code, out, err) = await run([
        'config',
        'check',
        '--config',
        config.path,
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('Env file:    ${envFile()} (1 variable(s): '));
      expect(out, contains('ONEPUB_TOKEN'));
      expect(out, isNot(contains('from-file')));
      // The malformed line is reported by number, never by content.
      expect(err, contains('ignored malformed line(s) 3'));
      expect(err, isNot(contains('broken')));
    });

    test('a real environment variable wins over the file', () async {
      final config = writeTokenConfig();
      Directory(home).createSync(recursive: true);
      File(envFile()).writeAsStringSync('ONEPUB_TOKEN=\n');
      // Empty in the file (invalid), set in the environment: valid.
      final (code, _, err) = await run(
        ['config', 'check', '--config', config.path],
        environment: {'ONEPUB_TOKEN': 'real'},
      );
      expect(code, 0, reason: err);
    });

    test('a PUB_RELAY_HOME in the file is ignored', () async {
      Directory(home).createSync(recursive: true);
      File(
        envFile(),
      ).writeAsStringSync('PUB_RELAY_HOME=${p.join(dir.path, 'elsewhere')}\n');
      final (code, out, _) = await run(['config', 'check']);
      expect(code, 0);
      expect(out, contains('Cache:       ${p.join(home, 'cache')}'));
    });
  });

  test('serve --log-file writes the banner and logs to the file', () async {
    final log = p.join(dir.path, 'logs', 'relay.log');
    // A file past the rotation size is moved aside at startup.
    Directory(p.dirname(log)).createSync(recursive: true);
    File(log).writeAsBytesSync(List.filled(10 * 1024 * 1024 + 1, 0x41));
    final stop = Completer<void>();
    final out = StringBuffer();
    final err = StringBuffer();
    final running = runCli(
      ['serve', '--port', '0', '--log-file', log, '--log-level', 'info'],
      out: out,
      err: err,
      environment: {'PUB_RELAY_HOME': home},
      onServerStarted: (_) => stop.complete(),
      stopSignal: stop.future.then((_) {}),
    );
    expect(await running, 0, reason: '$err');
    expect('$out', isEmpty);
    final content = File(log).readAsStringSync();
    expect(content, contains('Point clients at it with:'));
    expect(content, contains('Stopping pub_relay'));
    expect(File('$log.1').lengthSync(), 10 * 1024 * 1024 + 1);
  });

  group('production defaults', () {
    test('the default update processes run real commands', () async {
      const processes = UpdateProcesses();
      expect(
        await processes.runInherited([
          Platform.resolvedExecutable,
          '--version',
        ]),
        0,
      );
      expect(
        await processes.versionOf([
          Platform.resolvedExecutable,
          p.join('bin', 'pub_relay.dart'),
        ]),
        pubRelayVersion,
      );
      expect(await processes.versionOf(['/no/such/pub_relay']), isNull);
      expect(await processes.isElevated(), isA<bool>());
      expect(processes.hasTerminal(), isA<bool>());
    });

    test('the default service manager answers status', () async {
      // Read-only: the real registry of this user, and the OS definition.
      final out = StringBuffer();
      final code = await runCli(
        ['service', 'status'],
        out: out,
        err: StringBuffer(),
        environment: {'PUB_RELAY_HOME': home},
      );
      expect(code, 0);
      expect('$out', startsWith('relay: '));
    });
  });

  group('service failures and details', () {
    test('OS service manager errors become messages', () async {
      driver.failure = const svc.PermissionDeniedException('no rights');
      var (code, _, err) = await run(['service', 'install', '--wait', '0s']);
      expect(code, ExitCodes.failure);
      expect(err, contains('no rights (try again with sudo/Administrator)'));

      driver.failure = const svc.ServiceStartException('start failed');
      (code, _, err) = await run(['service', 'install', '--wait', '0s']);
      expect(code, ExitCodes.failure);
      expect(err.trim(), 'start failed');

      driver.failure = const FileSystemException('disk full', '/x/y');
      (code, _, err) = await run(['service', 'install', '--wait', '0s']);
      expect(code, ExitCodes.failure);
      expect(err.trim(), '/x/y: disk full');
    });

    test('info names the journal on Linux', () async {
      driver.platformName = 'linux';
      await run(['service', 'install', '--wait', '0s']);
      final (_, out, _) = await run(['service', 'info']);
      expect(out, contains('journalctl --user -u dart_pub_relay_relay'));
    }, testOn: '!mac-os');

    test('reports healthy when the relay answers', () async {
      final stop = Completer<void>();
      final started = Completer<int>();
      final serving = runCli(
        ['serve', '--host', '127.0.0.1', '--port', '0'],
        out: StringBuffer(),
        err: StringBuffer(),
        environment: {'PUB_RELAY_HOME': p.join(dir.path, 'serving')},
        onServerStarted: (server) => started.complete(server.port),
        stopSignal: stop.future,
      );
      final port = await started.future;
      final (code, out, err) = await run([
        'service',
        'install',
        '--host',
        '127.0.0.1',
        '--port',
        '$port',
        '--wait',
        '5s',
      ]);
      stop.complete();
      await serving;
      expect(code, 0, reason: err);
      expect(out, contains('Healthy at http://127.0.0.1:$port/'));
    });

    test('every subcommand has help', () async {
      // `args` prints help with print(), outside the captured sinks, so
      // only the exit code is checked; this renders each usage text.
      for (final command in [
        ['service', 'install'],
        ['service', 'reinstall'],
        ['service', 'reconfigure'],
        ['service', 'uninstall'],
        ['service', 'info'],
        ['service', 'status'],
        ['service', 'start'],
        ['service', 'stop'],
        ['service', 'restart'],
        ['update'],
      ]) {
        final (code, _, _) = await run([...command, '--help']);
        expect(code, 0, reason: command.join(' '));
      }
    });

    test('an unreadable env file is a warning', () async {
      Directory(home).createSync(recursive: true);
      File(envFile()).writeAsStringSync('A=1\n');
      await Process.run('chmod', ['000', envFile()]);
      addTearDown(() => Process.run('chmod', ['600', envFile()]));
      final (code, _, err) = await run(['config', 'check']);
      expect(code, 0);
      expect(err, contains('warning: cannot read'));
    }, testOn: '!windows');

    test('serve --log-file that cannot be opened', () async {
      final blocker = File(p.join(dir.path, 'a-file'))..writeAsStringSync('');
      final (code, _, err) = await run([
        'serve',
        '--log-file',
        p.join(blocker.path, 'relay.log'),
      ]);
      expect(code, ExitCodes.config);
      expect(err, contains('Cannot open log file'));
    });
  });

  test('serve --log-file records a configuration that fails', () async {
    final log = p.join(dir.path, 'logs', 'relay.log');
    Directory(home).createSync(recursive: true);
    File(envFile()).writeAsStringSync('not an assignment\n');
    final config = writeTokenConfig();
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      ['serve', '--config', config.path, '--log-file', log],
      out: out,
      err: err,
      environment: {'PUB_RELAY_HOME': home},
    );
    expect(code, ExitCodes.config);
    final content = File(log).readAsStringSync();
    // Where launchd discards stderr, the log file is all there is.
    expect(content, contains('ignored malformed line(s) 1'));
    expect(content, contains('ONEPUB_TOKEN'));
    expect(content, contains('did not start: invalid configuration'));
    expect('$err', isNot(contains('ONEPUB_TOKEN')));
  });

  group('update', () {
    Installation installation({
      PackageSource source = const HostedSource('https://pub.dev'),
      String version = '1.0.0',
    }) => Installation(
      package: 'pub_relay',
      method: InstallMethod.pubGlobal,
      source: source,
      version: version,
      root: dir.path,
    );

    test('explains that a source checkout cannot be updated', () async {
      final (code, _, err) = await run(['update']);
      expect(code, ExitCodes.failure);
      expect(err, contains('cannot be updated in place'));
    });

    test('--check reports an available update and the service', () async {
      await run(['service', 'install', '--wait', '0s']);
      String? asked;
      final (code, out, err) = await run(
        ['update', '--check'],
        detectInstall: installation,
        latestVersion: (package, source) async {
          asked = '$package@$source';
          return '9.9.9';
        },
      );
      expect(code, 0, reason: err);
      expect(asked, 'pub_relay@pub.dev');
      expect(out, contains('Installed: pub_relay 1.0.0'));
      expect(out, contains('Latest:    9.9.9'));
      expect(out, contains('Service:   relay (user scope, running)'));
      expect(out, contains('Update available'));
    });

    test('is up to date at the latest version', () async {
      final (code, out, _) = await run(
        ['update'],
        detectInstall: () => installation(version: '9.9.9'),
        latestVersion: (_, _) async => '9.9.9',
      );
      expect(code, 0);
      expect(out, contains('pub_relay is up to date'));
    });

    test('refuses to update blindly when the latest is unknown', () async {
      final (code, _, err) = await run(['update'], detectInstall: installation);
      expect(code, ExitCodes.unavailable);
      expect(err, contains('Could not tell the latest version'));
    });

    test('--to needs a hosted source', () async {
      final (code, _, err) = await run(
        ['update', '--to', '2.0.0'],
        detectInstall: () =>
            installation(source: const GitSource('https://x.example/r.git')),
      );
      expect(code, ExitCodes.usage);
      expect(err, contains('--to needs a package from pub.dev'));
    });

    test('--dry-run prints the update and the service refresh', () async {
      await run(['service', 'install', '--wait', '0s']);
      final (code, out, err) = await run(
        ['update', '--dry-run'],
        detectInstall: installation,
        latestVersion: (_, _) async => '9.9.9',
      );
      expect(code, 0, reason: err);
      expect(out, contains('Will run:'));
      expect(out, contains('pub global activate pub_relay'));
      expect(out, contains('Then refresh the "relay" service (user scope'));
    });

    test(
      '--refresh-services reinstalls the service, keeping it stopped',
      () async {
        await run(['service', 'install', '--port', '9600', '--wait', '0s']);
        await run(['service', 'stop']);
        driver.calls.clear();
        final log = p.join(dir.path, 'update.log');
        final (code, out, err) = await run([
          'update',
          '--refresh-services',
          '--log',
          log,
        ]);
        expect(code, 0, reason: err);
        expect(out, contains('it stays stopped'));
        expect(driver.calls, ['uninstall relay', 'install relay']);
        expect(File(log).readAsStringSync(), contains('Refreshed the "relay"'));
      },
    );

    group('runs the installer, then refreshes the service', () {
      /// The commands run, joined by spaces.
      late List<String> ran;

      /// The exit code of each command run, by its first matching word.
      late Map<String, int> exitCodes;

      setUp(() {
        ran = [];
        exitCodes = {};
        // The snapshot `directLauncher` finds in the activated package.
        File(p.join(dir.path, 'bin', 'pub_relay.dart-3.14.0.snapshot'))
          ..createSync(recursive: true)
          ..writeAsStringSync('');
      });

      UpdateProcesses processes({
        bool elevated = false,
        bool terminal = false,
        String? reportedVersion = '9.9.9',
      }) => UpdateProcesses(
        runInherited: (argv) async {
          final line = argv.join(' ');
          ran.add(line);
          for (final MapEntry(:key, :value) in exitCodes.entries) {
            if (line.contains(key)) return value;
          }
          return 0;
        },
        versionOf: (_) async => reportedVersion,
        isElevated: () async => elevated,
        hasTerminal: () => terminal,
      );

      Future<(int, String, String)> update(
        UpdateProcesses processes, [
        List<String> extra = const [],
      ]) => run(
        ['update', '--yes', ...extra],
        detectInstall: installation,
        latestVersion: (_, _) async => '9.9.9',
        updateProcesses: processes,
      );

      test('a user service is refreshed by the new binary', () async {
        await run(['service', 'install', '--wait', '0s']);
        final (code, out, err) = await update(processes());
        expect(code, 0, reason: err);
        expect(ran, hasLength(2));
        expect(ran[0], endsWith('pub global activate pub_relay'));
        expect(
          ran[1],
          endsWith(
            'update --refresh-services --log ${p.join(home, 'update.log')}',
          ),
        );
        expect(out, contains('Now:       pub_relay 9.9.9'));
      });

      test('reports a version other than the one asked for', () async {
        final (code, out, _) = await update(
          processes(reportedVersion: '9.9.8'),
        );
        expect(code, 0);
        expect(out, contains('expected pub_relay 9.9.9'));
      });

      test('a failed installer changes nothing more', () async {
        await run(['service', 'install', '--wait', '0s']);
        exitCodes['activate'] = 3;
        final (code, _, err) = await update(processes());
        expect(code, ExitCodes.failure);
        expect(err, contains('failed (exit 3)'));
        expect(ran, hasLength(1));
      });

      test('a failed refresh leaves a warning', () async {
        await run(['service', 'install', '--wait', '0s']);
        exitCodes['--refresh-services'] = 1;
        final (code, out, err) = await update(processes());
        expect(code, ExitCodes.failure);
        expect(err, contains('the service was not refreshed'));
        expect(out, contains('pub_relay service reinstall'));
      });

      test('--no-service leaves the service, with a note', () async {
        await run(['service', 'install', '--wait', '0s']);
        final (code, out, _) = await update(processes(), ['--no-service']);
        expect(code, 0);
        expect(ran, hasLength(1));
        expect(out, contains('keeps running the old version'));
      });

      group('a system service', () {
        setUp(() async {
          final (code, _, err) = await run([
            'service',
            'install',
            '--system',
            '--data-dir',
            p.join(dir.path, 'system'),
            '--wait',
            '0s',
          ]);
          expect(code, 0, reason: err);
        });

        test('without a terminal, prints the admin command', () async {
          final (code, out, _) = await update(processes());
          expect(code, ExitCodes.failure);
          expect(ran, hasLength(1));
          expect(out, contains('Refresh the system service as administrator'));
          expect(out, contains('needs administrator rights'));
        });

        test('with --no-elevate, prints the admin command', () async {
          final (code, out, _) = await update(processes(terminal: true), [
            '--no-elevate',
          ]);
          expect(code, ExitCodes.failure);
          expect(ran, hasLength(1));
          expect(out, contains('Refresh the system service as administrator'));
        });

        test('asks for administrator rights at a terminal', () async {
          final (code, out, err) = await update(processes(terminal: true));
          expect(code, 0, reason: err);
          expect(ran, hasLength(2));
          expect(
            ran[1],
            Platform.isWindows ? startsWith('powershell') : startsWith('sudo '),
          );
          expect(ran[1], contains('update-admin.log'));
          expect(out, contains('needs administrator rights'));
        });

        test('runs the refresh directly when already elevated', () async {
          final (code, _, err) = await update(processes(elevated: true));
          expect(code, 0, reason: err);
          expect(ran, hasLength(2));
          expect(ran[1], isNot(startsWith('sudo')));
          expect(ran[1], contains(p.join(home, 'update.log')));
        });
      });

      test('a new binary that cannot be found is reported', () async {
        Directory(p.join(dir.path, 'bin')).deleteSync(recursive: true);
        final (code, out, _) = await update(processes());
        expect(code, 0);
        expect(out, contains('could not be located'));
      });
    });

    test('refuses sudo on another user\'s installation', () async {
      final (code, _, err) = await run(
        ['update', '--check'],
        environment: {'SUDO_USER': 'alice'},
        detectInstall: () => Installation(
          package: 'pub_relay',
          method: InstallMethod.pubGlobal,
          source: const HostedSource('https://pub.dev'),
          version: '1.0.0',
          root: '/home/alice/.pub-cache/global_packages/pub_relay',
        ),
      );
      expect(code, ExitCodes.usage);
      expect(err, contains('without sudo'));
    }, testOn: '!windows');

    test('a git installation reinstalls from its source', () async {
      final (code, out, _) = await run(
        ['update', '--check'],
        detectInstall: () =>
            installation(source: const GitSource('https://x.example/r.git')),
      );
      expect(code, 0);
      expect(out, contains('no version list'));
      expect(out, contains('reinstall from its source'));
    });

    test('a dart install update runs dart install', () async {
      final (code, out, err) = await run(
        ['update', '--dry-run'],
        detectInstall: () => Installation(
          package: 'pub_relay',
          method: InstallMethod.dartInstall,
          source: const HostedSource('https://pub.dev'),
          version: '1.0.0',
          root: dir.path,
        ),
        latestVersion: (_, _) async => '9.9.9',
      );
      expect(code, 0, reason: err);
      expect(out, contains(' install pub_relay'));
    });

    test('--refresh-services warns about a log it cannot write', () async {
      await run(['service', 'install', '--wait', '0s']);
      final (code, _, err) = await run([
        'update',
        '--refresh-services',
        '--log',
        p.join(dir.path, 'missing', 'dir', 'update.log'),
      ]);
      expect(code, 0);
      expect(err, contains('warning: cannot write'));
    });

    test('--refresh-services without a service fails', () async {
      final (code, out, _) = await run(['update', '--refresh-services']);
      expect(code, ExitCodes.failure);
      expect(out, contains('Could not refresh'));
    });
  });
}
