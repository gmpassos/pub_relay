/// The `pub_relay` command-line interface.
///
/// Lives in `lib/` (not `bin/`) so tests can run commands in-process with
/// captured output.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:dart_service_manager/dart_service_manager.dart' as svc;
import 'package:logging/logging.dart';
import 'package:omnytui/omnytui.dart' show TerminalDriver;
import 'package:omnytui/omnytui_io.dart' show Terminal;
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../cache/cache_admin.dart';
import '../cache/cache_lock.dart';
import '../config/config_document.dart';
import '../config/config_files.dart';
import '../config/config_loader.dart';
import '../config/config_template.dart';
import '../config/relay_config.dart';
import '../config/units.dart';
import '../dashboard/config_session.dart';
import '../dashboard/config_wizard_view.dart';
import '../dashboard/dashboard_app.dart';
import '../dashboard/dashboard_backend.dart';
import '../pub/pub_paths.dart' show isValidPackageName, isValidVersion;
import '../server/relay_server.dart';
import '../update/installation.dart';
import '../update/latest_version.dart';
import '../update/service_targets.dart';
import '../util/env_file.dart';
import '../util/onepub_login.dart' show onepubPathEnvVar;
import '../util/pub_tokens.dart' show normalizeHostedUrl;
import '../util/redactor.dart';
import '../util/user_home.dart';
import '../version.dart';

part 'cache_commands.dart';
part 'config_commands.dart';
part 'dashboard_command.dart';
part 'service_commands.dart';
part 'update_command.dart';

/// Exit codes (BSD `sysexits` where one fits).
abstract final class ExitCodes {
  static const int ok = 0;
  static const int failure = 1;
  static const int usage = 64;
  static const int unavailable = 69;
  static const int config = 78;
}

/// Environment variable naming the default configuration file.
const String configEnvVar = 'PUB_RELAY_CONFIG';

/// Environment variable with the relay URL for `stats` and `health`.
const String urlEnvVar = 'PUB_RELAY_URL';

/// Environment variable with the token for `stats`.
const String tokenEnvVar = 'PUB_RELAY_TOKEN';

/// Creates the service manager the `service` and `update` commands use;
/// [verbose] turns on its debug logging.
typedef ServiceManagerFactory =
    svc.DartServiceManager Function({required bool verbose});

/// Finds how the running pub_relay was installed (see [detectInstallation]).
typedef InstallationDetector = Installation? Function();

/// Looks up the newest version of [package] at [source] (see
/// [latestHostedVersion]).
typedef LatestVersionLookup =
    Future<String?> Function(String package, HostedSource source);

/// The process-level operations of `pub_relay update`: running the
/// installer and the new binary, and asking about privileges and the
/// terminal. Tests replace them so that no real installer or `sudo` runs.
class UpdateProcesses {
  /// Runs a command attached to this terminal; returns its exit code.
  final Future<int> Function(List<String> argv) runInherited;

  /// The version a pub_relay launcher reports, or `null`.
  final Future<String?> Function(List<String> launcher) versionOf;

  /// Whether this process runs as root/Administrator.
  final Future<bool> Function() isElevated;

  /// Whether stdin is a terminal, so a prompt can be answered.
  final bool Function() hasTerminal;

  const UpdateProcesses({
    this.runInherited = _runInherited,
    this.versionOf = _versionOf,
    this.isElevated = _isElevated,
    this.hasTerminal = _stdinHasTerminal,
  });
}

/// Whether stdin is a terminal (the default [UpdateProcesses.hasTerminal]).
bool _stdinHasTerminal() => stdin.hasTerminal;

/// Runs the CLI with [args] and returns the exit code.
///
/// [out] and [err] default to stdout and stderr. [environment] defaults to
/// [Platform.environment]; the variables of the env file in the pub_relay
/// home directory (`pub_relay.env`, see [readEnvFile]) are added under it,
/// so a variable set in the real environment wins. [onServerStarted] lets
/// tests reach a server started by `serve`; [stopSignal] completing stops
/// it (instead of SIGINT/SIGTERM).
///
/// [serviceManager], [detectInstall], [latestVersion], [updateProcesses]
/// and [systemServiceDefined] replace the OS service manager, installation
/// detection, the pub.dev version lookup, the processes `update` runs and
/// the check for a system service definition, so tests never touch the
/// real system or network. [terminal] replaces the real terminal of the
/// full-screen commands (`dashboard`, `config wizard`).
Future<int> runCli(
  List<String> args, {
  StringSink? out,
  StringSink? err,
  Map<String, String>? environment,
  void Function(PubRelayServer server)? onServerStarted,
  Future<void>? stopSignal,
  ServiceManagerFactory? serviceManager,
  InstallationDetector? detectInstall,
  LatestVersionLookup? latestVersion,
  UpdateProcesses updateProcesses = const UpdateProcesses(),
  bool Function()? systemServiceDefined,
  TerminalDriver? terminal,
}) async {
  final errSink = err ?? stderr;
  final baseEnvironment = environment ?? Platform.environment;
  final envFile = _loadHomeEnvFile(baseEnvironment, errSink);
  final context = _CliContext(
    out: out ?? stdout,
    err: errSink,
    environment: _withEnvFile(baseEnvironment, envFile),
    baseEnvironment: baseEnvironment,
    envFile: envFile,
    onServerStarted: onServerStarted,
    stopSignal: stopSignal,
    serviceManager: serviceManager ?? _defaultServiceManager,
    detectInstall: detectInstall ?? detectInstallation,
    latestVersion: latestVersion ?? latestHostedVersion,
    updateProcesses: updateProcesses,
    systemServiceDefined: systemServiceDefined ?? _systemServiceDefined,
    terminal: terminal,
  );
  final runner =
      CommandRunner<int>(
          'pub_relay',
          'pub_relay $pubRelayVersion: a caching proxy for Dart and Flutter '
              'package repositories.',
        )
        ..argParser.addFlag(
          'version',
          abbr: 'V',
          negatable: false,
          help: 'Print the version and exit.',
        )
        ..addCommand(_ServeCommand(context))
        ..addCommand(_ConfigCommand(context))
        ..addCommand(_DashboardCommand(context))
        ..addCommand(_StatsCommand(context))
        ..addCommand(_HealthCommand(context))
        ..addCommand(_SetupClientCommand(context))
        ..addCommand(_CacheCommand(context))
        ..addCommand(_ServiceCommand(context))
        ..addCommand(_UpdateCommand(context));

  // `pub_relay` alone, or with only options, means `pub_relay serve`.
  var effectiveArgs = args;
  final first = args.isEmpty ? null : args.first;
  final isGlobalFlag = const {
    '-h',
    '--help',
    '-V',
    '--version',
  }.contains(first);
  if (first == null || (first.startsWith('-') && !isGlobalFlag)) {
    effectiveArgs = ['serve', ...args];
  }

  try {
    final topLevel = runner.parse(effectiveArgs);
    if (topLevel['version'] == true) {
      context.out.writeln('pub_relay $pubRelayVersion');
      return ExitCodes.ok;
    }
    return await runner.runCommand(topLevel) ?? ExitCodes.ok;
  } on UsageException catch (e) {
    context.err
      ..writeln(e.message)
      ..writeln()
      ..writeln(e.usage);
    return ExitCodes.usage;
  }
}

/// The environment commands see: [base] (the real environment) over the
/// variables of [envFile]. The home was already chosen to find the file: a
/// `PUB_RELAY_HOME` in it would point every later lookup somewhere else, so
/// it is ignored. Used by [runCli], and by the dashboard to re-read the env
/// file after the wizard wrote to it.
Map<String, String> _withEnvFile(Map<String, String> base, EnvFile? envFile) =>
    {
      for (final MapEntry(:key, :value)
          in envFile?.values.entries ?? const <MapEntry<String, String>>[])
        if (key != pubRelayHomeEnvVar) key: value,
      ...base,
    };

/// Reads the env file of the pub_relay home that [environment] selects, or
/// returns `null` when there is none. Malformed lines are reported on [err]
/// by line number only, since a line may hold a secret.
EnvFile? _loadHomeEnvFile(Map<String, String> environment, StringSink err) {
  final home = pubRelayHome(environment: environment);
  if (home == null) return null;
  final EnvFile? envFile;
  try {
    envFile = readEnvFile(envFilePath(home));
  } on FileSystemException catch (e) {
    err.writeln('warning: cannot read ${e.path}: ${e.message}');
    return null;
  }
  final warning = _envFileWarning(envFile);
  if (warning != null) err.writeln(warning);
  return envFile;
}

/// The warning about [envFile]'s malformed lines, or `null` when it has
/// none. Lines are named by number only, since a line may hold a secret.
/// Printed by [runCli], and again into `serve --log-file`, where a service
/// with no visible stderr would otherwise never show it.
String? _envFileWarning(EnvFile? envFile) =>
    envFile == null || envFile.malformedLines.isEmpty
    ? null
    : 'warning: ${envFile.path}: ignored malformed line(s) '
          '${envFile.malformedLines.join(', ')} (expected NAME=value)';

/// Whether a system-scope pub_relay service is defined on this machine (its
/// systemd unit or launchd plist exists). A service installed with `sudo`
/// is recorded in root's service registry only, so without sudo the
/// `service` commands find it only this way.
bool _systemServiceDefined() {
  final path = systemDefinitionPath();
  return path != null && File(path).existsSync();
}

/// The production [ServiceManagerFactory]: the platform's service manager
/// (systemd, launchd, or Task Scheduler on Windows).
svc.DartServiceManager _defaultServiceManager({required bool verbose}) =>
    svc.DartServiceManager.forCurrentPlatform(
      logger: svc.ConsoleServiceLogger(
        minLevel: verbose ? svc.LogLevel.debug : svc.LogLevel.info,
      ),
      // On Windows, run through Task Scheduler, not the Service Control
      // Manager: a plain Dart console app cannot do the SCM start handshake,
      // so the SCM would kill it (error 1053).
      windowsBackend: svc.WindowsServiceBackend.taskScheduler,
    );

class _CliContext {
  final StringSink out;
  final StringSink err;

  /// The environment commands see: [baseEnvironment] over the env file's
  /// variables.
  final Map<String, String> environment;

  /// The process environment alone, without the env file: what `service
  /// install --env NAME` captures from.
  final Map<String, String> baseEnvironment;

  /// The env file that was read, or `null` when there is none.
  final EnvFile? envFile;

  final void Function(PubRelayServer server)? onServerStarted;
  final Future<void>? stopSignal;
  final ServiceManagerFactory serviceManager;
  final InstallationDetector detectInstall;
  final LatestVersionLookup latestVersion;
  final UpdateProcesses updateProcesses;

  /// Whether the OS has a system-scope pub_relay service definition (see
  /// [_systemServiceDefined]).
  final bool Function() systemServiceDefined;

  /// The terminal of the full-screen commands; `null` for the real one.
  final TerminalDriver? terminal;

  _CliContext({
    this.terminal,
    required this.updateProcesses,
    required this.systemServiceDefined,
    required this.out,
    required this.err,
    required this.environment,
    required this.baseEnvironment,
    required this.envFile,
    required this.serviceManager,
    required this.detectInstall,
    required this.latestVersion,
    this.onServerStarted,
    this.stopSignal,
  });
}

/// Options shared by `serve` and `check-config`.
void _addConfigOptions(ArgParser parser) {
  parser
    ..addOption(
      'config',
      abbr: 'c',
      help:
          'YAML configuration file. Defaults to \$$configEnvVar, then '
          './$configFileName, then ~/.pub_relay/$configFileName '
          '(%USERPROFILE%\\pub_relay on Windows; \$$pubRelayHomeEnvVar '
          'overrides the directory). Without one, the relay serves pub.dev '
          'only.',
      valueHelp: 'path',
    )
    ..addOption(
      'host',
      help:
          'Address to listen on (overrides server.host; default 127.0.0.1, '
          'this machine only). Any other address makes the relay reachable '
          'by others, so it then needs auth.tokens (or auth.required: '
          'false).',
      valueHelp: 'address',
    )
    ..addOption(
      'port',
      abbr: 'p',
      help: 'Port to listen on (overrides server.port).',
      valueHelp: 'port',
    )
    ..addOption(
      'cache-dir',
      help: 'Cache directory (overrides cache.directory).',
      valueHelp: 'path',
    )
    ..addOption(
      'public-url',
      help:
          'URL clients use to reach the relay, used in rewritten archive '
          'URLs (overrides server.public_url).',
      valueHelp: 'url',
    )
    ..addOption(
      'log-level',
      help: 'Logging level (overrides logging.level).',
      allowed: logLevelNames,
    );
}

/// A loaded configuration, a description of where it came from (shown in
/// the startup banner and by `check-config`), and the absolute path of its
/// file ([file] is `null` for the built-in defaults; `service install` bakes
/// it into the service command).
typedef _LoadedConfig = ({RelayConfig config, String source, String? file});

/// Loads the configuration selected by [results], or prints the problems
/// and returns `null`.
///
/// Lookup order: `--config`, `$PUB_RELAY_CONFIG`, `./pub_relay.yaml`, then
/// `pub_relay.yaml` in the pub_relay home directory ([pubRelayHome]:
/// `~/.pub_relay`, or `%USERPROFILE%\pub_relay` on Windows). With none of
/// them, the built-in defaults (pub.dev only).
///
/// For a configuration file that lives in the home directory, however it
/// was found (`--config`, the env var, `./` while inside the home, or the
/// default location), and for the built-in defaults, the cache defaults to
/// `<home>/cache`. The same file therefore always uses the same cache, and
/// a relay started from any directory (e.g. by a service manager) shares
/// it.
///
/// [environment] replaces the context's environment: `service install`
/// passes the environment the service will run with, so the configuration
/// is validated against what the service will see. Problems are written to
/// [err] (default: the context's stderr; `serve --log-file` passes the log
/// file, since a service's stderr may go nowhere).
///
/// With [resolveSecrets] `false` no token is read (see [parseRelayConfig]):
/// the `cache` commands need the cache directory and the upstreams, not
/// credentials. Options a command does not define (the `cache` commands
/// take only `--config` and `--cache-dir`) count as not given.
_LoadedConfig? _loadConfig(
  ArgResults results,
  _CliContext context, {
  Map<String, String>? environment,
  StringSink? err,
  bool resolveSecrets = true,
}) {
  final errSink = err ?? context.err;
  String? option(String name) =>
      results.options.contains(name) ? results[name] as String? : null;
  final portText = option('port');
  final port = portText == null ? null : int.tryParse(portText);
  if (portText != null && port == null) {
    errSink.writeln('--port: "$portText" is not a number');
    return null;
  }
  final overrides = ConfigOverrides(
    host: option('host'),
    port: port,
    cacheDirectory: option('cache-dir'),
    publicUrl: option('public-url'),
    logLevel: option('log-level'),
  );
  final env = environment ?? context.environment;
  final lookup = _lookupConfigFile(option('config'), env);
  try {
    final file = lookup.file;
    if (file != null) {
      return (
        config: loadRelayConfig(
          file,
          overrides: overrides,
          environment: env,
          defaultCacheDirectory: lookup.defaultCacheDirectory,
          resolveSecrets: resolveSecrets,
        ),
        source: lookup.source,
        file: file.absolute.path,
      );
    }
    return (
      config: parseRelayConfig(
        '',
        overrides: overrides,
        environment: env,
        defaultCacheDirectory: lookup.defaultCacheDirectory,
        resolveSecrets: resolveSecrets,
      ),
      source: lookup.source,
      file: null,
    );
  } on ConfigException catch (e) {
    errSink.writeln(e);
    return null;
  }
}

/// One step of the configuration lookup, as `config path` prints it: what
/// the step is, the path it names (`null` when it names none, e.g. an unset
/// variable), and whether that file exists.
typedef _LookupStep = ({String label, String? path, bool exists});

/// The result of the configuration lookup: every step, the file chosen
/// ([file] is `null` for the built-in defaults), and the defaults that go
/// with it.
class _ConfigLookup {
  /// The lookup steps, in order.
  final List<_LookupStep> steps;

  /// Index into [steps] of the step that chose [file], or `null` for the
  /// built-in defaults.
  final int? chosenStep;

  /// The configuration file to load, or `null` for the built-in defaults.
  final File? file;

  /// Where the configuration came from, for the banner and `config check`.
  final String source;

  /// The pub_relay home directory, or `null` when none can be determined.
  final String? home;

  /// The cache directory used when the configuration sets none: `<home>/cache`
  /// for a file in the home directory and for the built-in defaults, else
  /// `null` (the loader's default, relative to the file).
  final String? defaultCacheDirectory;

  _ConfigLookup({
    required this.steps,
    required this.chosenStep,
    required this.file,
    required this.source,
    required this.home,
    required this.defaultCacheDirectory,
  });

  /// The file `config init`, `edit` and `wizard` write: the chosen file,
  /// else `<home>/pub_relay.yaml`; `null` with no file and no home.
  String? get writeTarget =>
      file?.absolute.path ??
      (home == null ? null : p.join(home!, configFileName));
}

/// Finds the configuration file. One definition of the lookup order, used to
/// load the configuration ([_loadConfig]), to print it (`config path`), and
/// to choose the file `config init`, `edit` and `wizard` write.
///
/// Order: [explicit] (`--config`), `$PUB_RELAY_CONFIG`, `./pub_relay.yaml`,
/// then `pub_relay.yaml` in the pub_relay home directory ([pubRelayHome]:
/// `~/.pub_relay`, or `%USERPROFILE%\pub_relay` on Windows). An explicit or
/// environment path is chosen even when the file is missing (loading it then
/// reports that); the other two only when they exist. With none, the
/// built-in defaults (pub.dev only).
///
/// For a file that lives in the home directory, however it was found, and
/// for the built-in defaults, the cache defaults to `<home>/cache`: the same
/// file always uses the same cache, and a relay started from any directory
/// (e.g. by a service manager) shares it.
_ConfigLookup _lookupConfigFile(String? explicit, Map<String, String> env) {
  final home = pubRelayHome(environment: env);
  final homeCache = home == null ? null : p.join(home, homeCacheDirName);
  final fromEnv = env[configEnvVar];
  final local = File(configFileName);
  final homeConfig = home == null ? null : File(p.join(home, configFileName));
  final steps = <_LookupStep>[
    (
      label: '--config',
      path: explicit == null ? null : p.absolute(explicit),
      exists: explicit != null && File(explicit).existsSync(),
    ),
    (
      label: '\$$configEnvVar',
      path: fromEnv == null || fromEnv.isEmpty ? null : p.absolute(fromEnv),
      exists:
          fromEnv != null && fromEnv.isNotEmpty && File(fromEnv).existsSync(),
    ),
    (
      label: './$configFileName',
      path: local.absolute.path,
      exists: local.existsSync(),
    ),
    (
      label: 'default location',
      path: homeConfig?.path,
      exists: homeConfig?.existsSync() ?? false,
    ),
  ];

  /// The lookup result for [file], chosen by step [index].
  _ConfigLookup chose(int index, File file, String source) {
    final inHome =
        home != null && p.equals(p.dirname(file.absolute.path), home);
    return _ConfigLookup(
      steps: steps,
      chosenStep: index,
      file: file,
      source: source,
      home: home,
      defaultCacheDirectory: inHome ? homeCache : null,
    );
  }

  if (explicit != null) return chose(0, File(explicit), p.absolute(explicit));
  if (fromEnv != null && fromEnv.isNotEmpty) {
    return chose(
      1,
      File(fromEnv),
      '${p.absolute(fromEnv)} (from \$$configEnvVar)',
    );
  }
  if (local.existsSync()) return chose(2, local, local.absolute.path);
  if (homeConfig != null && homeConfig.existsSync()) {
    return chose(3, homeConfig, '${homeConfig.path} (default location)');
  }
  return _ConfigLookup(
    steps: steps,
    chosenStep: null,
    file: null,
    source: home == null
        ? 'none (built-in defaults)'
        : 'none (built-in defaults; create '
              '${p.join(home, configFileName)} to configure)',
    home: home,
    defaultCacheDirectory: homeCache,
  );
}

/// The "Client auth" line of [_describeConfig]: whether clients need a
/// token, and plainly when a relay others can reach is open to them (the
/// warning for `auth.required: false` on a non-local relay).
String _describeClientAuth(RelayConfig config) {
  final security = config.security;
  final tokens = '${security.tokens.length} token(s)';
  final networks = security.allowedNetworks.isEmpty
      ? ''
      : ', networks ${security.allowedNetworks.join(', ')}';
  if (security.authRequired) return 'required, $tokens$networks';
  final open = config.server.localOnly
      ? 'none (local only)'
      : 'NONE: anyone who can reach ${_reachableAt(config.server)} can use it';
  return security.tokens.isEmpty
      ? '$open$networks'
      : 'optional, $tokens; $open$networks';
}

/// The URL of the relay [config] describes, for commands that talk to it
/// (`cache warm`, `dashboard`): its public URL, else its listen address,
/// with a wildcard address replaced by this machine's loopback.
Uri _configuredRelayUrl(RelayConfig config) {
  final host = switch (config.server.host) {
    '0.0.0.0' => '127.0.0.1',
    '::' => '::1',
    final other => other,
  };
  return config.server.publicUrl ??
      Uri(scheme: 'http', host: host, port: config.server.port, path: '/');
}

/// Where clients reach [server]: its public URL, else its listen address.
/// A wildcard address is no address anyone reaches: it means every one of
/// this machine's, which is what is said.
String _reachableAt(ServerConfig server) {
  if (server.publicUrl case final Uri url) return url.toString();
  if (server.host == '0.0.0.0' || server.host == '::') {
    return 'any address of this machine on port ${server.port}';
  }
  final host = server.host.contains(':') ? '[${server.host}]' : server.host;
  return 'http://$host:${server.port}/';
}

/// Describes the configuration (shared by the startup banner and
/// `check-config`).
void _describeConfig(
  RelayConfig config,
  StringSink out, {
  required String source,
  required EnvFile? envFile,
}) {
  out.writeln('  Config:      $source');
  if (envFile != null) {
    // Names only: the values are secrets.
    final names = envFile.names;
    out.writeln(
      '  Env file:    ${envFile.path} (${names.length} variable(s)'
      '${names.isEmpty ? '' : ': ${names.join(', ')}'})',
    );
  }
  out
    ..writeln(
      // Built by hand rather than with Uri, which throws on a host it
      // cannot parse: the banner must print whatever the configuration
      // holds. An IPv6 address is bracketed, as in a URL.
      '  Listening:   http://${config.server.host.contains(':') ? '[${config.server.host}]' : config.server.host}:${config.server.port}/',
    )
    ..writeln(
      '  Public URL:  ${config.server.publicUrl ?? 'from each request\'s Host header'}'
      '${config.server.trustProxyHeaders ? ' (X-Forwarded-* trusted)' : ''}',
    )
    ..writeln('  Cache:       ${config.cache.directory}')
    ..writeln('  Client auth: ${_describeClientAuth(config)}')
    ..writeln('  Routes:');
  final width = config.routes.fold(
    0,
    (w, r) => r.prefix.length > w ? r.prefix.length : w,
  );
  String authOf(UpstreamAuth auth) => switch (auth.mode) {
    UpstreamAuthMode.none => 'anonymous',
    UpstreamAuthMode.token => 'token from ${auth.token!.source}',
    UpstreamAuthMode.passthrough => 'client token passthrough',
  };
  for (final route in config.routes.reversed) {
    var first = true;
    for (final id in route.upstreamIds) {
      final lead = first ? route.prefix.padRight(width) : ' ' * width;
      first = false;
      final upstream = config.upstreams[id];
      final view = config.gitViews[id];
      if (upstream != null) {
        out.writeln(
          '    $lead  → ${upstream.id}  ${upstream.baseUrl}  '
          '(${authOf(upstream.auth)}, metadata TTL '
          '${formatDuration(upstream.cache.metadataTtl)})',
        );
      } else if (view != null) {
        final owned = [
          ...view.packages.keys,
          ...?view.convention?.names,
        ].join(', ');
        out.writeln(
          '    $lead  → ${view.id}  git packages from "${view.sourceId}" '
          '(owns: $owned)',
        );
      }
    }
  }
  if (config.gitSources.isNotEmpty) {
    out.writeln('  Git sources (served at /git/<host>/<repository>):');
    for (final source in config.gitSources.values) {
      out.writeln(
        '    ${source.id}  ${source.baseUrl}  ${source.repositories.join(', ')}  '
        '(${authOf(source.auth)}, branch TTL ${formatDuration(source.branchTtl)}, '
        'tags: ${source.tagPolicy.name})',
      );
    }
  }
}

class _ServeCommand extends Command<int> {
  final _CliContext context;

  _ServeCommand(this.context) {
    _addConfigOptions(argParser);
    argParser.addOption(
      'log-file',
      valueHelp: 'path',
      help:
          'Append the startup banner and logs to this file instead of '
          'stdout/stderr (a file over 10 MiB is rotated to <path>.1 at '
          'startup). `service install` sets it on macOS, where launchd keeps '
          'no output.',
    );
  }

  /// A log file larger than this is rotated at startup.
  static const int _logRotateBytes = 10 * 1024 * 1024;

  /// Opens [path] for appending, rotating it to `<path>.1` first when it has
  /// grown past [_logRotateBytes]: a relay run as a service for months would
  /// otherwise grow it without bound. One generation is kept.
  static IOSink _openLogFile(String path) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    if (file.existsSync() && file.lengthSync() > _logRotateBytes) {
      file.renameSync('$path.1');
    }
    return file.openWrite(mode: FileMode.append);
  }

  @override
  String get name => 'serve';

  @override
  String get description =>
      'Run the relay server (the default command). Stop it with Ctrl+C or '
      'SIGTERM.';

  @override
  Future<int> run() async {
    // The log file is opened first, so that configuration problems land in
    // it: a service's stderr may be discarded (launchd keeps none).
    final logFilePath = argResults!['log-file'] as String?;
    IOSink? logFile;
    if (logFilePath != null && logFilePath.isNotEmpty) {
      try {
        logFile = _openLogFile(logFilePath);
      } on FileSystemException catch (e) {
        context.err.writeln('Cannot open log file $logFilePath: ${e.message}');
        return ExitCodes.config;
      }
    }
    try {
      final err = logFile ?? context.err;
      if (logFile != null) {
        final warning = _envFileWarning(context.envFile);
        if (warning != null) logFile.writeln(warning);
      }
      final loaded = _loadConfig(argResults!, context, err: err);
      if (loaded == null) {
        logFile?.writeln(
          '${DateTime.now().toUtc().toIso8601String()} pub_relay '
          '$pubRelayVersion did not start: invalid configuration (above).',
        );
        return ExitCodes.config;
      }
      return await _serve(loaded, logFile ?? context.out, err);
    } finally {
      await logFile?.close();
    }
  }

  /// Runs the server for [loaded], writing the banner to [out] and logs to
  /// [err] (both the log file, with `--log-file`).
  Future<int> _serve(
    _LoadedConfig loaded,
    StringSink out,
    StringSink err,
  ) async {
    final config = loaded.config;
    final redactor = Redactor(config.secrets);
    final logSubscription = _setUpLogging(config.logLevel, redactor, err);
    try {
      // The configuration is shown before the server starts, so a failure
      // to start (a port in use, a cache that belongs to another URL) comes
      // with the configuration that caused it.
      out.writeln('pub_relay $pubRelayVersion');
      _describeConfig(
        config,
        out,
        source: loaded.source,
        envFile: context.envFile,
      );

      // One relay per cache: the lock also tells `pub_relay cache` commands
      // that change the cache to stay away while this relay runs.
      final cacheDirectory = config.cache.directory;
      final CacheLock? cacheLock;
      try {
        cacheLock = CacheLock.tryAcquire(
          cacheDirectory,
          holder: _lockHolder(config, null),
        );
      } on FileSystemException catch (e) {
        err.writeln('Cannot start: cannot lock $cacheDirectory: ${e.message}');
        return ExitCodes.unavailable;
      }
      if (cacheLock == null) {
        err.writeln(
          'Cannot start: the cache $cacheDirectory is in use by another '
          'pub_relay (${CacheLock.describe(CacheLock.holderOf(cacheDirectory))}). '
          'A cache serves one relay at a time: stop it, or give this one '
          'another --cache-dir.',
        );
        return ExitCodes.unavailable;
      }

      final PubRelayServer server;
      try {
        server = await PubRelayServer.start(config);
      } on CacheIdentityException catch (e) {
        cacheLock.release();
        err.writeln('Cannot start: $e');
        return ExitCodes.config;
      } on SocketException catch (e) {
        cacheLock.release();
        err.writeln(_listenFailure(config, e));
        return ExitCodes.unavailable;
      } on Exception catch (e) {
        cacheLock.release();
        err.writeln('Cannot start: ${redactor.redact('$e')}');
        return ExitCodes.unavailable;
      }
      cacheLock.record(_lockHolder(config, server.port));

      // Port 0 asks for any free port: the one chosen is only known now.
      if (config.server.port == 0) {
        out.writeln('  Port:        ${server.port} (chosen at start)');
      }
      out
        ..writeln(
          '  Cached:      ${server.store.blobCount} file(s), '
          '${formatBytes(server.store.totalSize)}',
        )
        ..writeln()
        ..writeln('Point clients at it with:')
        ..writeln(
          '  export PUB_HOSTED_URL=${config.server.publicUrl?.toString().replaceFirst(RegExp(r'/$'), '') ?? server.localUrl.toString().replaceFirst(RegExp(r'/$'), '')}',
        );
      context.onServerStarted?.call(server);

      await _waitForStop(context.stopSignal);
      out.writeln('Stopping pub_relay…');
      await server.close().timeout(
        const Duration(seconds: 10),
        onTimeout: () => server.close(force: true),
      );
      cacheLock.release();
      return ExitCodes.ok;
    } finally {
      await logSubscription.cancel();
    }
  }

  /// The record a running relay leaves in its cache lock (see [CacheLock]):
  /// who to look for when the lock is found taken. [port] is the bound
  /// port once known.
  static Map<String, Object?> _lockHolder(RelayConfig config, int? port) => {
    'pid': pid,
    'url':
        'http://${config.server.host.contains(':') ? '[${config.server.host}]' : config.server.host}'
        ':${port ?? config.server.port}/',
    'version': pubRelayVersion,
    'started_at': DateTime.now().toUtc().toIso8601String(),
  };

  /// The message for a listening socket [config] could not open, with what
  /// to do about the common causes: the address is taken (often by another
  /// pub_relay, such as the installed service), or not this machine's.
  static String _listenFailure(RelayConfig config, SocketException e) {
    final address = '${config.server.host}:${config.server.port}';
    final reason = (e.osError?.message ?? e.message).replaceFirst(
      RegExp(r'\.+$'),
      '',
    );
    // EADDRINUSE (macOS 48, Linux 98, Windows 10048); within one Dart
    // process a second bind fails with its own "binding multiple times".
    final inUse =
        const {48, 98, 10048}.contains(e.osError?.errorCode) ||
        reason.toLowerCase().contains('in use') ||
        reason.contains('binding multiple times');
    return inUse
        ? 'Cannot listen on $address: $reason.\n'
              'Another program is using that port: maybe another pub_relay, '
              'or the pub_relay service (`pub_relay service status`). Stop '
              'it, or choose another port with --port or server.port.'
        : 'Cannot listen on $address: $reason.\n'
              'Check that ${config.server.host} is an address of this machine '
              '(--host or server.host), and that the port may be used.';
  }

  /// Completes on [stopSignal], or on SIGINT/SIGTERM.
  Future<void> _waitForStop(Future<void>? stopSignal) {
    if (stopSignal != null) return stopSignal;
    final stop = Completer<void>();
    final subscriptions = <StreamSubscription<ProcessSignal>>[
      ProcessSignal.sigint.watch().listen((_) {
        if (!stop.isCompleted) stop.complete();
      }),
      if (!Platform.isWindows)
        ProcessSignal.sigterm.watch().listen((_) {
          if (!stop.isCompleted) stop.complete();
        }),
    ];
    return stop.future.whenComplete(() async {
      for (final s in subscriptions) {
        await s.cancel();
      }
    });
  }
}

/// Prints log records at [level] and above to [sink], scrubbed by
/// [redactor].
StreamSubscription<LogRecord> _setUpLogging(
  Level level,
  Redactor redactor,
  StringSink sink,
) {
  hierarchicalLoggingEnabled = false;
  Logger.root.level = level;
  return Logger.root.onRecord.listen((record) {
    final time = record.time.toUtc().toIso8601String();
    final buffer = StringBuffer(
      '$time ${record.level.name.padRight(7)} ${record.loggerName}: '
      '${record.message}',
    );
    if (record.error != null) buffer.write(' (${record.error})');
    if (record.stackTrace != null && level <= Level.FINE) {
      buffer.write('\n${record.stackTrace}');
    }
    sink.writeln(redactor.redact(buffer.toString()));
  });
}

/// Options shared by commands that talk to a running relay.
void _addClientOptions(ArgParser parser) {
  parser
    ..addOption(
      'url',
      abbr: 'u',
      help:
          'Base URL of the running relay (default: \$$urlEnvVar or http://127.0.0.1:8080/).',
      valueHelp: 'url',
    )
    ..addOption(
      'timeout',
      help: 'Request timeout.',
      defaultsTo: '10s',
      valueHelp: 'duration',
    );
}

Uri? _relayUrl(ArgResults results, _CliContext context) {
  final text =
      results['url'] as String? ??
      context.environment[urlEnvVar] ??
      'http://127.0.0.1:8080/';
  final uri = Uri.tryParse(text);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    context.err.writeln('--url: "$text" is not an absolute URL');
    return null;
  }
  return uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');
}

/// GETs [url] and returns `(status, body)`.
Future<(int, String)> _get(Uri url, Duration timeout, {String? token}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final request = await client.getUrl(url).timeout(timeout);
    if (token != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    final response = await request.close().timeout(timeout);
    final body = await utf8.decoder.bind(response).join().timeout(timeout);
    return (response.statusCode, body);
  } finally {
    client.close(force: true);
  }
}

class _StatsCommand extends Command<int> {
  final _CliContext context;

  _StatsCommand(this.context) {
    _addClientOptions(argParser);
    argParser
      ..addOption(
        'token',
        help:
            'Admin token, when statistics require one (default: \$$tokenEnvVar).',
        valueHelp: 'token',
      )
      ..addFlag('json', negatable: false, help: 'Print the raw JSON.');
  }

  @override
  String get name => 'stats';

  @override
  String get description => 'Show cache statistics of a running relay.';

  @override
  Future<int> run() async {
    final base = _relayUrl(argResults!, context);
    final timeout = parseDuration(argResults!['timeout']);
    if (base == null) return ExitCodes.usage;
    if (timeout == null) {
      context.err.writeln('--timeout: invalid duration');
      return ExitCodes.usage;
    }
    final token =
        argResults!['token'] as String? ?? context.environment[tokenEnvVar];
    final int status;
    final String body;
    try {
      (status, body) = await _get(
        base.resolve('-/stats'),
        timeout,
        token: token,
      );
    } on Exception catch (e) {
      context.err.writeln('Cannot reach pub_relay at $base: $e');
      return ExitCodes.unavailable;
    }
    if (status != 200) {
      context.err.writeln(
        'pub_relay answered HTTP $status: ${_errorMessage(body)}',
      );
      return ExitCodes.failure;
    }
    final json = jsonDecode(body) as Map<String, Object?>;
    if (argResults!['json'] == true) {
      context.out.writeln(const JsonEncoder.withIndent('  ').convert(json));
      return ExitCodes.ok;
    }
    _printStats(json, context.out);
    return ExitCodes.ok;
  }
}

String _errorMessage(String body) {
  try {
    final json = jsonDecode(body);
    if (json is Map && json['error'] is Map) {
      return '${(json['error'] as Map)['message']}';
    }
  } on FormatException {
    // Not JSON.
  }
  return body.length > 200 ? '${body.substring(0, 200)}…' : body;
}

void _printStats(Map<String, Object?> json, StringSink out) {
  String percent(Object? ratio) =>
      '${((ratio as num) * 100).toStringAsFixed(1)}%';
  String bytes(Object? value) => formatBytes(value as num);

  out
    ..writeln(
      'pub_relay ${json['version']} — up ${formatDuration(Duration(seconds: json['uptime_seconds'] as int))}',
    )
    ..writeln(
      '  Requests:          ${json['total_requests']} '
      '(${json['client_errors']} client errors, ${json['server_errors']} server errors, '
      '${json['rejected_requests']} rejected)',
    )
    ..writeln(
      '  Cache hits:        ${json['cache_hits']} / misses ${json['cache_misses']} '
      '(hit ratio ${percent(json['cache_hit_ratio'])})',
    )
    ..writeln(
      '  Served:            ${bytes(json['bytes_served'])}, '
      '${bytes(json['bytes_served_from_cache'])} from cache',
    )
    ..writeln(
      '  Downloaded:        ${bytes(json['bytes_downloaded_from_upstream'])} from upstreams',
    )
    ..writeln('  Bandwidth saved:   ${bytes(json['bandwidth_saved_bytes'])}')
    ..writeln(
      '  Upstream requests: ${json['upstream_requests']} '
      '(${json['upstream_errors']} errors, avg '
      '${(json['upstream_latency'] as Map)['average_ms']}ms, max '
      '${(json['upstream_latency'] as Map)['max_ms']}ms)',
    )
    ..writeln(
      '  Failures:          ${json['download_failures']} downloads, '
      '${json['integrity_failures']} integrity, '
      '${json['corrupted_cache_entries']} corrupted cache entries repaired',
    )
    ..writeln(
      '  Cache size:        ${bytes(json['cache_size_bytes'])} in ${json['cache_entries']} files',
    );
  final upstreams = json['upstreams'] as Map<String, Object?>;
  for (final entry in upstreams.entries) {
    final s = entry.value as Map<String, Object?>;
    out
      ..writeln()
      ..writeln('  [${entry.key}]')
      ..writeln(
        '    requests ${s['requests']}, hits ${s['cache_hits']}, misses '
        '${s['cache_misses']} (${percent(s['cache_hit_ratio'])})',
      )
      ..writeln(
        '    saved ${bytes(s['bandwidth_saved_bytes'])}, downloaded '
        '${bytes(s['bytes_downloaded_from_upstream'])}, cache '
        '${bytes(s['cache_size_bytes'] ?? 0)}',
      )
      ..writeln(
        '    upstream requests ${s['upstream_requests']}, errors '
        '${s['upstream_errors']}, avg latency '
        '${(s['upstream_latency'] as Map)['average_ms']}ms',
      );
  }
}

/// The literal leading segments of a repository pattern, as an insteadOf
/// prefix: `acme/*` → `acme/`, `*` → ``, and an exact repository
/// `acme/tools` → `acme/tools.git`.
///
/// git's insteadOf matches by plain string prefix, so `…/acme/tools` would
/// also capture `…/acme/tools-extra`, which the relay then refuses. The
/// `.git` form ends at the repository name, so only URLs written with
/// `.git` are redirected for exact-repository patterns; organization
/// patterns redirect both forms.
String insteadOfPrefix(String pattern) {
  final literal = <String>[];
  for (final segment in pattern.split('/')) {
    if (segment == '*' || segment == '**') {
      return literal.isEmpty ? '' : '${literal.join('/')}/';
    }
    literal.add(segment);
  }
  return '${literal.join('/')}.git';
}

/// A command `setup-client` runs (or prints with `--dry-run`).
class _ClientSetupStep {
  final String executable;
  final List<String> args;

  /// Whether a failure only warrants a warning (e.g. unsetting a key that
  /// does not exist).
  final bool optional;

  _ClientSetupStep(this.executable, this.args, {this.optional = false});

  String get display => [
    executable,
    ...args.map((a) => RegExp(r'^[\w./:@=-]+$').hasMatch(a) ? a : "'$a'"),
  ].join(' ');
}

class _SetupClientCommand extends Command<int> {
  final _CliContext context;

  _SetupClientCommand(this.context) {
    _addClientOptions(argParser);
    argParser
      ..addOption(
        'token-env',
        help:
            'Environment variable holding the relay token. Its *name* is '
            'stored (in pub\'s token store and git\'s credential helper), so '
            'the token itself is never written to disk; the variable must be '
            'set wherever dart pub or git run.',
        defaultsTo: tokenEnvVar,
        valueHelp: 'name',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'Print the commands instead of running them.',
      )
      ..addFlag(
        'git',
        defaultsTo: true,
        help: 'Configure git (insteadOf rewrites and credentials).',
      )
      ..addFlag(
        'pub',
        defaultsTo: true,
        help: 'Configure dart pub tokens for the relay\'s hosted URLs.',
      );
  }

  @override
  String get name => 'setup-client';

  @override
  String get description =>
      'Configure this machine (e.g. a CI runner) to use a relay: dart pub '
      'tokens for its hosted URLs, and global git settings that send the '
      'relayed GitHub/GitLab repositories through it. Prints '
      'PUB_HOSTED_URL to export.';

  @override
  Future<int> run() async {
    final results = argResults!;
    final base = _relayUrl(results, context);
    final timeout = parseDuration(results['timeout']);
    if (base == null) return ExitCodes.usage;
    if (timeout == null) {
      context.err.writeln('--timeout: invalid duration');
      return ExitCodes.usage;
    }
    final tokenVariable = results['token-env'] as String;
    if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(tokenVariable)) {
      context.err.writeln(
        '--token-env: "$tokenVariable" is not a variable name',
      );
      return ExitCodes.usage;
    }
    final token = context.environment[tokenVariable];
    final hasToken = token != null && token.isNotEmpty;

    final int status;
    final String body;
    try {
      (status, body) = await _get(
        base.resolve('-/client-config'),
        timeout,
        token: hasToken ? token : null,
      );
    } on Exception catch (e) {
      context.err.writeln('Cannot reach pub_relay at $base: $e');
      return ExitCodes.unavailable;
    }
    if (status != 200) {
      context.err.writeln(
        'pub_relay answered HTTP $status: ${_errorMessage(body)}'
        '${hasToken ? '' : ' (is \$$tokenVariable set?)'}',
      );
      return ExitCodes.failure;
    }
    final json = jsonDecode(body) as Map<String, Object?>;
    final steps = <_ClientSetupStep>[];

    if (results['pub'] == true && hasToken) {
      for (final hosted
          in (json['hosted'] as List).cast<Map<String, Object?>>()) {
        steps.add(
          _ClientSetupStep('dart', [
            'pub',
            'token',
            'add',
            hosted['url'] as String,
            '--env-var',
            tokenVariable,
          ]),
        );
      }
    }

    if (results['git'] == true) {
      final relayRoot = json['relay_url'] as String;
      for (final git in (json['git'] as List).cast<Map<String, Object?>>()) {
        final relayGit = git['relay_url'] as String;
        final upstream = git['base_url'] as String;
        final host = Uri.parse(upstream).host;
        final prefixes = {
          for (final pattern in (git['repositories'] as List).cast<String>())
            insteadOfPrefix(pattern),
        };
        for (final prefix in prefixes) {
          final key = 'url.$relayGit$prefix.insteadOf';
          steps
            ..add(
              _ClientSetupStep('git', [
                'config',
                '--global',
                '--unset-all',
                key,
              ], optional: true),
            )
            ..add(
              _ClientSetupStep('git', [
                'config',
                '--global',
                '--add',
                key,
                '$upstream$prefix',
              ]),
            )
            ..add(
              // ssh-style urls (git@github.com:acme/x.git) too.
              _ClientSetupStep('git', [
                'config',
                '--global',
                '--add',
                key,
                'git@$host:$prefix',
              ]),
            );
        }
      }
      if (hasToken && (json['git'] as List).isNotEmpty) {
        // The helper reads the token from the environment when git needs
        // it; other helpers (keychains) are disabled for the relay URL so a
        // stale stored credential is never sent instead.
        final helperKey = 'credential.$relayRoot.helper';
        steps
          ..add(
            _ClientSetupStep('git', [
              'config',
              '--global',
              '--replace-all',
              helperKey,
              '',
            ]),
          )
          ..add(
            _ClientSetupStep('git', [
              'config',
              '--global',
              '--add',
              helperKey,
              '!f() { test "\$1" = get && echo username=pub-relay && '
                  'echo "password=\${$tokenVariable}"; }; f',
            ]),
          );
      }
    }

    final dryRun = results['dry-run'] == true;
    var failures = 0;
    for (final step in steps) {
      if (dryRun) {
        context.out.writeln(step.display);
        continue;
      }
      final ProcessResult result;
      try {
        result = await Process.run(
          step.executable,
          step.args,
          environment: context.environment,
          runInShell: Platform.isWindows,
        );
      } on ProcessException catch (e) {
        context.err.writeln('Cannot run ${step.executable}: ${e.message}');
        failures++;
        continue;
      }
      if (result.exitCode != 0 && !step.optional) {
        failures++;
        context.err.writeln(
          'Failed: ${step.display}\n  ${'${result.stderr}'.trim()}',
        );
      }
    }
    final hostedUrl = (json['relay_url'] as String).replaceFirst(
      RegExp(r'/$'),
      '',
    );
    context.out
      ..writeln(dryRun ? '' : 'pub_relay client setup done.')
      ..writeln('Use it for hosted packages with:')
      ..writeln('  export PUB_HOSTED_URL=$hostedUrl');
    if (!hasToken) {
      context.out.writeln(
        'No token in \$$tokenVariable: tokens and git credentials were not '
        'configured.',
      );
    }
    return failures == 0 ? ExitCodes.ok : ExitCodes.failure;
  }
}

class _HealthCommand extends Command<int> {
  final _CliContext context;

  _HealthCommand(this.context) {
    _addClientOptions(argParser);
  }

  @override
  String get name => 'health';

  @override
  String get description =>
      'Check that a running relay is healthy. Exits 0 when healthy, '
      'non-zero otherwise (usable as a container or CI health check).';

  @override
  Future<int> run() async {
    final base = _relayUrl(argResults!, context);
    final timeout = parseDuration(argResults!['timeout']);
    if (base == null) return ExitCodes.usage;
    if (timeout == null) {
      context.err.writeln('--timeout: invalid duration');
      return ExitCodes.usage;
    }
    final int status;
    final String body;
    try {
      (status, body) = await _get(base.resolve('-/health'), timeout);
    } on Exception catch (e) {
      context.err.writeln('unhealthy: cannot reach pub_relay at $base ($e)');
      return ExitCodes.unavailable;
    }
    Map<String, Object?>? json;
    try {
      json = jsonDecode(body) as Map<String, Object?>;
    } catch (_) {
      json = null;
    }
    if (status == 200 && json?['status'] == 'ok') {
      context.out.writeln('healthy: pub_relay ${json!['version']} at $base');
      return ExitCodes.ok;
    }
    context.err.writeln(
      'unhealthy: HTTP $status, status ${json?['status'] ?? 'unknown'}'
      '${json?['cache_writable'] == false ? ' (cache not writable)' : ''}',
    );
    return ExitCodes.failure;
  }
}
