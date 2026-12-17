@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';
import 'package:pub_relay/src/cache/cache_admin.dart';
import 'package:pub_relay/src/cli/cli.dart';
import 'package:test/test.dart';

import '../support/mock_upstream.dart';

void main() {
  late Directory dir;
  late MockUpstream upstream;
  late String cacheDir;
  late File config;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pub_relay_cache_cmd_');
    addTearDown(() => dir.delete(recursive: true));
    upstream = await MockUpstream.start();
    addTearDown(upstream.close);
    cacheDir = p.join(dir.path, 'cache');
    config = File(p.join(dir.path, 'pub_relay.yaml'))
      ..writeAsStringSync('''
cache:
  directory: $cacheDir
upstreams:
  - id: main
    url: ${upstream.url}
    allow_http: true
''');
  });

  /// Runs the CLI in-process; no terminal, so nothing prompts.
  Future<(int, String, String)> run(
    List<String> args, {
    void Function(PubRelayServer)? onServerStarted,
    Future<void>? stopSignal,
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      args,
      out: out,
      err: err,
      environment: {'PUB_RELAY_HOME': p.join(dir.path, 'home')},
      updateProcesses: UpdateProcesses(
        runInherited: (_) async => 0,
        hasTerminal: () => false,
      ),
      onServerStarted: onServerStarted,
      stopSignal: stopSignal,
    );
    return (code, '$out', '$err');
  }

  /// `pub_relay cache <args>` on the test cache.
  Future<(int, String, String)> cache(List<String> args) =>
      run(['cache', ...args, '-c', config.path]);

  /// Starts the relay; returns its URL and a function that stops it.
  Future<(Uri, Future<void> Function())> startRelay() async {
    final stop = Completer<void>();
    final started = Completer<PubRelayServer>();
    final serving = run(
      [
        'serve',
        '-c',
        config.path,
        '--host',
        '127.0.0.1',
        '--port',
        '0',
        '--log-level',
        'off',
      ],
      onServerStarted: started.complete,
      stopSignal: stop.future,
    );
    unawaited(
      serving.then((result) {
        if (!started.isCompleted) {
          started.completeError(StateError('relay exited: ${result.$3}'));
        }
      }),
    );
    final server = await started.future;
    return (
      server.localUrl,
      () async {
        if (stop.isCompleted) throw StateError('already stopped');
        stop.complete();
        await serving;
      },
    );
  }

  /// Downloads [package] [version] through the relay at [relay].
  Future<(List<int>, String?)> fetch(
    Uri relay,
    String package,
    String version,
  ) async {
    final client = HttpClient();
    try {
      final response = await (await client.getUrl(
        relay.resolve('packages/$package/versions/$version.tar.gz'),
      )).close();
      final bytes = await response.fold<List<int>>([], (a, b) => a..addAll(b));
      return (bytes, response.headers.value('x-pub-relay-cache'));
    } finally {
      client.close(force: true);
    }
  }

  /// Fills the cache through a relay with [versions] of `alpha`.
  Future<void> fill(List<String> versions) async {
    for (final v in versions) {
      upstream.publish('alpha', v);
    }
    upstream.publish('beta', '1.0.0');
    final (relay, stop) = await startRelay();
    for (final v in versions) {
      await fetch(relay, 'alpha', v);
    }
    await fetch(relay, 'beta', '1.0.0');
    await stop();
  }

  File archiveFile(String package, String version) =>
      File(p.join(cacheDir, 'main', 'archives', package, '$version.tar.gz'));
  File recordFile(String package, String version) =>
      File(p.join(cacheDir, 'main', 'archives', package, '$version.json'));

  test('info and list describe the cache', () async {
    await fill(['1.0.0', '1.1.0']);
    var (code, out, err) = await cache(['info']);
    expect(code, 0, reason: err);
    expect(out, contains('Cache: $cacheDir'));
    expect(out, contains('no relay is running on it'));
    expect(out, contains('2 package(s), 3 archive(s)'));

    (code, out, _) = await cache(['info', '--json']);
    final info = jsonDecode(out) as Map;
    expect((info['upstreams'] as List).single['archives'], 3);
    expect(info['in_use'], isFalse);

    (code, out, _) = await cache(['list', 'main', 'alpha']);
    expect(out, contains('main  alpha 1.0.0'));
    expect(out, contains('main  alpha 1.1.0'));
    expect(out, isNot(contains('beta')));

    (code, out, _) = await cache(['list', '--json']);
    final list = jsonDecode(out) as List;
    expect(list, hasLength(3));
    expect(list.first['sha256'], hasLength(64));
    expect(list.first['package'], 'alpha');

    final (unknown, _, unknownErr) = await cache(['list', 'nope']);
    expect(unknown, ExitCodes.usage);
    expect(unknownErr, contains('no upstream "nope"'));
  });

  test(
    'a relay records package and version and its last-served time',
    () async {
      await fill(['1.0.0']);
      final record = jsonDecode(
        recordFile('alpha', '1.0.0').readAsStringSync(),
      );
      expect(
        (record['package'], record['package_version']),
        ('alpha', '1.0.0'),
      );

      final old = DateTime.now().subtract(const Duration(days: 10));
      recordFile('alpha', '1.0.0').setLastModifiedSync(old);
      final (relay, stop) = await startRelay();
      final (_, outcome) = await fetch(relay, 'alpha', '1.0.0');
      expect(outcome, 'HIT');
      // The touch happens in the background.
      for (var i = 0; i < 50; i++) {
        if (recordFile('alpha', '1.0.0').lastModifiedSync().isAfter(old)) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await stop();
      expect(
        recordFile('alpha', '1.0.0').lastModifiedSync().isAfter(
          DateTime.now().subtract(const Duration(minutes: 1)),
        ),
        isTrue,
      );
    },
  );

  test('verify finds and fixes broken entries', () async {
    await fill(['1.0.0', '1.1.0']);
    var (code, out, _) = await cache(['verify']);
    expect(code, 0);
    expect(out, contains('Checked 3 archive(s): all intact'));

    final bytes = archiveFile('alpha', '1.0.0').readAsBytesSync();
    bytes[bytes.length - 1] ^= 0xff;
    archiveFile('alpha', '1.0.0').writeAsBytesSync(bytes);
    archiveFile('alpha', '1.1.0').deleteSync();
    (code, out, _) = await cache(['verify', 'main']);
    expect(code, ExitCodes.failure);
    expect(out, contains('alpha 1.0.0: hash mismatch'));
    expect(out, contains('alpha 1.1.0: record without archive'));

    (code, out, _) = await cache(['verify', '--fix']);
    expect(code, 0);
    expect(out, contains('2 problem(s) fixed'));
    expect(archiveFile('alpha', '1.0.0').existsSync(), isFalse);
    expect(recordFile('alpha', '1.1.0').existsSync(), isFalse);
    (code, _, _) = await cache(['verify']);
    expect(code, 0);
  });

  test('remove deletes a version or a whole package', () async {
    await fill(['1.0.0', '1.1.0']);
    var (code, out, err) = await cache(['remove', 'main', 'alpha@1.0.0']);
    expect(code, 0, reason: err);
    expect(out, contains('alpha@1.0.0: removed 2 file(s)'));
    expect(archiveFile('alpha', '1.0.0').existsSync(), isFalse);
    expect(archiveFile('alpha', '1.1.0').existsSync(), isTrue);

    (code, out, _) = await cache(['remove', 'main', 'alpha@9.9.9', 'beta']);
    expect(out, contains('alpha@9.9.9: not cached'));
    expect(out, contains('beta: removed'));
    expect(
      File(p.join(cacheDir, 'main', 'metadata', 'beta.json')).existsSync(),
      isFalse,
    );
    expect(out, contains('Freed'));

    (code, _, err) = await cache(['remove', 'main', 'alpha@..']);
    expect(code, ExitCodes.usage);
  });

  test('clear needs --yes without a terminal', () async {
    await fill(['1.0.0']);
    var (code, _, err) = await cache(['clear', '--all']);
    expect(code, ExitCodes.usage);
    expect(err, contains('without --yes'));
    expect(Directory(p.join(cacheDir, 'main')).existsSync(), isTrue);

    (code, _, err) = await cache(['clear']);
    expect(code, ExitCodes.usage);

    String out;
    (code, out, err) = await cache(['clear', 'main', '--yes']);
    expect(code, 0, reason: err);
    expect(out, contains('Deleted'));
    expect(Directory(p.join(cacheDir, 'main')).existsSync(), isFalse);

    await fill(['1.0.0']);
    Directory(
      p.join(cacheDir, '.git-mirrors', 'x'),
    ).createSync(recursive: true);
    (code, _, _) = await cache(['clear', '--all', '--yes']);
    expect(code, 0);
    expect(Directory(p.join(cacheDir, '.git-mirrors')).existsSync(), isFalse);
  });

  test('prune evicts by count, age and size', () async {
    await fill(['1.0.0', '1.1.0', '2.0.0']);
    var (code, out, err) = await cache([
      'prune',
      '--keep-versions',
      '1',
      '--dry-run',
    ]);
    expect(code, 0, reason: err);
    expect(out, contains('would evict  main  alpha 1.0.0'));
    expect(out, contains('would evict  main  alpha 1.1.0'));
    expect(out, isNot(contains('alpha 2.0.0')));
    expect(archiveFile('alpha', '1.0.0').existsSync(), isTrue);

    recordFile(
      'beta',
      '1.0.0',
    ).setLastModifiedSync(DateTime.now().subtract(const Duration(days: 100)));
    (code, out, _) = await cache(['prune', 'main', '--older-than', '90d']);
    expect(out, contains('evicted  main  beta 1.0.0'));
    expect(archiveFile('beta', '1.0.0').existsSync(), isFalse);

    (code, out, _) = await cache(['prune', '--max-size', '1']);
    expect(out, contains('3 archive(s)'));
    expect(archiveFile('alpha', '2.0.0').existsSync(), isFalse);

    for (final bad in [
      <String>[],
      ['--older-than', 'soon'],
      ['--keep-versions', '0'],
      ['--max-size', 'big'],
    ]) {
      final (badCode, _, _) = await cache(['prune', ...bad]);
      expect(badCode, ExitCodes.usage, reason: '$bad');
    }
  });

  test('clean removes leftovers, never a valid archive', () async {
    await fill(['1.0.0']);
    final partial = File(
      p.join(cacheDir, 'main', 'archives', 'alpha', '1.0.0.tar.gz.partial-1'),
    )..writeAsStringSync('x');
    final orphan = File(
      p.join(cacheDir, 'main', 'archives', 'alpha', '0.1.0.json'),
    )..writeAsStringSync('{}');
    final listing = File(p.join(cacheDir, 'main', 'metadata', 'beta.json'));
    final entry = jsonDecode(listing.readAsStringSync()) as Map;
    entry['fetched_at'] = DateTime.now()
        .subtract(const Duration(days: 40))
        .toUtc()
        .toIso8601String();
    listing.writeAsStringSync(jsonEncode(entry));

    var (code, out, err) = await cache(['clean', '--dry-run']);
    expect(code, 0, reason: err);
    expect(out, contains('interrupted writes: 1'));
    expect(out, contains('records without archive: 1'));
    expect(out, contains('unused listings: 1'));
    expect(partial.existsSync(), isTrue);

    (code, out, _) = await cache(['clean']);
    expect(out, contains('Removed 3 file(s)'));
    expect(partial.existsSync(), isFalse);
    expect(orphan.existsSync(), isFalse);
    expect(listing.existsSync(), isFalse);
    expect(archiveFile('alpha', '1.0.0').existsSync(), isTrue);

    (code, out, _) = await cache(['clean']);
    expect(out, contains('Nothing to clean.'));
    (code, _, _) = await cache(['clean', '--listing-age', 'x']);
    expect(code, ExitCodes.usage);
  });

  test('import-pub-cache serves rebuilt archives with their hash', () async {
    final published = upstream.publish('gamma', '3.0.0');
    // A pub cache holding gamma 3.0.0 unpacked, as `dart pub get` leaves it.
    final pubCache = p.join(dir.path, 'pub-cache');
    final hostedName = pubCacheDirectoryName(upstream.url.toString());
    final unpacked = Directory(p.join(pubCache, 'hosted', hostedName));
    File(p.join(unpacked.path, 'gamma-3.0.0', 'pubspec.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('name: gamma\nversion: 3.0.0\n');
    File(p.join(unpacked.path, 'gamma-3.0.0', 'lib', 'gamma.dart'))
      ..createSync(recursive: true)
      ..writeAsStringSync('const gamma = 3;\n');
    File(p.join(pubCache, 'hosted-hashes', hostedName, 'gamma-3.0.0.sha256'))
      ..createSync(recursive: true)
      ..writeAsStringSync(published.sha256);

    var (code, out, err) = await cache([
      'import-pub-cache',
      'main',
      '--pub-cache',
      pubCache,
      '--dry-run',
    ]);
    expect(code, 0, reason: err);
    expect(out, contains('Would import 1 version(s)'));
    expect(archiveFile('gamma', '3.0.0').existsSync(), isFalse);

    (code, out, err) = await cache([
      'import-pub-cache',
      'main',
      '--pub-cache',
      pubCache,
      '--package',
      'gamma',
    ]);
    expect(code, 0, reason: err);
    expect(out, contains('Imported 1 version(s)'));
    final record = jsonDecode(recordFile('gamma', '3.0.0').readAsStringSync());
    expect(record['rebuilt'], isTrue);
    expect(record['published_sha256'], published.sha256);

    // Already cached: skipped.
    (code, out, _) = await cache([
      'import-pub-cache',
      'main',
      '--pub-cache',
      pubCache,
    ]);
    expect(out, contains('1 skipped'));

    // The relay serves the rebuilt archive, and its hash in the listing,
    // without asking the upstream for the archive.
    final (relay, stop) = await startRelay();
    final client = HttpClient();
    final listing =
        jsonDecode(
              await (await (await client.getUrl(
                relay.resolve('api/packages/gamma'),
              )).close()).transform(utf8.decoder).join(),
            )
            as Map;
    client.close(force: true);
    final (bytes, outcome) = await fetch(relay, 'gamma', '3.0.0');
    await stop();
    expect(outcome, 'HIT');
    final version = (listing['versions'] as List).single as Map;
    expect(version['archive_sha256'], sha256.convert(bytes).toString());
    expect(version['archive_sha256'], isNot(published.sha256));
    expect(upstream.archiveDownloads('gamma', '3.0.0'), 0);

    // Removing it drops it from the rebuilt index: the published hash is
    // served again.
    (code, _, _) = await cache(['remove', 'main', 'gamma@3.0.0']);
    expect(
      File(
        p.join(cacheDir, 'main', 'archives', 'gamma', 'rebuilt.json'),
      ).existsSync(),
      isFalse,
    );

    (code, _, err) = await cache([
      'import-pub-cache',
      'main',
      '--pub-cache',
      p.join(dir.path, 'empty'),
    ]);
    expect(code, ExitCodes.failure);
    expect(err, contains('No packages from'));
  });

  test('warm caches every hosted package of a lockfile', () async {
    upstream.publish('alpha', '1.0.0');
    upstream.publish('beta', '2.0.0');
    final (relay, stop) = await startRelay();
    addTearDown(() async {
      try {
        await stop();
      } on StateError {
        // Already stopped.
      }
    });
    final lock = File(p.join(dir.path, 'pubspec.lock'))
      ..writeAsStringSync('''
packages:
  alpha:
    dependency: "direct main"
    description:
      name: alpha
      url: "${upstream.url}"
    source: hosted
    version: "1.0.0"
  beta:
    dependency: "direct main"
    description:
      name: beta
      url: "${relay.toString().replaceFirst(RegExp(r'/$'), '')}"
    source: hosted
    version: "2.0.0"
  elsewhere:
    dependency: "direct main"
    description:
      name: elsewhere
      url: "https://pub.example.com"
    source: hosted
    version: "1.0.0"
  tool:
    dependency: "direct main"
    description:
      url: "https://github.com/acme/tool.git"
    source: git
    version: "1.0.0"
''');
    var (code, out, err) = await cache([
      'warm',
      lock.path,
      '--url',
      relay.toString(),
    ]);
    expect(code, 0, reason: err);
    expect(out, contains('miss  alpha 1.0.0'));
    expect(out, contains('miss  beta 2.0.0'));
    expect(out, contains('skip  elsewhere 1.0.0'));
    expect(out, contains('1 not hosted'));

    (code, out, _) = await cache(['warm', lock.path, '--url', '$relay']);
    expect(out, contains('hit   alpha 1.0.0'));
    expect(upstream.archiveDownloads('alpha', '1.0.0'), 1);

    final (failCode, _, failErr) = await cache([
      'warm',
      p.join(dir.path, 'missing.lock'),
    ]);
    expect(failCode, ExitCodes.failure);
    expect(failErr, contains('Cannot read'));
  });

  test('export and import move the cache to another machine', () async {
    await fill(['1.0.0']);
    final bundle = p.join(dir.path, 'cache.bundle');
    var (code, out, err) = await cache(['export', bundle]);
    expect(code, 0, reason: err);
    expect(out, contains('Exported'));

    final otherCache = p.join(dir.path, 'other');
    (code, out, err) = await run([
      'cache',
      'import',
      bundle,
      '--cache-dir',
      otherCache,
    ]);
    expect(code, 0, reason: err);
    expect(
      File(
        p.join(otherCache, 'main', 'archives', 'alpha', '1.0.0.tar.gz'),
      ).readAsBytesSync(),
      archiveFile('alpha', '1.0.0').readAsBytesSync(),
    );
    expect(
      File(p.join(otherCache, 'main', 'upstream.json')).existsSync(),
      isTrue,
    );
    (code, _, _) = await run(['cache', 'verify', '--cache-dir', otherCache]);
    expect(code, 0);

    // An archive that does not match its record is not imported.
    final bytes = archiveFile('beta', '1.0.0').readAsBytesSync();
    bytes[bytes.length - 1] ^= 0xff;
    archiveFile('beta', '1.0.0').writeAsBytesSync(bytes);
    (code, _, _) = await cache(['export', bundle, 'main']);
    final tampered = p.join(dir.path, 'third');
    (code, out, _) = await run([
      'cache',
      'import',
      bundle,
      '--cache-dir',
      tampered,
    ]);
    expect(code, ExitCodes.failure);
    expect(out, contains('does not match its record'));
    expect(
      File(
        p.join(tampered, 'main', 'archives', 'beta', '1.0.0.tar.gz'),
      ).existsSync(),
      isFalse,
    );

    // The same id cached for another URL is refused.
    Directory(p.join(dir.path, 'fourth', 'main')).createSync(recursive: true);
    File(p.join(dir.path, 'fourth', 'main', 'upstream.json')).writeAsStringSync(
      jsonEncode({'id': 'main', 'url': 'https://elsewhere.example/'}),
    );
    (code, _, err) = await run([
      'cache',
      'import',
      bundle,
      '--cache-dir',
      p.join(dir.path, 'fourth'),
    ]);
    expect(code, ExitCodes.failure);
    expect(err, contains('Clear it first'));

    File(p.join(dir.path, 'junk')).writeAsStringSync('not a bundle');
    (code, _, err) = await run([
      'cache',
      'import',
      p.join(dir.path, 'junk'),
      '--cache-dir',
      otherCache,
    ]);
    expect(code, ExitCodes.failure);
    expect(err, contains('not a pub_relay cache bundle'));
  });

  test('commands that change the cache respect a running relay', () async {
    await fill(['1.0.0']);
    final holder = await Process.start(Platform.resolvedExecutable, [
      'run',
      p.join('test', 'support', 'hold_cache_lock.dart'),
      cacheDir,
    ]);
    addTearDown(() async {
      await holder.stdin.close();
      await holder.exitCode;
    });
    final firstLine = await holder.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    expect(firstLine, 'locked');

    var (code, out, err) = await cache(['info']);
    expect(out, contains('In use: pid'));
    (code, _, err) = await cache(['remove', 'main', 'alpha@1.0.0']);
    expect(code, ExitCodes.unavailable);
    expect(err, contains('is in use'));
    expect(err, contains('--force'));
    expect(archiveFile('alpha', '1.0.0').existsSync(), isTrue);

    // Read-only commands still work, and --force overrides.
    (code, _, _) = await cache(['list']);
    expect(code, 0);
    (code, _, _) = await cache(['remove', 'main', 'alpha@1.0.0', '--force']);
    expect(code, 0);
    expect(archiveFile('alpha', '1.0.0').existsSync(), isFalse);

    // A second relay on the same cache refuses to start.
    (code, _, err) = await run(['serve', '-c', config.path, '--port', '0']);
    expect(code, ExitCodes.unavailable);
    expect(err, contains('is in use by another pub_relay'));
  });

  test('the configuration is read without its secrets', () async {
    config.writeAsStringSync('''
cache:
  directory: $cacheDir
upstreams:
  - id: private
    url: https://pub.example.com/
    auth:
      token_env: NOT_SET_ANYWHERE
''');
    final (code, out, err) = await cache(['info']);
    expect(code, 0, reason: err);
    expect(out, contains('(empty)'));
  });
}
