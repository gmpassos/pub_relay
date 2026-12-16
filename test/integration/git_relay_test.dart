@Tags(['integration', 'git'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/mock_git_host.dart';
import '../support/relay_harness.dart';

const relayToken = 'relay-token-0123456789abcdef';

void main() {
  if (!gitAvailable) {
    test('git relay', () {}, skip: 'git is not installed');
    return;
  }

  late MockGitHost host;
  late WorkingRepo repo;
  late TestGit client;
  late Directory clientDir;
  var cloneCount = 0;

  setUp(() async {
    host = await MockGitHost.start();
    addTearDown(host.close);
    repo = await host.createRepo('acme/tools');
    await repo.commit({'README.md': 'v1\n'});
    await repo.tag('v1.0.0');
    await repo.push();
    clientDir = await Directory.systemTemp.createTemp('git_client_');
    addTearDown(() => clientDir.delete(recursive: true));
    client = TestGit(clientDir.path);
  });

  String sourceYaml({String extra = '', String repositories = '[acme/*]'}) =>
      '''
git:
  sources:
    - id: hub
      url: ${host.url}
      allow_http: true
      repositories: $repositories
$extra''';

  Uri repoUrl(RelayHarness relay, [String name = 'acme/tools']) =>
      relay.url.resolve('git/${host.authority}/$name.git');

  /// `git clone --mirror` (what pub does) through the relay.
  Future<String> mirrorClone(
    RelayHarness relay, {
    String name = 'acme/tools',
    String? header,
  }) async {
    final target = p.join(
      clientDir.path,
      // A counter, not a timestamp: Windows' clock is too coarse to keep
      // concurrent clones apart.
      'clone-${cloneCount++}',
    );
    await client([
      if (header != null) ...['-c', 'http.extraHeader=$header'],
      'clone',
      '-q',
      '--mirror',
      repoUrl(relay, name).toString(),
      target,
    ]);
    return target;
  }

  test(
    'clones through the relay and reuses the mirror within the TTL',
    () async {
      final relay = await RelayHarness.start(
        sourceYaml(
          extra: '''
      branch_ttl: 1h
''',
        ),
      );
      final first = await mirrorClone(relay);
      expect(await client(['--git-dir=$first', 'tag']), 'v1.0.0');
      final upstreamAfterFirst = host.count('info/refs');

      final second = await mirrorClone(relay);
      expect(
        await client(['--git-dir=$second', 'rev-parse', 'main']),
        await client(['--git-dir=$first', 'rev-parse', 'main']),
      );
      expect(
        host.count('info/refs'),
        upstreamAfterFirst,
        reason: 'served from the mirror',
      );
      final stats = relay.server.stats.gitSources['hub']!;
      expect(stats.mirrorsCreated, 1);
      expect(stats.refHits, greaterThanOrEqualTo(1));
      expect(stats.bytesServed, greaterThan(0));
    },
  );

  test(
    'after the TTL, unchanged refs are revalidated without a fetch',
    () async {
      final relay = await RelayHarness.start(
        sourceYaml(
          extra: '''
      branch_ttl: 0s
''',
        ),
      );
      await mirrorClone(relay);
      await mirrorClone(relay);
      final stats = relay.server.stats.gitSources['hub']!;
      expect(stats.refRevalidations, 1);
      // ls-remote only. Under protocol v2 that is itself an upload-pack
      // POST at the host, so the relay's own fetch counter is the signal.
      expect(stats.fetches, 1, reason: 'only the initial mirror fetch');
    },
  );

  test('new commits appear after the TTL', () async {
    final relay = await RelayHarness.start(
      sourceYaml(
        extra: '''
      branch_ttl: 0s
''',
      ),
    );
    await mirrorClone(relay);
    final next = await repo.commit({'README.md': 'v2\n'});
    await repo.push();
    final clone = await mirrorClone(relay);
    expect(await client(['--git-dir=$clone', 'rev-parse', 'main']), next);
    expect(relay.server.stats.gitSources['hub']!.refRefreshes, 1);
  });

  test(
    'a moved tag is followed by default and kept with tag_policy: pin',
    () async {
      final original = await client([
        '--git-dir=${repo.remote}',
        'rev-parse',
        'v1.0.0',
      ]);
      for (final policy in ['follow', 'pin']) {
        final relay = await RelayHarness.start(
          sourceYaml(
            extra:
                '''
      branch_ttl: 0s
      tag_policy: $policy
''',
          ),
        );
        await mirrorClone(relay);
        final moved = await repo.commit({'README.md': 'moved $policy\n'});
        await repo.tag('v1.0.0');
        await repo.push();
        final clone = await mirrorClone(relay);
        final served = await client([
          '--git-dir=$clone',
          'rev-parse',
          'v1.0.0',
        ]);
        expect(served, policy == 'follow' ? moved : original, reason: policy);
        expect(relay.server.stats.gitSources['hub']!.tagChanges, 1);
        // Restore for the next policy.
        await repo.tag('v1.0.0', at: original);
        await repo.push();
      }
    },
  );

  test('a served commit survives a force-push upstream', () async {
    final relay = await RelayHarness.start(
      sourceYaml(
        extra: '''
      branch_ttl: 0s
''',
      ),
    );
    final base = await client([
      '--git-dir=${repo.remote}',
      'rev-parse',
      'main',
    ]);
    final doomed = await repo.commit({'README.md': 'soon gone\n'});
    await repo.push();
    await mirrorClone(relay); // A client receives `doomed`.
    await repo.forcePushTo(base);
    await host.git(['--git-dir=${repo.remote}', 'gc', '-q', '--prune=now']);

    // A fresh mirror clone (pub with an empty cache and a lockfile pinning
    // `doomed`) still receives it, through the relay's keep-ref.
    final clone = await mirrorClone(relay);
    expect(await client(['--git-dir=$clone', 'rev-parse', 'main']), base);
    expect(
      await client(['--git-dir=$clone', 'cat-file', '-t', doomed]),
      'commit',
    );
  });

  test('concurrent first clones share one upstream fetch', () async {
    final relay = await RelayHarness.start(sourceYaml());
    await Future.wait([for (var i = 0; i < 5; i++) mirrorClone(relay)]);
    final stats = relay.server.stats.gitSources['hub']!;
    expect(stats.mirrorsCreated, 1);
    expect(stats.fetches, 1);
  });

  test('repositories outside the allowlist and pushes are refused', () async {
    await (await host.createRepo('other/secret')).push().catchError((_) {});
    final relay = await RelayHarness.start(sourceYaml());
    final outside = await fetch(
      relay.url.resolve(
        'git/${host.authority}/other/secret.git/info/refs?service=git-upload-pack',
      ),
    );
    expect(outside.status, 404);
    expect(host.count('info/refs'), 0);
    final push = await fetch(
      relay.url.resolve(
        'git/${host.authority}/acme/tools.git/info/refs?service=git-receive-pack',
      ),
    );
    expect(push.status, 403);
    final dumb = await fetch(
      relay.url.resolve('git/${host.authority}/acme/tools.git/info/refs'),
    );
    expect(dumb.status, 403);
    final traversal = await fetch(
      relay.url.resolve('git/${host.authority}/acme/..%2F..%2Fx/info/refs'),
    );
    expect(traversal.status, 404);
  });

  test('relay authentication: Basic (credential helpers) and Bearer', () async {
    final relay = await RelayHarness.start(
      '''
${sourceYaml()}
auth:
  tokens:
    - name: ci
      token_env: RELAY_TOKEN
''',
      environment: {'RELAY_TOKEN': relayToken},
    );
    final anonymous = await fetch(
      repoUrl(relay).resolve('tools.git/info/refs?service=git-upload-pack'),
    );
    expect(anonymous.status, 401);
    expect(anonymous.header('www-authenticate'), startsWith('Basic'));

    final basic = base64.encode(utf8.encode('pub-relay:$relayToken'));
    final viaBasic = await mirrorClone(
      relay,
      header: 'Authorization: Basic $basic',
    );
    expect(await client(['--git-dir=$viaBasic', 'tag']), 'v1.0.0');
    final viaBearer = await mirrorClone(
      relay,
      header: 'Authorization: Bearer $relayToken',
    );
    expect(await client(['--git-dir=$viaBearer', 'tag']), 'v1.0.0');
    // The relay's own token never reaches the git host.
    expect(host.authorizationHeaders, everyElement(isNull));
  });

  test(
    'upstream token mode sends Basic credentials only to the git host',
    () async {
      host.acceptedTokens = {'gh-token-123'};
      final relay = await RelayHarness.start(
        sourceYaml(
          extra: '''
      auth:
        token_env: GH_TOKEN
''',
        ),
        environment: {'GH_TOKEN': 'gh-token-123'},
      );
      await mirrorClone(relay);
      final expected =
          'Basic ${base64.encode(utf8.encode('x-access-token:gh-token-123'))}';
      expect(host.authorizationHeaders, everyElement(expected));
    },
  );

  test('passthrough forwards the client credential and fails closed', () async {
    host.acceptedTokens = {'alice-token'};
    final relay = await RelayHarness.start(
      sourceYaml(
        extra: '''
      auth:
        mode: passthrough
''',
      ),
    );
    final alice = base64.encode(utf8.encode('alice:alice-token'));
    await mirrorClone(relay, header: 'Authorization: Basic $alice');

    final bob = base64.encode(utf8.encode('bob:bob-token'));
    final denied = await fetch(
      repoUrl(relay).resolve('tools.git/info/refs?service=git-upload-pack'),
      headers: {'authorization': 'Basic $bob'},
    );
    expect(denied.status, 403);
    final anonymous = await fetch(
      repoUrl(relay).resolve('tools.git/info/refs?service=git-upload-pack'),
    );
    expect(anonymous.status, 401);
    expect(anonymous.header('www-authenticate'), startsWith('Basic'));
  });

  test(
    'an unavailable host fails cleanly, or serves stale within stale_if_error',
    () async {
      final strict = await RelayHarness.start(
        sourceYaml(
          extra: '''
      branch_ttl: 0s
''',
        ),
      );
      final lenient = await RelayHarness.start(
        sourceYaml(
          extra: '''
      branch_ttl: 0s
      stale_if_error: 1h
''',
        ),
      );
      await mirrorClone(strict);
      await mirrorClone(lenient);
      await host.close();
      final failed = await fetch(
        repoUrl(strict).resolve('tools.git/info/refs?service=git-upload-pack'),
      );
      expect(failed.status, 502);
      final stale = await mirrorClone(lenient);
      expect(await client(['--git-dir=$stale', 'tag']), 'v1.0.0');
      expect(lenient.server.stats.gitSources['hub']!.staleServed, 1);
    },
  );

  test('an upload-pack POST never refreshes the mirror mid-session', () async {
    final relay = await RelayHarness.start(
      sourceYaml(
        extra: '''
      branch_ttl: 0s
''',
      ),
    );
    await mirrorClone(relay);
    final fetches = relay.server.stats.gitSources['hub']!.fetches;
    await repo.commit({'README.md': 'moved on\n'});
    await repo.push();
    // A protocol v2 ls-refs POST after the TTL expired: served from the
    // mirror as advertised, no fetch.
    String pkt(String s) =>
        '${(s.length + 4).toRadixString(16).padLeft(4, '0')}$s';
    final response = await fetch(
      repoUrl(relay).resolve('tools.git/git-upload-pack'),
      method: 'POST',
      headers: {
        'content-type': 'application/x-git-upload-pack-request',
        'git-protocol': 'version=2',
      },
      body: utf8.encode('${pkt('command=ls-refs\n')}0000'),
    );
    expect(response.status, 200);
    expect(relay.server.stats.gitSources['hub']!.fetches, fetches);
  });

  test('a gzip body that decompresses past the limit is refused', () async {
    final relay = await RelayHarness.start(sourceYaml());
    await mirrorClone(relay);
    // ~65 MiB of zeros compresses to ~64 KiB.
    final bomb = gzip.encode(List<int>.filled(65 * 1024 * 1024, 0));
    expect(bomb.length, lessThan(1024 * 1024));
    final response = await fetch(
      repoUrl(relay).resolve('tools.git/git-upload-pack'),
      method: 'POST',
      headers: {
        'content-type': 'application/x-git-upload-pack-request',
        'content-encoding': 'gzip',
      },
      body: bomb,
    );
    expect(response.status, 413);
  });

  test('protocol v0 clients get the service announcement', () async {
    final relay = await RelayHarness.start(sourceYaml());
    final target = p.join(clientDir.path, 'v0-clone');
    await client([
      '-c',
      'protocol.version=0',
      'clone',
      '-q',
      '--mirror',
      repoUrl(relay).toString(),
      target,
    ]);
    expect(await client(['--git-dir=$target', 'tag']), 'v1.0.0');
  });

  test('a tag deleted upstream: followed, or kept with pin', () async {
    for (final policy in ['follow', 'pin']) {
      final relay = await RelayHarness.start(
        sourceYaml(
          extra:
              '''
      branch_ttl: 0s
      tag_policy: $policy
''',
        ),
      );
      await mirrorClone(relay);
      await repo.deleteRemoteTag('v1.0.0');
      final clone = await mirrorClone(relay);
      final tags = await client(['--git-dir=$clone', 'tag']);
      expect(tags, policy == 'follow' ? isEmpty : 'v1.0.0', reason: policy);
      expect(relay.server.stats.gitSources['hub']!.tagChanges, 1);
      await repo.push(); // Restore the tag for the next policy.
    }
  });

  test('wrong methods, bad bodies and missing repositories', () async {
    final relay = await RelayHarness.start(sourceYaml());
    final base = repoUrl(relay);
    expect(
      (await fetch(base.resolve('tools.git/git-upload-pack'))).status,
      405,
    );
    expect(
      (await fetch(
        base.resolve('tools.git/info/refs?service=git-upload-pack'),
        method: 'POST',
      )).status,
      405,
    );
    final badGzip = await fetch(
      base.resolve('tools.git/git-upload-pack'),
      method: 'POST',
      headers: {'content-encoding': 'gzip'},
      body: utf8.encode('definitely not gzip'),
    );
    expect(badGzip.status, 400);
    final missing = await fetch(
      repoUrl(
        relay,
        'acme/missing',
      ).resolve('missing.git/info/refs?service=git-upload-pack'),
    );
    expect(missing.status, 404);
    expect(
      (await fetch(relay.url.resolve('git/${host.authority}/x'))).status,
      404,
    );
  });

  test('stats report git sources', () async {
    final relay = await RelayHarness.start(sourceYaml());
    await mirrorClone(relay);
    final stats = await relay.statsJson();
    final hub = (stats['git_sources'] as Map)['hub'] as Map;
    expect(hub['mirrors_created'], 1);
    expect(hub['bytes_served'], greaterThan(0));
    expect(hub['mirror_size_bytes'], greaterThan(0));
    expect((await relay.get('-/health')).json, containsPair('git', isNotEmpty));
  });

  test('client-config lists the git sources and hosted routes', () async {
    final relay = await RelayHarness.start(sourceYaml());
    final response = await relay.get('-/client-config');
    expect(response.status, 200);
    final json = response.json as Map;
    final git = (json['git'] as List).single as Map;
    expect(git['source'], 'hub');
    expect(
      git['relay_url'],
      relay.url.resolve('git/${host.authority}/').toString(),
    );
    expect(git['repositories'], ['acme/*']);
    expect((json['hosted'] as List).first, containsPair('prefix', '/'));
  });
}
