@Tags(['integration'])
library;

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

void main() {
  late MockUpstream upstream;

  setUp(() async {
    upstream = await MockUpstream.start();
    addTearDown(upstream.close);
  });

  Future<RelayHarness> startRelay({String cache = ''}) => RelayHarness.start('''
upstreams:
${upstreamYaml('main', upstream.url, extra: cache)}
''');

  group('metadata', () {
    test(
      'listing is served with pub v2 media type and rewritten URLs',
      () async {
        final v1 = upstream.publish('alpha', '1.0.0');
        upstream.publish('alpha', '1.1.0');
        final relay = await startRelay();

        final response = await relay.get(
          'api/packages/alpha',
          headers: {'accept': 'application/vnd.pub.v2+json'},
        );
        expect(response.status, 200);
        expect(
          response.header('content-type'),
          startsWith('application/vnd.pub.v2+json'),
        );
        final json = response.json as Map<String, Object?>;
        expect(json['name'], 'alpha');
        final versions = (json['versions'] as List)
            .cast<Map<String, Object?>>();
        expect(versions.map((v) => v['version']), ['1.0.0', '1.1.0']);
        expect(
          versions.first['archive_url'],
          relay.url.resolve('packages/alpha/versions/1.0.0.tar.gz').toString(),
        );
        // Integrity data and pubspec are passed through untouched.
        expect(versions.first['archive_sha256'], v1.sha256);
        expect(versions.first['pubspec'], v1.pubspec);
        expect(
          (json['latest'] as Map)['archive_url'],
          relay.url.resolve('packages/alpha/versions/1.1.0.tar.gz').toString(),
        );
      },
    );

    test('is cached and reused within the TTL', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();

      final first = await relay.get('api/packages/alpha');
      final second = await relay.get('api/packages/alpha');
      expect(first.status, 200);
      expect(second.status, 200);
      expect(first.header('x-pub-relay-cache'), 'MISS');
      expect(second.header('x-pub-relay-cache'), 'HIT');
      expect(upstream.listingRequests('alpha'), 1);
      expect(second.json, first.json);

      final stats = relay.upstreamStats('main');
      expect(stats.metadataMisses, 1);
      expect(stats.metadataHits, 1);
    });

    test('expired entries are revalidated with If-None-Match', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay(
        cache: '''
    cache:
      metadata_ttl: 0s
''',
      );
      await relay.get('api/packages/alpha');
      final second = await relay.get('api/packages/alpha');
      expect(second.status, 200);
      expect(second.header('x-pub-relay-cache'), 'REVALIDATED');
      expect(upstream.conditionalHeaders, [null, isNotNull]);
      expect(relay.upstreamStats('main').metadataRevalidated, 1);
    });

    test('expired entries pick up newly published versions', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay(
        cache: '''
    cache:
      metadata_ttl: 0s
''',
      );
      await relay.get('api/packages/alpha');
      upstream.publish('alpha', '2.0.0');
      final response = await relay.get('api/packages/alpha');
      final versions = (response.json as Map)['versions'] as List;
      expect(versions.map((v) => (v as Map)['version']), ['1.0.0', '2.0.0']);
    });

    test('a missing package is a 404 and is cached briefly', () async {
      final relay = await startRelay();
      final first = await relay.get('api/packages/nothing_here');
      final second = await relay.get('api/packages/nothing_here');
      expect(first.status, 404);
      expect(second.status, 404);
      expect(upstream.listingRequests('nothing_here'), 1);
      expect((first.json as Map)['error'], containsPair('code', 'NotFound'));
    });

    test('version endpoint returns one rewritten version', () async {
      final v = upstream.publish('alpha', '1.0.0+2');
      final relay = await startRelay();
      final response = await relay.get('api/packages/alpha/versions/1.0.0+2');
      expect(response.status, 200);
      final json = response.json as Map<String, Object?>;
      expect(json['version'], '1.0.0+2');
      expect(json['archive_sha256'], v.sha256);
      expect(
        json['archive_url'],
        relay.url.resolve('packages/alpha/versions/1.0.0+2.tar.gz').toString(),
      );
      expect(
        (await relay.get('api/packages/alpha/versions/9.9.9')).status,
        404,
      );
    });

    test('client ETag gets 304 Not Modified', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final first = await relay.get('api/packages/alpha');
      final etag = first.header('etag')!;
      final second = await relay.get(
        'api/packages/alpha',
        headers: {'if-none-match': etag},
      );
      expect(second.status, 304);
      expect(second.body, isEmpty);
    });

    test('advisories are relayed', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final response = await relay.get('api/packages/alpha/advisories');
      expect(response.status, 200);
      expect((response.json as Map)['advisories'], isEmpty);
    });

    test('large listings are gzip-compressed when accepted', () async {
      for (var i = 0; i < 30; i++) {
        upstream.publish('alpha', '1.0.$i');
      }
      final relay = await startRelay();
      final client = HttpClient()..autoUncompress = false;
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(
        relay.url.resolve('api/packages/alpha'),
      );
      request.headers.set('accept-encoding', 'gzip');
      final response = await request.close();
      await response.drain<void>();
      expect(response.headers.value('content-encoding'), 'gzip');
    });
  });

  group('archives', () {
    test('are downloaded once and then served from cache', () async {
      final v = upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();

      final first = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      final second = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(first.status, 200);
      expect(second.status, 200);
      expect(first.body, v.archive);
      expect(second.body, v.archive);
      expect(first.header('x-pub-relay-cache'), 'MISS');
      expect(second.header('x-pub-relay-cache'), 'HIT');
      expect(second.header('content-length'), '${v.archive.length}');
      expect(second.header('cache-control'), contains('immutable'));
      expect(upstream.archiveDownloads('alpha', '1.0.0'), 1);
      expect(sha256.convert(second.body).toString(), v.sha256);
    });

    test('archives gzip-encoded in transit are stored as the original '
        'archive, as pub itself would receive it', () async {
      final v = upstream.publish('alpha', '1.0.0');
      upstream.gzipArchiveTransfer = true;
      final relay = await startRelay();
      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.status, 200);
      expect(response.body, v.archive);
    });

    test('pub.dev style archive alias path works', () async {
      final v = upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final response = await relay.get('api/archives/alpha-1.0.0.tar.gz');
      expect(response.status, 200);
      expect(response.body, v.archive);
    });

    test('survive a relay restart (persistent cache)', () async {
      final v = upstream.publish('alpha', '1.0.0');
      final cacheDir = await Directory.systemTemp.createTemp(
        'pub_relay_persist_',
      );
      addTearDown(() => cacheDir.delete(recursive: true));
      final yaml =
          '''
upstreams:
${upstreamYaml('main', upstream.url)}
''';
      final first = await RelayHarness.start(yaml, cacheDir: cacheDir);
      await first.get('packages/alpha/versions/1.0.0.tar.gz');
      await first.server.close();

      final second = await RelayHarness.start(yaml, cacheDir: cacheDir);
      final response = await second.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.body, v.archive);
      expect(response.header('x-pub-relay-cache'), 'HIT');
      expect(upstream.archiveDownloads('alpha', '1.0.0'), 1);
    });

    test('unknown version is a 404', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final response = await relay.get('packages/alpha/versions/3.0.0.tar.gz');
      expect(response.status, 404);
    });

    test('HEAD returns headers without downloading twice', () async {
      final v = upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final head = await relay.get(
        'packages/alpha/versions/1.0.0.tar.gz',
        method: 'HEAD',
      );
      expect(head.status, 200);
      expect(head.header('content-length'), '${v.archive.length}');
      expect(head.body, isEmpty);
      final get = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(get.body, v.archive);
      expect(upstream.archiveDownloads('alpha', '1.0.0'), 1);
    });
  });
}
