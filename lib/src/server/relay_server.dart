/// The relay HTTP server: routing, access control and the Pub API handlers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';

import '../cache/archive_cache.dart';
import '../cache/blob_store.dart';
import '../cache/cache_layout.dart';
import '../cache/file_system_blob_store.dart';
import '../cache/metadata_cache.dart';
import '../config/relay_config.dart';
import '../pub/media_types.dart';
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

  PubRelayServer._(
    this.config,
    this.stats,
    this.store,
    this._server,
    this._upstreams,
    this._auth,
    this.redactor,
  );

  /// Opens the cache and binds the server.
  ///
  /// [store] defaults to a [FileSystemBlobStore] at `cache.directory`.
  /// Throws [CacheIdentityException] when the cache holds another
  /// repository under one of the configured upstream ids.
  static Future<PubRelayServer> start(
    RelayConfig config, {
    BlobStore? store,
  }) async {
    final blobStore = store ?? FileSystemBlobStore(config.cache.directory);
    await blobStore.open();
    await _checkFingerprints(config, blobStore);

    final stats = RelayStats(config.upstreams.keys);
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
      ClientAuthenticator(config.security),
      Redactor(config.secrets),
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
    for (final upstream in config.upstreams.values) {
      final key = fingerprintKey(upstream.id);
      final url = upstream.baseUrl.toString();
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

    if (!await _consumeBody(request)) return '';

    final path = request.uri.path;
    if (path.startsWith('/-/')) return _handleAdmin(request, path);

    final route = config.routes.firstWhere(
      (r) => path.startsWith(r.prefix),
      orElse: () => config.routes.last,
    );
    if (!path.startsWith(route.prefix)) {
      await _notFound(request);
      return '';
    }
    final upstream = _upstreams[route.upstreamId]!;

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
    await _sendMetadata(
      request,
      upstream,
      result,
      result.listing!.rewritten(routeBase),
      routeBase,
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
    var entry = result.found
        ? result.listing!.rewrittenVersion(version, routeBase)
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
          ? result.listing!.rewrittenVersion(version, routeBase)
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
    await _sendMetadata(request, upstream, result, entry, routeBase, version);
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
    Uri? routeBase, [
    String? version,
  ]) async {
    // The served body depends on the cached document, the route base used
    // for rewriting and (for version info) the version.
    final etagSeed = sha256
        .convert(
          utf8.encode('${result.entry.bodyHash}|$routeBase|${version ?? ''}'),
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
      upstream,
      sent,
      fromCache: result.outcome != CacheOutcome.miss,
    );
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

    final response = request.response;
    final etag = '"${archive.sha256}"';
    response.headers
      ..contentType = archiveContentType
      ..set(
        HttpHeaders.cacheControlHeader,
        'public, max-age=31536000, immutable',
      )
      ..set(HttpHeaders.etagHeader, etag)
      ..set('x-pub-relay-cache', archive.fromCache ? 'HIT' : 'MISS');
    if (upstream.isPassthrough) {
      // Shared caches must not serve an authorized archive to others.
      response.headers.set(
        HttpHeaders.cacheControlHeader,
        'private, max-age=31536000, immutable',
      );
    }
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
    _countServed(upstream, sent, fromCache: archive.fromCache);
    return archive.fromCache ? 'HIT' : 'MISS';
  }

  void _countServed(_Upstream upstream, int bytes, {required bool fromCache}) {
    upstream.stats.bytesServed += bytes;
    if (fromCache) upstream.stats.bytesServedFromCache += bytes;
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
            'routes': {for (final r in config.routes) r.prefix: r.upstreamId},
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
          ),
        }, cacheControl: 'no-store');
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

  Map<String, int> _upstreamCacheSizes() => {
    for (final id in _upstreams.keys) id: store.sizeUnder('$id/'),
  };
}
