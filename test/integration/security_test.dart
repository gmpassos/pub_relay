@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';

import 'package:test/test.dart';

import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

const ciToken = 'ci-token-0123456789abcdef';
const publicOnlyToken = 'public-only-0123456789abcdef';
const adminToken = 'admin-token-0123456789abcdef';

void main() {
  late MockUpstream public;
  late MockUpstream private;

  setUp(() async {
    public = await MockUpstream.start();
    private = await MockUpstream.start(basePath: '/api/acme/');
    addTearDown(public.close);
    addTearDown(private.close);
  });

  Map<String, String> bearer(String token) => {
    'authorization': 'Bearer $token',
  };

  group('relay authentication', () {
    Future<RelayHarness> startRelay() => RelayHarness.start(
      '''
default_upstream: public
upstreams:
${upstreamYaml('public', public.url)}
${upstreamYaml('acme', private.url)}
auth:
  required: true
  tokens:
    - name: ci
      token_env: CI_TOKEN
    - name: public-only
      token_env: PUBLIC_ONLY_TOKEN
      upstreams: [public]
    - name: admin
      token_env: ADMIN_TOKEN
      admin: true
security:
  stats_require_admin: true
''',
      environment: {
        'CI_TOKEN': ciToken,
        'PUBLIC_ONLY_TOKEN': publicOnlyToken,
        'ADMIN_TOKEN': adminToken,
      },
    );

    test('requests without a token get 401 with a pub-readable hint', () async {
      public.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final response = await relay.get('api/packages/alpha');
      expect(response.status, 401);
      expect(
        response.header('www-authenticate'),
        startsWith('Bearer realm="pub"'),
      );
      expect(
        response.header('www-authenticate'),
        contains('dart pub token add'),
      );
      expect(public.listingRequests('alpha'), 0);
    });

    test('unknown tokens get 401', () async {
      final relay = await startRelay();
      final response = await relay.get(
        'api/packages/alpha',
        headers: bearer('not-a-valid-token-at-all'),
      );
      expect(response.status, 401);
    });

    test('valid tokens are accepted and not forwarded upstream', () async {
      public.publish('alpha', '1.0.0');
      final relay = await startRelay();
      final response = await relay.get(
        'api/packages/alpha',
        headers: bearer(ciToken),
      );
      expect(response.status, 200);
      expect(public.authorizationHeaders, everyElement(isNull));
    });

    test('token scopes restrict upstreams', () async {
      public.publish('alpha', '1.0.0');
      private.publish('beta', '1.0.0');
      final relay = await startRelay();
      expect(
        (await relay.get(
          'api/packages/alpha',
          headers: bearer(publicOnlyToken),
        )).status,
        200,
      );
      final denied = await relay.get(
        'acme/api/packages/beta',
        headers: bearer(publicOnlyToken),
      );
      expect(denied.status, 403);
      expect(
        ((denied.json as Map)['error'] as Map)['message'],
        contains('may not access repository "acme"'),
      );
    });

    test('stats need an admin token; health stays open', () async {
      final relay = await startRelay();
      expect((await relay.get('-/stats')).status, 401);
      expect(
        (await relay.get('-/stats', headers: bearer(ciToken))).status,
        403,
      );
      expect(
        (await relay.get('-/stats', headers: bearer(adminToken))).status,
        200,
      );
      expect(
        (await relay.get('-/metrics', headers: bearer(adminToken))).status,
        200,
      );
      expect((await relay.get('-/health')).status, 200);
      expect(relay.server.stats.rejectedRequests, 2);
    });

    test('tokens never appear in stats or error bodies', () async {
      final relay = await startRelay();
      final stats = await relay.get('-/stats', headers: bearer(adminToken));
      final error = await relay.get(
        'api/packages/x',
        headers: bearer('wrong-token-123456789'),
      );
      for (final text in [stats.text, error.text]) {
        expect(text, isNot(contains(ciToken)));
        expect(text, isNot(contains(adminToken)));
      }
    });
  });

  group('passthrough authorization', () {
    Future<RelayHarness> startRelay() => RelayHarness.start('''
default_upstream: public
upstreams:
${upstreamYaml('public', public.url)}
${upstreamYaml('acme', private.url, extra: '''
    auth:
      mode: passthrough
      auth_cache_ttl: 1m
''')}
''');

    test('the client token is forwarded to the upstream', () async {
      private.publish('closed', '1.0.0');
      private.requiredToken = 'alice-token';
      final relay = await startRelay();
      final listing = await relay.get(
        'acme/api/packages/closed',
        headers: bearer('alice-token'),
      );
      expect(listing.status, 200);
      final archive = await relay.get(
        'acme/packages/closed/versions/1.0.0.tar.gz',
        headers: bearer('alice-token'),
      );
      expect(archive.status, 200);
      expect(private.authorizationHeaders, everyElement('Bearer alice-token'));
    });

    test(
      'a cached private archive is not served to an unauthorized client',
      () async {
        private.publish('closed', '1.0.0');
        private.packageTokens['closed'] = {'alice-token'};
        final relay = await startRelay();

        // Alice fills the cache.
        expect(
          (await relay.get(
            'acme/api/packages/closed',
            headers: bearer('alice-token'),
          )).status,
          200,
        );
        expect(
          (await relay.get(
            'acme/packages/closed/versions/1.0.0.tar.gz',
            headers: bearer('alice-token'),
          )).status,
          200,
        );

        // Bob's token is rejected upstream, so the cached copy is refused.
        final bob = await relay.get(
          'acme/packages/closed/versions/1.0.0.tar.gz',
          headers: bearer('bob-token'),
        );
        expect(bob.status, 403);
        final anonymous = await relay.get(
          'acme/packages/closed/versions/1.0.0.tar.gz',
        );
        expect(anonymous.status, 401);
        expect(
          anonymous.header('www-authenticate'),
          contains('dart pub token add'),
        );
        final bobListing = await relay.get(
          'acme/api/packages/closed',
          headers: bearer('bob-token'),
        );
        expect(bobListing.status, 403);

        // The archive itself was downloaded only once.
        expect(private.archiveDownloads('closed', '1.0.0'), 1);
      },
    );

    test(
      'a 404 for one credential does not hide the package from others',
      () async {
        final v = private.publish('closed', '1.0.0');
        private.packageTokens['closed'] = {'alice-token'};
        private.hideUnauthorizedAs404 = true;
        final relay = await startRelay();

        // Alice is authorized (and remembered for auth_cache_ttl).
        expect(
          (await relay.get(
            'acme/api/packages/closed',
            headers: bearer('alice-token'),
          )).status,
          200,
        );
        // Bob is told the package does not exist...
        expect(
          (await relay.get(
            'acme/api/packages/closed',
            headers: bearer('bob-token'),
          )).status,
          404,
        );
        // ...which must not replace the cached listing Alice relies on.
        final stored = File(
          p.join(relay.cacheDir.path, 'acme', 'metadata', 'closed.json'),
        ).readAsStringSync();
        expect(jsonDecode(stored), containsPair('status', 200));
        final archive = await relay.get(
          'acme/packages/closed/versions/1.0.0.tar.gz',
          headers: bearer('alice-token'),
        );
        expect(archive.status, 200);
        expect(archive.body, v.archive);
      },
    );

    test('authorization is reused within auth_cache_ttl', () async {
      private.publish('closed', '1.0.0');
      private.requiredToken = 'alice-token';
      final relay = await startRelay();
      await relay.get(
        'acme/api/packages/closed',
        headers: bearer('alice-token'),
      );
      final before = private.listingRequests('closed');
      for (var i = 0; i < 3; i++) {
        await relay.get(
          'acme/packages/closed/versions/1.0.0.tar.gz',
          headers: bearer('alice-token'),
        );
      }
      expect(private.listingRequests('closed'), before);
    });

    test('fails closed when the upstream is down', () async {
      private.publish('closed', '1.0.0');
      private.requiredToken = 'alice-token';
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('acme', private.url, maxAttempts: 1, extra: '''
    auth:
      mode: passthrough
      auth_cache_ttl: 0s
    cache:
      stale_if_error: 1h
''')}
''');
      await relay.get('api/packages/closed', headers: bearer('alice-token'));
      await relay.get(
        'packages/closed/versions/1.0.0.tar.gz',
        headers: bearer('alice-token'),
      );
      await private.close();
      final listing = await relay.get(
        'api/packages/closed',
        headers: bearer('alice-token'),
      );
      final archive = await relay.get(
        'packages/closed/versions/1.0.0.tar.gz',
        headers: bearer('alice-token'),
      );
      expect(listing.status, 502);
      expect(archive.status, 502);
    });
  });

  group('SSRF and credential scoping', () {
    test('redirects to hosts outside allowed_hosts are refused', () async {
      final evil = await MockUpstream.start();
      addTearDown(evil.close);
      public.publish('alpha', '1.0.0');
      // "localhost" is a different host name than the allowed 127.0.0.1.
      public.redirectArchivesTo = Uri.parse('http://localhost:${evil.port}/');
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
''');
      final response = await relay.get('packages/alpha/versions/1.0.0.tar.gz');
      expect(response.status, 502);
      expect(response.text, contains('may not access'));
      expect(evil.requestCounts, isEmpty);
    });

    test(
      'credentials are not sent to another origin after a redirect',
      () async {
        final storage = await MockUpstream.start();
        addTearDown(storage.close);
        final v = public.publish('alpha', '1.0.0');
        storage.publish('alpha', '1.0.0');
        public.redirectArchivesTo = storage.url;
        final relay = await RelayHarness.start(
          '''
upstreams:
${upstreamYaml('main', public.url, extra: '''
    auth:
      token_env: UPSTREAM_TOKEN
''')}
''',
          environment: {'UPSTREAM_TOKEN': 'upstream-secret-1234'},
        );
        final response = await relay.get(
          'packages/alpha/versions/1.0.0.tar.gz',
        );
        expect(response.status, 200);
        expect(response.body, v.archive);
        expect(
          public.authorizationHeaders,
          everyElement('Bearer upstream-secret-1234'),
        );
        expect(storage.authorizationHeaders, [isNull]);
      },
    );

    test('there is no way to make the relay fetch an arbitrary URL', () async {
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
''');
      for (final path in [
        'api/packages/x/../../../etc/passwd',
        'api/packages/..%2F..%2Fsecret',
        'packages/alpha/versions/..%2F..%2Fsecret.tar.gz',
        'api/packages/Alpha',
        'packages/alpha/versions/not-a-version.tar.gz',
      ]) {
        final response = await relay.get(path);
        expect(response.status, anyOf(400, 404), reason: path);
      }
      expect(public.requestCounts, isEmpty);

      // A proxy-style absolute-form request target is not a proxy request:
      // only its path is used, against the configured upstream.
      final socket = await Socket.connect('127.0.0.1', relay.server.port);
      addTearDown(socket.destroy);
      socket.write(
        'GET http://evil.example/api/packages/x HTTP/1.1\r\n'
        'Host: evil.example\r\n'
        'Connection: close\r\n\r\n',
      );
      final raw = await utf8.decoder.bind(socket).join();
      expect(raw, startsWith('HTTP/1.1 404'));
      expect(public.requestCounts.keys, ['/api/packages/x']);
    });
  });

  group('request restrictions', () {
    Future<RelayHarness> startRelay({String security = ''}) =>
        RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
server:
  max_request_body: 1KB
  max_url_length: 300
$security
''');

    test('writes are refused: the relay is read-only', () async {
      final relay = await startRelay();
      final post = await fetch(
        relay.url.resolve('api/packages/alpha'),
        method: 'POST',
        body: utf8.encode('{}'),
      );
      expect(post.status, 405);
      final publish = await relay.get('api/packages/versions/new');
      expect(publish.status, 405);
      expect(publish.text, contains('publish to the upstream'));
    });

    test('oversized bodies are refused', () async {
      final relay = await startRelay();
      final response = await fetch(
        relay.url.resolve('api/packages/alpha'),
        body: List.filled(4096, 65),
      );
      expect(response.status, 413);
    });

    test('oversized URLs are refused', () async {
      final relay = await startRelay();
      final response = await relay.get('api/packages/${'a' * 400}');
      expect(response.status, 414);
    });

    test('allowed_networks restricts clients', () async {
      public.publish('alpha', '1.0.0');
      final blocked = await startRelay(
        security: '''
security:
  allowed_networks: [10.0.0.0/8]
''',
      );
      expect((await blocked.get('api/packages/alpha')).status, 403);
      final allowed = await startRelay(
        security: '''
security:
  allowed_networks: [10.0.0.0/8, 127.0.0.1/32, "::1"]
''',
      );
      expect((await allowed.get('api/packages/alpha')).status, 200);
    });

    test('with trusted proxies, only the proxy-added address counts', () async {
      public.publish('alpha', '1.0.0');
      final relay = await startRelay(
        security: '''
  trust_proxy_headers: true
security:
  allowed_networks: [10.0.0.0/8]
auth:
  required: false   # behind a proxy (public): opt out of the token default
''',
      );
      // A forged first entry, then the real client address the proxy
      // appended.
      final forged = await relay.get(
        'api/packages/alpha',
        headers: {'x-forwarded-for': '10.1.2.3, 203.0.113.7'},
      );
      expect(forged.status, 403);
      final allowed = await relay.get(
        'api/packages/alpha',
        headers: {'x-forwarded-for': '203.0.113.7, 10.1.2.3'},
      );
      expect(allowed.status, 200);
    });

    test(
      'forwarded addresses are ignored unless proxy headers are trusted',
      () async {
        public.publish('alpha', '1.0.0');
        final relay = await startRelay(
          security: '''
security:
  allowed_networks: [10.0.0.0/8]
''',
        );
        final response = await relay.get(
          'api/packages/alpha',
          headers: {'x-forwarded-for': '10.1.2.3'},
        );
        expect(response.status, 403);
      },
    );
  });

  test('a relay open to others warns when it starts', () async {
    final records = <String>[];
    final subscription = Logger.root.onRecord.listen(
      (r) => records.add('${r.level.name} ${r.message}'),
    );
    addTearDown(subscription.cancel);
    final config = parseRelayConfig(
      '''
server:
  host: 127.0.0.1
  port: 0
  trust_proxy_headers: true
upstreams:
${upstreamYaml('main', public.url)}
auth:
  required: false
''',
      overrides: ConfigOverrides(
        cacheDirectory: p.join(Directory.systemTemp.path, 'unused'),
      ),
    );
    final cache = await Directory.systemTemp.createTemp('pub_relay_warn_');
    addTearDown(() => cache.delete(recursive: true));
    final server = await PubRelayServer.start(
      config,
      store: FileSystemBlobStore(cache.path),
    );
    await server.close();
    expect(
      records,
      contains(startsWith('WARNING Client auth is off on 127.0.0.1:0')),
    );
  });

  group('public URL', () {
    test('public_url is used for archive URLs', () async {
      public.publish('alpha', '1.0.0');
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
server:
  public_url: https://pub-relay.example.com/mirror
auth:
  required: false
''');
      final listing = await relay.get('api/packages/alpha');
      expect(
        ((listing.json as Map)['latest'] as Map)['archive_url'],
        'https://pub-relay.example.com/mirror/packages/alpha/versions/1.0.0.tar.gz',
      );
    });

    test('forwarded headers are honoured only when trusted', () async {
      public.publish('alpha', '1.0.0');
      const forwarded = {
        'x-forwarded-proto': 'https',
        'x-forwarded-host': 'relay.example.com',
      };
      final untrusted = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
''');
      final trusted = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
server:
  trust_proxy_headers: true
auth:
  required: false
''');
      String archiveUrl(TestResponse r) =>
          ((r.json as Map)['latest'] as Map)['archive_url'] as String;
      expect(
        archiveUrl(
          await untrusted.get('api/packages/alpha', headers: forwarded),
        ),
        startsWith(untrusted.url.toString()),
      );
      expect(
        archiveUrl(await trusted.get('api/packages/alpha', headers: forwarded)),
        startsWith('https://relay.example.com/'),
      );
    });

    test('X-Forwarded-Prefix mounts the relay under a sub-path', () async {
      public.publish('alpha', '1.0.0');
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
server:
  trust_proxy_headers: true
auth:
  required: false
''');
      final listing = await relay.get(
        'api/packages/alpha',
        headers: {
          'x-forwarded-proto': 'https',
          'x-forwarded-host': 'relay.example.com',
          'x-forwarded-prefix': '/mirror',
        },
      );
      expect(
        ((listing.json as Map)['latest'] as Map)['archive_url'],
        'https://relay.example.com/mirror/packages/alpha/versions/1.0.0.tar.gz',
      );
      final invalid = await relay.get(
        'api/packages/alpha',
        headers: {'x-forwarded-prefix': '/bad prefix?x'},
      );
      expect(
        ((invalid.json as Map)['latest'] as Map)['archive_url'],
        startsWith(relay.url.toString()),
        reason: 'an invalid prefix is ignored',
      );
    });

    test('a malformed Host header is not echoed into URLs', () async {
      public.publish('alpha', '1.0.0');
      final relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', public.url)}
''');
      final socket = await Socket.connect('127.0.0.1', relay.server.port);
      addTearDown(socket.destroy);
      socket.write(
        'GET /api/packages/alpha HTTP/1.1\r\n'
        'Host: evil.example/path?x=\r\n'
        'Connection: close\r\n\r\n',
      );
      final raw = await utf8.decoder.bind(socket).join();
      expect(raw, isNot(contains('evil.example')));
    });
  });
}
