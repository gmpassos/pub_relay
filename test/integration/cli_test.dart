@Tags(['integration'])
library;

import 'dart:async';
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
