@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:dart_service_manager/dart_service_manager.dart' as svc;
import 'package:path/path.dart' as p;
import 'package:pub_relay/src/cli/cli.dart';
import 'package:pub_relay/src/update/installation.dart';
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
        'check-config',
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
        ['check-config', '--config', config.path],
        environment: {'ONEPUB_TOKEN': 'real'},
      );
      expect(code, 0, reason: err);
    });

    test('a PUB_RELAY_HOME in the file is ignored', () async {
      Directory(home).createSync(recursive: true);
      File(
        envFile(),
      ).writeAsStringSync('PUB_RELAY_HOME=${p.join(dir.path, 'elsewhere')}\n');
      final (code, out, _) = await run(['check-config']);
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

    test('--refresh-services without a service fails', () async {
      final (code, out, _) = await run(['update', '--refresh-services']);
      expect(code, ExitCodes.failure);
      expect(out, contains('Could not refresh'));
    });
  });
}
