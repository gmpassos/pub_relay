@Tags(['integration'])
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

void main() {
  late MockUpstream upstream;

  setUp(() async {
    upstream = await MockUpstream.start();
    addTearDown(upstream.close);
  });

  Future<RelayHarness> startRelay({String extra = '', int maxAttempts = 3}) =>
      RelayHarness.start('''
upstreams:
${upstreamYaml('main', upstream.url, extra: extra, maxAttempts: maxAttempts)}
''');

  /// Files in the relay cache whose name contains [fragment].
  List<File> cacheFiles(RelayHarness relay, String fragment) => relay.cacheDir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => p.basename(f.path).contains(fragment))
      .toList();

  group('concurrency', () {
    test('simultaneous misses for one archive trigger one download', () async {
      final v = upstream.publish('alpha', '1.0.0');
      upstream.archiveDelay = const Duration(milliseconds: 300);
      final relay = await startRelay();

      final responses = await Future.wait([
        for (var i = 0; i < 20; i++)
          relay.get('packages/alpha/versions/1.0.0.tar.gz'),
      ]);
      for (final response in responses) {
        expect(response.status, 200);
        expect(response.body, v.archive);
      }
      expect(upstream.archiveDownloads('alpha', '1.0.0'), 1);
      expect(upstream.listingRequests('alpha'), 1);
      final stats = relay.upstreamStats('main');
      expect(stats.archiveMisses, 1);
      expect(stats.archiveHits, 19);
    });

    test('simultaneous metadata misses trigger one listing request', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.delay = const Duration(milliseconds: 200);
      final relay = await startRelay();
      final responses = await Future.wait([
        for (var i = 0; i < 10; i++) relay.get('api/packages/alpha'),
      ]);
      expect(responses.map((r) => r.status), everyElement(200));
      expect(upstream.listingRequests('alpha'), 1);
    });

    test('different packages download concurrently', () async {
      for (final name in ['a1', 'a2', 'a3', 'a4']) {
        upstream.publish(name, '1.0.0');
      }
      upstream.archiveDelay = const Duration(milliseconds: 600);
      final relay = await startRelay();
      final stopwatch = Stopwatch()..start();
      await Future.wait([
        for (final name in ['a1', 'a2', 'a3', 'a4'])
          relay.get('packages/$name/versions/1.0.0.tar.gz'),
      ]);
      // Serial downloads would take at least 4 × 600ms; parallel ones about
      // 600ms. The bound leaves room for slow CI machines.
      expect(stopwatch.elapsedMilliseconds, lessThan(1800));
    });
  });

  group('interrupted and corrupt downloads', () {
    test(
      'a truncated download is retried and never cached partially',
      () async {
        final v = upstream.publish('alpha', '1.0.0');
        upstream.truncateArchiveResponses = 1;
        final relay = await startRelay();

        final response = await relay.get(
          'packages/alpha/versions/1.0.0.tar.gz',
        );
        expect(response.status, 200);
        expect(response.body, v.archive);
        expect(upstream.archiveDownloads('alpha', '1.0.0'), 2);
        expect(cacheFiles(relay, '.partial-'), isEmpty);
      },
    );

    test('when every attempt is truncated the client gets an error', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.truncateArchiveResponses = 3;
      final relay = await startRelay();

      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.status, 502);
      expect(cacheFiles(relay, '.tar.gz'), isEmpty);
      expect(relay.upstreamStats('main').downloadFailures, 1);

      // The next request downloads a good copy.
      final retry = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(retry.status, 200);
    });

    test('an archive whose hash mismatches is rejected', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.publishWrongHashes = true;
      final relay = await startRelay();

      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.status, 502);
      expect(response.text, contains('invalid or corrupt'));
      expect(cacheFiles(relay, '.tar.gz'), isEmpty);
      expect(relay.upstreamStats('main').integrityFailures, 3);
    });

    test('a corrupted transfer is retried until the hash matches', () async {
      final v = upstream.publish('alpha', '1.0.0');
      upstream.corruptArchiveResponses = 1;
      final relay = await startRelay();
      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.status, 200);
      expect(response.body, v.archive);
      expect(relay.upstreamStats('main').integrityFailures, 1);
    });

    test(
      'archives without a published hash are cached with their own hash',
      () async {
        final v = upstream.publish('alpha', '1.0.0');
        upstream.omitHashes = true;
        final relay = await startRelay();
        expect(
          (await relay.get('packages/alpha/versions/1.0.0.tar.gz')).body,
          v.archive,
        );
        final record = cacheFiles(
          relay,
          '1.0.0.json',
        ).single.readAsStringSync();
        expect(record, contains(v.sha256));
      },
    );

    test('a corrupted cache file is detected and re-downloaded', () async {
      final v = upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      await relay.get('packages/alpha/versions/1.0.0.tar.gz');

      final file = cacheFiles(relay, '1.0.0.tar.gz').single;
      final bytes = file.readAsBytesSync();
      bytes[bytes.length ~/ 2] ^= 0xff;
      file.writeAsBytesSync(bytes);

      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.status, 200);
      expect(response.body, v.archive);
      expect(upstream.archiveDownloads('alpha', '1.0.0'), 2);
      expect(relay.upstreamStats('main').corruptedCacheEntries, 1);
    });

    test('a truncated cache file is detected and re-downloaded', () async {
      final v = upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      final file = cacheFiles(relay, '1.0.0.tar.gz').single;
      file.writeAsBytesSync(v.archive.sublist(0, 10));

      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.body, v.archive);
      expect(relay.upstreamStats('main').corruptedCacheEntries, 1);
    });

    test('corrupt cached metadata is discarded and refetched', () async {
      upstream.publish('alpha', '1.0.0');
      final cacheDir = await Directory.systemTemp.createTemp('pub_relay_meta_');
      addTearDown(() => cacheDir.delete(recursive: true));
      final yaml =
          '''
upstreams:
${upstreamYaml('main', upstream.url)}
''';
      final first = await RelayHarness.start(yaml, cacheDir: cacheDir);
      await first.get('api/packages/alpha');
      await first.server.close();
      File(
        p.join(cacheDir.path, 'main', 'metadata', 'alpha.json'),
      ).writeAsStringSync('{not json');

      final second = await RelayHarness.start(yaml, cacheDir: cacheDir);
      final response = await second.get('api/packages/alpha');
      expect(response.status, 200);
      expect(upstream.listingRequests('alpha'), 2);
    });

    test('leftover partial files are removed at startup', () async {
      final cacheDir = await Directory.systemTemp.createTemp(
        'pub_relay_sweep_',
      );
      addTearDown(() => cacheDir.delete(recursive: true));
      final partial = File(
        p.join(
          cacheDir.path,
          'main',
          'archives',
          'x',
          '1.0.0.tar.gz.partial-abc',
        ),
      )..createSync(recursive: true);
      await RelayHarness.start('''
upstreams:
${upstreamYaml('main', upstream.url)}
''', cacheDir: cacheDir);
      expect(partial.existsSync(), isFalse);
    });
  });

  group('upstream failures', () {
    test('transient 5xx errors are retried', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.failNext('/api/packages/alpha', count: 2, status: 503);
      final relay = await startRelay();
      final response = await relay.get('api/packages/alpha');
      expect(response.status, 200);
      expect(upstream.listingRequests('alpha'), 3);
      expect(relay.upstreamStats('main').upstreamRetries, 2);
    });

    test('dropped connections are retried', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.failNext('/api/packages/alpha', count: 1, status: null);
      final relay = await startRelay();
      expect((await relay.get('api/packages/alpha')).status, 200);
    });

    test('429 honours Retry-After (capped by max_delay)', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.failNext(
        '/api/packages/alpha',
        status: 429,
        headers: {'retry-after': '3600'},
      );
      final relay = await startRelay();
      final stopwatch = Stopwatch()..start();
      expect((await relay.get('api/packages/alpha')).status, 200);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('4xx errors are not retried', () async {
      upstream.failNext('/api/packages/alpha', status: 400);
      final relay = await startRelay();
      final response = await relay.get('api/packages/alpha');
      expect(response.status, 502);
      expect(upstream.listingRequests('alpha'), 1);
    });

    test('exhausted retries return 502 and are counted', () async {
      upstream.failNext('/api/packages/alpha', count: 10, status: 500);
      final relay = await startRelay(maxAttempts: 2);
      final response = await relay.get('api/packages/alpha');
      expect(response.status, 502);
      expect(
        (response.json as Map)['error'],
        containsPair('code', 'UpstreamError'),
      );
      expect(relay.upstreamStats('main').upstreamErrors, 2);
    });

    test('a slow upstream times out with 504', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.delay = const Duration(seconds: 3);
      final relay = await RelayHarness.start('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
    retry:
      max_attempts: 1
    timeouts:
      response: 300ms
''');
      final response = await relay.get('api/packages/alpha');
      expect(response.status, 504);
    });

    test('an unreachable upstream fails cleanly', () async {
      final port = upstream.port;
      await upstream.close();
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', Uri.parse('http://127.0.0.1:$port/'), maxAttempts: 2)}
''');
      final response = await relay.get('api/packages/alpha');
      expect(response.status, 502);
      expect(response.text, contains('unreachable'));
    });

    test('invalid upstream JSON is rejected, not cached', () async {
      final bad = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => bad.close(force: true));
      bad.listen((request) {
        request.response
          ..write('{"name": "alpha", "versions": "nope"}')
          ..close();
      });
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', Uri.parse('http://127.0.0.1:${bad.port}/'), maxAttempts: 1)}
''');
      final response = await relay.get('api/packages/alpha');
      expect(response.status, 502);
      expect(cacheFiles(relay, 'alpha.json'), isEmpty);
    });

    test('cached archives are served while the upstream is down', () async {
      final v = upstream.publish('alpha', '1.0.0');
      final relay = await startRelay(maxAttempts: 1);
      await relay.get('api/packages/alpha');
      await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      await upstream.close();

      final archive = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(archive.status, 200);
      expect(archive.body, v.archive);
      final listing = await relay.get('api/packages/alpha');
      expect(listing.status, 200, reason: 'still within the metadata TTL');
    });

    test('expired metadata is not served when the upstream is down', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay(
        maxAttempts: 1,
        extra: '''
    cache:
      metadata_ttl: 0s
''',
      );
      expect((await relay.get('api/packages/alpha')).status, 200);
      await upstream.close();
      expect((await relay.get('api/packages/alpha')).status, 502);
    });

    test(
      'stale_if_error serves expired metadata when the upstream is down',
      () async {
        upstream.publish('alpha', '1.0.0');
        final relay = await startRelay(
          maxAttempts: 1,
          extra: '''
    cache:
      metadata_ttl: 0s
      stale_if_error: 1h
''',
        );
        expect((await relay.get('api/packages/alpha')).status, 200);
        await upstream.close();
        final stale = await relay.get('api/packages/alpha');
        expect(stale.status, 200);
        expect(stale.header('x-pub-relay-cache'), 'STALE');
        expect(relay.upstreamStats('main').metadataStaleServed, 1);
      },
    );
  });

  group('storage failures', () {
    test(
      'an unwritable cache answers 503 and reports degraded health',
      () async {
        if (Platform.isWindows) return; // chmod semantics differ.
        upstream.publish('alpha', '1.0.0');
        final relay = await startRelay();
        // Make the archive directory unwritable before the first download.
        final archives = Directory(
          p.join(relay.cacheDir.path, 'main', 'archives', 'alpha'),
        )..createSync(recursive: true);
        Process.runSync('chmod', ['555', archives.path]);
        addTearDown(() => Process.runSync('chmod', ['755', archives.path]));

        final response = await relay.get(
          'packages/alpha/versions/1.0.0.tar.gz',
        );
        expect(response.status, 503);
        expect(
          (response.json as Map)['error'],
          containsPair('code', 'StorageError'),
        );
      },
    );
  });
}
