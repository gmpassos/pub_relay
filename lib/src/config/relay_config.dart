/// The immutable, validated configuration model of a relay.
///
/// Instances are normally produced by `loadRelayConfig` /
/// `parseRelayConfig` (config_loader.dart), which apply defaults and report
/// validation errors; the constructors here only assert invariants.
library;

import 'dart:io' show InternetAddress;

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
  /// Address to bind (`127.0.0.1`, the default; `0.0.0.0` or `::` for
  /// every interface).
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
    this.host = '127.0.0.1',
    this.port = 8080,
    this.publicUrl,
    this.trustProxyHeaders = false,
    this.maxRequestBodyBytes = 64 * 1024,
    this.maxUrlLength = 4096,
  });

  /// Whether only this machine can use the relay: it listens on a loopback
  /// address, does not trust proxy headers, and has no public URL other
  /// than a loopback one. A reverse proxy on the same machine (which sets
  /// `trust_proxy_headers` or `public_url`) makes it reachable by others.
  ///
  /// Only a local-only relay is open by default: anything else needs a
  /// client token unless `auth.required: false` says otherwise.
  bool get localOnly =>
      isLoopbackHost(host) &&
      !trustProxyHeaders &&
      (publicUrl == null || isLoopbackHost(publicUrl!.host));
}

/// Whether [host] names this machine only: a loopback address
/// (`127.0.0.0/8`, `::1`, also bracketed) or `localhost`.
bool isLoopbackHost(String host) {
  final bare = host.startsWith('[') && host.endsWith(']')
      ? host.substring(1, host.length - 1)
      : host;
  if (bare.toLowerCase() == 'localhost') return true;
  return InternetAddress.tryParse(bare)?.isLoopback ?? false;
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

  /// For git sources: the Basic-auth user name sent with [token] (git hosts
  /// take the token as password: GitHub expects `x-access-token`, GitLab
  /// `oauth2`).
  final String username;

  const UpstreamAuth({
    this.mode = UpstreamAuthMode.none,
    this.token,
    this.authCacheTtl = const Duration(seconds: 60),
    this.username = 'x-access-token',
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
  /// (`https://pub.dev/`, `https://onepub.dev/api/your-org-id/`). Never holds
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

/// Maps a relay path prefix to one or more package sources.
@immutable
class RouteConfig {
  /// Normalized prefix: `/` for the default route, otherwise `/name/` (one or
  /// more segments, always starting and ending with `/`).
  final String prefix;

  /// Ids of the [UpstreamConfig]s / [GitViewConfig]s served under [prefix],
  /// in order. With several, every id but the last is a git view, which
  /// *owns* the package names it is configured for; any other name goes to
  /// the next id (see `RelayConfig.sourceFor`).
  final List<String> upstreamIds;

  const RouteConfig({required this.prefix, required this.upstreamIds});
}

/// What happens when an upstream git tag is moved or deleted.
enum TagPolicy {
  /// Mirror the change (as the upstream would serve it); log and count it.
  follow,

  /// Keep the first-seen commit for every tag; a deleted tag stays.
  pin,
}

/// A git hosting service (GitHub, GitLab, Gitea, …) whose repositories the
/// relay mirrors and serves over git smart-HTTP.
@immutable
class GitSourceConfig {
  /// Unique id: cache namespace, token scope and stats key.
  final String id;

  /// Base URL of the host, ending with `/` (`https://github.com/`).
  final Uri baseUrl;

  /// Allowlist of repository path patterns (`acme/*`, `acme/tools`,
  /// `group/**` for nested GitLab groups, `*` for one-level everything).
  /// Repositories matching none are refused.
  final List<String> repositories;

  /// How the relay authenticates to the host. [UpstreamAuth.username] is the
  /// Basic-auth user sent with the token (`x-access-token` for GitHub,
  /// `oauth2` for GitLab).
  final UpstreamAuth auth;

  /// How long a mirror's branches are served before revalidating upstream.
  final Duration branchTtl;

  /// How long tags are trusted for repositories whose branches are not
  /// revalidated (tags are compared on every revalidation anyway).
  final Duration tagTtl;

  final TagPolicy tagPolicy;

  /// How long past [branchTtl] a mirror may be served while the host fails.
  final Duration staleIfError;

  /// Most concurrent upstream git operations for this source.
  final int maxConcurrentFetches;

  /// Longest time one upstream git command (ls-remote, fetch) may run.
  final Duration commandTimeout;

  const GitSourceConfig({
    required this.id,
    required this.baseUrl,
    required this.repositories,
    this.auth = const UpstreamAuth(),
    this.branchTtl = const Duration(minutes: 1),
    this.tagTtl = const Duration(days: 1),
    this.tagPolicy = TagPolicy.follow,
    this.staleIfError = Duration.zero,
    this.maxConcurrentFetches = 4,
    this.commandTimeout = const Duration(minutes: 10),
  });

  /// Whether [repository] (`owner/repo`, no `.git`) is allowed.
  bool allows(String repository) => repositories.any(
    (pattern) => matchRepositoryPattern(pattern, repository),
  );

  /// The upstream clone URL of [repository].
  Uri repositoryUrl(String repository) => baseUrl.resolve('$repository.git');
}

/// Matches a repository path against a pattern of `/`-separated segments:
/// `*` matches one whole segment, `**` any number of segments (at least
/// one), anything else literally (case-insensitive, as git hosts are).
bool matchRepositoryPattern(String pattern, String repository) {
  final p = pattern.toLowerCase().split('/');
  final r = repository.toLowerCase().split('/');
  bool match(int i, int j) {
    if (i == p.length) return j == r.length;
    if (p[i] == '**') {
      for (var k = j + 1; k <= r.length; k++) {
        if (match(i + 1, k)) return true;
      }
      return false;
    }
    if (j == r.length) return false;
    return (p[i] == '*' || p[i] == r[j]) && match(i + 1, j + 1);
  }

  return match(0, 0);
}

/// Matches a package name against a glob with `*` (any characters).
bool matchNamePattern(String pattern, String name) {
  final regex = RegExp(
    '^${pattern.split('*').map(RegExp.escape).join('.*')}\$',
  );
  return regex.hasMatch(name);
}

/// Where one package of a git view lives.
@immutable
class GitPackageSpec {
  /// Repository path on the git source (`acme/acme_core`).
  final String repository;

  /// Directory of the package inside the repository (`''` for the root).
  final String path;

  /// Tag pattern containing `{{version}}`; `null` uses the view default.
  final String? tagPattern;

  /// Branches exposed as prerelease snapshots; `null` uses the view default.
  final List<String>? snapshotBranches;

  const GitPackageSpec({
    required this.repository,
    this.path = '',
    this.tagPattern,
    this.snapshotBranches,
  });
}

/// The naming convention of a git view: packages whose names match
/// [names] live in repository [repositoryTemplate] (with `{{package}}`).
@immutable
class GitConvention {
  final String repositoryTemplate;
  final List<String> names;

  const GitConvention({required this.repositoryTemplate, required this.names});
}

/// A Hosted Pub repository built from git repositories: tags (and branch
/// snapshots) become package versions.
@immutable
class GitViewConfig {
  /// Unique id (shared namespace with [UpstreamConfig.id]).
  final String id;

  /// The [GitSourceConfig.id] providing repositories and credentials.
  final String sourceId;

  /// Default tag pattern, containing `{{version}}`.
  final String tagPattern;

  /// Explicitly configured packages.
  final Map<String, GitPackageSpec> packages;

  final GitConvention? convention;

  /// Default branches exposed as prerelease snapshots.
  final List<String> snapshotBranches;

  /// How long retracted, never-downloaded snapshots stay listed.
  final Duration snapshotRetention;

  /// How long a package's version list is served before rescanning git.
  final Duration metadataTtl;

  /// Archive size limit.
  final int maxArchiveBytes;

  const GitViewConfig({
    required this.id,
    required this.sourceId,
    this.tagPattern = 'v{{version}}',
    this.packages = const {},
    this.convention,
    this.snapshotBranches = const [],
    this.snapshotRetention = const Duration(days: 30),
    this.metadataTtl = const Duration(minutes: 1),
    this.maxArchiveBytes = 512 * 1024 * 1024,
  });

  /// Whether this view is responsible for [package]: it is listed, or its
  /// name matches the convention. On merged routes, owned names are never
  /// looked up elsewhere.
  bool owns(String package) =>
      packages.containsKey(package) ||
      (convention?.names.any((p) => matchNamePattern(p, package)) ?? false);

  /// Where [package] lives, or `null` when this view does not own it.
  GitPackageSpec? specFor(String package) {
    final explicit = packages[package];
    if (explicit != null) return explicit;
    final c = convention;
    if (c == null || !c.names.any((p) => matchNamePattern(p, package))) {
      return null;
    }
    return GitPackageSpec(
      repository: c.repositoryTemplate.replaceAll('{{package}}', package),
    );
  }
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

  /// Hosted upstreams by id, in declaration order.
  final Map<String, UpstreamConfig> upstreams;

  /// Git-backed hosted views by id.
  final Map<String, GitViewConfig> gitViews;

  /// Git sources by id.
  final Map<String, GitSourceConfig> gitSources;

  /// Routes sorted longest prefix first, so the most specific one matches.
  final List<RouteConfig> routes;

  RelayConfig({
    this.server = const ServerConfig(),
    this.cache = const CacheConfig(),
    this.security = const SecurityConfig(),
    this.logLevel = Level.INFO,
    required this.upstreams,
    this.gitViews = const {},
    this.gitSources = const {},
    required List<RouteConfig> routes,
  }) : routes = List<RouteConfig>.unmodifiable(
         <RouteConfig>[...routes]
           ..sort((a, b) => b.prefix.length - a.prefix.length),
       );

  /// The id of the upstream or git view that serves [package] on [route]:
  /// the first git view that owns the name, else the route's last id when
  /// that is not a git view (a git view only serves names it owns).
  String? sourceFor(RouteConfig route, String package) {
    for (final id in route.upstreamIds) {
      final view = gitViews[id];
      if (view == null) return id;
      if (view.owns(package)) return id;
    }
    return null;
  }

  /// Every secret in the configuration, so log redaction can scrub their
  /// values wherever they appear.
  Iterable<Secret> get secrets sync* {
    for (final upstream in upstreams.values) {
      final token = upstream.auth.token;
      if (token != null) yield token;
    }
    for (final source in gitSources.values) {
      final token = source.auth.token;
      if (token != null) yield token;
    }
    for (final token in security.tokens) {
      yield token.token;
    }
  }
}
