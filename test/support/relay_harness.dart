import 'dart:convert';
import 'dart:io';

import 'package:pub_relay/pub_relay.dart';
import 'package:test/test.dart';

/// A relay started for one test, with its own temporary cache directory.
/// Stopped and deleted automatically at the end of the test.
class RelayHarness {
  final PubRelayServer server;
  final Directory cacheDir;

  RelayHarness._(this.server, this.cacheDir);

  /// Starts a relay from [yaml] (cache directory and port are filled in).
  /// [environment] provides `token_env` values.
  static Future<RelayHarness> start(
    String yaml, {
    Map<String, String> environment = const {},
    Directory? cacheDir,
  }) async {
    final dir =
        cacheDir ?? await Directory.systemTemp.createTemp('pub_relay_test_');
    final config = parseRelayConfig(
      yaml,
      overrides: ConfigOverrides(
        host: '127.0.0.1',
        port: 0,
        cacheDirectory: dir.path,
      ),
      environment: environment,
    );
    final server = await PubRelayServer.start(config);
    final harness = RelayHarness._(server, dir);
    addTearDown(() async {
      await server.close(force: true);
      if (cacheDir == null && dir.existsSync()) {
        await dir.delete(recursive: true);
      }
    });
    return harness;
  }

  Uri get url => server.localUrl;

  /// GETs [path] (relative to the relay root, e.g. `api/packages/foo`).
  Future<TestResponse> get(
    String path, {
    Map<String, String> headers = const {},
    String method = 'GET',
  }) => fetch(url.resolve(path), headers: headers, method: method);

  /// The stats JSON, read through the HTTP endpoint.
  Future<Map<String, Object?>> statsJson({
    Map<String, String> headers = const {},
  }) async {
    final response = await get('-/stats', headers: headers);
    expect(response.status, 200, reason: response.text);
    return response.json as Map<String, Object?>;
  }

  /// Stats of one upstream.
  UpstreamStats upstreamStats(String id) => server.stats.upstream(id);
}

/// A fully read HTTP response.
class TestResponse {
  final int status;
  final HttpHeaders headers;
  final List<int> body;

  TestResponse(this.status, this.headers, this.body);

  String get text => utf8.decode(body, allowMalformed: true);

  Object? get json => jsonDecode(text);

  String? header(String name) => headers.value(name);
}

/// Performs an HTTP request and reads the whole response. Connection
/// errors (e.g. a dropped stream) are rethrown.
Future<TestResponse> fetch(
  Uri url, {
  Map<String, String> headers = const {},
  String method = 'GET',
  List<int>? body,
}) async {
  final client = HttpClient()..autoUncompress = true;
  try {
    final request = await client.openUrl(method, url);
    request.followRedirects = false;
    headers.forEach(request.headers.set);
    if (body != null) {
      request.contentLength = body.length;
      request.add(body);
    }
    final response = await request.close();
    final bytes = await response.fold<List<int>>(
      [],
      (all, chunk) => all..addAll(chunk),
    );
    return TestResponse(response.statusCode, response.headers, bytes);
  } finally {
    client.close(force: true);
  }
}

/// YAML for an upstream entry pointing at a mock (plain http allowed, fast
/// retries).
String upstreamYaml(
  String id,
  Uri url, {
  String extra = '',
  int maxAttempts = 3,
}) =>
    '''
  - id: $id
    url: $url
    allow_http: true
    retry:
      max_attempts: $maxAttempts
      initial_delay: 1ms
      max_delay: 5ms
    timeouts:
      connect: 2s
      response: 5s
      idle: 2s
$extra''';
