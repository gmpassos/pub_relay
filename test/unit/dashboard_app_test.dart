import 'dart:async';
import 'dart:io';

import 'package:omnytui/testing.dart';
import 'package:pub_relay/src/cache/cache_admin.dart';
import 'package:pub_relay/src/config/config_document.dart';
import 'package:pub_relay/src/dashboard/config_session.dart';
import 'package:pub_relay/src/dashboard/dashboard_app.dart';
import 'package:pub_relay/src/dashboard/dashboard_backend.dart';
import 'package:test/test.dart';

/// A scripted [DashboardBackend] that records what the app asks for.
class FakeBackend implements DashboardBackend {
  final List<String> calls = [];

  bool reachable = true;
  bool statsAvailable = true;
  bool cacheFails = false;
  int editCount = 0;

  /// Outputs by command (joined arguments, without `--config <path>`).
  final Map<String, CommandOutput> outputs = {};

  @override
  Uri get relayUrl => Uri.parse('http://127.0.0.1:8888/');

  @override
  String? configPath = '/tmp/fake/pub_relay.yaml';

  @override
  String? get editTarget => configPath ?? '/tmp/fake/new.yaml';

  @override
  Future<RelaySnapshot> relayStatus() async {
    calls.add('relayStatus');
    final now = DateTime.now();
    if (!reachable) {
      return RelaySnapshot(error: 'Connection refused', fetchedAt: now);
    }
    return RelaySnapshot(
      health: const {
        'status': 'ok',
        'version': '9.9.9',
        'cache_writable': true,
        'uptime_seconds': 3725,
        'routes': {'/': 'pub-dev', '/onepub/': 'onepub'},
      },
      stats: statsAvailable
          ? const {
              'total_requests': 42,
              'cache_hits': 30,
              'cache_misses': 10,
              'cache_hit_ratio': 0.75,
              'bytes_served': 2048,
              'bytes_served_from_cache': 1024,
              'bytes_downloaded_from_upstream': 4096,
              'upstream_errors': 1,
              'client_errors': 0,
              'server_errors': 0,
              'cache_size_bytes': 10 << 20,
              'cache_entries': 12,
              'upstreams': {
                'pub-dev': {
                  'requests': 40,
                  'cache_hit_ratio': 0.8,
                  'upstream_errors': 1,
                  'bytes_served': 2000,
                  'cache_size_bytes': 9 << 20,
                },
              },
              'git_sources': {
                'gh': {
                  'requests': 2,
                  'bytes_served': 48,
                  'mirror_size_bytes': 100,
                },
              },
            }
          : null,
      statsError: statsAvailable ? null : 'needs a token',
      fetchedAt: now,
    );
  }

  @override
  Future<CacheOverview> cacheOverview() async {
    calls.add('cacheOverview');
    if (cacheFails) throw StateError('cannot open the cache');
    return CacheOverview('/tmp/fake/cache', const [
      UpstreamCacheSummary(
        id: 'pub-dev',
        url: 'https://pub.dev/',
        packages: 3,
        archives: 5,
        archiveBytes: 5 << 20,
        rebuiltArchives: 0,
        listings: 3,
        advisories: 0,
        otherBytes: 1024,
        oldestCached: null,
        newestCached: null,
      ),
    ]);
  }

  @override
  Future<List<CachedArchiveFile>> archives(String upstream) async {
    calls.add('archives $upstream');
    return [
      CachedArchiveFile(
        upstream: upstream,
        package: 'http',
        version: '1.2.0',
        archive: File('/tmp/x.tar.gz'),
        recordFile: File('/tmp/x.json'),
        size: 4096,
        record: null,
        lastServed: DateTime(2026, 12, 1, 10, 30),
      ),
    ];
  }

  @override
  Future<CommandOutput> run(List<String> args) async {
    final shown = [...args];
    final at = shown.indexOf('--config');
    if (at >= 0) shown.removeRange(at, at + 2);
    final key = shown.join(' ');
    calls.add('run $key');
    return outputs[key] ?? (code: 0, out: '$key: ok\n', err: '');
  }

  @override
  Future<List<String>> serviceLog() async => ['log line 1', 'log line 2'];

  ConfigSession? session;

  @override
  ConfigSession openConfig() =>
      session ??
      ConfigSession(
        path: '/tmp/fake/pub_relay.yaml',
        document: ConfigDocument('logging:\n  level: info\n'),
        isNew: false,
        environment: const {},
        home: null,
      );

  @override
  Future<int> editConfig() async {
    editCount++;
    if (editFails) throw StateError('cannot run nope: not found');
    return 0;
  }

  bool editFails = false;
}

void main() {
  late FakeTerminal term;
  late FakeBackend backend;
  late Future<void> running;

  Future<void> start() async {
    term = FakeTerminal(cols: 120, rows: 30);
    running = DashboardApp(
      terminal: term,
      backend: backend,
      refreshInterval: null,
    ).run();
    await pump();
  }

  Future<void> press(List<Object> keys) async {
    for (final key in keys) {
      key is String ? term.sendKeys(key) : term.send(key as List<int>);
      await pump(12);
    }
  }

  String screen() => frameText(term.lastFrame);

  setUp(() => backend = FakeBackend());

  tearDown(() async {
    term.send(Keys.ctrl('q'));
    await running.timeout(const Duration(seconds: 5));
  });

  test('the Relay tab shows health and statistics', () async {
    await start();
    final text = screen();
    expect(text, contains('1 Relay'));
    expect(text, contains('http://127.0.0.1:8888/'));
    expect(text, contains('Version'));
    expect(text, contains('9.9.9'));
    expect(text, contains('1h2m5s'));
    expect(text, contains('30 hit / 10 miss (75.0%)'));
    expect(text, contains('pub-dev'));
    expect(text, contains('80.0% hits'));
    expect(text, contains('mirror 100 B'));
    expect(text, contains('/onepub/'));
    await press([Keys.down, Keys.up]);
  });

  test('an unreachable relay, and statistics that need a token', () async {
    backend.reachable = false;
    await start();
    expect(screen(), contains('not reachable: Connection refused'));
    backend
      ..reachable = true
      ..statsAvailable = false;
    await press(['r']);
    expect(screen(), contains('needs a token'));
    expect(screen(), contains('Refreshed.'));
  });

  test('tabs switch with digits and Tab', () async {
    await start();
    await press(['2']);
    expect(screen(), contains('pub-dev'));
    expect(screen(), contains('5 archives'));
    await press([Keys.tab]);
    expect(backend.calls, contains('run service status'));
    await press([Keys.backTab, Keys.backTab]);
    expect(screen(), contains('Version'));
  });

  test('Cache: archives, remove, verify, prune and clean', () async {
    await start();
    await press(['2', Keys.enter]);
    expect(screen(), contains('pub-dev: 1 archive(s)'));
    expect(screen(), contains('1.2.0'));
    await press(['x']);
    expect(screen(), contains('Remove http 1.2.0?'));
    await press(['y']);
    expect(backend.calls, contains('run cache remove pub-dev http 1.2.0'));
    await press(['v']);
    expect(backend.calls, contains('run cache verify pub-dev'));
    expect(screen(), contains('Verify pub-dev'));
    await press([Keys.enter]); // close the verify output
    await pressEscape(term); // back to the upstreams
    await press(['p']);
    expect(screen(), contains('Prune the cache'));
    await press([Keys.end, Keys.enter]);
    expect(screen(), contains('Set at least one limit.'));
    await press([Keys.home, '90d', Keys.end, Keys.enter]);
    expect(
      backend.calls,
      contains('run cache prune --older-than=90d --dry-run'),
    );
    await press([Keys.enter, 'c']);
    expect(backend.calls, contains('run cache clean --dry-run'));
    // The list comes first and can be scrolled; Enter there only closes it.
    expect(screen(), contains('Clean: what would be deleted'));
    await press([Keys.down, Keys.enter]);
    expect(backend.calls, isNot(contains('run cache clean')));
    expect(screen(), contains('Clean the cache?'));
    await press(['y']);
    expect(backend.calls, contains('run cache clean'));
  });

  test('Cache with the built-in defaults: no --config is passed', () async {
    backend.configPath = null;
    await start();
    await press(['2', 'v']);
    expect(backend.calls, contains('run cache verify pub-dev'));
    await press([Keys.enter, '4']);
    expect(backend.calls, contains('run config check'));
    expect(screen(), contains('built-in defaults'));
  });

  test('Cache: a cache that cannot be opened', () async {
    backend.cacheFails = true;
    await start();
    await press(['2']);
    expect(screen(), contains('cannot open the cache'));
  });

  test('Service: actions, log and install', () async {
    backend.outputs['service status'] = (
      code: 0,
      out: 'relay: running\n',
      err: '',
    );
    await start();
    await press(['3']);
    expect(screen(), contains('relay: running'));
    expect(screen(), contains('service info: ok'));
    await press(['s', 'S', 'R']);
    expect(
      backend.calls,
      containsAll([
        'run service start',
        'run service stop',
        'run service restart',
      ]),
    );
    backend.outputs['service restart'] = (code: 1, out: '', err: 'boom\n');
    await press(['R']);
    expect(screen(), contains('boom'));
    await press(['l']);
    expect(screen(), contains('log line 2'));
    await press([Keys.enter, 'i', 'y']);
    expect(backend.calls, contains('run service install'));
  });

  test('Config: check output, the editor and the wizard', () async {
    backend.outputs['config check'] = (
      code: 78,
      out: '',
      err: 'Invalid pub_relay configuration:\n  - server.port: bad\n',
    );
    await start();
    await press(['4']);
    expect(screen(), contains('config path: ok'));
    expect(screen(), contains('Check failed'));
    expect(screen(), contains('server.port: bad'));
    await press(['e']);
    expect(backend.editCount, 1);
    expect(term.enterCount, 2); // the terminal was released and taken back
    expect(screen(), contains('Edited.'));
    await press(['c']);
    expect(screen(), contains('Checked.'));
    await press(['w']);
    expect(screen(), contains('Configuration wizard'));
    await press(['q']);
    expect(screen(), contains('Wizard closed without saving.'));

    // Ctrl-Q in the wizard asks before discarding changes, and closes only
    // the wizard.
    backend.session = ConfigSession(
      path: '/tmp/fake/pub_relay.yaml',
      document: ConfigDocument('logging:\n  level: info\n'),
      isNew: true,
      environment: const {},
      home: null,
    );
    await press(['w']);
    expect(screen(), contains('Host:')); // a new file: guided, Server form
    term.send(Keys.ctrl('q'));
    await pump(12);
    expect(screen(), contains('Quit without saving?'));
    await press(['y']);
    expect(screen(), contains('Wizard closed without saving.'));

    // An editor that cannot start is reported.
    backend.editFails = true;
    await press(['e']);
    expect(screen(), contains('cannot run nope'));
  });

  test('q quits', () async {
    await start();
    term.sendKeys('q');
    await running.timeout(const Duration(seconds: 5));
    expect(term.entered, isFalse);
    // tearDown's Ctrl-Q goes to a finished app.
    running = Future.value();
  });

  test('automatic refresh polls the Relay tab', () async {
    term = FakeTerminal();
    running = DashboardApp(
      terminal: term,
      backend: backend,
      refreshInterval: const Duration(milliseconds: 10),
    ).run();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(
      backend.calls.where((c) => c == 'relayStatus').length,
      greaterThan(2),
    );
  });
}
