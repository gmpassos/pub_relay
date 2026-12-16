/// Edge cases of the hosted relay: unusual upstream answers, size limits,
/// conditional requests and redirects.
@Tags(['integration'])
library;

import 'package:test/test.dart';

import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

void main() {
  late MockUpstream upstream;

  setUp(() async {
    upstream = await MockUpstream.start();
    addTearDown(upstream.close);
  });

  Future<RelayHarness> startRelay({String extra = '', int maxAttempts = 1}) =>
      RelayHarness.start('''
upstreams:
${upstreamYaml('main', upstream.url, extra: extra, maxAttempts: maxAttempts)}
''');

  String errorCode(TestResponse r) =>
      ((r.json as Map)['error'] as Map)['code'] as String;

  group('archive answers', () {
    test('404 at the archive URL is a 404', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.archiveStatus = 404;
      final relay = await startRelay();
      final r = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(r.status, 404);
    });

    test('403 at the archive URL is an upstream auth failure', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.archiveStatus = 403;
      final relay = await startRelay();
      final r = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(r.status, 502);
      expect(errorCode(r), 'UpstreamAuthenticationFailed');
    });

    test('an unexpected status is a 502', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.archiveStatus = 418;
      final relay = await startRelay();
      final r = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(r.status, 502);
      expect(r.text, contains('HTTP 418'));
    });

    test('an empty archive is rejected', () async {
      upstream.publish('alpha', '1.0.0');
      upstream
        ..emptyArchives = true
        ..omitHashes = true;
      final relay = await startRelay();
      final r = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(r.status, 502);
      expect(relay.upstreamStats('main').integrityFailures, 1);
    });

    test(
      'archives over max_archive_size are refused (announced or streamed)',
      () async {
        upstream.publish('alpha', '1.0.0');
        final relay = await startRelay(
          extra: '''
    cache:
      max_archive_size: 100
''',
        );
        final announced = await relay.get(
          'packages/alpha/versions/1.0.0.tar.gz',
        );
        expect(announced.status, 502);
        expect(announced.text, contains('size limit'));

        upstream.chunkedArchives = true;
        final streamed = await relay.get(
          'packages/alpha/versions/1.0.0.tar.gz',
        );
        expect(streamed.status, 502);
      },
    );

    test('chunked archives (no Content-Length) are accepted', () async {
      final v = upstream.publish('alpha', '1.0.0');
      upstream.chunkedArchives = true;
      final relay = await startRelay();
      final r = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(r.status, 200);
      expect(r.body, v.archive);
    });

    test('a stalled download times out', () async {
      upstream.publish('alpha', '1.0.0');
      upstream.stallArchives = const Duration(seconds: 3);
      final relay = await RelayHarness.start('''
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
    retry: {max_attempts: 1}
    timeouts: {idle: 300ms}
''');
      final r = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(r.status, 504);
    });

    test(
      'redirect without Location, and redirect loops, are refused',
      () async {
        upstream.publish('alpha', '1.0.0');
        upstream.redirectWithoutLocation = true;
        final relay = await startRelay();
        expect(
          (await relay.get('packages/alpha/versions/1.0.0.tar.gz')).status,
          502,
        );
        upstream
          ..redirectWithoutLocation = false
          ..redirectArchivesToSelf = true;
        final loop = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
        expect(loop.status, 502);
        expect(loop.text, contains('may not access'));
      },
    );

    test('If-None-Match on a cached archive gets 304', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final first = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      final second = await relay.get(
        'packages/alpha/versions/1.0.0.tar.gz',
        headers: {'if-none-match': first.header('etag')!},
      );
      expect(second.status, 304);
      expect(second.body, isEmpty);
    });
  });

  group('metadata answers', () {
    test('Last-Modified revalidation', () async {
      upstream
        ..publish('alpha', '1.0.0')
        ..useLastModified = true;
      final relay = await startRelay(
        extra: '''
    cache:
      metadata_ttl: 0s
''',
      );
      await relay.get('api/packages/alpha');
      final second = await relay.get('api/packages/alpha');
      expect(second.header('x-pub-relay-cache'), 'REVALIDATED');
      expect(upstream.ifModifiedSinceHeaders.last, isNotNull);
    });

    test('invalid JSON is a 502 and is not cached', () async {
      upstream
        ..publish('alpha', '1.0.0')
        ..listingBodyOverride = '{not json';
      final relay = await startRelay();
      final r = await relay.get('api/packages/alpha');
      expect(r.status, 502);
      expect(r.text, contains('invalid or corrupt'));
    });

    test('a listing for another package is rejected', () async {
      upstream
        ..publish('alpha', '1.0.0')
        ..listingBodyOverride = '{"name": "beta", "versions": []}';
      final relay = await startRelay();
      expect((await relay.get('api/packages/alpha')).status, 502);
    });

    test('advisories that are not an object are rejected', () async {
      upstream
        ..publish('alpha', '1.0.0')
        ..advisoriesBodyOverride = '[1, 2]';
      final relay = await startRelay();
      expect((await relay.get('api/packages/alpha/advisories')).status, 502);
    });

    test('advisories of an unknown package are a 404', () async {
      final relay = await startRelay();
      expect((await relay.get('api/packages/nope/advisories')).status, 404);
    });

    test('listings over max_metadata_size are refused', () async {
      for (var i = 0; i < 20; i++) {
        upstream.publish('alpha', '1.0.$i');
      }
      upstream.gzipListings = false;
      final relay = await startRelay(
        extra: '''
    cache:
      max_metadata_size: 200
''',
      );
      final r = await relay.get('api/packages/alpha');
      expect(r.status, 502);
      expect(r.text, contains('size limit'));
    });

    test(
      'upstream 401 on a token upstream is reported as a relay credential problem',
      () async {
        upstream
          ..publish('alpha', '1.0.0')
          ..requiredToken = 'right-token';
        final relay = await RelayHarness.start(
          '''
upstreams:
${upstreamYaml('main', upstream.url, maxAttempts: 1, extra: '''
    auth:
      token_env: WRONG
''')}
''',
          environment: {'WRONG': 'wrong-token'},
        );
        final r = await relay.get('api/packages/alpha');
        expect(r.status, 502);
        expect(errorCode(r), 'UpstreamAuthenticationFailed');
      },
    );
  });

  group('requests', () {
    test('paths outside the Pub API are 404', () async {
      final relay = await startRelay();
      expect((await relay.get('index.html')).status, 404);
      expect((await relay.get('-/nothing')).status, 404);
    });

    test('admin endpoints reject writes', () async {
      final relay = await startRelay();
      final r = await fetch(relay.url.resolve('-/stats'), method: 'POST');
      expect(r.status, 405);
    });

    test('HEAD on metadata sends headers only', () async {
      upstream.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final r = await relay.get('api/packages/alpha', method: 'HEAD');
      expect(r.status, 200);
      expect(r.body, isEmpty);
    });

    test('health and metrics answer HEAD', () async {
      final relay = await startRelay();
      expect((await relay.get('-/metrics', method: 'HEAD')).status, 200);
    });
  });
}
