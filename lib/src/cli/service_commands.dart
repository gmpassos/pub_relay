part of 'cli.dart';

// `pub_relay service …`: installs and manages the relay as an OS service
// (systemd on Linux, launchd on macOS, Task Scheduler on Windows) through
// `dart_service_manager`. Ported from omnyshell's `service` command, for a
// single service named `relay` (no role argument).

/// Where the system-scope service keeps its home (configuration, env file,
/// cache and logs) unless `--data-dir` says otherwise.
String _systemServiceHome(Map<String, String> environment) => Platform.isWindows
    ? p.join(environment['ProgramData'] ?? r'C:\ProgramData', 'pub_relay')
    : '/var/lib/pub_relay';

/// The log file the service writes on macOS, inside its home. launchd keeps
/// no output for a service whose definition names no log file (and
/// `dart_service_manager` names none), so the relay writes its own; systemd
/// keeps output in the journal, and the Task Scheduler backend redirects it
/// to a log of its own.
String _serviceLogFile(String home) => p.join(home, 'logs', 'pub_relay.log');

/// Adds the `--verbose` flag shared by every `service` subcommand, surfacing
/// the service manager's debug-level logging.
void _addVerboseFlag(ArgParser parser) {
  parser.addFlag(
    'verbose',
    abbr: 'v',
    negatable: false,
    help: 'Show debug-level service manager logging.',
  );
}

/// Adds the options shared by `service install`, `reinstall` and
/// `reconfigure`: the `serve` options plus where and how to install.
void _addServiceConfigOptions(ArgParser parser) {
  _addConfigOptions(parser);
  _addVerboseFlag(parser);
  parser
    ..addMultiOption(
      'env',
      valueHelp: 'NAME',
      splitCommas: false,
      help:
          'Copy the current value of the environment variable NAME into the '
          'service\'s $envFileName (in its home directory), so a `token_env: '
          'NAME` in the configuration works under the service. Repeatable.',
    )
    ..addFlag(
      'system',
      negatable: false,
      help:
          'Install machine-wide, starting at boot (requires sudo or '
          'Administrator). Its home defaults to /var/lib/pub_relay '
          '(%ProgramData%\\pub_relay on Windows).',
    )
    ..addOption(
      'data-dir',
      valueHelp: 'path',
      help:
          'The service\'s home directory (\$$pubRelayHomeEnvVar): its '
          '$envFileName, default configuration and cache. Defaults to your '
          'pub_relay home, or the system one under --system.',
    );
}

/// What `service install`, `reinstall` and `reconfigure` act on, built from
/// their options by [_planService].
class _ServicePlan {
  /// The service to install.
  final svc.ServiceDescriptor descriptor;

  /// The service's home directory (its `PUB_RELAY_HOME`).
  final String home;

  /// The `--env` variables to store in the service's env file.
  final Map<String, String> captured;

  /// The configuration the service will run with, validated.
  final RelayConfig config;

  const _ServicePlan({
    required this.descriptor,
    required this.home,
    required this.captured,
    required this.config,
  });

  String get envFile => envFilePath(home);
}

/// The variables a user service gets from the installing shell: where the
/// user's home and configuration directories are. A service manager may
/// start the relay with few or none of them, and `auth.token_from` needs
/// them to find the user's `onepub login` (`~/.onepub`, `$ONEPUB_PATH`) and
/// pub's token store (Dart's configuration directory). Locations only,
/// never secrets.
const List<String> _userLocationVariables = [
  'HOME',
  'USERPROFILE',
  'APPDATA',
  'XDG_CONFIG_HOME',
  onepubPathEnvVar,
];

/// The `serve` options a service records, which `reconfigure` and
/// `reinstall` merge with the ones given (see [_mergeRecordedOptions]).
const List<String> _recordedServeOptions = [
  'config',
  'host',
  'port',
  'cache-dir',
  'public-url',
  'log-level',
];

/// [args]'s `serve` options over the ones [recorded] in an installed
/// service's command (`serve --port 9000 …`): an option given now wins, one
/// not given keeps its recorded value. So `reconfigure --port 9100` changes
/// the port and keeps the recorded `--config`, `--host` and the rest.
///
/// Returns [args] unchanged when the recorded command cannot be parsed (a
/// service recorded by another version, say).
ArgResults _mergeRecordedOptions(ArgResults args, List<String> recorded) {
  final parser = ArgParser();
  _addConfigOptions(parser);
  // Recorded, but regenerated rather than merged.
  parser.addOption('log-file');
  try {
    final old = parser.parse(
      recorded.isNotEmpty && recorded.first == 'serve'
          ? recorded.skip(1)
          : recorded,
    );
    return parser.parse([
      for (final name in _recordedServeOptions)
        if ((args.wasParsed(name) ? args[name] : old[name])
            case final String v) ...[
          '--$name',
          v,
        ],
    ]);
  } on FormatException {
    return args;
  }
}

/// The current values of the `--env` NAMEs in [args], read from the
/// environment (so a secret never appears on the command line), or prints
/// why one cannot be stored and returns `null`.
Map<String, String>? _captureEnv(ArgResults args, _CliContext context) {
  final err = context.err;
  final captured = <String, String>{};
  for (final name in args['env'] as List<String>) {
    if (!isValidEnvName(name)) {
      err.writeln(
        '--env: "$name" is not a variable name (pass NAME; the value is '
        'read from your environment, so it never appears on the command '
        'line).',
      );
      return null;
    }
    final value = context.environment[name];
    if (value == null) {
      final underSudo = (context.baseEnvironment['SUDO_USER'] ?? '').isNotEmpty;
      err.writeln(
        '--env: \$$name is not set.'
        '${underSudo ? ' sudo clears the environment: run `sudo --preserve-env=$name pub_relay service …`.' : ''}',
      );
      return null;
    }
    if (value.contains('\n') || value.contains('\r')) {
      err.writeln(
        '--env: \$$name contains a line break, which $envFileName cannot '
        'hold. Store it in a file and use token_file instead.',
      );
      return null;
    }
    captured[name] = value;
  }
  return captured;
}

/// The default home of a service in [scope]: the system home, or the
/// user's pub_relay home (`null` when there is none).
String? _defaultServiceHome(svc.ServiceScope scope, _CliContext context) =>
    scope == svc.ServiceScope.system
    ? _systemServiceHome(context.baseEnvironment)
    : pubRelayHome(environment: context.baseEnvironment);

/// Builds the [_ServicePlan] for [args], or prints why it cannot and returns
/// `null`.
///
/// With [installed] (`reconfigure`, `reinstall` with options), the plan
/// starts from that service: its scope and home are kept unless `--system`
/// or `--data-dir` is given, and its recorded `serve` options are kept
/// unless given again (see [_mergeRecordedOptions]). Without it (`install`)
/// only the options given count.
///
/// The configuration is resolved and validated against the environment the
/// service will run with: its `PUB_RELAY_HOME`, the variables already in its
/// env file, and the `--env` captures. The shell's other variables are not
/// visible to a service, so a `token_env` that only the shell defines fails
/// here, at install time, rather than when the service starts.
///
/// The configuration file found is baked into the service command as an
/// absolute `--config`, as is `--cache-dir`: a service runs from a working
/// directory of the service manager's choosing.
_ServicePlan? _planService(
  ArgResults args,
  _CliContext context, {
  svc.RegistryEntry? installed,
}) {
  final err = context.err;
  final scope = args['system'] as bool
      ? svc.ServiceScope.system
      : installed?.scope ?? svc.ServiceScope.user;

  final dataDir = args['data-dir'] as String?;
  final installedHome = installed != null && installed.scope == scope
      ? installed.environment[pubRelayHomeEnvVar]
      : null;
  final home = dataDir != null && dataDir.trim().isNotEmpty
      ? p.normalize(p.absolute(dataDir.trim()))
      : installedHome ?? _defaultServiceHome(scope, context);
  if (home == null) {
    err.writeln(
      'Cannot tell the home directory for the service; pass --data-dir.',
    );
    return null;
  }

  final captured = _captureEnv(args, context);
  if (captured == null) return null;
  final options = installed == null
      ? args
      : _mergeRecordedOptions(args, installed.arguments);

  EnvFile? serviceEnvFile;
  try {
    serviceEnvFile = readEnvFile(envFilePath(home));
  } on FileSystemException catch (e) {
    err.writeln('Cannot read ${e.path}: ${e.message}');
    return null;
  }
  // The definition's environment: the home, and for a user service the
  // directories `token_from` reads the user's login from (see
  // [_userLocationVariables]). No secrets: those stay in the env file, out
  // of the definition, which `service info` prints and others may read.
  final definitionEnvironment = <String, String>{
    pubRelayHomeEnvVar: home,
    if (scope == svc.ServiceScope.user) ..._userLocations(context),
  };
  final configEnv = context.baseEnvironment[configEnvVar];
  final serviceEnvironment = <String, String>{
    ...?serviceEnvFile?.values,
    ...captured,
    ...definitionEnvironment,
    // Only to find the configuration here; the file found is baked in.
    if (configEnv != null && configEnv.isNotEmpty) configEnvVar: configEnv,
  };
  final loaded = _loadConfig(options, context, environment: serviceEnvironment);
  if (loaded == null) {
    err.writeln(
      'The service would not start with this configuration. It sees only '
      'the variables in ${envFilePath(home)}; add one with --env NAME.',
    );
    return null;
  }

  final arguments = <String>['serve'];
  void option(String name, String? value) {
    if (value != null && value.isNotEmpty) arguments.addAll(['--$name', value]);
  }

  option('config', loaded.file);
  option('host', options['host'] as String?);
  option('port', options['port'] as String?);
  final cacheDir = options['cache-dir'] as String?;
  option('cache-dir', cacheDir == null ? null : p.absolute(cacheDir));
  option('public-url', options['public-url'] as String?);
  option('log-level', options['log-level'] as String?);
  if (Platform.isMacOS) option('log-file', _serviceLogFile(home));

  return _ServicePlan(
    descriptor: svc.ServiceDescriptor.forCurrentExecutable(
      packageName: servicePackage,
      serviceName: serviceName,
      description: 'pub_relay: caching proxy for Dart and Flutter packages',
      arguments: arguments,
      environment: definitionEnvironment,
      scope: scope,
      restart: svc.RestartPolicy.always,
    ),
    home: home,
    captured: captured,
    config: loaded.config,
  );
}

/// Stores [captured] `--env` values in the env file at [envFile], and says
/// so (names only).
Future<void> _storeCaptured(
  Map<String, String> captured,
  String envFile,
  _CliContext context,
) async {
  if (captured.isEmpty) return;
  await updateEnvFile(envFile, captured);
  context.out.writeln(
    'Stored ${(captured.keys.toList()..sort()).join(', ')} in $envFile.',
  );
}

/// The installed service, or `null` when this user's registry has none.
Future<svc.ServiceInfo?> _describeInstalled(
  svc.DartServiceManager manager,
) async {
  try {
    return await manager.describe(servicePackage, serviceName);
  } on svc.ServiceNotFoundException {
    return null;
  }
}

/// Refuses (with a message, returning `false`) to change the installed
/// service to another scope in place: `reconfigure` and `reinstall` would
/// leave the definition of the old scope installed and running beside the
/// new one. `service install --force` moves it, removing the old one.
bool _checkSameScope(
  svc.RegistryEntry installed,
  svc.ServiceScope scope,
  _CliContext context,
) {
  if (installed.scope == scope) return true;
  context.err.writeln(
    'The "$serviceName" service is installed in ${installed.scope.name} '
    'scope; to move it to ${scope.name} scope, use `pub_relay service '
    'install --force${scope == svc.ServiceScope.system ? ' --system' : ''} '
    '…`, which removes the old one.',
  );
  return false;
}

/// The [_userLocationVariables] of [context]'s environment that are set: what
/// a user service is given so `auth.token_from` finds the user's login.
Map<String, String> _userLocations(_CliContext context) => {
  for (final name in _userLocationVariables)
    if (context.baseEnvironment[name] case final String value
        when value.isNotEmpty)
      name: value,
};

/// [entry]'s service rebuilt for *this* executable, so a reinstall refreshes
/// the binary, from its recorded configuration. `entry.arguments` is the
/// command alone (no runtime script), so the runtime that installed it is
/// never carried over.
///
/// A user service also gets the current user's location variables that its
/// record lacks (see [_userLocations]); the recorded ones win. A service
/// recorded before they were added (1.1.0) gets them on its next
/// `reinstall` or `pub_relay update`.
svc.ServiceDescriptor _descriptorForThisExecutable(
  svc.RegistryEntry entry,
  _CliContext context,
) => svc.ServiceDescriptor.forCurrentExecutable(
  packageName: servicePackage,
  serviceName: serviceName,
  description: entry.description,
  arguments: entry.arguments,
  environment: {
    if (entry.scope == svc.ServiceScope.user) ..._userLocations(context),
    ...entry.environment,
  },
  scope: entry.scope,
  restart: svc.RestartPolicy.always,
);

/// Why the service [descriptor] would not start with this pub_relay, or
/// `null` when its configuration is valid.
///
/// The recorded `serve` options are loaded against the environment the
/// service runs with (its env file and recorded variables), as the service
/// itself will load them. A refresh after an upgrade checks this first: a
/// configuration the new version refuses (2.0.0 requires tokens on a relay
/// others can reach) would otherwise be restarted into a crash loop.
///
/// [captured] are `--env` values about to be stored in the env file: they
/// count, since they may be what makes the configuration valid.
String? _configProblemOf(
  svc.ServiceDescriptor descriptor,
  _CliContext context, {
  Map<String, String> captured = const {},
}) {
  final parser = ArgParser();
  _addConfigOptions(parser);
  final options = _mergeRecordedOptions(
    parser.parse(const []),
    descriptor.commandArguments,
  );
  final home = descriptor.environment[pubRelayHomeEnvVar];
  EnvFile? envFile;
  if (home != null) {
    try {
      envFile = readEnvFile(envFilePath(home));
    } on FileSystemException {
      envFile = null;
    }
  }
  final problems = StringBuffer();
  final loaded = _loadConfig(
    options,
    context,
    environment: {
      ...?envFile?.values,
      ...captured,
      ...descriptor.environment,
    },
    err: problems,
  );
  return loaded == null ? problems.toString().trim() : null;
}

/// The installed service rebuilt for this executable (see
/// [_descriptorForThisExecutable]), and its live status.
///
/// Throws [svc.ServiceNotFoundException] when it is not installed.
Future<({svc.ServiceDescriptor descriptor, svc.ServiceStatus status})>
_installedServiceForThisExecutable(
  svc.DartServiceManager manager,
  _CliContext context,
) async {
  final info = await manager.describe(servicePackage, serviceName);
  return (
    descriptor: _descriptorForThisExecutable(info.entry, context),
    status: info.status,
  );
}

/// The message for a service missing from this user's registry: when a
/// system service is defined, it was installed with sudo and is recorded in
/// root's registry, so the command must run with sudo too.
String _notInstalledMessage(_CliContext context) =>
    context.systemServiceDefined()
    ? 'The "$serviceName" service is installed machine-wide (system scope); '
          'run this command with sudo.'
    : 'The "$serviceName" service is not installed; install it with '
          '`pub_relay service install`.';

/// Runs a service manager [action], turning its exceptions into a message
/// on stderr and an exit code.
Future<int> _runService(
  _CliContext context,
  Future<int> Function() action,
) async {
  try {
    return await action();
  } on svc.ServiceNotFoundException {
    context.err.writeln(_notInstalledMessage(context));
    return ExitCodes.failure;
  } on svc.PermissionDeniedException catch (e) {
    context.err.writeln('${e.message} (try again with sudo/Administrator)');
    return ExitCodes.failure;
  } on svc.ServiceManagerException catch (e) {
    context.err.writeln(e.message);
    return ExitCodes.failure;
  } on FileSystemException catch (e) {
    context.err.writeln('${e.path ?? ''}: ${e.message}');
    return ExitCodes.failure;
  }
}

/// Adds `--wait`: how long install and reinstall wait for the started
/// service to answer its health check.
void _addWaitOption(ArgParser parser) {
  parser.addOption(
    'wait',
    valueHelp: 'duration',
    defaultsTo: '15s',
    help:
        'How long to wait for the started service to report healthy '
        '(0 to not wait).',
  );
}

/// Waits up to `--wait` for the service started with [config] to answer
/// `/-/health`, and reports it. A service that does not answer in time is a
/// warning, not a failure: it may still be starting (scanning a large
/// cache), and the service manager restarts one that exits.
Future<void> _reportHealth(
  ArgResults args,
  RelayConfig config,
  _CliContext context,
) async {
  final wait = parseDuration(args['wait']) ?? const Duration(seconds: 15);
  if (wait == Duration.zero) return;
  // A wildcard listen address is reachable through loopback.
  final host = switch (config.server.host) {
    '0.0.0.0' || '' => '127.0.0.1',
    '::' => '::1',
    final other => other,
  };
  final url = Uri(
    scheme: 'http',
    host: host,
    port: config.server.port,
    path: '/-/health',
  );
  final deadline = DateTime.now().add(wait);
  while (true) {
    try {
      final (status, body) = await _get(url, const Duration(seconds: 2));
      final json = jsonDecode(body);
      if (status == 200 && json is Map && json['status'] == 'ok') {
        context.out.writeln('Healthy at ${url.replace(path: '/')}');
        return;
      }
    } on Object {
      // Not up yet.
    }
    if (DateTime.now().isAfter(deadline)) break;
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  context.err.writeln(
    'warning: the service did not report healthy at $url within '
    '${formatDuration(wait)}; it may still be starting. Check `pub_relay '
    'service status` and its log (`pub_relay service info` shows where).',
  );
}

class _ServiceCommand extends Command<int> {
  _ServiceCommand(_CliContext context) {
    addSubcommand(_ServiceInstallCommand(context));
    addSubcommand(_ServiceReinstallCommand(context));
    addSubcommand(_ServiceReconfigureCommand(context));
    addSubcommand(_ServiceUninstallCommand(context));
    addSubcommand(_ServiceInfoCommand(context));
    addSubcommand(_ServiceStatusCommand(context));
    addSubcommand(_ServiceStartCommand(context));
    addSubcommand(_ServiceStopCommand(context));
    addSubcommand(_ServiceRestartCommand(context));
  }

  @override
  String get name => 'service';

  @override
  String get description =>
      'Install and manage the relay as an OS service (systemd, launchd or '
      'Windows Task Scheduler), started at boot or login and restarted on '
      'failure.';
}

class _ServiceInstallCommand extends Command<int> {
  final _CliContext context;

  _ServiceInstallCommand(this.context) {
    _addServiceConfigOptions(argParser);
    _addWaitOption(argParser);
    argParser
      ..addFlag(
        'dry-run',
        negatable: false,
        help:
            'Print the service definition that would be installed, and '
            'change nothing.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Replace an installed service.',
      );
  }

  @override
  String get name => 'install';

  @override
  String get description =>
      'Install the relay as a service and start it. Takes the `serve` '
      'options, which are recorded in the service.';

  @override
  String get invocation => 'pub_relay service install [options]';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isNotEmpty) {
      usageException('unexpected arguments: ${args.rest.join(' ')}');
    }
    final dryRun = args['dry-run'] as bool;
    final force = args['force'] as bool;
    final manager = context.serviceManager(verbose: args['verbose'] as bool);
    return _runService(context, () async {
      final installed = await _describeInstalled(manager);
      if (installed != null && !force && !dryRun) {
        context.err.writeln(
          'The "$serviceName" service is already installed. Use --force to '
          'replace it, `pub_relay service reinstall` to refresh it, or '
          '`pub_relay service reconfigure` to change its options.',
        );
        return ExitCodes.failure;
      }
      final plan = _planService(args, context);
      if (plan == null) return ExitCodes.config;
      // Installed with sudo, the system service is recorded in root's
      // registry only: a user service would run beside it, on its port.
      if (installed == null &&
          !dryRun &&
          plan.descriptor.scope == svc.ServiceScope.user &&
          context.systemServiceDefined()) {
        context.err.writeln(
          'A machine-wide (system scope) "$serviceName" service is already '
          'installed; manage it with sudo (`sudo pub_relay service …`).',
        );
        return ExitCodes.failure;
      }
      if (dryRun) {
        context.out.writeln(manager.renderDefinition(plan.descriptor));
        if (plan.captured.isNotEmpty) {
          context.out.writeln(
            '(would store ${plan.captured.keys.join(', ')} in '
            '${plan.envFile})',
          );
        }
        return ExitCodes.ok;
      }
      await _storeCaptured(plan.captured, plan.envFile, context);
      if (installed != null) {
        // --force: `reinstall` removes the installed service first (in
        // whatever scope it has) and starts the new one. Installing over it
        // instead would leave a running service on its old options, as
        // starting an active systemd unit or a loaded launchd job does
        // nothing.
        await manager.reinstall(plan.descriptor, startNow: true);
      } else {
        await manager.installDescriptor(plan.descriptor, startNow: true);
      }
      context.out.writeln(
        'Installed and started service "$serviceName" '
        '(${plan.descriptor.scope.name} scope, home ${plan.home}).',
      );
      await _reportHealth(args, plan.config, context);
      return ExitCodes.ok;
    });
  }
}

class _ServiceReinstallCommand extends Command<int> {
  final _CliContext context;

  _ServiceReinstallCommand(this.context) {
    _addServiceConfigOptions(argParser);
    _addWaitOption(argParser);
    argParser.addFlag(
      'dry-run',
      negatable: false,
      help:
          'Print the service definition that would be installed, and change '
          'nothing.',
    );
  }

  @override
  String get name => 'reinstall';

  @override
  String get description =>
      'Reinstall the service onto this pub_relay executable (e.g. after '
      '`dart pub global activate pub_relay` installed a new version) and '
      'start it. Its recorded options are kept; options given replace '
      'theirs.';

  @override
  String get invocation => 'pub_relay service reinstall [options]';

  /// Whether a `serve` option or `--data-dir` was given: then the service
  /// is rebuilt (and its configuration validated again) with them merged
  /// over the recorded ones. `--system` and `--env` alone do not rebuild
  /// it: the first only confirms the scope, the second only adds secrets.
  bool _hasConfigOverride(ArgResults args) =>
      [..._recordedServeOptions, 'data-dir'].any(args.wasParsed);

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isNotEmpty) {
      usageException('unexpected arguments: ${args.rest.join(' ')}');
    }
    final manager = context.serviceManager(verbose: args['verbose'] as bool);
    return _runService(context, () async {
      final installed = (await _describeInstalled(manager))?.entry;
      final svc.ServiceDescriptor descriptor;
      final Map<String, String> captured;
      final String envFile;
      RelayConfig? config;
      if (_hasConfigOverride(args)) {
        final plan = _planService(args, context, installed: installed);
        if (plan == null) return ExitCodes.config;
        if (installed != null &&
            !_checkSameScope(installed, plan.descriptor.scope, context)) {
          return ExitCodes.config;
        }
        (descriptor, captured, envFile, config) = (
          plan.descriptor,
          plan.captured,
          plan.envFile,
          plan.config,
        );
      } else {
        if (installed == null) {
          context.err.writeln(_notInstalledMessage(context));
          return ExitCodes.failure;
        }
        if (args['system'] as bool &&
            !_checkSameScope(installed, svc.ServiceScope.system, context)) {
          return ExitCodes.config;
        }
        final home =
            installed.environment[pubRelayHomeEnvVar] ??
            _defaultServiceHome(installed.scope, context);
        final values = _captureEnv(args, context);
        if (values == null) return ExitCodes.config;
        if (home == null && values.isNotEmpty) {
          context.err.writeln(
            'Cannot tell the service\'s home directory for --env; pass '
            '--data-dir.',
          );
          return ExitCodes.config;
        }
        descriptor = _descriptorForThisExecutable(installed, context);
        captured = values;
        envFile = home == null ? '' : envFilePath(home);
        // Recorded by an older pub_relay: check it still starts with this
        // one (a refused configuration would crash-loop as a service).
        final problem = _configProblemOf(
          descriptor,
          context,
          captured: captured,
        );
        if (problem != null) {
          context.err.writeln(
            'The service\'s recorded configuration is not valid for '
            'pub_relay $pubRelayVersion, so it would fail to start:\n'
            '$problem\nFix it, or pass options to replace the recorded '
            'ones (e.g. `--host 127.0.0.1`).',
          );
          return ExitCodes.config;
        }
      }
      if (args['dry-run'] as bool) {
        context.out.writeln(manager.renderDefinition(descriptor));
        if (captured.isNotEmpty) {
          context.out.writeln(
            '(would store ${captured.keys.join(', ')} in $envFile)',
          );
        }
        return ExitCodes.ok;
      }
      await _storeCaptured(captured, envFile, context);
      await manager.reinstall(descriptor, startNow: true);
      context.out.writeln(
        'Reinstalled and started service "$serviceName" '
        '(${descriptor.scope.name} scope, pub_relay $pubRelayVersion).',
      );
      if (config != null) await _reportHealth(args, config, context);
      return ExitCodes.ok;
    });
  }
}

class _ServiceReconfigureCommand extends Command<int> {
  final _CliContext context;

  _ServiceReconfigureCommand(this.context) {
    _addServiceConfigOptions(argParser);
  }

  @override
  String get name => 'reconfigure';

  @override
  String get description =>
      'Change the installed service\'s options: those given replace the '
      'recorded ones, the others are kept. A running service is restarted '
      'with them, a stopped one stays stopped.';

  @override
  String get invocation => 'pub_relay service reconfigure [options]';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isNotEmpty) {
      usageException('unexpected arguments: ${args.rest.join(' ')}');
    }
    final manager = context.serviceManager(verbose: args['verbose'] as bool);
    return _runService(context, () async {
      final installed = (await _describeInstalled(manager))?.entry;
      if (installed == null) {
        context.err.writeln(_notInstalledMessage(context));
        return ExitCodes.failure;
      }
      final plan = _planService(args, context, installed: installed);
      if (plan == null) return ExitCodes.config;
      if (!_checkSameScope(installed, plan.descriptor.scope, context)) {
        return ExitCodes.config;
      }
      await _storeCaptured(plan.captured, plan.envFile, context);
      await manager.reconfigure(plan.descriptor);
      context.out.writeln('Reconfigured service "$serviceName".');
      return ExitCodes.ok;
    });
  }
}

/// Base for the subcommands that take no options but `--verbose`.
abstract class _ServiceActionCommand extends Command<int> {
  final _CliContext context;

  _ServiceActionCommand(this.context) {
    _addVerboseFlag(argParser);
  }

  @override
  String get invocation => 'pub_relay service $name';

  /// Performs the action through [manager]; returns the exit code.
  Future<int> act(svc.DartServiceManager manager);

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isNotEmpty) {
      usageException('unexpected arguments: ${args.rest.join(' ')}');
    }
    final manager = context.serviceManager(verbose: args['verbose'] as bool);
    return _runService(context, () => act(manager));
  }
}

class _ServiceUninstallCommand extends _ServiceActionCommand {
  _ServiceUninstallCommand(super.context);

  @override
  String get name => 'uninstall';

  @override
  String get description => 'Stop and remove the service.';

  @override
  Future<int> act(svc.DartServiceManager manager) async {
    final info = await manager.describe(servicePackage, serviceName);
    await manager.uninstall(servicePackage, serviceName: serviceName);
    context.out.writeln('Uninstalled service "$serviceName".');
    final home = info.entry.environment[pubRelayHomeEnvVar];
    if (home != null && File(envFilePath(home)).existsSync()) {
      context.out.writeln(
        'Its env file was kept: ${envFilePath(home)} (delete it if its '
        'secrets are no longer needed).',
      );
    }
    return ExitCodes.ok;
  }
}

class _ServiceStartCommand extends _ServiceActionCommand {
  _ServiceStartCommand(super.context);

  @override
  String get name => 'start';

  @override
  String get description => 'Start the installed service.';

  @override
  Future<int> act(svc.DartServiceManager manager) async {
    await manager.start(servicePackage, serviceName);
    context.out.writeln('Started service "$serviceName".');
    return ExitCodes.ok;
  }
}

class _ServiceStopCommand extends _ServiceActionCommand {
  _ServiceStopCommand(super.context);

  @override
  String get name => 'stop';

  @override
  String get description => 'Stop the installed service.';

  @override
  Future<int> act(svc.DartServiceManager manager) async {
    await manager.stop(servicePackage, serviceName);
    context.out.writeln('Stopped service "$serviceName".');
    return ExitCodes.ok;
  }
}

class _ServiceRestartCommand extends _ServiceActionCommand {
  _ServiceRestartCommand(super.context);

  @override
  String get name => 'restart';

  @override
  String get description => 'Restart the installed service.';

  @override
  Future<int> act(svc.DartServiceManager manager) async {
    await manager.restart(servicePackage, serviceName);
    context.out.writeln('Restarted service "$serviceName".');
    return ExitCodes.ok;
  }
}

class _ServiceStatusCommand extends _ServiceActionCommand {
  _ServiceStatusCommand(super.context);

  @override
  String get name => 'status';

  @override
  String get description => 'Show the status of the service.';

  @override
  Future<int> act(svc.DartServiceManager manager) async {
    try {
      final status = await manager.status(servicePackage, serviceName);
      context.out.writeln('$serviceName: ${status.name}');
    } on svc.ServiceNotFoundException {
      context.out.writeln(_notInstalledStatus(context));
    }
    return ExitCodes.ok;
  }
}

/// What `status` and `info` print for a service missing from this user's
/// registry (see [_notInstalledMessage]).
String _notInstalledStatus(_CliContext context) =>
    context.systemServiceDefined()
    ? '$serviceName: installed machine-wide (system scope); run with sudo '
          'to see it'
    : '$serviceName: not installed';

class _ServiceInfoCommand extends _ServiceActionCommand {
  _ServiceInfoCommand(super.context);

  @override
  String get name => 'info';

  @override
  String get description =>
      'Show the installed service: its options, the command the OS runs, '
      'its env file (variable names only) and its native definition.';

  @override
  Future<int> act(svc.DartServiceManager manager) async {
    final svc.ServiceInfo info;
    try {
      info = await manager.describe(servicePackage, serviceName);
    } on svc.ServiceNotFoundException {
      context.out.writeln(_notInstalledStatus(context));
      return ExitCodes.ok;
    }
    context.out.write(_formatServiceInfo(info));
    return ExitCodes.ok;
  }
}

/// Renders a [svc.ServiceInfo] as `service info` prints it: the recorded
/// options, the resolved command, the env file and the native definition.
/// Env file values are never shown, only their names.
String _formatServiceInfo(svc.ServiceInfo info) {
  final e = info.entry;
  final command = [e.binaryPath, ...e.commandLine].join(' ');
  final out = StringBuffer()
    ..writeln('Service "$serviceName" (${e.qualifiedName})')
    ..writeln('  status:      ${info.status.name}')
    ..writeln('  scope:       ${e.scope.name}')
    ..writeln('  installed:   ${e.installedAt.toIso8601String()}')
    ..writeln('  restart:     ${e.restart.name}')
    ..writeln('  command:     $command');
  if (e.environment.isNotEmpty) {
    out.writeln('  environment:');
    for (final entry in e.environment.entries) {
      out.writeln('    ${entry.key}=${entry.value}');
    }
  }
  final home = e.environment[pubRelayHomeEnvVar];
  if (home != null) {
    final path = envFilePath(home);
    EnvFile? envFile;
    try {
      envFile = readEnvFile(path);
    } on FileSystemException {
      envFile = null;
    }
    out.writeln(
      envFile == null
          ? '  env file:    $path (none)'
          : '  env file:    $path (${envFile.names.isEmpty ? 'empty' : envFile.names.join(', ')})',
    );
  }
  final logFileIndex = e.arguments.indexOf('--log-file');
  if (logFileIndex >= 0 && logFileIndex + 1 < e.arguments.length) {
    out.writeln('  log:         ${e.arguments[logFileIndex + 1]}');
  } else if (e.platform == 'linux') {
    out.writeln(
      '  log:         journalctl ${e.scope == svc.ServiceScope.user ? '--user ' : ''}'
      '-u ${_systemdUnitName()}',
    );
  }
  out.writeln('  definition (${e.platform}):');
  for (final line in info.definition.split('\n')) {
    out.writeln('    $line');
  }
  return out.toString();
}

/// The systemd unit name of the service.
String _systemdUnitName() => svc.ServiceDescriptor(
  packageName: servicePackage,
  serviceName: serviceName,
  executablePath: '',
).systemName;
