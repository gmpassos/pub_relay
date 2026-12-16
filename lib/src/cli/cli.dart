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
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../config/config_loader.dart';
import '../config/relay_config.dart';
import '../config/units.dart';
import '../server/relay_server.dart';
import '../util/redactor.dart';
import '../util/user_home.dart';
import '../version.dart';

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

/// Runs the CLI with [args] and returns the exit code.
///
/// [out] and [err] default to stdout and stderr. [environment] defaults to
/// [Platform.environment]. [onServerStarted] lets tests reach a server
/// started by `serve`; [stopSignal] completing stops it (instead of
/// SIGINT/SIGTERM).
Future<int> runCli(
  List<String> args, {
  StringSink? out,
  StringSink? err,
  Map<String, String>? environment,
  void Function(PubRelayServer server)? onServerStarted,
  Future<void>? stopSignal,
}) async {
  final context = _CliContext(
    out: out ?? stdout,
    err: err ?? stderr,
    environment: environment ?? Platform.environment,
    onServerStarted: onServerStarted,
    stopSignal: stopSignal,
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
        ..addCommand(_CheckConfigCommand(context))
        ..addCommand(_StatsCommand(context))
        ..addCommand(_HealthCommand(context));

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

class _CliContext {
  final StringSink out;
  final StringSink err;
  final Map<String, String> environment;
  final void Function(PubRelayServer server)? onServerStarted;
  final Future<void>? stopSignal;

  _CliContext({
    required this.out,
    required this.err,
    required this.environment,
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
      help: 'Address to listen on (overrides server.host).',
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

/// A loaded configuration and a description of where it came from (shown in
/// the startup banner and by `check-config`).
typedef _LoadedConfig = ({RelayConfig config, String source});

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
_LoadedConfig? _loadConfig(ArgResults results, _CliContext context) {
  final portText = results['port'] as String?;
  final port = portText == null ? null : int.tryParse(portText);
  if (portText != null && port == null) {
    context.err.writeln('--port: "$portText" is not a number');
    return null;
  }
  final overrides = ConfigOverrides(
    host: results['host'] as String?,
    port: port,
    cacheDirectory: results['cache-dir'] as String?,
    publicUrl: results['public-url'] as String?,
    logLevel: results['log-level'] as String?,
  );
  final env = context.environment;
  final home = pubRelayHome(environment: env);
  final homeCache = home == null ? null : p.join(home, homeCacheDirName);

  /// Loads [file]; the home cache default applies when the file is in the
  /// home directory, whichever lookup step found it.
  _LoadedConfig load(File file, String source) {
    final inHome =
        home != null && p.equals(p.dirname(file.absolute.path), home);
    return (
      config: loadRelayConfig(
        file,
        overrides: overrides,
        environment: env,
        defaultCacheDirectory: inHome ? homeCache : null,
      ),
      source: source,
    );
  }

  try {
    final explicit = results['config'] as String?;
    if (explicit != null) {
      return load(File(explicit), p.absolute(explicit));
    }
    final fromEnv = env[configEnvVar];
    if (fromEnv != null && fromEnv.isNotEmpty) {
      return load(
        File(fromEnv),
        '${p.absolute(fromEnv)} (from \$$configEnvVar)',
      );
    }
    final local = File(configFileName);
    if (local.existsSync()) {
      return load(local, local.absolute.path);
    }
    if (home != null) {
      final homeConfig = File(p.join(home, configFileName));
      if (homeConfig.existsSync()) {
        return load(homeConfig, '${homeConfig.path} (default location)');
      }
    }
    return (
      config: parseRelayConfig(
        '',
        overrides: overrides,
        environment: env,
        defaultCacheDirectory: homeCache,
      ),
      source: home == null
          ? 'none (built-in defaults)'
          : 'none (built-in defaults; create '
                '${p.join(home, configFileName)} to configure)',
    );
  } on ConfigException catch (e) {
    context.err.writeln(e);
    return null;
  }
}

/// Describes the configuration (shared by the startup banner and
/// `check-config`).
void _describeConfig(
  RelayConfig config,
  StringSink out, {
  required String source,
  Uri? listening,
}) {
  final security = config.security;
  out
    ..writeln('  Config:      $source')
    ..writeln(
      '  Listening:   ${listening ?? 'http://${config.server.host}:${config.server.port}/'}',
    )
    ..writeln(
      '  Public URL:  ${config.server.publicUrl ?? 'from each request\'s Host header'}'
      '${config.server.trustProxyHeaders ? ' (X-Forwarded-* trusted)' : ''}',
    )
    ..writeln('  Cache:       ${config.cache.directory}')
    ..writeln(
      '  Client auth: ${security.authRequired ? 'required' : 'optional'}, '
      '${security.tokens.length} token(s)'
      '${security.allowedNetworks.isEmpty ? '' : ', networks ${security.allowedNetworks.join(', ')}'}',
    )
    ..writeln('  Routes:');
  final width = config.routes.fold(
    0,
    (w, r) => r.prefix.length > w ? r.prefix.length : w,
  );
  for (final route in config.routes.reversed) {
    final upstream = config.upstreams[route.upstreamId]!;
    final auth = switch (upstream.auth.mode) {
      UpstreamAuthMode.none => 'anonymous',
      UpstreamAuthMode.token => 'token from ${upstream.auth.token!.source}',
      UpstreamAuthMode.passthrough => 'client token passthrough',
    };
    out.writeln(
      '    ${route.prefix.padRight(width)}  → ${upstream.id}  '
      '${upstream.baseUrl}  ($auth, metadata TTL '
      '${formatDuration(upstream.cache.metadataTtl)})',
    );
  }
}

class _ServeCommand extends Command<int> {
  final _CliContext context;

  _ServeCommand(this.context) {
    _addConfigOptions(argParser);
  }

  @override
  String get name => 'serve';

  @override
  String get description =>
      'Run the relay server (the default command). Stop it with Ctrl+C or '
      'SIGTERM.';

  @override
  Future<int> run() async {
    final loaded = _loadConfig(argResults!, context);
    if (loaded == null) return ExitCodes.config;
    final config = loaded.config;

    final redactor = Redactor(config.secrets);
    final logSubscription = _setUpLogging(
      config.logLevel,
      redactor,
      context.err,
    );
    try {
      final PubRelayServer server;
      try {
        server = await PubRelayServer.start(config);
      } on CacheIdentityException catch (e) {
        context.err.writeln('Cannot start: $e');
        return ExitCodes.config;
      } on SocketException catch (e) {
        context.err.writeln(
          'Cannot listen on ${config.server.host}:${config.server.port}: '
          '${e.osError?.message ?? e.message}',
        );
        return ExitCodes.unavailable;
      } on Exception catch (e) {
        context.err.writeln('Cannot start: ${redactor.redact('$e')}');
        return ExitCodes.unavailable;
      }

      final out = context.out;
      final listening = Uri(
        scheme: 'http',
        host: config.server.host,
        port: server.port,
        path: '/',
      );
      out.writeln('pub_relay $pubRelayVersion');
      _describeConfig(config, out, source: loaded.source, listening: listening);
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
      return ExitCodes.ok;
    } finally {
      await logSubscription.cancel();
    }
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

class _CheckConfigCommand extends Command<int> {
  final _CliContext context;

  _CheckConfigCommand(this.context) {
    _addConfigOptions(argParser);
  }

  @override
  String get name => 'check-config';

  @override
  String get description =>
      'Validate the configuration (including that token environment '
      'variables and files are present) and print a summary.';

  @override
  Future<int> run() async {
    final loaded = _loadConfig(argResults!, context);
    if (loaded == null) return ExitCodes.config;
    context.out.writeln('Configuration is valid.');
    _describeConfig(loaded.config, context.out, source: loaded.source);
    return ExitCodes.ok;
  }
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
