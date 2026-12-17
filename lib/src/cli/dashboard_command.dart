part of 'cli.dart';

/// `pub_relay dashboard`: the full-screen terminal UI ([DashboardApp]).
class _DashboardCommand extends Command<int> {
  final _CliContext context;

  _DashboardCommand(this.context) {
    _addConfigFileOption(argParser);
    _addClientOptions(argParser);
    argParser
      ..addOption(
        'token',
        help:
            'Admin token, when statistics require one (default: '
            '\$$tokenEnvVar).',
        valueHelp: 'token',
      )
      ..addOption(
        'interval',
        help: 'How often the Relay tab refreshes (0 turns it off).',
        defaultsTo: '2s',
        valueHelp: 'duration',
      );
  }

  @override
  String get name => 'dashboard';

  @override
  String get description =>
      'Open the full-screen dashboard: the running relay\'s traffic, the '
      'cache, the service, and the configuration (with the wizard).';

  @override
  Future<int> run() async {
    final args = argResults!;
    final interval = parseDuration(args['interval']);
    final timeout = parseDuration(args['timeout']);
    if (interval == null) usageException('--interval: invalid duration');
    if (timeout == null) usageException('--timeout: invalid duration');
    final lookup = _lookupConfigFile(
      args['config'] as String?,
      context.environment,
    );
    // The relay to watch: --url or $PUB_RELAY_URL, else the one this
    // configuration describes.
    Uri? relayUrl;
    if (args['url'] == null && context.environment[urlEnvVar] == null) {
      final loaded = _loadConfig(args, context, resolveSecrets: false);
      relayUrl = loaded == null
          ? Uri.parse('http://127.0.0.1:8080/')
          : _configuredRelayUrl(loaded.config);
    } else {
      relayUrl = _relayUrl(args, context);
      if (relayUrl == null) return ExitCodes.usage;
    }
    final backend = _CliDashboardBackend(
      context,
      relayUrl: relayUrl,
      token: args['token'] as String? ?? context.environment[tokenEnvVar],
      timeout: timeout,
      configPath: lookup.writeTarget,
    );
    return _runFullScreen(context, (terminal) async {
      await DashboardApp(
        terminal: terminal,
        backend: backend,
        refreshInterval: interval == Duration.zero ? null : interval,
      ).run();
      return null;
    });
  }
}

/// The real [DashboardBackend]: HTTP to the relay, the cache on disk, and
/// pub_relay's own commands run in-process.
class _CliDashboardBackend implements DashboardBackend {
  final _CliContext context;

  @override
  final Uri relayUrl;

  @override
  final String? configPath;

  /// The admin token for `/-/stats`, or `null`.
  final String? token;

  final Duration timeout;

  _CliDashboardBackend(
    this.context, {
    required this.relayUrl,
    required this.token,
    required this.timeout,
    required this.configPath,
  });

  @override
  Future<RelaySnapshot> relayStatus() async {
    final now = DateTime.now();
    Map<String, Object?>? health;
    try {
      final (_, body) = await _get(relayUrl.resolve('-/health'), timeout);
      health = jsonDecode(body) as Map<String, Object?>;
    } on Object catch (e) {
      return RelaySnapshot(error: _shortError(e), fetchedAt: now);
    }
    try {
      final (status, body) = await _get(
        relayUrl.resolve('-/stats'),
        timeout,
        token: token,
      );
      if (status != 200) {
        return RelaySnapshot(
          health: health,
          statsError: status == 401 || status == 403
              ? 'needs a token: pass --token or set \$$tokenEnvVar'
              : 'HTTP $status',
          fetchedAt: now,
        );
      }
      return RelaySnapshot(
        health: health,
        stats: jsonDecode(body) as Map<String, Object?>,
        fetchedAt: now,
      );
    } on Object catch (e) {
      return RelaySnapshot(
        health: health,
        statsError: _shortError(e),
        fetchedAt: now,
      );
    }
  }

  static String _shortError(Object e) {
    final text = '$e'.split('\n').first;
    return text.length > 100 ? '${text.substring(0, 99)}…' : text;
  }

  /// The cache directory of the configuration, or throws why it cannot be
  /// read.
  String _cacheRoot() {
    final errors = StringBuffer();
    final loaded = _loadConfig(
      _configArgs(),
      context,
      err: errors,
      resolveSecrets: false,
    );
    if (loaded == null) throw StateError('$errors'.trim());
    return loaded.config.cache.directory;
  }

  /// `--config` for [_loadConfig], as parsed arguments.
  ArgResults _configArgs() {
    final parser = ArgParser();
    _addConfigFileOption(parser);
    return parser.parse([if (configPath != null) '--config=$configPath']);
  }

  @override
  Future<CacheOverview> cacheOverview() async {
    final root = _cacheRoot();
    final admin = CacheAdmin(root);
    return CacheOverview(root, [
      for (final id in admin.upstreamIds()) admin.summarize(id),
    ]);
  }

  @override
  Future<List<CachedArchiveFile>> archives(String upstream) async =>
      CacheAdmin(_cacheRoot()).archives(upstream: upstream);

  @override
  Future<CommandOutput> run(List<String> args) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runCli(
      args,
      out: out,
      err: err,
      environment: context.baseEnvironment,
      // Quiet: the service manager's own logger would write over the
      // full-screen UI.
      serviceManager: identical(context.serviceManager, _defaultServiceManager)
          ? _quietServiceManager
          : context.serviceManager,
      detectInstall: context.detectInstall,
      latestVersion: context.latestVersion,
      updateProcesses: context.updateProcesses,
      systemServiceDefined: context.systemServiceDefined,
    );
    return (code: code, out: '$out', err: '$err');
  }

  @override
  Future<List<String>> serviceLog() async {
    final home = pubRelayHome(environment: context.environment);
    if (home == null) return const ['No pub_relay home: no service log.'];
    final file = File(_serviceLogFile(home));
    if (file.existsSync()) {
      final lines = file.readAsLinesSync();
      return lines.length > 2000 ? lines.sublist(lines.length - 2000) : lines;
    }
    return [
      'No log file at ${file.path}.',
      if (Platform.isLinux)
        'On Linux the service logs to the journal: '
            'journalctl --user -u ${_systemdUnitName()}'
      else if (Platform.isWindows)
        'On Windows, see the task\'s history in Task Scheduler.',
    ];
  }

  @override
  ConfigSession openConfig() {
    final path = configPath;
    if (path == null) {
      throw StateError(
        'No configuration file to edit: pass --config, or set '
        '\$$configEnvVar or \$$pubRelayHomeEnvVar.',
      );
    }
    final errors = StringBuffer();
    final session = _openConfigSession(path, context, err: errors);
    if (session == null) throw StateError('$errors'.trim());
    return session;
  }

  @override
  Future<int> editConfig() async {
    final path = configPath;
    if (path == null) return ExitCodes.config;
    if (!File(path).existsSync()) saveConfigFile(path, starterConfig());
    return context.updateProcesses.runInherited([
      ..._editorCommand(context.environment),
      path,
    ]);
  }
}

/// The platform service manager with a silent logger, for commands the
/// dashboard runs while it owns the screen.
svc.DartServiceManager _quietServiceManager({required bool verbose}) =>
    svc.DartServiceManager.forCurrentPlatform(
      logger: const svc.SilentServiceLogger(),
      windowsBackend: svc.WindowsServiceBackend.taskScheduler,
    );
