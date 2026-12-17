// Ported from omnyshell's test/unit/update/update_support_test.dart, with a
// local HTTP server in place of package:http's MockClient.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_service_manager/dart_service_manager.dart' as svc;
import 'package:path/path.dart' as p;
import 'package:pub_relay/src/update/installation.dart';
import 'package:pub_relay/src/update/latest_version.dart';
import 'package:pub_relay/src/update/service_targets.dart';
import 'package:test/test.dart';

import '../../support/fake_service_manager.dart';

/// Serves [handler] on loopback for one test; returns its base URL.
Future<String> serve(Future<void> Function(HttpRequest request) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handler);
  return 'http://127.0.0.1:${server.port}/';
}

void main() {
  group('latestHostedVersion', () {
    test('reads latest.version from the repository API', () async {
      String? asked;
      String? accept;
      final base = await serve((request) async {
        asked = request.uri.path;
        accept = request.headers.value(HttpHeaders.acceptHeader);
        request.response.write(
          jsonEncode({
            'latest': {'version': '1.64.0'},
          }),
        );
        await request.response.close();
      });
      expect(
        await latestHostedVersion('pub_relay', HostedSource(base)),
        '1.64.0',
      );
      expect(asked, '/api/packages/pub_relay');
      expect(accept, 'application/vnd.pub.v2+json');
    });

    test('is null when the repository does not answer in time', () async {
      final base = await serve((_) => Completer<void>().future);
      expect(
        await latestHostedVersion(
          'pub_relay',
          HostedSource(base),
          timeout: const Duration(milliseconds: 100),
        ),
        isNull,
      );
    });

    test('is null for an answer without a latest version', () async {
      final base = await serve((request) async {
        request.response.write(jsonEncode({'name': 'pub_relay'}));
        await request.response.close();
      });
      expect(
        await latestHostedVersion('pub_relay', HostedSource(base)),
        isNull,
      );
    });

    test('is null when the repository cannot tell', () async {
      final base = await serve((request) async {
        request.response
          ..statusCode = 503
          ..write('nope');
        await request.response.close();
      });
      expect(
        await latestHostedVersion('pub_relay', HostedSource(base)),
        isNull,
      );
    });

    test('is null when nothing listens', () async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      expect(
        await latestHostedVersion(
          'pub_relay',
          HostedSource('http://127.0.0.1:$port'),
        ),
        isNull,
      );
    });
  });

  test('isNewerVersion follows semver', () {
    expect(isNewerVersion('1.64.0', '1.63.4'), isTrue);
    expect(isNewerVersion('1.63.10', '1.63.9'), isTrue);
    expect(isNewerVersion('1.63.4', '1.63.4'), isFalse);
    expect(isNewerVersion('1.64.0-dev', '1.64.0'), isFalse);
    expect(isNewerVersion('garbage', '1.0.0'), isFalse);
    expect(isNewerVersion('2.0.0', 'garbage'), isFalse);
  });

  test('systemDefinitionPath: systemd and launchd system locations', () {
    expect(
      systemDefinitionPath(operatingSystem: 'linux'),
      '/etc/systemd/system/dart_pub_relay_relay.service',
    );
    expect(
      systemDefinitionPath(operatingSystem: 'macos'),
      '/Library/LaunchDaemons/com.dartservices.pub_relay.relay.plist',
    );
    expect(systemDefinitionPath(operatingSystem: 'windows'), isNull);
  });

  group('findInstalledService', () {
    late Directory tmp;
    late FakeServiceDriver driver;
    late svc.DartServiceManager manager;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('pub_relay_services_');
      driver = FakeServiceDriver();
      manager = fakeServiceManager(driver, p.join(tmp.path, 'registry'));
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('finds the service in this user\'s registry', () async {
      await manager.installDescriptor(
        svc.ServiceDescriptor(
          packageName: servicePackage,
          serviceName: serviceName,
          executablePath: '/bin/true',
        ),
        startNow: true,
      );
      final found = (await findInstalledService(
        manager,
        exists: (_) => false,
      ))!;
      expect(found.registered, isTrue);
      expect(found.scope, svc.ServiceScope.user);
      expect(found.status, svc.ServiceStatus.running);
      expect(found.needsElevation, isFalse);
      expect('$found', 'relay (user scope, running)');
    });

    test('finds a system service root installed, by its definition', () async {
      final found = await findInstalledService(
        manager,
        operatingSystem: 'linux',
        exists: (path) =>
            path == '/etc/systemd/system/dart_pub_relay_relay.service',
      );
      expect(found!.scope, svc.ServiceScope.system);
      expect(found.registered, isFalse);
      expect(found.needsElevation, isTrue);
      expect('$found', 'relay (system scope)');
    });

    test('finds nothing where nothing is installed', () async {
      expect(
        await findInstalledService(
          manager,
          operatingSystem: 'macos',
          exists: (_) => false,
        ),
        isNull,
      );
    });
  });

  group('elevatedCommand', () {
    test('POSIX: sudo', () {
      expect(
        elevatedCommand(['/opt/pub_relay', 'update'], operatingSystem: 'linux'),
        ['sudo', '/opt/pub_relay', 'update'],
      );
    });

    test('Windows: a UAC prompt that waits and passes the exit code on', () {
      final cmd = elevatedCommand([
        r'C:\Program Files\dart\dart.exe',
        r'C:\cache\pub_relay.snapshot',
        'update',
        '--log',
        r'C:\Users\o brien\pub_relay\update.log',
      ], operatingSystem: 'windows');
      expect(cmd.take(3), ['powershell', '-NoProfile', '-Command']);
      final script = cmd.last;
      expect(script, contains(r"-FilePath 'C:\Program Files\dart\dart.exe'"));
      expect(script, contains('-Verb RunAs -Wait -PassThru -ErrorAction Stop'));
      expect(script, contains(r'exit $p.ExitCode'));
      // A declined prompt makes Start-Process fail: never exit 0 for it.
      expect(script, startsWith('try {'));
      expect(script, endsWith('catch { exit $uacDeclinedExitCode }'));
      // Arguments with spaces are quoted for the new process's command line.
      expect(script, contains(r'"C:\Users\o brien\pub_relay\update.log"'));
    });
  });

  test('displayCommand quotes what a shell would split', () {
    expect(
      displayCommand([
        'dart',
        'install',
        'pub_relay@{path: /a b}',
      ], operatingSystem: 'linux'),
      "dart install 'pub_relay@{path: /a b}'",
    );
    expect(displayCommand(["it's"], operatingSystem: 'linux'), r"'it'\''s'");
    expect(
      displayCommand([r'C:\a b\dart.exe', 'pub'], operatingSystem: 'windows'),
      r'"C:\a b\dart.exe" pub',
    );
  });
}
