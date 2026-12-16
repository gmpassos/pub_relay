/// Cache of upstream metadata documents: version listings and advisories.
///
/// Documents are stored exactly as the upstream sent them, with the time
/// they were fetched and the validators (`ETag`, `Last-Modified`) needed to
/// revalidate them cheaply. Rewriting for clients happens later, at serve
/// time, so the cache does not depend on the relay's public URL.
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';

import '../config/relay_config.dart';
import '../pub/media_types.dart';
import '../pub/package_listing.dart';
import '../stats/relay_stats.dart';
import '../upstream/upstream_client.dart';
import '../util/in_flight.dart';
import 'blob_store.dart';
import 'cache_layout.dart';

final Logger _log = Logger('pub_relay.metadata');

/// The upstream refused the credentials used (HTTP 401 or 403). Never
/// cached: the answer depends on who asked.
class UpstreamAccessDenied implements Exception {
  final String upstreamId;
  final int statusCode;

  UpstreamAccessDenied(this.upstreamId, this.statusCode);

  @override
  String toString() =>
      'Upstream "$upstreamId" denied access (HTTP $statusCode)';
}

/// The kinds of metadata document the relay caches.
enum MetadataKind {
  /// `api/packages/<package>`.
  listing,

  /// `api/packages/<package>/advisories`.
  advisories,
}

/// How a metadata lookup was satisfied, for stats and the
/// `X-Pub-Relay-Cache` response header.
enum CacheOutcome {
  /// Served from a fresh cache entry; upstream not contacted.
  hit,

  /// Upstream confirmed the cached entry is current (HTTP 304).
  revalidated,

  /// Downloaded from upstream.
  miss,

  /// Expired entry served because upstream failed (`stale_if_error`).
  stale,
}

/// A stored metadata document.
class MetadataEntry {
  /// Upstream status: 200, or 404 for a cached "no such package".
  final int status;
  final DateTime fetchedAt;
  final String? etag;
  final String? lastModified;

  /// The upstream body (UTF-8 JSON text) for status 200.
  final String? body;

  MetadataEntry({
    required this.status,
    required this.fetchedAt,
    this.etag,
    this.lastModified,
    this.body,
  });

  /// A strong validator of [body], used as the relay's own `ETag` base.
  late final String bodyHash = sha256
      .convert(utf8.encode(body ?? ''))
      .toString()
      .substring(0, 32);

  MetadataEntry refreshed(DateTime now) => MetadataEntry(
    status: status,
    fetchedAt: now,
    etag: etag,
    lastModified: lastModified,
    body: body,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'status': status,
    'fetched_at': fetchedAt.toUtc().toIso8601String(),
    'etag': ?etag,
    'last_modified': ?lastModified,
    'body': ?body,
  };

  /// Parses a stored entry, or returns `null` when it is unreadable.
  static MetadataEntry? tryParse(Uint8List bytes) {
    try {
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, Object?> || json['version'] != 1) return null;
      final status = json['status'];
      final fetchedAt = DateTime.tryParse('${json['fetched_at']}');
      final body = json['body'];
      if (status is! int || fetchedAt == null) return null;
      if (status == 200 && body is! String) return null;
      return MetadataEntry(
        status: status,
        fetchedAt: fetchedAt,
        etag: json['etag'] as String?,
        lastModified: json['last_modified'] as String?,
        body: body as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// The result of a metadata lookup.
class MetadataResult {
  final MetadataEntry entry;
  final CacheOutcome outcome;

  /// The decoded document; `null` when the upstream reported the package
  /// missing.
  final Object? document;

  /// The validated listing, for [MetadataKind.listing] documents.
  final PackageListing? listing;

  MetadataResult(this.entry, this.outcome, this.document, this.listing);

  bool get found => entry.status == 200;
}

/// The metadata cache of one upstream.
class MetadataCache {
  final UpstreamConfig upstream;
  final BlobStore _store;
  final UpstreamClient _client;
  final UpstreamStats _stats;
  final DateTime Function() _now;

  /// Concurrent refreshes of the same document share one upstream request.
  /// Keys are the blob key, plus a credential hash in passthrough mode
  /// (where the answer depends on the credential).
  final InFlight<String, MetadataResult> _refreshes = InFlight();

  /// Recently used documents, decoded, by blob key: spares a disk read and
  /// a JSON parse for hot packages. Bounded by [_memoryCacheCapacity];
  /// insertion order is recency (entries are re-inserted on use).
  final LinkedHashMap<String, MetadataResult> _memoryCache = LinkedHashMap();

  static const int _memoryCacheCapacity = 512;

  MetadataCache(
    this.upstream,
    this._store,
    this._client,
    this._stats, {
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  CachePolicy get _policy => upstream.cache;

  /// The version listing of [package].
  ///
  /// [revalidate] forces an upstream check even when the entry is fresh
  /// (passthrough mode authorizes every client this way), using
  /// [clientAuthorization] as the forwarded credential.
  Future<MetadataResult> listing(
    String package, {
    bool revalidate = false,
    String? clientAuthorization,
    bool record = true,
  }) => _lookup(
    MetadataKind.listing,
    package,
    revalidate: revalidate,
    clientAuthorization: clientAuthorization,
    record: record,
  );

  /// The advisories document of [package].
  Future<MetadataResult> advisories(
    String package, {
    bool revalidate = false,
    String? clientAuthorization,
  }) => _lookup(
    MetadataKind.advisories,
    package,
    revalidate: revalidate,
    clientAuthorization: clientAuthorization,
    record: true,
  );

  /// Looks up a document. [record] says whether the lookup answers a client
  /// request for metadata and so counts in the hit/miss statistics; internal
  /// lookups (resolving an archive URL, authorizing a passthrough client)
  /// pass `false` so each client request is counted once.
  Future<MetadataResult> _lookup(
    MetadataKind kind,
    String package, {
    required bool revalidate,
    required bool record,
    String? clientAuthorization,
  }) async {
    final key = switch (kind) {
      MetadataKind.listing => listingKey(upstream.id, package),
      MetadataKind.advisories => advisoriesKey(upstream.id, package),
    };
    final cached = await _load(kind, package, key);
    if (cached != null && !revalidate && _isFresh(cached.entry)) {
      if (record) _stats.metadataHits++;
      return MetadataResult(
        cached.entry,
        CacheOutcome.hit,
        cached.document,
        cached.listing,
      );
    }

    final flightKey = clientAuthorization == null
        ? key
        : '$key#${sha256.convert(utf8.encode(clientAuthorization))}';
    // A request that joins a refresh another request started causes no
    // upstream download of its own: it counts (and reports) as a hit.
    final joined = _refreshes.isPending(flightKey);
    try {
      final result = await _refreshes.run(
        flightKey,
        () => _refresh(kind, package, key, cached, clientAuthorization),
      );
      if (!record) {
        // Internal lookup: not a client request.
      } else if (joined || result.outcome == CacheOutcome.revalidated) {
        _stats.metadataHits++;
      } else {
        _stats.metadataMisses++;
      }
      return joined
          ? MetadataResult(
              result.entry,
              CacheOutcome.hit,
              result.document,
              result.listing,
            )
          : result;
    } on UpstreamException catch (e) {
      // Serve an expired entry only within the explicit stale-if-error
      // window, and never in passthrough mode, where serving would skip the
      // upstream's authorization of this client.
      if (cached != null &&
          cached.entry.status == 200 &&
          clientAuthorization == null &&
          upstream.auth.mode != UpstreamAuthMode.passthrough &&
          _age(cached.entry) <= _policy.metadataTtl + _policy.staleIfError &&
          _policy.staleIfError > Duration.zero) {
        _log.warning(
          'Serving stale $kind of $package from ${upstream.id}: ${e.message}',
        );
        _stats.metadataStaleServed++;
        if (record) _stats.metadataHits++;
        return MetadataResult(
          cached.entry,
          CacheOutcome.stale,
          cached.document,
          cached.listing,
        );
      }
      rethrow;
    }
  }

  Duration _age(MetadataEntry entry) => _now().difference(entry.fetchedAt);

  bool _isFresh(MetadataEntry entry) {
    final ttl = entry.status == 200 ? _policy.metadataTtl : _policy.negativeTtl;
    final age = _age(entry);
    // A negative age means the clock moved backwards; treat as expired.
    return !age.isNegative && age < ttl;
  }

  /// The cached entry for [key], from memory or storage. A corrupt stored
  /// entry is deleted and reported as absent.
  Future<MetadataResult?> _load(
    MetadataKind kind,
    String package,
    String key,
  ) async {
    final remembered = _memoryCache.remove(key);
    if (remembered != null) {
      _memoryCache[key] = remembered;
      return remembered;
    }
    Uint8List? bytes;
    try {
      bytes = await _store.readAll(key);
    } on BlobStoreException catch (e) {
      _log.warning('Cannot read cached $kind of $package: $e');
      return null;
    }
    if (bytes == null) return null;
    final entry = MetadataEntry.tryParse(bytes);
    MetadataResult? result;
    if (entry != null) {
      try {
        result = _decode(kind, package, entry, CacheOutcome.hit);
      } on FormatException {
        result = null;
      } on InvalidUpstreamResponse {
        result = null;
      }
    }
    if (result == null) {
      _log.warning(
        'Discarding corrupt cached $kind of $package (${upstream.id})',
      );
      await _deleteQuietly(key);
      return null;
    }
    _remember(key, result);
    return result;
  }

  MetadataResult _decode(
    MetadataKind kind,
    String package,
    MetadataEntry entry,
    CacheOutcome outcome,
  ) {
    if (entry.status != 200) return MetadataResult(entry, outcome, null, null);
    final document = jsonDecode(entry.body!);
    final listing = kind == MetadataKind.listing
        ? PackageListing.parse(
            package,
            document,
            _client.resolve('api/packages/$package'),
          )
        : null;
    if (kind == MetadataKind.advisories && document is! Map) {
      throw InvalidUpstreamResponse('advisories are not a JSON object');
    }
    return MetadataResult(entry, outcome, document, listing);
  }

  Future<MetadataResult> _refresh(
    MetadataKind kind,
    String package,
    String key,
    MetadataResult? cached,
    String? clientAuthorization,
  ) {
    final path = switch (kind) {
      MetadataKind.listing => 'api/packages/$package',
      MetadataKind.advisories => 'api/packages/$package/advisories',
    };
    final url = _client.resolve(path);
    final conditional = cached?.entry.status == 200 ? cached!.entry : null;
    return _client.send(
      url,
      clientAuthorization: clientAuthorization,
      headers: {
        HttpHeaders.acceptHeader: pubV2MediaType,
        if (conditional?.etag != null)
          HttpHeaders.ifNoneMatchHeader: conditional!.etag!,
        if (conditional?.lastModified != null)
          HttpHeaders.ifModifiedSinceHeader: conditional!.lastModified!,
      },
      handle: (response) async {
        final status = response.statusCode;
        if (status == 304 && conditional != null) {
          await response.body.drain<void>();
          _stats.metadataRevalidated++;
          final entry = conditional.refreshed(_now());
          await _save(key, entry);
          final result = MetadataResult(
            entry,
            CacheOutcome.revalidated,
            cached!.document,
            cached.listing,
          );
          _remember(key, result);
          return result;
        }
        if (status == 401 || status == 403) {
          await response.body.drain<void>();
          throw UpstreamAccessDenied(upstream.id, status);
        }
        if (status == 404 || status == 410) {
          await response.body.drain<void>();
          final entry = MetadataEntry(status: 404, fetchedAt: _now());
          final result = MetadataResult(entry, CacheOutcome.miss, null, null);
          // In passthrough mode a 404 may only mean "not visible with this
          // credential" (repositories often hide private packages that
          // way). It is answered to this client only and never cached:
          // caching it under the shared key would replace another client's
          // valid listing.
          if (upstream.auth.mode != UpstreamAuthMode.passthrough) {
            await _save(key, entry);
            _remember(key, result);
          }
          return result;
        }
        if (status != 200) {
          await response.body.drain<void>();
          throw UpstreamException(
            upstream.id,
            UpstreamFailure.status,
            'unexpected HTTP $status for $kind of $package',
            statusCode: status,
          );
        }

        final bytes = await readLimitedBody(
          response,
          _policy.maxMetadataBytes,
          upstream.id,
        );
        final String body;
        final MetadataResult result;
        try {
          body = utf8.decode(bytes);
          final entry = MetadataEntry(
            status: 200,
            fetchedAt: _now(),
            etag: response.headers.value(HttpHeaders.etagHeader),
            lastModified: response.headers.value(
              HttpHeaders.lastModifiedHeader,
            ),
            body: body,
          );
          result = _decode(kind, package, entry, CacheOutcome.miss);
        } on FormatException catch (e) {
          throw UpstreamException(
            upstream.id,
            UpstreamFailure.invalidResponse,
            '$kind of $package is not valid JSON (${e.message})',
          );
        } on InvalidUpstreamResponse catch (e) {
          throw UpstreamException(
            upstream.id,
            UpstreamFailure.invalidResponse,
            '$kind of $package: ${e.message}',
          );
        }
        await _save(key, result.entry);
        _remember(key, result);
        return result;
      },
    );
  }

  /// Persists [entry]. A storage failure is logged, not thrown: the fetched
  /// document is still valid for this response, it just is not cached.
  Future<void> _save(String key, MetadataEntry entry) async {
    try {
      await writeBlob(_store, key, utf8.encode(jsonEncode(entry.toJson())));
    } on BlobStoreException catch (e) {
      _log.severe('Cannot cache metadata $key: $e');
    }
  }

  void _remember(String key, MetadataResult result) {
    _memoryCache.remove(key);
    _memoryCache[key] = result;
    while (_memoryCache.length > _memoryCacheCapacity) {
      _memoryCache.remove(_memoryCache.keys.first);
    }
  }

  Future<void> _deleteQuietly(String key) async {
    _memoryCache.remove(key);
    try {
      await _store.delete(key);
    } on BlobStoreException catch (e) {
      _log.warning('Cannot delete $key: $e');
    }
  }
}

/// Reads [response]'s whole body, failing with [UpstreamFailure.tooLarge]
/// beyond [maxBytes] and with [UpstreamFailure.invalidResponse] when it is
/// shorter than its `Content-Length`.
Future<Uint8List> readLimitedBody(
  UpstreamResponse response,
  int maxBytes,
  String upstreamId,
) async {
  if (response.contentLength > maxBytes) {
    throw UpstreamException(
      upstreamId,
      UpstreamFailure.tooLarge,
      'response of ${response.contentLength} bytes exceeds the '
      '$maxBytes-byte limit',
    );
  }
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response.body) {
    builder.add(chunk);
    if (builder.length > maxBytes) {
      throw UpstreamException(
        upstreamId,
        UpstreamFailure.tooLarge,
        'response exceeds the $maxBytes-byte limit',
      );
    }
  }
  if (response.contentLength >= 0 && builder.length != response.contentLength) {
    throw UpstreamException(
      upstreamId,
      UpstreamFailure.invalidResponse,
      'response truncated (${builder.length} of ${response.contentLength} '
      'bytes)',
    );
  }
  return builder.takeBytes();
}
