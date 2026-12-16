import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';
import 'package:pub_relay/src/cache/archive_cache.dart';
import 'package:pub_relay/src/cache/metadata_cache.dart';
import 'package:pub_relay/src/git/git_package_view.dart'
    show withPubspecVersion;
import 'package:pub_relay/src/git/git_runner.dart';
import 'package:pub_relay/src/git/mirror_manager.dart';
import 'package:pub_relay/src/git/pub_ignore.dart';
import 'package:pub_relay/src/upstream/upstream_client.dart';
import 'package:pub_relay/src/util/user_home.dart';
import 'package:test/test.dart';

void main() {
  group('ignore pattern syntax', () {
    PubFileSelector selector(List<String> rules) =>
        PubFileSelector([IgnoreRuleSet('', parseIgnoreRules(rules))]);

    test('escapes, trailing spaces and comments', () {
      final s = selector([
        '# a comment',
        r'\#literal',
        r'\!bang',
        r'space\ ',
        'trailing   ',
      ]);
      expect(s.includes('#literal'), isFalse);
      expect(s.includes('!bang'), isFalse);
      expect(s.includes('space '), isFalse);
      expect(s.includes('trailing'), isFalse);
      expect(s.includes('a comment'), isTrue);
    });

    test('character classes, ** inside a segment, escaped characters', () {
      final s = selector(['file[0-9].txt', 'x[!a]y', 'a**b', r'star\*']);
      expect(s.includes('file1.txt'), isFalse);
      expect(s.includes('filex.txt'), isTrue);
      expect(s.includes('xby'), isFalse);
      expect(s.includes('xay'), isTrue);
      expect(s.includes('aZZb'), isFalse);
      expect(s.includes('star*'), isFalse);
      expect(s.includes('starx'), isTrue);
    });

    test('invalid patterns are skipped', () {
      final rules = parseIgnoreRules(['broken[', '', '!', '/']);
      expect(rules, isEmpty);
    });
  });

  test('snapshot pubspec rewriting keeps everything but the version', () {
    const pubspec = 'name: x\n# keep me\nversion: 1.5.0\ndescription: d\n';
    final rewritten = utf8.decode(
      withPubspecVersion(utf8.encode(pubspec), '1.5.0-dev.main.1.gabc'),
    );
    expect(
      rewritten,
      'name: x\n# keep me\nversion: 1.5.0-dev.main.1.gabc\ndescription: d\n',
    );
  });

  group('stored metadata entries', () {
    MetadataEntry? parse(Object? json) =>
        MetadataEntry.tryParse(utf8.encode(jsonEncode(json)));

    test('round trip', () {
      final entry = MetadataEntry(
        status: 200,
        fetchedAt: DateTime.utc(2026),
        etag: '"e"',
        lastModified: 'Wed, 16 Dec 2026 10:00:00 GMT',
        body: '{}',
      );
      final back = parse(entry.toJson())!;
      expect(back.etag, '"e"');
      expect(back.lastModified, entry.lastModified);
      expect(back.fetchedAt, entry.fetchedAt);
    });

    test('rejects malformed entries', () {
      expect(parse([1]), isNull);
      expect(parse({'version': 2}), isNull);
      expect(
        parse({'version': 1, 'status': 'x', 'fetched_at': '2026-01-01'}),
        isNull,
      );
      expect(
        parse({'version': 1, 'status': 200, 'fetched_at': 'nope'}),
        isNull,
      );
      expect(
        parse({
          'version': 1,
          'status': 200,
          'fetched_at': '2026-01-01T00:00:00Z',
        }),
        isNull,
        reason: 'a 200 entry needs a body',
      );
      expect(MetadataEntry.tryParse(utf8.encode('{broken')), isNull);
    });
  });

  test('exceptions describe themselves without secrets', () {
    expect('${ArchiveNotFound('a', '1.0.0')}', contains('a 1.0.0'));
    expect('${UpstreamAccessDenied('u', 403)}', contains('403'));
    expect('${GitRepositoryNotFound('acme/x')}', contains('acme/x'));
    expect('${GitAccessDenied('hub', 'acme/x')}', contains('hub'));
    expect('${GitUnavailableException('no git')}', 'no git');
    expect(
      '${GitCommandException(GitFailure.network, 'boom')}',
      contains('network'),
    );
    expect(
      '${UpstreamException('u', UpstreamFailure.timeout, 'slow')}',
      contains('slow'),
    );
    expect('${BlobNotFoundException('k')}', contains('k'));
    expect('${BlobStoreException('m', 'cause')}', contains('cause'));
    expect('${CacheIdentityException('x')}', 'x');
  });

  test('GitRunner.detect reports a missing git', () async {
    final dir = await Directory.systemTemp.createTemp('git_runner_');
    addTearDown(() => dir.delete(recursive: true));
    await expectLater(
      GitRunner.detect(
        executable: p.join(dir.path, 'no-such-git'),
        homeDirectory: dir.path,
      ),
      throwsA(isA<GitUnavailableException>()),
    );
  });

  test('GitRunner times out long commands', () async {
    if (Process.runSync('git', ['--version']).exitCode != 0) return;
    final dir = await Directory.systemTemp.createTemp('git_runner_');
    addTearDown(() => dir.delete(recursive: true));
    final git = await GitRunner.detect(homeDirectory: dir.path);
    // A zero timeout expires before any process can exit.
    await expectLater(
      git.run(['--version'], timeout: Duration.zero),
      throwsA(
        isA<GitCommandException>().having(
          (e) => e.failure,
          'failure',
          GitFailure.timeout,
        ),
      ),
    );
  });

  test('a blob store rooted at a file fails to open', () async {
    final dir = await Directory.systemTemp.createTemp('blob_store_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'not-a-dir'))..writeAsStringSync('x');
    await expectLater(
      FileSystemBlobStore(p.join(file.path, 'cache')).open(),
      throwsA(isA<BlobStoreException>()),
    );
  });

  group('UpstreamClient refuses URLs before connecting', () {
    final stats = UpstreamStats('u');
    final client = UpstreamClient(
      UpstreamConfig(
        id: 'u',
        baseUrl: Uri.parse('https://pub.example.com/'),
        allowedHosts: {'pub.example.com', '*.cdn.example.com'},
      ),
      stats,
    );
    tearDownAll(() => client.close(force: true));

    Future<void> expectRefused(String url) => expectLater(
      client.send(Uri.parse(url), handle: (_) async => null),
      throwsA(
        isA<UpstreamException>().having(
          (e) => e.failure,
          'failure',
          UpstreamFailure.forbiddenRedirect,
        ),
      ),
    );

    test(
      'plain http from an https upstream',
      () => expectRefused('http://pub.example.com/x'),
    );
    test('non-http schemes', () => expectRefused('ftp://pub.example.com/x'));
    test(
      'hosts outside the allowlist',
      () => expectRefused('https://evil.example.com/x'),
    );
    test(
      'user info in URLs',
      () => expectRefused('https://u:p@pub.example.com/x'),
    );
    test('wildcards cover subdomains only', () {
      expect(client.isHostAllowed('a.cdn.example.com'), isTrue);
      expect(client.isHostAllowed('cdn.example.com'), isFalse);
    });
  });

  test('pub_relay home on Windows ignores an empty USERPROFILE', () {
    expect(
      resolveUserHome(
        environment: {'USERPROFILE': '', 'HOME': r'D:\home'},
        isWindows: true,
      ),
      r'D:\home',
    );
    expect(resolveUserHome(environment: const {}, isWindows: true), isNull);
  });
}
