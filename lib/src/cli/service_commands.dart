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

/// Builds the [_ServicePlan] for [args], or prints why it cannot and returns
/// `null`.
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
_ServicePlan? _planService(ArgResults args, _CliContext context) {
  final err = context.err;
  final scope = args['system'] as bool
      ? svc.ServiceScope.system
      : svc.ServiceScope.user;

  final dataDir = args['data-dir'] as String?;
  final home = dataDir != null && dataDir.trim().isNotEmpty
      ? p.normalize(p.absolute(dataDir.trim()))
      : scope == svc.ServiceScope.system
      ? _systemServiceHome(context.baseEnvironment)
      : pubRelayHome(environment: context.baseEnvironment);
  if (home == null) {
    err.writeln(
      'Cannot tell the home directory for the service; pass --data-dir.',
    );
    return null;
  }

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
    captured[name] = value;
  }

  EnvFile? serviceEnvFile;
  try {
    serviceEnvFile = readEnvFile(envFilePath(home));
  } on FileSystemException catch (e) {
    err.writeln('Cannot read ${e.path}: ${e.message}');
    return null;
  }
  final configEnv = context.baseEnvironment[configEnvVar];
  final serviceEnvironment = <String, String>{
    ...?serviceEnvFile?.values,
    ...captured,
    pubRelayHomeEnvVar: home,
    // Only to find the configuration here; the file found is baked in.
    if (configEnv != null && configEnv.isNotEmpty) configEnvVar: configEnv,
  };
  final loaded = _loadConfig(args, context, environment: serviceEnvironment);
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
  option('host', args['host'] as String?);
  option('port', args['port'] as String?);
  final cacheDir = args['cache-dir'] as String?;
  option('cache-dir', cacheDir == null ? null : p.absolute(cacheDir));
  option('public-url', args['public-url'] as String?);
  option('log-level', args['log-level'] as String?);
  if (Platform.isMacOS) option('log-file', _serviceLogFile(home));

  return _ServicePlan(
    descriptor: svc.ServiceDescriptor.forCurrentExecutable(
      packageName: servicePackage,
      serviceName: serviceName,
      description: 'pub_relay: caching proxy for Dart and Flutter packages',
      arguments: arguments,
      // The home only: secrets stay in its env file, out of the service
      // definition (which `service info` prints and others may read).
      environment: {pubRelayHomeEnvVar: home},
      scope: scope,
      restart: svc.RestartPolicy.always,
    ),
    home: home,
    captured: captured,
    config: loaded.config,
  );
}

/// Stores the plan's `--env` captures in the service's env file, and says
/// so (names only).
Future<void> _storeCaptured(_ServicePlan plan, _CliContext context) async {
  if (plan.captured.isEmpty) return;
  await updateEnvFile(plan.envFile, plan.captured);
  context.out.writeln(
    'Stored ${(plan.captured.keys.toList()..sort()).join(', ')} in '
    '${plan.envFile}.',
  );
}

/// The installed service's descriptor rebuilt for *this* executable (so a
/// reinstall refreshes the binary) from its recorded configuration, and its
/// live status. `entry.arguments` is the command alone (no runtime script),
/// so the runtime that installed it is never carried over.
///
/// Throws [svc.ServiceNotFoundException] when it is not installed.
Future<({svc.ServiceDescriptor descriptor, svc.ServiceStatus status})>
_installedServiceForThisExecutable(svc.DartServiceManager manager) async {
  final info = await manager.describe(servicePackage, serviceName);
  return (
    descriptor: svc.ServiceDescriptor.forCurrentExecutable(
      packageName: servicePackage,
      serviceName: serviceName,
      description: info.entry.description,
      arguments: info.entry.arguments,
      environment: info.entry.environment,
      scope: info.entry.scope,
      restart: svc.RestartPolicy.always,
    ),
    status: info.status,
  );
}

/// Runs a service manager [action], turning its exceptions into a message
/// on stderr and an exit code.
Future<int> _runService(
  _CliContext context,
  Future<int> Function() action,
) async {
  try {
    return await action();
  } on svc.ServiceNotFoundException {
    context.err.writeln(
      'The "$serviceName" service is not installed; install it with '
      '`pub_relay service install`.',
    );
    return ExitCodes.failure;
  } on svc.ServiceAlreadyInstalledException {
    context.err.writeln(
      'The "$serviceName" service is already installed. Use --force to '
      'replace it, `pub_relay service reinstall` to refresh it, or '
      '`pub_relay service reconfigure` to change its options.',
    );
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
    final plan = _planService(args, context);
    if (plan == null) return ExitCodes.config;
    final manager = context.serviceManager(verbose: args['verbose'] as bool);
    if (args['dry-run'] as bool) {
      return _runService(context, () async {
        context.out.writeln(manager.renderDefinition(plan.descriptor));
        if (plan.captured.isNotEmpty) {
          context.out.writeln(
            '(would store ${plan.captured.keys.join(', ')} in '
            '${plan.envFile})',
          );
        }
        return ExitCodes.ok;
      });
    }
    return _runService(context, () async {
      await _storeCaptured(plan, context);
      await manager.installDescriptor(
        plan.descriptor,
        startNow: true,
        force: args['force'] as bool,
      );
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
      'start it. Without options the recorded ones are kept; with options, '
      'they replace them.';

  @override
  String get invocation => 'pub_relay service reinstall [options]';

  /// Whether a configuration option was passed (anything but `--verbose`,
  /// `--dry-run` and `--wait`): then the service is rebuilt from the
  /// options rather than from its recorded configuration.
  bool _hasConfigOverride(ArgResults args) => args.options.any(
    (o) =>
        !const {'verbose', 'dry-run', 'wait'}.contains(o) && args.wasParsed(o),
  );

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isNotEmpty) {
      usageException('unexpected arguments: ${args.rest.join(' ')}');
    }
    _ServicePlan? plan;
    if (_hasConfigOverride(args)) {
      plan = _planService(args, context);
      if (plan == null) return ExitCodes.config;
    }
    final manager = context.serviceManager(verbose: args['verbose'] as bool);
    return _runService(context, () async {
      final descriptor =
          plan?.descriptor ??
          (await _installedServiceForThisExecutable(manager)).descriptor;
      if (args['dry-run'] as bool) {
        context.out.writeln(manager.renderDefinition(descriptor));
        return ExitCodes.ok;
      }
      if (plan != null) await _storeCaptured(plan, context);
      await manager.reinstall(descriptor, startNow: true);
      context.out.writeln(
        'Reinstalled and started service "$serviceName" '
        '(${descriptor.scope.name} scope, pub_relay $pubRelayVersion).',
      );
      if (plan != null) await _reportHealth(args, plan.config, context);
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
      'Replace the installed service\'s options, keeping its state: a '
      'running service is restarted with them, a stopped one stays stopped.';

  @override
  String get invocation => 'pub_relay service reconfigure [options]';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isNotEmpty) {
      usageException('unexpected arguments: ${args.rest.join(' ')}');
    }
    final plan = _planService(args, context);
    if (plan == null) return ExitCodes.config;
    final manager = context.serviceManager(verbose: args['verbose'] as bool);
    return _runService(context, () async {
      await _storeCaptured(plan, context);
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
      context.out.writeln('$serviceName: not installed');
    }
    return ExitCodes.ok;
  }
}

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
      context.out.writeln('$serviceName: not installed');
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
