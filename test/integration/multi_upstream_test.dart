@Tags(['integration'])
library;

import 'dart:io';

import 'package:test/test.dart';

import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

void main() {
  late MockUpstream public;
  late MockUpstream private;

  setUp(() async {
    public = await MockUpstream.start();
    // Like OnePub: the hosted URL carries a per-organization path.
    private = await MockUpstream.start(basePath: '/api/acme/');
    addTearDown(public.close);
    addTearDown(private.close);
  });

  Future<RelayHarness> startRelay() => RelayHarness.start(
    '''
default_upstream: public
upstreams:
${upstreamYaml('public', public.url)}
${upstreamYaml('acme', private.url, extra: '''
    auth:
      mode: token
      token_env: ACME_TOKEN
''')}
''',
    environment: {'ACME_TOKEN': 'acme-secret-token-123'},
  );

  test(
    'same package and version from two upstreams are never confused',
    () async {
      final fromPublic = public.publish('shared', '1.0.0', marker: 'public');
      final fromPrivate = private.publish('shared', '1.0.0', marker: 'private');
      expect(fromPublic.sha256, isNot(fromPrivate.sha256));
      final relay = await startRelay();

      final publicArchive = await relay.get(
        'packages/shared/versions/1.0.0.tar.gz',
      );
      final privateArchive = await relay.get(
        'acme/packages/shared/versions/1.0.0.tar.gz',
      );
      expect(publicArchive.body, fromPublic.archive);
      expect(privateArchive.body, fromPrivate.archive);

      // Again, from cache.
      expect(
        (await relay.get('packages/shared/versions/1.0.0.tar.gz')).body,
        fromPublic.archive,
      );
      expect(
        (await relay.get('acme/packages/shared/versions/1.0.0.tar.gz')).body,
        fromPrivate.archive,
      );

      final publicListing = await relay.get('api/packages/shared');
      final privateListing = await relay.get('acme/api/packages/shared');
      expect(
        ((publicListing.json as Map)['latest'] as Map)['archive_sha256'],
        fromPublic.sha256,
      );
      expect(
        ((privateListing.json as Map)['latest'] as Map)['archive_sha256'],
        fromPrivate.sha256,
      );
      expect(public.archiveDownloads('shared', '1.0.0'), 1);
      expect(private.archiveDownloads('shared', '1.0.0'), 1);
    },
  );

  test('archive URLs keep the route prefix', () async {
    private.publish('secret', '2.0.0');
    final relay = await startRelay();
    final listing = await relay.get('acme/api/packages/secret');
    expect(listing.status, 200);
    final latest = (listing.json as Map)['latest'] as Map;
    expect(
      latest['archive_url'],
      relay.url
          .resolve('acme/packages/secret/versions/2.0.0.tar.gz')
          .toString(),
    );
    final archive = await fetch(Uri.parse(latest['archive_url'] as String));
    expect(archive.status, 200);
  });

  test('relay-held tokens are sent to the private upstream only', () async {
    public.publish('open', '1.0.0');
    private.publish('closed', '1.0.0');
    private.requiredToken = 'acme-secret-token-123';
    final relay = await startRelay();

    expect((await relay.get('acme/api/packages/closed')).status, 200);
    expect(
      (await relay.get('acme/packages/closed/versions/1.0.0.tar.gz')).status,
      200,
    );
    expect((await relay.get('api/packages/open')).status, 200);

    expect(
      private.authorizationHeaders,
      everyElement('Bearer acme-secret-token-123'),
    );
    expect(public.authorizationHeaders, everyElement(isNull));
  });

  test('the private token never appears in responses', () async {
    private.publish('closed', '1.0.0');
    private.requiredToken = 'acme-secret-token-123';
    final relay = await startRelay();
    final listing = await relay.get('acme/api/packages/closed');
    expect(listing.text, isNot(contains('acme-secret-token-123')));
  });

  test(
    'a package only in the private upstream is not visible on the default route',
    () async {
      private.publish('closed', '1.0.0');
      final relay = await startRelay();
      expect((await relay.get('api/packages/closed')).status, 404);
      expect((await relay.get('acme/api/packages/closed')).status, 200);
    },
  );

  test('stats are kept per upstream', () async {
    public.publish('open', '1.0.0');
    private.publish('closed', '1.0.0');
    final relay = await startRelay();
    await relay.get('api/packages/open');
    await relay.get('packages/open/versions/1.0.0.tar.gz');
    await relay.get('packages/open/versions/1.0.0.tar.gz');
    await relay.get('acme/api/packages/closed');

    final stats = await relay.statsJson();
    final upstreams = stats['upstreams'] as Map;
    final publicStats = upstreams['public'] as Map;
    final acmeStats = upstreams['acme'] as Map;
    expect(publicStats['requests'], 3);
    expect(acmeStats['requests'], 1);
    expect((publicStats['archives'] as Map)['hits'], 1);
    expect((acmeStats['archives'] as Map)['hits'], 0);
    expect(publicStats['cache_size_bytes'], greaterThan(0));
  });

  test('changing an upstream URL under the same id is refused', () async {
    final cacheDir = await Directory.systemTemp.createTemp(
      'pub_relay_identity_',
    );
    addTearDown(() => cacheDir.delete(recursive: true));
    final first = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
''', cacheDir: cacheDir);
    await first.server.close();
    await expectLater(
      RelayHarness.start('''
upstreams:
${upstreamYaml('main', private.url)}
''', cacheDir: cacheDir),
      throwsA(
        isA<Exception>().having((e) => '$e', 'message', contains('new id')),
      ),
    );
  });

  test(
    'archives stored on another host are fetched via the allowlist',
    () async {
      final storage = await MockUpstream.start();
      addTearDown(storage.close);
      final upstream = await MockUpstream.start();
      addTearDown(upstream.close);
      upstream.archiveHost = storage;
      final v = upstream.publish('alpha', '1.0.0');

      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', upstream.url, extra: '''
    allowed_hosts: [127.0.0.1]
''')}
''');
      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.status, 200);
      expect(response.body, v.archive);
      expect(storage.archiveDownloads('alpha', '1.0.0'), 1);
    },
  );
}
