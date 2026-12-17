/// `pub_relay dashboard`: a full-screen terminal UI over the relay, its
/// cache, its service and its configuration.
library;

import 'dart:async';

import 'package:omnytui/omnytui.dart';

import '../cache/cache_admin.dart';
import '../config/units.dart';
import '../version.dart';
import 'config_wizard_view.dart';
import 'dashboard_backend.dart';

/// The dashboard's tabs, in strip order.
enum DashboardTab {
  relay('Relay'),
  cache('Cache'),
  service('Service'),
  config('Config');

  final String title;

  const DashboardTab(this.title);
}

/// The dashboard. [run] takes over the terminal until the user quits
/// (`q` or Ctrl-Q), then restores it.
///
/// Everything it shows and does goes through [DashboardBackend], so the app
/// is driven in tests with a fake terminal and a fake backend.
class DashboardApp {
  final TerminalDriver _terminal;
  final DashboardBackend _backend;

  /// How often the Relay tab refreshes; `null` turns automatic refresh off.
  final Duration? refreshInterval;

  final TuiTheme theme;

  DashboardApp({
    required TerminalDriver terminal,
    required DashboardBackend backend,
    this.refreshInterval = const Duration(seconds: 2),
    this.theme = TuiTheme.monochrome,
  }) : _terminal = terminal,
       _backend = backend;

  final _done = Completer<void>();
  StreamSubscription<List<int>>? _inputSub;
  StreamSubscription<void>? _resizeSub;
  LoneEscapeTimer? _escape;
  Timer? _refreshTimer;

  DashboardTab _tab = DashboardTab.relay;

  /// The last frame (for tests).
  ScreenBuffer? get debugScreen => _screen;
  ScreenBuffer? _screen;

  String? _message;
  bool _messageIsError = false;

  Confirm? _confirm;
  Form? _form;
  Pager? _pager;

  /// Runs when [_pager] closes: the clean confirmation, asked only after
  /// the list of what would be deleted was read.
  void Function()? _afterPager;

  /// The wizard, while it is open (it takes the Config tab's body).
  ConfigWizardView? _wizard;

  // Relay tab.
  RelaySnapshot? _relay;
  int _relayScroll = 0;

  // Cache tab.
  CacheOverview? _cache;
  String? _cacheError;
  final _cacheList = ListState();

  /// The upstream whose archives are listed, or `null` for the overview.
  String? _archivesOf;
  List<CachedArchiveFile> _archives = const [];
  final _archiveList = ListState();

  // Service tab.
  List<String> _serviceLines = const [];
  int _serviceScroll = 0;

  // Config tab.
  List<String> _configLines = const [];
  int _configScroll = 0;

  /// Rows of the tab body at the last render, for paging.
  int _bodyHeight = 10;

  /// Runs the dashboard until the user quits.
  Future<void> run() async {
    _terminal.enter();
    try {
      await _reload(_tab);
      _render();
      _subscribe();
      final interval = refreshInterval;
      if (interval != null) {
        _refreshTimer = Timer.periodic(interval, (_) => _autoRefresh());
      }
      await _done.future;
    } finally {
      _refreshTimer?.cancel();
      await _unsubscribe();
      _terminal.leave();
    }
  }

  void _finish() {
    if (!_done.isCompleted) _done.complete();
  }

  /// The timer tick: refreshes the Relay tab while nothing modal is open.
  Future<void> _autoRefresh() async {
    if (_done.isCompleted || _tab != DashboardTab.relay || _hasOverlay) return;
    await _reload(DashboardTab.relay);
    if (!_done.isCompleted) _render();
  }

  bool get _hasOverlay =>
      _confirm != null || _form != null || _pager != null || _wizard != null;

  // ---------------------------------------------------------------- input

  void _subscribe() {
    final decoder = KeyDecoder();
    late final StreamSubscription<List<int>> sub;

    // Keys are handled one at a time with input paused; resumed only if
    // [sub] is still the live subscription (a terminal handoff replaces it).
    Future<void> dispatch(List<KeyEvent> keys) async {
      sub.pause();
      for (final key in keys) {
        try {
          await _handleKey(key);
        } on Object catch (e) {
          _setMessage('Unexpected error: $e', isError: true);
        }
        // Let what a submit scheduled (a follow-up form) appear.
        await Future<void>.delayed(Duration.zero);
        if (_done.isCompleted) break;
      }
      if (!_done.isCompleted) _render();
      if (!_done.isCompleted && identical(_inputSub, sub)) sub.resume();
    }

    final escape = LoneEscapeTimer(decoder, (keys) {
      if (!_done.isCompleted && identical(_inputSub, sub)) {
        unawaited(dispatch(keys));
      }
    });
    sub = _terminal.input.listen(
      (bytes) async {
        escape.cancel();
        await dispatch(decoder.decode(bytes));
        escape.arm();
      },
      onError: (_) => _finish(),
      onDone: _finish,
    );
    _inputSub = sub;
    _escape = escape;
    _resizeSub = _terminal.resizeEvents.listen((_) {
      _terminal.invalidate();
      if (!_done.isCompleted) _render();
    });
  }

  Future<void> _unsubscribe() async {
    _escape?.cancel();
    _escape = null;
    await _inputSub?.cancel();
    _inputSub = null;
    await _resizeSub?.cancel();
    _resizeSub = null;
  }

  /// Gives the real terminal to [body] (an editor) and takes it back.
  Future<void> _withTerminalReleased(Future<void> Function() body) async {
    await _unsubscribe();
    _terminal.leave();
    try {
      await body();
    } finally {
      _terminal
        ..enter()
        ..invalidate();
      _subscribe();
    }
  }

  Future<void> _handleKey(KeyEvent key) async {
    if (key.isCtrl('q')) {
      // With the wizard open, Ctrl-Q quits the wizard first (asking before
      // unsaved changes are discarded), not the whole dashboard.
      if (_wizard case final wizard?) {
        wizard.requestQuit();
        if (wizard.done) await _closeWizard(wizard);
        return;
      }
      _finish();
      return;
    }
    if (_confirm case final confirm?) {
      switch (Confirm.answer(key)) {
        case true:
          _confirm = null;
          await confirm.onYes();
        case false:
          _confirm = null;
        case null:
          break;
      }
      return;
    }
    if (_pager case final pager?) {
      if (pager.handleKey(key, pageSize: _bodyHeight)) {
        _pager = null;
        final after = _afterPager;
        _afterPager = null;
        after?.call();
      }
      return;
    }
    if (_form case final form?) {
      if (await form.handleKey(key) && identical(_form, form)) _form = null;
      return;
    }
    if (_wizard case final wizard?) {
      await wizard.handleKey(key);
      if (wizard.done) await _closeWizard(wizard);
      return;
    }
    _message = null;
    _messageIsError = false;
    if (_isChar(key, 'q')) {
      _finish();
      return;
    }
    final digit = key.type == KeyType.char ? int.tryParse(key.text) : null;
    if (digit != null && digit >= 1 && digit <= DashboardTab.values.length) {
      await _switchTab(DashboardTab.values[digit - 1]);
      return;
    }
    if (key.type == KeyType.tab || key.type == KeyType.backTab) {
      final n = DashboardTab.values.length;
      final delta = key.type == KeyType.tab ? 1 : -1;
      await _switchTab(DashboardTab.values[(_tab.index + delta + n) % n]);
      return;
    }
    if (_isChar(key, 'r')) {
      await _reload(_tab);
      _setMessage('Refreshed.');
      return;
    }
    switch (_tab) {
      case DashboardTab.relay:
        _relayScroll = _scrolled(key, _relayScroll);
      case DashboardTab.cache:
        await _handleCacheKey(key);
      case DashboardTab.service:
        await _handleServiceKey(key);
      case DashboardTab.config:
        await _handleConfigKey(key);
    }
  }

  static bool _isChar(KeyEvent key, String c) =>
      key.type == KeyType.char && key.text == c;

  /// [scroll] moved by an arrow or page key.
  int _scrolled(KeyEvent key, int scroll) => switch (key.type) {
    KeyType.up || KeyType.wheelUp => scroll > 0 ? scroll - 1 : 0,
    KeyType.down || KeyType.wheelDown => scroll + 1,
    KeyType.pageUp => (scroll - _bodyHeight).clamp(0, 1 << 30),
    KeyType.pageDown => scroll + _bodyHeight,
    KeyType.home => 0,
    _ => scroll,
  };

  Future<void> _switchTab(DashboardTab tab) async {
    if (tab == _tab) return;
    _tab = tab;
    await _reload(tab);
  }

  /// Reloads [tab]'s data.
  Future<void> _reload(DashboardTab tab) async {
    switch (tab) {
      case DashboardTab.relay:
        _relay = await _backend.relayStatus();
      case DashboardTab.cache:
        try {
          _cache = await _backend.cacheOverview();
          _cacheError = null;
          if (_archivesOf case final upstream?) {
            _archives = await _backend.archives(upstream);
          }
        } on Object catch (e) {
          _cache = null;
          _cacheError = '$e';
        }
      case DashboardTab.service:
        final status = await _backend.run(const ['service', 'status']);
        final info = await _backend.run(const ['service', 'info']);
        _serviceLines = [
          ..._lines(status.out),
          ..._lines(status.err),
          if (!status.out.contains('not installed') &&
              !info.out.contains('not installed')) ...[
            '',
            ..._lines(info.out),
            ..._lines(info.err),
          ],
        ];
      case DashboardTab.config:
        final args = _configArgs;
        final path = await _backend.run(['config', 'path', ...args]);
        final check = await _backend.run(['config', 'check', ...args]);
        _configLines = [
          ..._lines(path.out),
          '',
          if (check.code == 0)
            ..._lines(check.out)
          else ...[
            'Check failed (w: wizard, e: edit):',
            ..._lines(check.err),
          ],
        ];
    }
  }

  List<String> get _configArgs {
    final path = _backend.configPath;
    return path == null ? const [] : ['--config', path];
  }

  static List<String> _lines(String text) {
    final lines = text.split(RegExp(r'\r?\n'));
    while (lines.isNotEmpty && lines.last.trim().isEmpty) {
      lines.removeLast();
    }
    return lines;
  }

  // ---------------------------------------------------------------- cache

  Future<void> _handleCacheKey(KeyEvent key) async {
    final upstreams = _cache?.upstreams ?? const [];
    final archivesOf = _archivesOf;
    if (archivesOf != null) {
      if (_archiveList.handleKey(
        key,
        count: _archives.length,
        pageSize: _bodyHeight,
      )) {
        return;
      }
      if (key.type == KeyType.escape) {
        _archivesOf = null;
      } else if (_isChar(key, 'x') && _archives.isNotEmpty) {
        final a = _archives[_archiveList.selected];
        _confirm = Confirm(
          title: 'Remove ${a.package} ${a.version}?',
          hint: 'From the ${a.upstream} cache · y = remove · n = keep',
          onYes: () async {
            await _runAndReport([
              'cache',
              'remove',
              ..._configArgs,
              a.upstream,
              a.package,
              a.version,
            ], 'Removed ${a.package} ${a.version}');
            await _reload(DashboardTab.cache);
          },
        );
      } else if (_isChar(key, 'v')) {
        await _verify(archivesOf);
      }
      return;
    }
    if (_cacheList.handleKey(
      key,
      count: upstreams.length,
      pageSize: _bodyHeight,
    )) {
      return;
    }
    final selected = upstreams.isEmpty
        ? null
        : upstreams[_cacheList.selected.clamp(0, upstreams.length - 1)];
    if (key.type == KeyType.enter && selected != null) {
      _archivesOf = selected.id;
      _archives = await _backend.archives(selected.id);
      _archiveList
        ..selected = 0
        ..scroll = 0;
    } else if (_isChar(key, 'v')) {
      await _verify(selected?.id);
    } else if (_isChar(key, 'p')) {
      _openPruneForm();
    } else if (_isChar(key, 'c')) {
      final dryRun = await _backend.run([
        'cache',
        'clean',
        '--dry-run',
        ..._configArgs,
      ]);
      _pager = Pager('Clean: what would be deleted (Esc/q to continue)', [
        ..._lines(dryRun.out),
        ..._lines(dryRun.err),
      ]);
      // Asked once the list is closed, so the list can be scrolled and read.
      _afterPager = () => _confirm = Confirm(
        title: 'Clean the cache?',
        hint: 'Deletes the files listed · y = clean · n = no',
        onYes: () async {
          await _runAndReport(['cache', 'clean', ..._configArgs], 'Cleaned');
          await _reload(DashboardTab.cache);
        },
      );
    }
  }

  Future<void> _verify(String? upstream) async {
    _setBusy('Verifying ${upstream ?? 'the cache'}…');
    final result = await _backend.run([
      'cache',
      'verify',
      ..._configArgs,
      ?upstream,
    ]);
    _pager = Pager('Verify ${upstream ?? 'all upstreams'}', [
      ..._lines(result.out),
      ..._lines(result.err),
    ]);
    _setMessage(
      result.code == 0 ? 'Verified.' : 'Verify found problems.',
      isError: result.code != 0,
    );
  }

  void _openPruneForm() {
    _form = Form(
      title: 'Prune the cache',
      hint: 'Enter on Submit · Esc cancels',
      labelWidth: 16,
      fields: [
        FormField.text(
          'Older than',
          key: 'older-than',
          help: 'Archives not served for this long (e.g. 90d).',
        ),
        FormField.text(
          'Keep versions',
          key: 'keep-versions',
          help: 'Keep only the newest N versions of each package.',
        ),
        FormField.text(
          'Max size',
          key: 'max-size',
          help: 'Shrink the cache to this size, least recently served first.',
        ),
        FormField.toggle(
          'Dry run',
          on: true,
          key: 'dry-run',
          help: 'Only list what would be deleted.',
        ),
      ],
      onSubmit: (fields) async {
        String value(String key) =>
            fields.firstWhere((f) => f.key == key).value.trim();
        final limits = [
          for (final name in const ['older-than', 'keep-versions', 'max-size'])
            if (value(name).isNotEmpty) '--$name=${value(name)}',
        ];
        if (limits.isEmpty) {
          _setMessage('Set at least one limit.', isError: true);
          return false;
        }
        final result = await _backend.run([
          'cache',
          'prune',
          ..._configArgs,
          ...limits,
          if (fields.firstWhere((f) => f.key == 'dry-run').isOn) '--dry-run',
        ]);
        _pager = Pager('Prune', [..._lines(result.out), ..._lines(result.err)]);
        await _reload(DashboardTab.cache);
        return true;
      },
    );
  }

  // -------------------------------------------------------------- service

  Future<void> _handleServiceKey(KeyEvent key) async {
    final action = switch (key) {
      _ when _isChar(key, 's') => 'start',
      _ when _isChar(key, 'S') => 'stop',
      _ when _isChar(key, 'R') => 'restart',
      _ => null,
    };
    if (action != null) {
      _setBusy('${action[0].toUpperCase()}${action.substring(1)}ing…');
      await _runAndReport(['service', action], 'Service $action');
      await _reload(DashboardTab.service);
    } else if (_isChar(key, 'l')) {
      _pager = Pager('Service log', await _backend.serviceLog());
      _pager!.scroll = (_pager!.lines.length - _bodyHeight).clamp(0, 1 << 30);
    } else if (_isChar(key, 'i')) {
      _confirm = Confirm(
        title: 'Install the service?',
        hint:
            'Runs the relay at login with ${_backend.configPath ?? 'the default config'} '
            '· y = install · n = no',
        onYes: () async {
          await _runAndReport([
            'service',
            'install',
            ..._configArgs,
          ], 'Service installed');
          await _reload(DashboardTab.service);
        },
      );
    } else {
      _serviceScroll = _scrolled(key, _serviceScroll);
    }
  }

  // --------------------------------------------------------------- config

  Future<void> _handleConfigKey(KeyEvent key) async {
    if (_isChar(key, 'w')) {
      try {
        _wizard = ConfigWizardView(_backend.openConfig(), theme: theme);
      } on Object catch (e) {
        _setMessage(_errorText(e), isError: true);
      }
    } else if (_isChar(key, 'e')) {
      var code = 0;
      String? failure;
      await _withTerminalReleased(() async {
        try {
          code = await _backend.editConfig();
        } on Object catch (e) {
          failure = _errorText(e);
        }
      });
      await _reload(DashboardTab.config);
      if (failure case final message?) {
        _setMessage(message, isError: true);
      } else {
        _setMessage(
          code == 0 ? 'Edited.' : 'The editor exited with code $code.',
          isError: code != 0,
        );
      }
    } else if (_isChar(key, 'c')) {
      await _reload(DashboardTab.config);
      _setMessage('Checked.');
    } else {
      _configScroll = _scrolled(key, _configScroll);
    }
  }

  Future<void> _closeWizard(ConfigWizardView wizard) async {
    _wizard = null;
    await _reload(DashboardTab.config);
    _setMessage(
      wizard.saved
          ? 'Saved ${wizard.session.path}. Restart the relay to use it.'
          : 'Wizard closed without saving.',
    );
  }

  // -------------------------------------------------------------- helpers

  /// Runs a command and reports its outcome: [done] on success, else its
  /// error output.
  Future<void> _runAndReport(List<String> args, String done) async {
    final result = await _backend.run(args);
    if (result.code == 0) {
      final out = _lines(result.out);
      _setMessage(out.isEmpty ? '$done.' : '$done: ${out.last.trim()}');
    } else {
      final err = _lines(result.err.isEmpty ? result.out : result.err);
      _setMessage(
        err.isEmpty ? '$done failed (${result.code}).' : err.join(' '),
        isError: true,
      );
    }
  }

  void _setMessage(String message, {bool isError = false}) {
    _message = message;
    _messageIsError = isError;
  }

  /// Shows [message] at once, before a slow action.
  void _setBusy(String message) {
    _setMessage(message);
    if (!_done.isCompleted) _render();
  }

  // --------------------------------------------------------------- render

  void _render() {
    final size = _terminal.size;
    final buf = ScreenBuffer(size.cols, size.rows)..clear(theme.background);
    final full = Rect(0, 0, size.cols, size.rows);
    final (above, statusRow) = full.splitBottom(1);
    final (main, hintRow) = above.splitBottom(1);
    final (tabRow, body) = main.splitTop(1);
    TabStrip.render(
      buf,
      tabRow,
      labels: [
        for (final t in DashboardTab.values) ' ${t.index + 1} ${t.title} ',
      ],
      active: _tab.index,
      leading: 1,
      gap: 1,
      theme: theme,
    );
    buf.drawText(
      (tabRow.right - 22).clamp(0, tabRow.right),
      tabRow.top,
      'pub_relay $pubRelayVersion',
      theme.tabBarBg,
    );
    _bodyHeight = body.height < 1 ? 1 : body.height;

    final wizard = _wizard;
    if (wizard != null) {
      wizard.render(buf, body);
      KeyHints.render(buf, hintRow, wizard.hints, theme: theme);
      final status = wizard.status;
      StatusLine.render(
        buf,
        statusRow,
        status.text,
        message: status.message,
        isError: status.isError,
        theme: theme,
      );
      wizard.renderOverlays(buf, full);
    } else {
      switch (_tab) {
        case DashboardTab.relay:
          _renderRelay(buf, body);
        case DashboardTab.cache:
          _renderCache(buf, body);
        case DashboardTab.service:
          _serviceScroll = _renderLines(
            buf,
            body,
            _serviceLines,
            _serviceScroll,
          );
        case DashboardTab.config:
          _configScroll = _renderLines(buf, body, _configLines, _configScroll);
      }
      KeyHints.render(buf, hintRow, _hints, theme: theme);
      StatusLine.render(
        buf,
        statusRow,
        _statusText,
        message: _message,
        isError: _messageIsError,
        theme: theme,
      );
    }
    _form?.render(buf, full, theme: theme);
    _pager?.render(buf, full, theme: theme);
    _confirm?.render(buf, full, theme: theme);
    _terminal.present(buf);
    _screen = buf;
  }

  List<(String, String)> get _hints => [
    ...switch (_tab) {
      DashboardTab.relay => const [('↑↓', 'scroll'), ('r', 'refresh')],
      DashboardTab.cache =>
        _archivesOf != null
            ? const [('x', 'remove'), ('v', 'verify'), ('Esc', 'back')]
            : const [
                ('Enter', 'archives'),
                ('v', 'verify'),
                ('p', 'prune'),
                ('c', 'clean'),
                ('r', 'refresh'),
              ],
      DashboardTab.service => const [
        ('s', 'start'),
        ('S', 'stop'),
        ('R', 'restart'),
        ('l', 'log'),
        ('i', 'install'),
        ('r', 'refresh'),
      ],
      DashboardTab.config => const [
        ('w', 'wizard'),
        ('e', 'edit'),
        ('c', 'check'),
      ],
    },
    ('Tab', 'tab'),
    ('q', 'quit'),
  ];

  String get _statusText => switch (_tab) {
    DashboardTab.relay =>
      ' ${_backend.relayUrl}  ·  '
          '${_relay?.reachable ?? false ? 'up' : 'not reachable'}'
          '${refreshInterval == null ? '' : '  ·  refresh every ${formatDuration(refreshInterval!)}'}',
    DashboardTab.cache => ' ${_cache?.root ?? 'cache'}',
    DashboardTab.service => ' Service "relay"',
    DashboardTab.config => ' ${_backend.configPath ?? 'built-in defaults'}',
  };

  /// Draws [lines] into [area] from [scroll]; returns [scroll] clamped.
  int _renderLines(
    ScreenBuffer buf,
    Rect area,
    List<String> lines,
    int scroll,
  ) {
    final maxScroll = (lines.length - area.height).clamp(0, lines.length);
    final top = scroll.clamp(0, maxScroll);
    for (var i = 0; i < area.height && top + i < lines.length; i++) {
      buf.drawText(
        area.left + 1,
        area.top + i,
        lines[top + i],
        theme.background.copyWith(fg: theme.value),
        maxWidth: area.width - 2,
      );
    }
    return top;
  }

  void _renderRelay(ScreenBuffer buf, Rect area) {
    final relay = _relay;
    final rows = <KeyValueRow>[
      const KeyValueRow.heading('Relay'),
      KeyValueRow('URL', '${_backend.relayUrl}'),
    ];
    if (relay == null || !relay.reachable) {
      rows.add(
        KeyValueRow(
          'Status',
          'not reachable${relay?.error == null ? '' : ': ${relay!.error}'}',
          color: Color.red,
        ),
      );
      rows.add(
        const KeyValueRow(
          '',
          'Start it with `pub_relay serve` or `pub_relay service start`; '
              'this tab retries on each refresh.',
        ),
      );
    } else {
      final health = relay.health!;
      final ok = health['status'] == 'ok';
      rows
        ..add(
          KeyValueRow(
            'Status',
            '${health['status']}',
            color: ok ? Color.green : Color.red,
          ),
        )
        ..add(KeyValueRow('Version', '${health['version']}'))
        ..add(
          KeyValueRow(
            'Uptime',
            formatDuration(Duration(seconds: _int(health['uptime_seconds']))),
          ),
        )
        ..add(KeyValueRow('Cache writable', '${health['cache_writable']}'));
      final routes = health['routes'];
      if (routes is Map) {
        rows.add(const KeyValueRow.heading('Routes'));
        for (final e in routes.entries) {
          rows.add(KeyValueRow('${e.key}', '${e.value}'));
        }
      }
      final stats = relay.stats;
      if (stats == null) {
        rows
          ..add(const KeyValueRow.heading('Statistics'))
          ..add(KeyValueRow('', relay.statsError ?? 'not available'));
      } else {
        rows
          ..add(const KeyValueRow.heading('Traffic'))
          ..add(KeyValueRow('Requests', '${stats['total_requests']}'))
          ..add(
            KeyValueRow(
              'Cache hits',
              '${stats['cache_hits']} hit / ${stats['cache_misses']} miss '
                  '(${_percent(stats['cache_hit_ratio'])})',
            ),
          )
          ..add(
            KeyValueRow(
              'Served',
              '${formatBytes(_int(stats['bytes_served']))}, '
                  '${formatBytes(_int(stats['bytes_served_from_cache']))} from '
                  'cache',
            ),
          )
          ..add(
            KeyValueRow(
              'Downloaded',
              formatBytes(_int(stats['bytes_downloaded_from_upstream'])),
            ),
          )
          ..add(
            KeyValueRow(
              'Errors',
              'upstream ${stats['upstream_errors']}, client '
                  '${stats['client_errors']}, server ${stats['server_errors']}',
              color:
                  _int(stats['upstream_errors']) +
                          _int(stats['server_errors']) >
                      0
                  ? Color.yellow
                  : null,
            ),
          )
          ..add(
            KeyValueRow(
              'Cache size',
              '${formatBytes(_int(stats['cache_size_bytes']))} '
                  '(${stats['cache_entries']} entries)',
            ),
          );
        void section(String title, Object? map) {
          if (map is! Map || map.isEmpty) return;
          rows.add(KeyValueRow.heading(title));
          for (final e in map.entries) {
            final s = e.value is Map ? e.value as Map : const {};
            rows.add(
              KeyValueRow(
                '${e.key}',
                '${s['requests']} req'
                    '${s.containsKey('cache_hit_ratio') ? ', ${_percent(s['cache_hit_ratio'])} hits' : ''}'
                    ', ${s['upstream_errors'] ?? 0} errors'
                    ', ${formatBytes(_int(s['bytes_served']))} served'
                    '${s['cache_size_bytes'] != null ? ', ${formatBytes(_int(s['cache_size_bytes']))} cached' : ''}'
                    '${s['mirror_size_bytes'] != null ? ', mirror ${formatBytes(_int(s['mirror_size_bytes']))}' : ''}',
              ),
            );
          }
        }

        section('Upstreams', stats['upstreams']);
        section('Git sources', stats['git_sources']);
      }
    }
    _relayScroll = KeyValueView.render(
      buf,
      area,
      rows,
      scroll: _relayScroll,
      labelWidth: 16,
      theme: theme,
    );
  }

  static int _int(Object? value) => value is num ? value.toInt() : 0;

  /// [e] as a message: a [StateError]'s text without its "Bad state:"
  /// prefix (the backend reports user-facing problems that way).
  static String _errorText(Object e) => e is StateError ? e.message : '$e';

  static String _percent(Object? ratio) =>
      ratio is num ? '${(ratio * 100).toStringAsFixed(1)}%' : '–';

  void _renderCache(ScreenBuffer buf, Rect area) {
    final (header, rows) = area.splitTop(1);
    final error = _cacheError;
    if (error != null) {
      drawBar(buf, header, ' Cache', theme.bar.copyWith(bold: true));
      buf.drawText(
        rows.left + 1,
        rows.top,
        error,
        theme.background.copyWith(fg: Color.red),
        maxWidth: rows.width - 2,
      );
      return;
    }
    final archivesOf = _archivesOf;
    if (archivesOf != null) {
      drawBar(
        buf,
        header,
        ' $archivesOf: ${_archives.length} archive(s)',
        theme.bar.copyWith(bold: true),
      );
      ListView.render(
        buf,
        rows,
        _archiveList,
        count: _archives.length,
        paintRow: (i, row, selected) {
          final a = _archives[i];
          drawBar(
            buf,
            row,
            ' ${a.package.padRight(28)} ${a.version.padRight(16)} '
            '${formatBytes(a.size).padLeft(10)}  served '
            '${a.lastServed.toLocal().toIso8601String().substring(0, 16)}'
            '${a.record?.rebuilt ?? false ? '  rebuilt' : ''}',
            selected ? theme.rowSelected : theme.background,
          );
        },
      );
      return;
    }
    final upstreams = _cache?.upstreams ?? const [];
    final total = upstreams.fold(0, (sum, u) => sum + u.totalBytes);
    drawBar(
      buf,
      header,
      ' ${upstreams.length} upstream(s), ${formatBytes(total)}',
      theme.bar.copyWith(bold: true),
    );
    ListView.render(
      buf,
      rows,
      _cacheList,
      count: upstreams.length,
      paintRow: (i, row, selected) {
        final u = upstreams[i];
        drawBar(
          buf,
          row,
          ' ${u.id.padRight(16)} ${'${u.packages} pkg'.padLeft(8)} '
          '${'${u.archives} archives'.padLeft(14)} '
          '${formatBytes(u.totalBytes).padLeft(10)}  ${u.url ?? ''}',
          selected ? theme.rowSelected : theme.background,
        );
      },
    );
  }
}
