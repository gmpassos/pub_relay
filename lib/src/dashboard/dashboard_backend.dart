/// What the dashboard ([DashboardApp]) reads and does, behind an interface:
/// the CLI provides the real one, tests a scripted fake.
library;

import '../cache/cache_admin.dart';
import 'config_session.dart';

/// The running relay, as `/-/health` and `/-/stats` describe it.
class RelaySnapshot {
  /// The `/-/health` body, or `null` when the relay could not be reached.
  final Map<String, Object?>? health;

  /// The `/-/stats` body, or `null` when unavailable (see [statsError]).
  final Map<String, Object?>? stats;

  /// Why the relay could not be reached, or `null`.
  final String? error;

  /// Why statistics are missing while health is not (e.g. they need an
  /// admin token), or `null`.
  final String? statsError;

  /// When this was fetched.
  final DateTime fetchedAt;

  const RelaySnapshot({
    this.health,
    this.stats,
    this.error,
    this.statsError,
    required this.fetchedAt,
  });

  /// Whether the relay answered.
  bool get reachable => health != null;
}

/// The output of a pub_relay command run by the dashboard.
typedef CommandOutput = ({int code, String out, String err});

/// The local cache, as `pub_relay cache info` reads it.
class CacheOverview {
  /// The cache directory.
  final String root;

  /// One summary per cached upstream.
  final List<UpstreamCacheSummary> upstreams;

  const CacheOverview(this.root, this.upstreams);
}

/// The dashboard's capabilities.
abstract interface class DashboardBackend {
  /// The relay the Relay tab watches.
  Uri get relayUrl;

  /// The configuration file in use, passed to commands as `--config`;
  /// `null` for the built-in defaults (no file).
  String? get configPath;

  /// The file the wizard and the editor write: [configPath], else where the
  /// default configuration would be created; `null` with nowhere to create
  /// one.
  String? get editTarget;

  /// Fetches the relay's health and statistics.
  Future<RelaySnapshot> relayStatus();

  /// Reads the local cache; throws when it cannot be opened.
  Future<CacheOverview> cacheOverview();

  /// The cached archives of [upstream].
  Future<List<CachedArchiveFile>> archives(String upstream);

  /// Runs `pub_relay [args]` in-process and captures its output (cache and
  /// service actions, `config check`).
  Future<CommandOutput> run(List<String> args);

  /// The last lines of the service's log, or lines saying where it is.
  Future<List<String>> serviceLog();

  /// Opens the configuration for the wizard, or throws with the reason.
  ConfigSession openConfig();

  /// Opens the configuration in the user's editor. The dashboard has
  /// released the terminal for it. Returns the editor's exit code; throws
  /// when the editor cannot be started.
  Future<int> editConfig();
}
