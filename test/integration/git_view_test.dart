@Tags(['integration', 'git'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../support/mock_git_host.dart';
import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

String pubspec(String name, String version, {String extra = ''}) =>
    '''
name: $name
version: $version
description: Test package $name.
environment:
  sdk: '>=3.0.0 <4.0.0'
$extra''';

void main() {
  if (!gitAvailable) {
    test('git views', () {}, skip: 'git is not installed');
    return;
  }

  late MockGitHost host;
  late MockUpstream public;
  late WorkingRepo core;
  late String v100;

  setUp(() async {
    host = await MockGitHost.start();
    addTearDown(host.close);
    public = await MockUpstream.start();
    addTearDown(public.close);
    public.publish('http', '1.2.0');

    core = await host.createRepo('acme/acme_core');
    v100 = await core.commit({
      'pubspec.yaml': pubspec('acme_core', '1.0.0'),
      'lib/acme_core.dart': 'const version = "1.0.0";\n',
      'tool/run.sh': '#!/bin/sh\n',
      '.github/workflows/ci.yml': 'on: push\n',
      'pubspec.lock': 'packages: {}\n',
      '.pubignore': 'secret.txt\n',
      'secret.txt': 'do not publish\n',
    }, date: DateTime.utc(2026, 12, 1, 10));
    await core.tag('v1.0.0', annotated: true);
    await core.commit({
      'pubspec.yaml': pubspec('acme_core', '1.1.0'),
      'lib/acme_core.dart': 'const version = "1.1.0";\n',
    }, date: DateTime.utc(2026, 12, 2, 10));
    await core.tag('v1.1.0');
    await core.tag('v9.9.9'); // pubspec says 1.1.0: skipped.
    await core.push();

    final mono = await host.createRepo('acme/mono');
    await mono.commit({
      'packages/acme_ui/pubspec.yaml': pubspec(
        'acme_ui',
        '2.0.0',
        extra: 'dependencies:\n  acme_core: ^1.0.0\n',
      ),
      'packages/acme_ui/lib/acme_ui.dart': '// ui\n',
      'packages/other/pubspec.yaml': pubspec('other', '0.1.0'),
    });
    await mono.tag('acme_ui-v2.0.0');
    await mono.push();
  });

  Future<RelayHarness> startRelay({String viewExtra = ''}) =>
      RelayHarness.start('''
git:
  sources:
    - id: hub
      url: ${host.url}
      allow_http: true
      repositories: [acme/*]
      branch_ttl: 0s
upstreams:
${upstreamYaml('public', public.url)}
  - id: acme
    git:
      source: hub
      metadata_ttl: 0s
      snapshot_branches: [main]
      packages:
        acme_core: acme/acme_core
        acme_ui:
          repository: acme/mono
          path: packages/acme_ui
          tag_pattern: "acme_ui-v{{version}}"
          snapshot_branches: []
      convention:
        repository: "acme/{{package}}"
        names: ["acme_*"]
$viewExtra
routes:
  - prefix: /
    upstreams: [acme, public]
  - prefix: /acme/
    upstream: acme
''');

  Map<String, Object?> versionOf(Map<String, Object?> listing, String v) =>
      (listing['versions'] as List).cast<Map<String, Object?>>().firstWhere(
        (e) => e['version'] == v,
      );

  List<String> versionsOf(Map<String, Object?> listing) => [
    for (final e in (listing['versions'] as List).cast<Map<String, Object?>>())
      e['version'] as String,
  ];

  test('tags become versions; mismatched pubspecs are skipped', () async {
    final relay = await startRelay();
    final response = await relay.get('api/packages/acme_core');
    expect(response.status, 200, reason: response.text);
    final listing = response.json as Map<String, Object?>;
    final versions = versionsOf(listing);
    expect(versions, containsAll(['1.0.0', '1.1.0']));
    expect(versions, isNot(contains('9.9.9')));
    expect((listing['latest'] as Map)['version'], '1.1.0');
    expect(
      versionOf(listing, '1.0.0')['archive_url'],
      relay.url.resolve('packages/acme_core/versions/1.0.0.tar.gz').toString(),
    );
    expect(
      (versionOf(listing, '1.0.0')['pubspec'] as Map)['name'],
      'acme_core',
    );
    expect(relay.server.stats.gitViews['acme']!.skippedVersions, 1);
  });

  test('archives follow pub\'s file selection and are reproducible', () async {
    final relay = await startRelay();
    final response = await relay.get(
      'packages/acme_core/versions/1.0.0.tar.gz',
    );
    expect(response.status, 200, reason: response.text);
    final files = TarDecoder().decodeBytes(
      GZipDecoder().decodeBytes(response.body),
    );
    final names = files.files.map((f) => f.name).toList()..sort();
    expect(names, ['lib/acme_core.dart', 'pubspec.yaml', 'tool/run.sh']);

    // The listing now publishes the archive's hash.
    final listing =
        (await relay.get('api/packages/acme_core')).json
            as Map<String, Object?>;
    expect(
      versionOf(listing, '1.0.0')['archive_sha256'],
      sha256.convert(response.body).toString(),
    );

    // Another relay with an empty cache builds the same bytes.
    final other = await startRelay();
    final again = await other.get('packages/acme_core/versions/1.0.0.tar.gz');
    expect(again.body, response.body);
  });

  test('a moved tag keeps its version frozen and retracts it', () async {
    final relay = await startRelay();
    final before = await relay.get('packages/acme_core/versions/1.0.0.tar.gz');

    await core.commit({'lib/acme_core.dart': 'const version = "hijack";\n'});
    await core.tag('v1.0.0');
    await core.push();

    final listing =
        (await relay.get('api/packages/acme_core')).json
            as Map<String, Object?>;
    expect(versionOf(listing, '1.0.0')['retracted'], isTrue);
    final after = await relay.get('packages/acme_core/versions/1.0.0.tar.gz');
    expect(after.body, before.body, reason: 'still the original commit');
    expect(relay.server.stats.gitViews['acme']!.tagChanges, 1);
    expect(v100, isNotEmpty);
  });

  test(
    'branch snapshots become prereleases; superseded ones are retracted',
    () async {
      final relay = await startRelay();
      var listing =
          (await relay.get('api/packages/acme_core')).json
              as Map<String, Object?>;
      final first = versionsOf(
        listing,
      ).singleWhere((v) => v.contains('-dev.main.'));
      expect(first, startsWith('1.1.0-dev.main.20261202100000.g'));

      await core.commit({
        'pubspec.yaml': pubspec('acme_core', '1.2.0'),
      }, date: DateTime.utc(2026, 12, 3, 9, 30));
      await core.push();
      listing =
          (await relay.get('api/packages/acme_core')).json
              as Map<String, Object?>;
      final snapshots = versionsOf(
        listing,
      ).where((v) => v.contains('-dev.main.')).toList();
      expect(snapshots, hasLength(2));
      final second = snapshots.firstWhere((v) => v != first);
      expect(second, startsWith('1.2.0-dev.main.20261203093000.g'));
      expect(versionOf(listing, first)['retracted'], isTrue);
      expect(versionOf(listing, second)['retracted'], isNull);
      // Stable releases stay `latest`.
      expect((listing['latest'] as Map)['version'], '1.1.0');
      final archive = await relay.get(
        'packages/acme_core/versions/$second.tar.gz',
      );
      expect(archive.status, 200);
    },
  );

  test('monorepo packages use their path and tag pattern', () async {
    final relay = await startRelay();
    final listing =
        (await relay.get('api/packages/acme_ui')).json as Map<String, Object?>;
    expect(versionsOf(listing), ['2.0.0']);
    final archive = await relay.get('packages/acme_ui/versions/2.0.0.tar.gz');
    final files = TarDecoder().decodeBytes(
      GZipDecoder().decodeBytes(archive.body),
    );
    expect(files.files.map((f) => f.name).toList()..sort(), [
      'lib/acme_ui.dart',
      'pubspec.yaml',
    ]);
  });

  test('merged route: owned names never fall through to pub.dev', () async {
    final relay = await startRelay();
    // Matches the convention (acme_*), but no such repository: 404, and
    // the public upstream is never asked.
    expect((await relay.get('api/packages/acme_missing')).status, 404);
    expect(public.listingRequests('acme_missing'), 0);
    // Not owned: served by the next upstream.
    final http = await relay.get('api/packages/http');
    expect(http.status, 200);
    expect(public.listingRequests('http'), 1);
  });

  test('the separate prefix serves only the view', () async {
    final relay = await startRelay();
    final listing = await relay.get('acme/api/packages/acme_core');
    expect(listing.status, 200);
    expect(
      versionOf(listing.json as Map<String, Object?>, '1.0.0')['archive_url'],
      relay.url
          .resolve('acme/packages/acme_core/versions/1.0.0.tar.gz')
          .toString(),
    );
    expect((await relay.get('acme/api/packages/http')).status, 404);
  });

  test('version info and unknown versions', () async {
    final relay = await startRelay();
    final info = await relay.get('api/packages/acme_core/versions/1.1.0');
    expect(info.status, 200);
    expect((info.json as Map)['version'], '1.1.0');
    expect(
      (await relay.get('api/packages/acme_core/versions/7.0.0')).status,
      404,
    );
    expect(
      (await relay.get('packages/acme_core/versions/7.0.0.tar.gz')).status,
      404,
    );
  });

  test('known versions are served while the git host is down', () async {
    final relay = await startRelay();
    final built = await relay.get('packages/acme_core/versions/1.0.0.tar.gz');
    await relay.get('api/packages/acme_core'); // 1.1.0 known, not built.
    await host.close();
    // metadata_ttl is 0s, so a rescan would hit the dead host: archives of
    // known versions must not need it.
    final again = await relay.get('packages/acme_core/versions/1.0.0.tar.gz');
    expect(again.status, 200);
    expect(again.body, built.body);
    final fromMirror = await relay.get(
      'packages/acme_core/versions/1.1.0.tar.gz',
    );
    expect(fromMirror.status, 200, reason: 'built from the local mirror');
  });

  test(
    'snapshot archives carry the snapshot version in their pubspec',
    () async {
      final relay = await startRelay();
      final listing =
          (await relay.get('api/packages/acme_core')).json
              as Map<String, Object?>;
      final snapshot = versionsOf(
        listing,
      ).singleWhere((v) => v.contains('-dev.'));
      final archive = await relay.get(
        'packages/acme_core/versions/$snapshot.tar.gz',
      );
      final files = TarDecoder().decodeBytes(
        GZipDecoder().decodeBytes(archive.body),
      );
      final pubspecText = String.fromCharCodes(
        files.files.firstWhere((f) => f.name == 'pubspec.yaml').content,
      );
      expect(pubspecText, contains('version: $snapshot'));
      expect(pubspecText, contains('name: acme_core'));
    },
  );

  test(
    'a branch returning to an earlier commit revives its snapshot',
    () async {
      final relay = await startRelay();
      final head = await host.git([
        '--git-dir=${core.remote}',
        'rev-parse',
        'main',
      ]);
      var listing =
          (await relay.get('api/packages/acme_core')).json
              as Map<String, Object?>;
      final first = versionsOf(listing).singleWhere((v) => v.contains('-dev.'));

      await core.commit({'pubspec.yaml': pubspec('acme_core', '1.2.0')});
      await core.push();
      await relay.get('api/packages/acme_core');
      await core.forcePushTo(head); // Revert.

      listing =
          (await relay.get('api/packages/acme_core')).json
              as Map<String, Object?>;
      final live = (listing['versions'] as List)
          .cast<Map<String, Object?>>()
          .where(
            (e) =>
                '${e['version']}'.contains('-dev.') && e['retracted'] != true,
          )
          .map((e) => e['version'])
          .toList();
      expect(live, [first]);
    },
  );

  test(
    'passthrough: Bearer becomes Basic upstream; TTL respected per credential',
    () async {
      host.acceptedTokens = {'gh-user-token'};
      final relay = await RelayHarness.start('''
git:
  sources:
    - id: hub
      url: ${host.url}
      allow_http: true
      repositories: [acme/*]
      auth:
        mode: passthrough
upstreams:
  - id: acme
    git:
      source: hub
      metadata_ttl: 1h
      packages:
        acme_core: acme/acme_core
''');
      const bearer = {'authorization': 'Bearer gh-user-token'};
      expect(
        (await relay.get('api/packages/acme_core', headers: bearer)).status,
        200,
      );
      final hitsBefore = relay.upstreamStats('acme').metadataHits;
      expect(
        (await relay.get('api/packages/acme_core', headers: bearer)).status,
        200,
      );
      expect(
        relay.upstreamStats('acme').metadataHits,
        hitsBefore + 1,
        reason: 'within metadata_ttl: no rescan',
      );
      final basic =
          'Basic ${base64.encode(utf8.encode('x-access-token:gh-user-token'))}';
      expect(
        host.authorizationHeaders.whereType<String>(),
        everyElement(basic),
      );

      // Another credential is still checked upstream, and refused.
      final denied = await relay.get(
        'api/packages/acme_core',
        headers: {'authorization': 'Bearer someone-else'},
      );
      expect(denied.status, anyOf(403, 404));
    },
  );

  test('the registry persists frozen versions across restarts', () async {
    final cacheDir = await Directory.systemTemp.createTemp('pub_relay_view_');
    addTearDown(() => cacheDir.delete(recursive: true));
    final yaml =
        '''
git:
  sources:
    - id: hub
      url: ${host.url}
      allow_http: true
      repositories: [acme/*]
      branch_ttl: 0s
upstreams:
  - id: acme
    git:
      source: hub
      metadata_ttl: 0s
      packages:
        acme_core: acme/acme_core
''';
    final first = await RelayHarness.start(yaml, cacheDir: cacheDir);
    final before = await first.get('packages/acme_core/versions/1.0.0.tar.gz');
    await first.server.close();

    await core.commit({'lib/acme_core.dart': 'moved\n'});
    await core.tag('v1.0.0');
    await core.push();

    final second = await RelayHarness.start(yaml, cacheDir: cacheDir);
    final after = await second.get('packages/acme_core/versions/1.0.0.tar.gz');
    expect(after.body, before.body);
  });
}
