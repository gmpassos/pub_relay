/// The relay HTTP server: routing, access control and the Pub API handlers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../cache/archive_cache.dart';
import '../cache/blob_store.dart';
import '../cache/cache_layout.dart';
import '../cache/file_system_blob_store.dart';
import '../cache/metadata_cache.dart';
import '../config/relay_config.dart';
import '../git/git_http_handler.dart';
import '../git/git_package_view.dart';
import '../git/git_runner.dart';
import '../git/mirror_manager.dart';
import '../pub/media_types.dart';
import '../pub/package_listing.dart';
import '../pub/pub_paths.dart';
import '../stats/prometheus_format.dart';
import '../stats/relay_stats.dart';
import '../upstream/upstream_client.dart';
import '../util/redactor.dart';
import '../version.dart';
import 'client_auth.dart';
import 'public_url.dart';
import 'pub_responses.dart';

final Logger _log = Logger('pub_relay.server');

/// The cache directory holds data of a different repository under an
/// upstream id (the id was reused for another URL).
class CacheIdentityException implements Exception {
  final String message;
  CacheIdentityException(this.message);

  @override
  String toString() => message;
}

/// Everything the relay keeps for one upstream.
class _Upstream {
  final UpstreamConfig config;
  final UpstreamClient client;
  final MetadataCache metadata;
  final ArchiveCache archives;
  final UpstreamStats stats;

  _Upstream(this.config, this.client, this.metadata, this.archives, this.stats);

  bool get isPassthrough => config.auth.mode == UpstreamAuthMode.passthrough;
}

/// A running pub_relay server.
class PubRelayServer {
  final RelayConfig config;
  final RelayStats stats;
  final BlobStore store;
  final HttpServer _server;
  final Map<String, _Upstream> _upstreams;
  final ClientAuthenticator _auth;
  final Redactor redactor;

  /// Passthrough authorizations: `upstream|credential hash|package` mapped
  /// to the time the upstream last accepted that credential for that
  /// package. An archive request for a cached archive is allowed without a
  /// new upstream check while the entry is younger than the upstream's
  /// `auth_cache_ttl`. In memory only, never persisted.
  final Map<String, DateTime> _passthroughAuthCache = {};

  final Completer<void> _done = Completer();

  /// Git-backed hosted views, by id.
  final Map<String, GitPackageView> _views;

  /// Serves `/git/…` when git sources are configured.
  final GitHttpHandler? _git;

  /// The git runner, when git sources are configured (for health).
  final GitRunner? gitRunner;

  /// Mirrors of git sources, when configured (for stats).
  final MirrorManager? _mirrors;

  PubRelayServer._(
    this.config,
    this.stats,
    this.store,
    this._server,
    this._upstreams,
    this._auth,
    this.redactor,
    this._views,
    this._git,
    this.gitRunner,
    this._mirrors,
  );

  /// Directory (inside the cache directory) holding git mirrors. Its name
  /// starts with "." so the blob store never treats it as cache entries.
  static String gitMirrorsDirectory(RelayConfig config) =>
      p.join(config.cache.directory, '.git-mirrors');

  /// Opens the cache and binds the server.
  ///
  /// [store] defaults to a [FileSystemBlobStore] at `cache.directory`.
  /// Throws [CacheIdentityException] when the cache holds another
  /// repository under one of the configured upstream ids.
  static Future<PubRelayServer> start(
    RelayConfig config, {
    BlobStore? store,
  }) async {
    // The configuration loader refuses a reachable relay without tokens;
    // one built in code (or opted out with `auth.required: false`) that is
    // open to others is at least said out loud.
    if (!config.security.authRequired && !config.server.localOnly) {
      _log.warning(
        'Client auth is off on ${config.server.host}:${config.server.port}'
        '${config.server.publicUrl == null ? '' : ' (${config.server.publicUrl})'}'
        ': anyone who can reach this relay can use it, including its '
        'token-mode upstreams.',
      );
    }
    final blobStore = store ?? FileSystemBlobStore(config.cache.directory);
    await blobStore.open();
    await _checkFingerprints(config, blobStore);

    final stats = RelayStats(
      config.upstreams.keys,
      gitViewIds: config.gitViews.keys,
      gitSourceIds: config.gitSources.keys,
    );

    // Git sources need the git executable; fail at startup, not on the
    // first request, when it is missing.
    GitRunner? gitRunner;
    MirrorManager? mirrors;
    GitHttpHandler? gitHandler;
    final auth = ClientAuthenticator(config.security);
    final views = <String, GitPackageView>{};
    if (config.gitSources.isNotEmpty) {
      final mirrorsRoot = gitMirrorsDirectory(config);
      gitRunner = await GitRunner.detect(
        homeDirectory: p.join(mirrorsRoot, '.home'),
      );
      mirrors = MirrorManager(
        git: gitRunner,
        root: mirrorsRoot,
        sources: config.gitSources,
        stats: stats.gitSources,
      );
      gitHandler = GitHttpHandler(
        git: gitRunner,
        mirrors: mirrors,
        sources: config.gitSources.values.toList(),
        stats: stats.gitSources,
        authorize: (request, source) =>
            _authorizeGit(auth, request, source, stats),
      );
      for (final view in config.gitViews.values) {
        views[view.id] = GitPackageView(
          config: view,
          source: config.gitSources[view.sourceId]!,
          mirrors: mirrors,
          git: gitRunner,
          store: blobStore,
          stats: stats.upstream(view.id),
          viewStats: stats.gitViews[view.id]!,
        );
      }
    }

    final upstreams = <String, _Upstream>{};
    for (final upstream in config.upstreams.values) {
      final upstreamStats = stats.upstream(upstream.id);
      final client = UpstreamClient(upstream, upstreamStats);
      upstreams[upstream.id] = _Upstream(
        upstream,
        client,
        MetadataCache(upstream, blobStore, client, upstreamStats),
        ArchiveCache(upstream, blobStore, client, upstreamStats),
        upstreamStats,
      );
    }

    final server = await HttpServer.bind(
      config.server.host,
      config.server.port,
    );
    server
      ..autoCompress = false
      ..idleTimeout = const Duration(seconds: 120)
      ..serverHeader = 'pub_relay/$pubRelayVersion';
    final relay = PubRelayServer._(
      config,
      stats,
      blobStore,
      server,
      upstreams,
      auth,
      Redactor(config.secrets),
      views,
      gitHandler,
      gitRunner,
      mirrors,
    );
    server.listen(
      relay._handle,
      onDone: () {
        if (!relay._done.isCompleted) relay._done.complete();
      },
    );
    return relay;
  }

  /// Records each upstream's base URL in the cache, and refuses to start
  /// when a recorded URL differs from the configured one: entries cached
  /// for one repository must never be served as another's.
  static Future<void> _checkFingerprints(
    RelayConfig config,
    BlobStore store,
  ) async {
    // Identity of every cache namespace: an upstream's URL, a git source's
    // base URL, and for a git view the URL of the git source it reads.
    final identities = <({String id, String url})>[
      for (final u in config.upstreams.values)
        (id: u.id, url: u.baseUrl.toString()),
      for (final s in config.gitSources.values)
        (id: s.id, url: 'git:${s.baseUrl}'),
      for (final v in config.gitViews.values)
        (id: v.id, url: 'git-view:${config.gitSources[v.sourceId]!.baseUrl}'),
    ];
    for (final upstream in identities) {
      final key = fingerprintKey(upstream.id);
      final url = upstream.url;
      final existing = await store.readAll(key);
      if (existing != null) {
        Object? recorded;
        try {
          recorded = (jsonDecode(utf8.decode(existing)) as Map)['url'];
        } catch (_) {
          recorded = null;
        }
        if (recorded == url) continue;
        if (recorded != null) {
          throw CacheIdentityException(
            'The cache for upstream "${upstream.id}" was filled from '
            '$recorded, but the configuration now points it at $url. Give '
            'this upstream a new id, or delete the directory '
            '"${upstream.id}" inside the cache directory.',
          );
        }
      }
      await writeBlob(
        store,
        key,
        utf8.encode(jsonEncode({'id': upstream.id, 'url': url})),
      );
    }
  }

  /// The port the server listens on.
  int get port => _server.port;

  /// The address the server listens on.
  InternetAddress get address => _server.address;

  /// A URL to reach the server locally (`http://127.0.0.1:<port>/` when
  /// bound to all interfaces).
  Uri get localUrl {
    final address = _server.address;
    final String host;
    if (address.address == '0.0.0.0' || address.address == '::') {
      host = '127.0.0.1';
    } else if (address.type == InternetAddressType.IPv6) {
      host = '[${address.address}]';
    } else {
      host = address.address;
    }
    return Uri.parse('http://$host:$port/');
  }

  /// Completes when the server stopped listening.
  Future<void> get done => _done.future;

  /// Stops the server. With [force], open connections are dropped;
  /// otherwise in-flight requests finish first.
  Future<void> close({bool force = false}) async {
    await _server.close(force: force);
    for (final upstream in _upstreams.values) {
      upstream.client.close(force: force);
    }
    // Git requests may still run git (e.g. recording served commits after
    // the response); let them finish so no process outlives the relay.
    await _git?.idle().timeout(
      const Duration(seconds: 30),
      onTimeout: () => <void>[],
    );
    if (!_done.isCompleted) _done.complete();
  }

  // --------------------------------------------------------------- dispatch

  Future<void> _handle(HttpRequest request) async {
    final started = Stopwatch()..start();
    stats.totalRequests++;
    String outcome = '';
    try {
      outcome = await _dispatch(request);
    } catch (e, st) {
      _log.severe(
        'Unhandled error for ${request.method} ${request.uri.path}: '
        '${redactor.redact('$e')}',
        null,
        st,
      );
      try {
        await writeError(
          request,
          HttpStatus.internalServerError,
          'InternalError',
          'pub_relay hit an internal error',
        );
      } catch (_) {
        // Headers already sent: the connection is dropped below.
      }
    }
    final status = request.response.statusCode;
    if (status >= 500) {
      stats.serverErrors++;
    } else if (status >= 400) {
      stats.clientErrors++;
    }
    if (_log.isLoggable(Level.FINE)) {
      _log.fine(
        '${request.method} ${request.uri.path} $status '
        '${outcome.isEmpty ? '' : '$outcome '}'
        '${started.elapsedMilliseconds}ms',
      );
    }
  }

  /// Handles [request]; returns a short cache outcome label for the access
  /// log (`HIT`, `MISS`, ...) or an empty string.
  Future<String> _dispatch(HttpRequest request) async {
    final server = config.server;

    final allowedNetworks = config.security.allowedNetworks;
    if (allowedNetworks.isNotEmpty) {
      final address = clientAddress(request, server);
      if (address == null || !allowedNetworks.any((n) => n.contains(address))) {
        stats.rejectedRequests++;
        await writeError(
          request,
          HttpStatus.forbidden,
          'Forbidden',
          'your network is not allowed to use this pub_relay',
        );
        return '';
      }
    }

    if (request.uri.toString().length > server.maxUrlLength) {
      await writeError(
        request,
        HttpStatus.requestUriTooLong,
        'UriTooLong',
        'request URI too long',
      );
      return '';
    }

    final path = request.uri.path;
    // Git requests carry bodies (upload-pack negotiation): the git handler
    // reads them itself, with its own limit.
    final git = _git;
    if (git != null && path.startsWith(gitPathPrefix)) {
      return git.handle(request);
    }

    if (!await _consumeBody(request)) return '';

    if (path.startsWith('/-/')) return _handleAdmin(request, path);

    final route = config.routes.firstWhere(
      (r) => path.startsWith(r.prefix),
      orElse: () => config.routes.last,
    );
    if (!path.startsWith(route.prefix)) {
      await _notFound(request);
      return '';
    }

    // Decoded segments after the route prefix. Prefixes contain no
    // characters that need encoding, so the prefix's segment count can be
    // skipped directly. Decoding turns `%2F` into a "/" inside a segment,
    // which parsePubRequest rejects.
    final prefixSegments = route.prefix
        .split('/')
        .where((s) => s.isNotEmpty)
        .length;
    final List<String> segments;
    try {
      segments = request.uri.pathSegments.skip(prefixSegments).toList();
    } on FormatException {
      await writeError(
        request,
        HttpStatus.badRequest,
        'BadRequest',
        'malformed path',
      );
      return '';
    }
    final pubRequest = parsePubRequest(segments);
    if (pubRequest == null) {
      await _notFound(request);
      return '';
    }

    if (pubRequest is UnsupportedPubRequest) {
      await writeError(
        request,
        HttpStatus.methodNotAllowed,
        'NotSupported',
        pubRequest.reason,
        extraHeaders: const {HttpHeaders.allowHeader: 'GET, HEAD'},
      );
      return '';
    }
    if (request.method != 'GET' && request.method != 'HEAD') {
      await writeError(
        request,
        HttpStatus.methodNotAllowed,
        'MethodNotAllowed',
        'pub_relay is read-only',
        extraHeaders: const {HttpHeaders.allowHeader: 'GET, HEAD'},
      );
      return '';
    }
    if (pubRequest is InvalidPubRequest) {
      await writeError(
        request,
        HttpStatus.badRequest,
        'InvalidInput',
        pubRequest.reason,
      );
      return '';
    }

    // Which source serves this package on this route: a git view that owns
    // the name, else the route's hosted upstream.
    final package = switch (pubRequest) {
      PackageListingRequest(:final package) ||
      VersionInfoRequest(:final package) ||
      AdvisoriesRequest(:final package) ||
      ArchiveRequest(:final package) => package,
      UnsupportedPubRequest() ||
      InvalidPubRequest() => throw StateError('handled above'),
    };
    final sourceId = config.sourceFor(route, package);
    if (sourceId == null) {
      await _notFound(request, 'package "$package" not found');
      return '';
    }
    final view = _views[sourceId];
    if (view != null) {
      return _serveGitView(request, view, route, pubRequest);
    }
    final upstream = _upstreams[sourceId]!;

    upstream.stats.requests++;

    // Relay credentials. On a passthrough route the client's Authorization
    // header belongs to the upstream, which authorizes instead.
    String? forwardedAuthorization;
    if (upstream.isPassthrough) {
      forwardedAuthorization = request.headers.value(
        HttpHeaders.authorizationHeader,
      );
    } else {
      final auth = _auth.authorizeUpstream(request, upstream.config.id);
      if (!await _enforce(request, auth)) return '';
    }

    final routeBase = routeBaseUrl(
      publicBaseUrl(request, server, port),
      route.prefix,
    );
    try {
      return switch (pubRequest) {
        PackageListingRequest(:final package) => await _serveListing(
          request,
          upstream,
          package,
          routeBase,
          forwardedAuthorization,
        ),
        VersionInfoRequest(:final package, :final version) =>
          await _serveVersion(
            request,
            upstream,
            package,
            version,
            routeBase,
            forwardedAuthorization,
          ),
        AdvisoriesRequest(:final package) => await _serveAdvisories(
          request,
          upstream,
          package,
          forwardedAuthorization,
        ),
        ArchiveRequest(:final package, :final version) => await _serveArchive(
          request,
          upstream,
          package,
          version,
          forwardedAuthorization,
        ),
        UnsupportedPubRequest() ||
        InvalidPubRequest() => throw StateError('handled above'),
      };
    } on UpstreamAccessDenied catch (e) {
      return _upstreamDenied(request, upstream, e);
    } on ArchiveNotFound catch (e) {
      await _notFound(
        request,
        'version ${e.version} of package ${e.package} not found',
      );
      return '';
    } on UpstreamException catch (e) {
      return _upstreamFailed(request, upstream, e);
    } on BlobStoreException catch (e) {
      _log.severe('Cache storage failure: ${redactor.redact('$e')}');
      await writeError(
        request,
        HttpStatus.serviceUnavailable,
        'StorageError',
        'pub_relay cannot use its cache storage right now',
        extraHeaders: const {HttpHeaders.retryAfterHeader: '30'},
      );
      return '';
    }
  }

  /// Reads (and discards) any request body, enforcing the size limit.
  /// Returns `false` when the request was rejected.
  Future<bool> _consumeBody(HttpRequest request) async {
    final limit = config.server.maxRequestBodyBytes;
    if (request.contentLength > limit) {
      await _rejectBodyTooLarge(request);
      return false;
    }
    var received = 0;
    var tooLarge = false;
    await for (final chunk in request) {
      received += chunk.length;
      if (received > limit) {
        tooLarge = true;
        break;
      }
    }
    if (tooLarge) {
      await _rejectBodyTooLarge(request);
      return false;
    }
    return true;
  }

  Future<void> _rejectBodyTooLarge(HttpRequest request) async {
    request.response.persistentConnection = false;
    await writeError(
      request,
      HttpStatus.requestEntityTooLarge,
      'PayloadTooLarge',
      'request body exceeds ${config.server.maxRequestBodyBytes} bytes',
    );
  }

  Future<bool> _enforce(HttpRequest request, ClientAuthResult result) async {
    switch (result) {
      case ClientAuthorized():
        return true;
      case ClientUnauthenticated(:final message):
        stats.rejectedRequests++;
        await writeError(
          request,
          HttpStatus.unauthorized,
          'MissingAuthentication',
          message,
        );
        return false;
      case ClientForbidden(:final message):
        stats.rejectedRequests++;
        await writeError(
          request,
          HttpStatus.forbidden,
          'InsufficientPermissions',
          message,
        );
        return false;
    }
  }

  Future<void> _notFound(HttpRequest request, [String message = 'not found']) =>
      writeError(request, HttpStatus.notFound, 'NotFound', message);

  // --------------------------------------------------------------- handlers

  Future<String> _serveListing(
    HttpRequest request,
    _Upstream upstream,
    String package,
    Uri routeBase,
    String? forwardedAuthorization,
  ) async {
    final result = await upstream.metadata.listing(
      package,
      revalidate: upstream.isPassthrough,
      clientAuthorization: forwardedAuthorization,
    );
    if (!result.found) {
      await _notFound(request, 'package "$package" not found');
      return _label(result.outcome);
    }
    if (upstream.isPassthrough) {
      _rememberPassthrough(upstream, forwardedAuthorization, package);
    }
    final archiveHashes = await upstream.archives.rebuiltHashes(package);
    await _sendMetadata(
      request,
      upstream,
      result,
      result.listing!.rewritten(routeBase, archiveHashes: archiveHashes),
      routeBase,
      archiveHashes: archiveHashes,
    );
    return _label(result.outcome);
  }

  Future<String> _serveVersion(
    HttpRequest request,
    _Upstream upstream,
    String package,
    String version,
    Uri routeBase,
    String? forwardedAuthorization,
  ) async {
    var result = await upstream.metadata.listing(
      package,
      revalidate: upstream.isPassthrough,
      clientAuthorization: forwardedAuthorization,
    );
    final archiveHashes = await upstream.archives.rebuiltHashes(package);
    var entry = result.found
        ? result.listing!.rewrittenVersion(
            version,
            routeBase,
            archiveHashes: archiveHashes,
          )
        : null;
    if (entry == null && result.outcome == CacheOutcome.hit) {
      // Possibly published after the listing was cached: check upstream.
      // (Not recorded: this request was already counted.)
      result = await upstream.metadata.listing(
        package,
        revalidate: true,
        clientAuthorization: forwardedAuthorization,
        record: false,
      );
      entry = result.found
          ? result.listing!.rewrittenVersion(
              version,
              routeBase,
              archiveHashes: archiveHashes,
            )
          : null;
    }
    if (entry == null) {
      await _notFound(
        request,
        'version $version of package "$package" not found',
      );
      return _label(result.outcome);
    }
    if (upstream.isPassthrough) {
      _rememberPassthrough(upstream, forwardedAuthorization, package);
    }
    await _sendMetadata(
      request,
      upstream,
      result,
      entry,
      routeBase,
      version: version,
      archiveHashes: archiveHashes,
    );
    return _label(result.outcome);
  }

  Future<String> _serveAdvisories(
    HttpRequest request,
    _Upstream upstream,
    String package,
    String? forwardedAuthorization,
  ) async {
    final result = await upstream.metadata.advisories(
      package,
      revalidate: upstream.isPassthrough,
      clientAuthorization: forwardedAuthorization,
    );
    if (!result.found) {
      await _notFound(request, 'no advisories for package "$package"');
      return _label(result.outcome);
    }
    await _sendMetadata(request, upstream, result, result.document, null);
    return _label(result.outcome);
  }

  Future<void> _sendMetadata(
    HttpRequest request,
    _Upstream upstream,
    MetadataResult result,
    Object? body,
    Uri? routeBase, {
    String? version,
    Map<String, String> archiveHashes = const {},
  }) async {
    // The served body depends on the cached document, the route base used
    // for rewriting, (for version info) the version, and the rebuilt
    // archives' hashes put in place of the published ones: an import or
    // removal changes the body without changing the cached document, and a
    // client or proxy revalidating with the old ETag must not get a 304.
    final rebuilt = [
      for (final MapEntry(:key, :value) in archiveHashes.entries) '$key=$value',
    ]..sort();
    final etagSeed = sha256
        .convert(
          utf8.encode(
            '${result.entry.bodyHash}|$routeBase|${version ?? ''}|'
            '${rebuilt.join(',')}',
          ),
        )
        .toString()
        .substring(0, 32);
    final sent = await writeJson(
      request,
      body,
      etagSeed: etagSeed,
      extraHeaders: {'x-pub-relay-cache': _label(result.outcome)},
    );
    _countServed(
      upstream.stats,
      sent,
      fromCache: result.outcome != CacheOutcome.miss,
    );
  }

  // ------------------------------------------------------------- git views

  /// Serves a Pub API request from a git view.
  Future<String> _serveGitView(
    HttpRequest request,
    GitPackageView view,
    RouteConfig route,
    PubRequest pubRequest,
  ) async {
    view.stats.requests++;
    final passthrough = view.source.auth.mode == UpstreamAuthMode.passthrough;
    String? forwardedAuthorization;
    if (passthrough) {
      forwardedAuthorization = request.headers.value(
        HttpHeaders.authorizationHeader,
      );
    } else if (!await _enforce(
      request,
      _auth.authorizeUpstream(request, view.config.id),
    )) {
      return '';
    }
    final routeBase = routeBaseUrl(
      publicBaseUrl(request, config.server, port),
      route.prefix,
    );
    try {
      switch (pubRequest) {
        case PackageListingRequest(:final package):
          final json = await view.listing(
            package,
            clientAuthorization: forwardedAuthorization,
          );
          if (json == null) {
            await _notFound(request, 'package "$package" not found');
            return '';
          }
          await _sendViewJson(
            request,
            view,
            PackageListing.parse(
              package,
              json,
              gitViewListingBase,
            ).rewritten(routeBase),
          );
        case VersionInfoRequest(:final package, :final version):
          var json = await view.listing(
            package,
            clientAuthorization: forwardedAuthorization,
          );
          var entry = json == null
              ? null
              : PackageListing.parse(
                  package,
                  json,
                  gitViewListingBase,
                ).rewrittenVersion(version, routeBase);
          if (entry == null) {
            // Possibly tagged after the last scan.
            json = await view.listing(
              package,
              clientAuthorization: forwardedAuthorization,
              forceRefresh: true,
            );
            entry = json == null
                ? null
                : PackageListing.parse(
                    package,
                    json,
                    gitViewListingBase,
                  ).rewrittenVersion(version, routeBase);
          }
          if (entry == null) {
            await _notFound(
              request,
              'version $version of package "$package" not found',
            );
            return '';
          }
          await _sendViewJson(request, view, entry);
        case AdvisoriesRequest(:final package):
          await _notFound(request, 'no advisories for package "$package"');
        case ArchiveRequest(:final package, :final version):
          final archive = await view.archive(
            package,
            version,
            clientAuthorization: forwardedAuthorization,
          );
          return await _sendArchive(
            request,
            archive,
            view.stats,
            private: passthrough,
          );
        case UnsupportedPubRequest() || InvalidPubRequest():
          throw StateError('handled before');
      }
      return '';
    } on ArchiveNotFound catch (e) {
      await _notFound(
        request,
        'version ${e.version} of package "${e.package}" not found',
      );
      return '';
    } on GitAccessDenied {
      if (passthrough) {
        stats.rejectedRequests++;
        await writeError(
          request,
          HttpStatus.forbidden,
          'InsufficientPermissions',
          'repository access was denied with your token',
        );
      } else {
        _log.severe(
          'Git source "${view.source.id}" rejected the relay credentials',
        );
        await writeError(
          request,
          HttpStatus.badGateway,
          'UpstreamAuthenticationFailed',
          'the git host rejected pub_relay\'s credentials',
        );
      }
      return '';
    } on GitCommandException catch (e) {
      _log.warning(
        'Git view "${view.config.id}": ${redactor.redact(e.message)}',
      );
      await writeError(
        request,
        e.failure == GitFailure.timeout
            ? HttpStatus.gatewayTimeout
            : HttpStatus.badGateway,
        'UpstreamError',
        'the git host is unavailable',
      );
      return 'ERROR';
    } on GitViewException catch (e) {
      await writeError(
        request,
        HttpStatus.badGateway,
        'UpstreamError',
        e.message,
      );
      return 'ERROR';
    }
  }

  Future<void> _sendViewJson(
    HttpRequest request,
    GitPackageView view,
    Map<String, Object?> body,
  ) async {
    // Small documents: the body itself is the validator.
    final etagSeed = sha256
        .convert(utf8.encode(jsonEncode(body)))
        .toString()
        .substring(0, 32);
    final sent = await writeJson(request, body, etagSeed: etagSeed);
    _countServed(view.stats, sent, fromCache: true);
  }

  /// Relay authentication for git requests. A refusal answers 401 with a
  /// Basic challenge, so git asks its credential helper and retries.
  static Future<bool> _authorizeGit(
    ClientAuthenticator auth,
    HttpRequest request,
    GitSourceConfig source,
    RelayStats stats,
  ) async {
    final result = auth.authorizeUpstream(request, source.id);
    switch (result) {
      case ClientAuthorized():
        return true;
      case ClientUnauthenticated(:final message):
        stats.rejectedRequests++;
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set(
            HttpHeaders.wwwAuthenticateHeader,
            'Basic realm="pub_relay"',
          )
          ..write('$message\n');
        await request.response.close();
        return false;
      case ClientForbidden(:final message):
        stats.rejectedRequests++;
        request.response
          ..statusCode = HttpStatus.forbidden
          ..write('$message\n');
        await request.response.close();
        return false;
    }
  }

  Future<String> _serveArchive(
    HttpRequest request,
    _Upstream upstream,
    String package,
    String version,
    String? forwardedAuthorization,
  ) async {
    if (upstream.isPassthrough &&
        !_isPassthroughAuthorized(upstream, forwardedAuthorization, package)) {
      // Ask the upstream whether this credential may read the package; an
      // UpstreamAccessDenied here becomes a 401/403 for the client.
      final check = await upstream.metadata.listing(
        package,
        revalidate: true,
        clientAuthorization: forwardedAuthorization,
        record: false,
      );
      if (!check.found) {
        await _notFound(request, 'package "$package" not found');
        return '';
      }
      _rememberPassthrough(upstream, forwardedAuthorization, package);
    }

    final archive = await upstream.archives.get(
      package,
      version,
      clientAuthorization: forwardedAuthorization,
      // Internal lookups (record: false): the archive request is counted by
      // the archive cache, not as a metadata request.
      resolve: () async {
        var listing = await upstream.metadata.listing(
          package,
          clientAuthorization: forwardedAuthorization,
          record: false,
        );
        var ref = listing.found ? listing.listing!.archiveFor(version) : null;
        if (ref == null && listing.outcome == CacheOutcome.hit) {
          // Possibly published after the listing was cached.
          listing = await upstream.metadata.listing(
            package,
            revalidate: true,
            clientAuthorization: forwardedAuthorization,
            record: false,
          );
          ref = listing.found ? listing.listing!.archiveFor(version) : null;
        }
        return ref;
      },
    );
    return _sendArchive(
      request,
      archive,
      upstream.stats,
      private: upstream.isPassthrough,
    );
  }

  /// Streams a cached [archive] (with ETag, HEAD and 304 support) and counts
  /// the bytes in [upstreamStats]. [private] marks archives that needed a
  /// per-client authorization, which shared HTTP caches must not reuse.
  Future<String> _sendArchive(
    HttpRequest request,
    CachedArchive archive,
    UpstreamStats upstreamStats, {
    required bool private,
  }) async {
    final response = request.response;
    final etag = '"${archive.sha256}"';
    response.headers
      ..contentType = archiveContentType
      ..set(
        HttpHeaders.cacheControlHeader,
        '${private ? 'private' : 'public'}, max-age=31536000, immutable',
      )
      ..set(HttpHeaders.etagHeader, etag)
      ..set('x-pub-relay-cache', archive.fromCache ? 'HIT' : 'MISS');
    if (request.headers.value(HttpHeaders.ifNoneMatchHeader)?.contains(etag) ??
        false) {
      response
        ..statusCode = HttpStatus.notModified
        ..contentLength = 0;
      await response.close();
      return archive.fromCache ? 'HIT' : 'MISS';
    }
    response.contentLength = archive.size;
    if (request.method == 'HEAD') {
      await response.close();
      return archive.fromCache ? 'HIT' : 'MISS';
    }

    var sent = 0;
    try {
      await response.addStream(
        store.openRead(archive.key).map((chunk) {
          sent += chunk.length;
          return chunk;
        }),
      );
      await response.close();
    } catch (e) {
      // The status line is already out, so no error status can be sent.
      // Closing with fewer bytes than the announced Content-Length makes
      // dart:io drop the connection, and the client sees a failed (never a
      // short but "successful") download.
      _log.warning('Streaming ${archive.key} failed: ${redactor.redact('$e')}');
      try {
        await response.close();
      } catch (_) {
        // Expected: the content length was not reached.
      }
    }
    _countServed(upstreamStats, sent, fromCache: archive.fromCache);
    return archive.fromCache ? 'HIT' : 'MISS';
  }

  void _countServed(
    UpstreamStats upstreamStats,
    int bytes, {
    required bool fromCache,
  }) {
    upstreamStats.bytesServed += bytes;
    if (fromCache) upstreamStats.bytesServedFromCache += bytes;
  }

  static String _label(CacheOutcome outcome) => switch (outcome) {
    CacheOutcome.hit => 'HIT',
    CacheOutcome.revalidated => 'REVALIDATED',
    CacheOutcome.miss => 'MISS',
    CacheOutcome.stale => 'STALE',
  };

  // ------------------------------------------------------------ passthrough

  String _passthroughKey(
    _Upstream upstream,
    String? authorization,
    String package,
  ) {
    final credential = sha256
        .convert(utf8.encode(authorization ?? ''))
        .toString();
    return '${upstream.config.id}|$credential|$package';
  }

  void _rememberPassthrough(
    _Upstream upstream,
    String? authorization,
    String package,
  ) {
    if (_passthroughAuthCache.length > 10000) {
      final cutoff = DateTime.now().subtract(upstream.config.auth.authCacheTtl);
      _passthroughAuthCache.removeWhere((_, at) => at.isBefore(cutoff));
      if (_passthroughAuthCache.length > 10000) _passthroughAuthCache.clear();
    }
    _passthroughAuthCache[_passthroughKey(upstream, authorization, package)] =
        DateTime.now();
  }

  bool _isPassthroughAuthorized(
    _Upstream upstream,
    String? authorization,
    String package,
  ) {
    final at =
        _passthroughAuthCache[_passthroughKey(
          upstream,
          authorization,
          package,
        )];
    return at != null &&
        DateTime.now().difference(at) < upstream.config.auth.authCacheTtl;
  }

  // ----------------------------------------------------------------- errors

  Future<String> _upstreamDenied(
    HttpRequest request,
    _Upstream upstream,
    UpstreamAccessDenied e,
  ) async {
    final id = upstream.config.id;
    if (upstream.isPassthrough) {
      stats.rejectedRequests++;
      await writeError(
        request,
        e.statusCode,
        e.statusCode == 401
            ? 'MissingAuthentication'
            : 'InsufficientPermissions',
        e.statusCode == 401
            ? 'repository "$id" requires authentication: add your token for '
                  'this hosted URL with `dart pub token add`'
            : 'repository "$id" denied access with your token',
      );
    } else {
      _log.severe(
        'Upstream "$id" rejected the relay credentials (HTTP ${e.statusCode}); '
        'check its auth configuration',
      );
      await writeError(
        request,
        HttpStatus.badGateway,
        'UpstreamAuthenticationFailed',
        'repository "$id" rejected pub_relay\'s credentials',
      );
    }
    return '';
  }

  Future<String> _upstreamFailed(
    HttpRequest request,
    _Upstream upstream,
    UpstreamException e,
  ) async {
    final id = upstream.config.id;
    _log.warning(redactor.redact(e.toString()));
    // Client-facing messages name the failure, not upstream URLs.
    final (status, message) = switch (e.failure) {
      UpstreamFailure.timeout => (
        HttpStatus.gatewayTimeout,
        'repository "$id" timed out',
      ),
      UpstreamFailure.network => (
        HttpStatus.badGateway,
        'repository "$id" is unreachable',
      ),
      UpstreamFailure.status => (
        HttpStatus.badGateway,
        'repository "$id" answered HTTP ${e.statusCode}',
      ),
      UpstreamFailure.invalidResponse => (
        HttpStatus.badGateway,
        'repository "$id" sent an invalid or corrupt response',
      ),
      UpstreamFailure.tooLarge => (
        HttpStatus.badGateway,
        'repository "$id" sent a response over the size limit',
      ),
      UpstreamFailure.forbiddenRedirect => (
        HttpStatus.badGateway,
        'repository "$id" pointed to a location pub_relay may not access',
      ),
    };
    await writeError(request, status, 'UpstreamError', message);
    return 'ERROR';
  }

  // ------------------------------------------------------------------ admin

  Future<String> _handleAdmin(HttpRequest request, String path) async {
    if (request.method != 'GET' && request.method != 'HEAD') {
      await writeError(
        request,
        HttpStatus.methodNotAllowed,
        'MethodNotAllowed',
        'use GET',
      );
      return '';
    }
    switch (path) {
      case '/-/health':
        final writable = await store.isWritable();
        await writeJson(
          request,
          {
            'status': writable ? 'ok' : 'degraded',
            'version': pubRelayVersion,
            'cache_writable': writable,
            'uptime_seconds': DateTime.now()
                .difference(stats.startedAt)
                .inSeconds,
            'routes': {
              for (final r in config.routes)
                r.prefix: r.upstreamIds.length == 1
                    ? r.upstreamIds.single
                    : r.upstreamIds,
            },
            if (gitRunner case final git?) 'git': git.version,
          },
          status: writable ? HttpStatus.ok : HttpStatus.serviceUnavailable,
          cacheControl: 'no-store',
        );
      case '/-/stats':
        if (!await _enforce(request, _auth.authorizeStats(request))) return '';
        await writeJson(request, {
          'version': pubRelayVersion,
          ...stats.toJson(
            totalCacheSizeBytes: store.totalSize,
            cacheEntries: store.blobCount,
            cacheSizeBytes: _upstreamCacheSizes(),
            mirrorSizeBytes: {
              if (_mirrors case final mirrors?)
                for (final id in config.gitSources.keys) id: mirrors.sizeOf(id),
            },
          ),
        }, cacheControl: 'no-store');
      case '/-/client-config':
        return _clientConfig(request);
      case '/-/metrics':
        if (!await _enforce(request, _auth.authorizeStats(request))) return '';
        final body = utf8.encode(
          formatPrometheus(
            stats,
            cacheSizeBytes: store.totalSize,
            upstreamCacheSizeBytes: _upstreamCacheSizes(),
          ),
        );
        request.response
          ..headers.contentType = ContentType(
            'text',
            'plain',
            parameters: {'version': '0.0.4'},
            charset: 'utf-8',
          )
          ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
          ..contentLength = body.length;
        if (request.method != 'HEAD') request.response.add(body);
        await request.response.close();
      default:
        await _notFound(request);
    }
    return '';
  }

  /// `/-/client-config`: what a client (CI job) needs to use this relay,
  /// filtered by the presented token's scopes. `pub_relay setup-client`
  /// turns it into `dart pub token add` and git `insteadOf` settings.
  Future<String> _clientConfig(HttpRequest request) async {
    final auth = _auth.authorizeAny(request);
    if (!await _enforce(request, auth)) return '';
    final token = (auth as ClientAuthorized).token;
    bool allowed(String id) => token == null || token.allows(id);
    final base = publicBaseUrl(request, config.server, port);
    await writeJson(request, {
      'version': pubRelayVersion,
      'relay_url': base.toString(),
      'hosted': [
        for (final route in config.routes.reversed)
          if (route.upstreamIds.any(allowed))
            {
              'prefix': route.prefix,
              'url': routeBaseUrl(base, route.prefix).toString(),
              'upstreams': route.upstreamIds.where(allowed).toList(),
            },
      ],
      'git': [
        for (final source in config.gitSources.values)
          if (allowed(source.id))
            {
              'source': source.id,
              'base_url': source.baseUrl.toString(),
              'relay_url': base
                  .resolve('git/${source.baseUrl.authority}/')
                  .toString(),
              'repositories': source.repositories,
              'auth': source.auth.mode.name,
            },
      ],
    }, cacheControl: 'no-store');
    return '';
  }

  Map<String, int> _upstreamCacheSizes() => {
    for (final id in _upstreams.keys) id: store.sizeUnder('$id/'),
  };
}
