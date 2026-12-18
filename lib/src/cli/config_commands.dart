part of 'cli.dart';

/// `pub_relay config`: find, create, inspect, validate and edit the
/// configuration file.
class _ConfigCommand extends Command<int> {
  _ConfigCommand(_CliContext context) {
    addSubcommand(_ConfigPathCommand(context));
    addSubcommand(_ConfigCheckCommand(context));
    addSubcommand(_ConfigShowCommand(context));
    addSubcommand(_ConfigInitCommand(context));
    addSubcommand(_ConfigEditCommand(context));
    addSubcommand(_ConfigWizardCommand(context));
  }

  @override
  String get name => 'config';

  @override
  String get description =>
      'Find, create, check and edit the configuration (path, check, show, '
      'init, edit, wizard).';
}

/// Adds `--config`, the option every `config` subcommand takes.
void _addConfigFileOption(ArgParser parser) {
  parser.addOption(
    'config',
    abbr: 'c',
    help:
        'Configuration file. Defaults to \$$configEnvVar, then '
        './$configFileName, then ~/.pub_relay/$configFileName '
        '(%USERPROFILE%\\pub_relay on Windows; \$$pubRelayHomeEnvVar '
        'overrides the directory).',
    valueHelp: 'path',
  );
}

/// The file `config init`, `edit` and `wizard` write (see
/// [_ConfigLookup.writeTarget]), or `null` after reporting that there is
/// none.
String? _configWriteTarget(ArgResults results, _CliContext context) {
  final target = _lookupConfigFile(
    results['config'] as String?,
    context.environment,
  ).writeTarget;
  if (target == null) {
    context.err.writeln(
      'No configuration file to write: pass --config, or set '
      '\$$configEnvVar or \$$pubRelayHomeEnvVar.',
    );
  }
  return target;
}

class _ConfigPathCommand extends Command<int> {
  final _CliContext context;

  _ConfigPathCommand(this.context) {
    _addConfigFileOption(argParser);
  }

  @override
  String get name => 'path';

  @override
  String get description =>
      'Show which configuration file is used and why (the lookup order), '
      'and the cache and env file that go with it.';

  @override
  Future<int> run() async {
    final out = context.out;
    final lookup = _lookupConfigFile(
      argResults!['config'] as String?,
      context.environment,
    );
    out.writeln('Lookup order (first match is used):');
    for (var i = 0; i < lookup.steps.length; i++) {
      final step = lookup.steps[i];
      final marker = lookup.chosenStep == i ? '→' : ' ';
      final where = step.path ?? '(not set)';
      final state = step.path == null
          ? ''
          : step.exists
          ? '  exists'
          : '  missing';
      out.writeln(' $marker ${i + 1}. ${step.label.padRight(18)} $where$state');
    }
    out.writeln();
    out.writeln('Using:     ${lookup.source}');
    final file = lookup.file;
    if (file != null && !file.existsSync()) {
      out.writeln(
        '           (missing: create it with `pub_relay config init` or '
        '`pub_relay config wizard`)',
      );
    }
    final cache = file == null
        ? lookup.defaultCacheDirectory
        : _configuredCacheDirectory(file, lookup);
    if (cache != null) out.writeln('Cache:     $cache');
    if (lookup.home case final home?) {
      final envPath = envFilePath(home);
      out.writeln(
        'Env file:  $envPath${File(envPath).existsSync() ? '' : ' (none)'}',
      );
    }
    return ExitCodes.ok;
  }

  /// The cache directory [file] configures, or its default; `null` when the
  /// file cannot be read as a configuration (`config check` reports why).
  String? _configuredCacheDirectory(File file, _ConfigLookup lookup) {
    try {
      return loadRelayConfig(
        file,
        environment: context.environment,
        defaultCacheDirectory: lookup.defaultCacheDirectory,
        resolveSecrets: false,
      ).cache.directory;
    } on ConfigException {
      return null;
    }
  }
}

class _ConfigCheckCommand extends Command<int> {
  final _CliContext context;

  _ConfigCheckCommand(this.context) {
    _addConfigOptions(argParser);
  }

  @override
  String get name => 'check';

  @override
  String get description =>
      'Validate the configuration (including that token environment '
      'variables and files are present) and print a summary.';

  @override
  Future<int> run() async {
    final loaded = _loadConfig(argResults!, context);
    if (loaded == null) return ExitCodes.config;
    context.out.writeln('Configuration is valid.');
    _describeConfig(
      loaded.config,
      context.out,
      source: loaded.source,
      envFile: context.envFile,
    );
    return ExitCodes.ok;
  }
}

class _ConfigShowCommand extends Command<int> {
  final _CliContext context;

  _ConfigShowCommand(this.context) {
    _addConfigFileOption(argParser);
    argParser.addFlag(
      'raw',
      negatable: false,
      help: 'Print the file\'s text instead of the summary.',
    );
  }

  @override
  String get name => 'show';

  @override
  String get description =>
      'Print a summary of the configuration (without reading any token, '
      'so it works before they are set up), or the file with --raw.';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args['raw'] as bool) {
      final lookup = _lookupConfigFile(
        args['config'] as String?,
        context.environment,
      );
      final file = lookup.file;
      if (file == null) {
        context.err.writeln('No configuration file: ${lookup.source}');
        return ExitCodes.config;
      }
      if (!file.existsSync()) {
        context.err.writeln('configuration file not found: ${file.path}');
        return ExitCodes.config;
      }
      context.out.write(file.readAsStringSync());
      return ExitCodes.ok;
    }
    final loaded = _loadConfig(args, context, resolveSecrets: false);
    if (loaded == null) return ExitCodes.config;
    _describeConfig(
      loaded.config,
      context.out,
      source: loaded.source,
      envFile: context.envFile,
    );
    return ExitCodes.ok;
  }
}

class _ConfigInitCommand extends Command<int> {
  final _CliContext context;

  _ConfigInitCommand(this.context) {
    _addConfigFileOption(argParser);
    argParser
      ..addFlag(
        'force',
        abbr: 'f',
        negatable: false,
        help: 'Replace an existing file (it is kept as <file>.bak).',
      )
      ..addOption('host', help: 'server.host to write.', valueHelp: 'address')
      ..addOption('port', abbr: 'p', help: 'server.port to write.')
      ..addOption(
        'cache-dir',
        help: 'cache.directory to write.',
        valueHelp: 'path',
      )
      ..addOption(
        'public-url',
        help: 'server.public_url to write.',
        valueHelp: 'url',
      )
      ..addMultiOption(
        'upstream',
        help:
            'An extra hosted upstream, served at /<id>/ (repeatable). pub.dev '
            'is always the default upstream.',
        valueHelp: 'id=url',
      );
  }

  @override
  String get name => 'init';

  @override
  String get description =>
      'Write a commented starter configuration (pub.dev, plus any '
      '--upstream).';

  @override
  Future<int> run() async {
    final args = argResults!;
    final path = _configWriteTarget(args, context);
    if (path == null) return ExitCodes.config;
    if (File(path).existsSync() && !(args['force'] as bool)) {
      context.err.writeln(
        '$path already exists. Edit it with `pub_relay config wizard` or '
        '`config edit`, or replace it with --force.',
      );
      return ExitCodes.failure;
    }
    final portText = args['port'] as String?;
    final port = portText == null ? null : int.tryParse(portText);
    if (portText != null && port == null) {
      usageException('--port: "$portText" is not a number');
    }
    final upstreams = <StarterUpstream>[];
    for (final spec in args['upstream'] as List<String>) {
      final eq = spec.indexOf('=');
      if (eq <= 0 || eq == spec.length - 1) {
        usageException('--upstream: "$spec" is not id=url');
      }
      upstreams.add((id: spec.substring(0, eq), url: spec.substring(eq + 1)));
    }
    final text = starterConfig(
      host: args['host'] as String?,
      port: port,
      cacheDirectory: args['cache-dir'] as String?,
      publicUrl: args['public-url'] as String?,
      upstreams: upstreams,
    );
    // Checked before anything is written: a bad --upstream id or URL is
    // reported now, not when the relay starts.
    // Only the file's structure is checked: a starter for a relay others
    // can reach has no client token yet, which is said below (the wizard
    // or the editor adds one).
    final RelayConfig config;
    try {
      config = parseRelayConfig(
        text,
        baseDirectory: p.dirname(p.absolute(path)),
        environment: context.environment,
        resolveSecrets: false,
      );
    } on ConfigException catch (e) {
      context.err.writeln(e);
      return ExitCodes.config;
    }
    final backup = saveConfigFile(path, text);
    context.out.writeln(
      'Wrote $path${backup == null ? '' : ' (previous file: $backup)'}',
    );
    if (!config.server.localOnly) {
      context.out.writeln(
        'This relay is reachable by others, so clients need a token: add '
        'auth.tokens (`pub_relay config wizard`), or it will not start.',
      );
    }
    context.out.writeln('Next: `pub_relay config check -c $path`.');
    return ExitCodes.ok;
  }
}

class _ConfigEditCommand extends Command<int> {
  final _CliContext context;

  _ConfigEditCommand(this.context) {
    _addConfigFileOption(argParser);
  }

  @override
  String get name => 'edit';

  @override
  String get description =>
      'Open the configuration in \$VISUAL or \$EDITOR (created from the '
      'starter if missing), then check it.';

  @override
  Future<int> run() async {
    final path = _configWriteTarget(argResults!, context);
    if (path == null) return ExitCodes.config;
    final file = File(path);
    if (!file.existsSync()) {
      saveConfigFile(path, starterConfig());
      context.out.writeln('Created $path from the starter configuration.');
    }
    final editor = _editorCommand(context.environment);
    while (true) {
      final int code;
      try {
        code = await context.updateProcesses.runInherited([...editor, path]);
      } on ProcessException catch (e) {
        context.err.writeln(
          'Cannot run ${editor.first}: ${e.message}. Set \$VISUAL or '
          '\$EDITOR to your editor.',
        );
        return ExitCodes.failure;
      }
      if (code != 0) {
        context.err.writeln('${editor.first} exited with code $code.');
        return ExitCodes.failure;
      }
      final problems = _checkConfigFile(file);
      if (problems == null) {
        context.out.writeln('$path is valid.');
        return ExitCodes.ok;
      }
      context.err.writeln(problems);
      if (!context.updateProcesses.hasTerminal()) return ExitCodes.config;
      context.out.write('Edit again? [Y/n] ');
      final answer = stdin.readLineSync()?.trim().toLowerCase() ?? 'n';
      if (answer == 'n' || answer == 'no') return ExitCodes.config;
    }
  }

  /// The problems of the configuration in [file] (secrets not read: a
  /// token may be set up later), or `null` when it is valid.
  String? _checkConfigFile(File file) {
    try {
      final lookup = _lookupConfigFile(file.path, context.environment);
      loadRelayConfig(
        file,
        environment: context.environment,
        defaultCacheDirectory: lookup.defaultCacheDirectory,
        resolveSecrets: false,
      );
      return null;
    } on ConfigException catch (e) {
      return '$e';
    }
  }
}

/// The editor to run: `$VISUAL`, else `$EDITOR` (split on spaces, so
/// `code --wait` works), else notepad on Windows and vi elsewhere.
List<String> _editorCommand(Map<String, String> environment) {
  for (final name in const ['VISUAL', 'EDITOR']) {
    final value = environment[name]?.trim();
    if (value != null && value.isNotEmpty) {
      return value.split(RegExp(r'\s+'));
    }
  }
  return [Platform.isWindows ? 'notepad' : 'vi'];
}

class _ConfigWizardCommand extends Command<int> {
  final _CliContext context;

  _ConfigWizardCommand(this.context) {
    _addConfigFileOption(argParser);
  }

  @override
  String get name => 'wizard';

  @override
  String get description =>
      'Create or edit the configuration in full-screen forms: every section, '
      'upstream, route, git source and client token. Comments are kept.';

  @override
  Future<int> run() async {
    final path = _configWriteTarget(argResults!, context);
    if (path == null) return ExitCodes.config;
    final session = _openConfigSession(path, context);
    if (session == null) return ExitCodes.config;
    return _runFullScreen(context, (terminal, _) async {
      final app = ConfigWizardApp(terminal: terminal, session: session);
      await app.run();
      return app.saved
          ? 'Saved $path.${app.backupPath == null ? '' : ' Previous version: ${app.backupPath}.'}'
          : null;
    });
  }
}

/// Opens [path] for editing in the wizard, or reports why it cannot be
/// (not YAML) on [err] (default: the context's stderr) and returns `null`.
/// Tokens are checked against [environment] (default: the context's).
ConfigSession? _openConfigSession(
  String path,
  _CliContext context, {
  StringSink? err,
  Map<String, String>? environment,
}) {
  final env = environment ?? context.environment;
  final file = File(path);
  final exists = file.existsSync();
  try {
    final session = ConfigSession(
      path: path,
      document: ConfigDocument(
        exists ? file.readAsStringSync() : starterConfig(),
      ),
      isNew: !exists,
      environment: env,
      processEnvironment: context.baseEnvironment,
      home: pubRelayHome(environment: env),
      defaultCacheDirectory: _lookupConfigFile(path, env).defaultCacheDirectory,
      describe: (config) {
        final summary = StringBuffer();
        _describeConfig(
          config,
          summary,
          source: path,
          // Read again: earlier saves in this run may have added to it.
          envFile: _loadHomeEnvFile(context.baseEnvironment, StringBuffer()),
        );
        return const LineSplitter().convert('$summary');
      },
    );
    // Listed in the background: only the Security form's suggestion uses
    // them, long after the wizard opens, and the session stays sync to open.
    unawaited(localNetworkCidrs().then((nets) => session.localNetworks = nets));
    return session;
  } on YamlException catch (e) {
    (err ?? context.err).writeln(
      '$path is not valid YAML (${e.message}); fix it with '
      '`pub_relay config edit` first.',
    );
    return null;
  }
}

/// Runs a full-screen app ([body]) on the terminal: the injected one in
/// tests, else the real TTY, which must be interactive. Prints [body]'s
/// closing message after the screen is restored.
///
/// [body] also gets a [_TerminalHandoff] to run a program that takes over
/// the terminal (an editor). The app must leave full-screen mode around it.
Future<int> _runFullScreen(
  _CliContext context,
  Future<String?> Function(TerminalDriver terminal, _TerminalHandoff handoff)
  body,
) async {
  final injected = context.terminal;
  if (injected != null) {
    final message = await body(injected, _noHandoff);
    if (message != null) context.out.writeln(message);
    return ExitCodes.ok;
  }
  if (!stdin.hasTerminal || !stdout.hasTerminal) {
    context.err.writeln('This command needs an interactive terminal.');
    return ExitCodes.usage;
  }
  // One stdin subscription for the whole run, rebroadcast: stdin cannot be
  // listened to twice, and the app re-subscribes after each handoff.
  final input = StreamController<List<int>>.broadcast();
  final subscription = stdin.listen(
    input.add,
    onError: input.addError,
    onDone: input.close,
  );
  final terminal = Terminal(inputOverride: input.stream);

  // A program given the terminal reads the real stdin itself: this process
  // stops reading it meanwhile, or the two would split the keystrokes.
  Future<int> handoff(Future<int> Function() run) async {
    subscription.pause();
    try {
      return await run();
    } finally {
      subscription.resume();
    }
  }

  // Ctrl-C still sends SIGINT in raw mode. Restore the terminal (leave the
  // alternate screen, echo and line mode back on) before exiting, or the
  // shell is left unusable.
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    terminal.leave();
    exit(130);
  });
  try {
    final message = await body(terminal, handoff);
    if (message != null) context.out.writeln(message);
    return ExitCodes.ok;
  } finally {
    await sigint.cancel();
    await subscription.cancel();
    await input.close();
  }
}
