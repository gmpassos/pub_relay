/// The immutable, validated configuration model of a relay.
///
/// Instances are normally produced by `loadRelayConfig` /
/// `parseRelayConfig` (config_loader.dart), which apply defaults and report
/// validation errors; the constructors here only assert invariants.
library;

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';

import '../util/ip_network.dart';

/// A credential loaded from the configuration. [toString] never reveals the
/// value, so a secret that ends up in a log line or error message by mistake
/// prints as `***`.
@immutable
class Secret {
  /// The credential itself.
  final String value;

  /// Where the value came from (`env:ONEPUB_TOKEN`, `file:/run/token`,
  /// `inline`), for diagnostics.
  final String source;

  const Secret(this.value, {required this.source});

  @override
  String toString() => '*** ($source)';
}

/// HTTP listener settings.
@immutable
class ServerConfig {
  /// Address to bind (`0.0.0.0`, `127.0.0.1`, `::`).
  final String host;

  /// Port to bind; `0` picks a free port (tests).
  final int port;

  /// Externally visible base URL of the relay, used when rewriting archive
  /// URLs. When `null` it is derived from each request's `Host` header.
  final Uri? publicUrl;

  /// Whether `X-Forwarded-Proto`/`X-Forwarded-Host`/`X-Forwarded-For` are
  /// trusted. Enable only behind a reverse proxy that sets them.
  final bool trustProxyHeaders;

  /// Largest request body accepted. The relay is read-only, so bodies are
  /// never needed; the limit only bounds what a client can make it read.
  final int maxRequestBodyBytes;

  /// Longest request URI accepted.
  final int maxUrlLength;

  const ServerConfig({
    this.host = '0.0.0.0',
    this.port = 8080,
    this.publicUrl,
    this.trustProxyHeaders = false,
    this.maxRequestBodyBytes = 64 * 1024,
    this.maxUrlLength = 4096,
  });
}

/// Freshness and size limits for one upstream's cache entries.
@immutable
class CachePolicy {
  /// How long fetched package metadata is served without asking upstream.
  final Duration metadataTtl;

  /// How long an upstream 404 for a package is remembered.
  final Duration negativeTtl;

  /// How long past its TTL metadata may still be served when the upstream is
  /// failing. `Duration.zero` (the default) never serves expired metadata.
  final Duration staleIfError;

  /// Re-hash cached archives before serving them, so on-disk corruption is
  /// detected and repaired instead of being sent to clients.
  final bool verifyOnRead;

  /// Largest archive the relay downloads.
  final int maxArchiveBytes;

  /// Largest metadata document the relay downloads.
  final int maxMetadataBytes;

  const CachePolicy({
    this.metadataTtl = const Duration(minutes: 10),
    this.negativeTtl = const Duration(minutes: 1),
    this.staleIfError = Duration.zero,
    this.verifyOnRead = true,
    this.maxArchiveBytes = 512 * 1024 * 1024,
    this.maxMetadataBytes = 64 * 1024 * 1024,
  });
}

/// Cache storage settings shared by every upstream.
@immutable
class CacheConfig {
  /// Root directory of the persistent cache.
  final String directory;

  /// Defaults applied to upstreams that do not override them.
  final CachePolicy defaults;

  const CacheConfig({
    this.directory = '.pub_relay_cache',
    this.defaults = const CachePolicy(),
  });
}

/// How the relay authenticates to an upstream.
enum UpstreamAuthMode {
  /// Anonymous requests (pub.dev).
  none,

  /// A bearer token held by the relay (`token_env`/`token_file`). Every
  /// client allowed to use the route shares the relay's access.
  token,

  /// The client's own `Authorization` header is forwarded. Access to cached
  /// content is re-authorized upstream for each credential.
  passthrough,
}

/// Upstream authentication settings.
@immutable
class UpstreamAuth {
  final UpstreamAuthMode mode;

  /// The relay-held token, for [UpstreamAuthMode.token].
  final Secret? token;

  /// For [UpstreamAuthMode.passthrough]: how long a successful upstream
  /// authorization of one credential for one package is reused before the
  /// upstream is asked again.
  final Duration authCacheTtl;

  const UpstreamAuth({
    this.mode = UpstreamAuthMode.none,
    this.token,
    this.authCacheTtl = const Duration(seconds: 60),
  }) : assert(mode != UpstreamAuthMode.token || token != null);
}

/// Retry behaviour for failed upstream requests.
@immutable
class RetryPolicy {
  /// Total attempts, including the first one (`1` disables retries).
  final int maxAttempts;

  /// Delay before the first retry; doubled for each further retry.
  final Duration initialDelay;

  /// Upper bound of a single backoff delay.
  final Duration maxDelay;

  const RetryPolicy({
    this.maxAttempts = 3,
    this.initialDelay = const Duration(milliseconds: 200),
    this.maxDelay = const Duration(seconds: 5),
  });
}

/// Upstream network timeouts.
@immutable
class UpstreamTimeouts {
  /// Time allowed to open a TCP/TLS connection.
  final Duration connect;

  /// Time allowed for the response headers to arrive.
  final Duration response;

  /// Longest pause allowed between two body chunks (a stalled download is
  /// aborted after this).
  final Duration idle;

  const UpstreamTimeouts({
    this.connect = const Duration(seconds: 10),
    this.response = const Duration(seconds: 30),
    this.idle = const Duration(seconds: 30),
  });
}

/// One upstream Hosted Pub repository.
@immutable
class UpstreamConfig {
  /// Unique, filesystem-safe identifier; also the cache namespace.
  final String id;

  /// Hosted URL of the repository, normalized to end with `/`
  /// (`https://pub.dev/`, `https://onepub.dev/api/soaddavuhn/`). Never holds
  /// credentials: the loader rejects URLs with user info.
  final Uri baseUrl;

  /// Hosts the relay may contact for this upstream: the base URL host plus
  /// any archive/redirect hosts (e.g. `storage.googleapis.com`).
  final Set<String> allowedHosts;

  final UpstreamAuth auth;
  final CachePolicy cache;
  final UpstreamTimeouts timeouts;
  final RetryPolicy retry;

  /// Most concurrent connections the relay opens to this upstream.
  final int maxConnections;

  const UpstreamConfig({
    required this.id,
    required this.baseUrl,
    required this.allowedHosts,
    this.auth = const UpstreamAuth(),
    this.cache = const CachePolicy(),
    this.timeouts = const UpstreamTimeouts(),
    this.retry = const RetryPolicy(),
    this.maxConnections = 16,
  });
}

/// Maps a relay path prefix to an upstream.
@immutable
class RouteConfig {
  /// Normalized prefix: `/` for the default route, otherwise `/name/` (one or
  /// more segments, always starting and ending with `/`).
  final String prefix;

  /// The [UpstreamConfig.id] served under [prefix].
  final String upstreamId;

  const RouteConfig({required this.prefix, required this.upstreamId});
}

/// A bearer token accepted by the relay itself.
@immutable
class ClientToken {
  /// Label used in logs (never the token value).
  final String name;

  final Secret token;

  /// Upstream ids this token may use; `null` means all of them.
  final Set<String>? upstreams;

  /// Whether the token may read `/-/stats` and `/-/metrics` when those
  /// require admin access.
  final bool admin;

  const ClientToken({
    required this.name,
    required this.token,
    this.upstreams,
    this.admin = false,
  });

  /// Whether this token grants access to [upstreamId].
  bool allows(String upstreamId) =>
      upstreams == null || upstreams!.contains(upstreamId);
}

/// Access control for the relay.
@immutable
class SecurityConfig {
  /// Whether clients must present one of [tokens] (on routes whose upstream
  /// is not in passthrough mode, where the upstream decides instead).
  final bool authRequired;

  final List<ClientToken> tokens;

  /// Client networks allowed to connect; empty allows everyone.
  final List<IpNetwork> allowedNetworks;

  /// Whether `/-/stats` and `/-/metrics` need an admin token. `/-/health`
  /// is always open so load balancers can probe it.
  final bool statsRequireAdmin;

  const SecurityConfig({
    this.authRequired = false,
    this.tokens = const [],
    this.allowedNetworks = const [],
    this.statsRequireAdmin = false,
  });
}

/// The complete relay configuration.
@immutable
class RelayConfig {
  final ServerConfig server;
  final CacheConfig cache;
  final SecurityConfig security;
  final Level logLevel;

  /// Upstreams by id, in declaration order.
  final Map<String, UpstreamConfig> upstreams;

  /// Routes sorted longest prefix first, so the most specific one matches.
  final List<RouteConfig> routes;

  RelayConfig({
    this.server = const ServerConfig(),
    this.cache = const CacheConfig(),
    this.security = const SecurityConfig(),
    this.logLevel = Level.INFO,
    required this.upstreams,
    required List<RouteConfig> routes,
  }) : routes = List<RouteConfig>.unmodifiable(
         <RouteConfig>[...routes]
           ..sort((a, b) => b.prefix.length - a.prefix.length),
       );

  /// Every secret in the configuration, so log redaction can scrub their
  /// values wherever they appear.
  Iterable<Secret> get secrets sync* {
    for (final upstream in upstreams.values) {
      final token = upstream.auth.token;
      if (token != null) yield token;
    }
    for (final token in security.tokens) {
      yield token.token;
    }
  }
}
