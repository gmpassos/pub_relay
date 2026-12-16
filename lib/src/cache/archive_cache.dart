/// Cache of package archives.
///
/// Published versions are immutable, so a verified archive is cached
/// permanently. Each archive has a record (SHA-256 and size) written next
/// to it; the record is committed before the archive, so a committed
/// archive always has a record to be checked against.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';

import '../config/relay_config.dart';
import '../pub/package_listing.dart';
import '../stats/relay_stats.dart';
import '../upstream/upstream_client.dart';
import '../util/in_flight.dart';
import 'blob_store.dart';
import 'cache_layout.dart';
import 'metadata_cache.dart';

final Logger _log = Logger('pub_relay.archives');

/// The archive does not exist: the version is not in the upstream listing,
/// or the upstream answered 404 for it.
class ArchiveNotFound implements Exception {
  final String package;
  final String version;

  ArchiveNotFound(this.package, this.version);

  @override
  String toString() => 'Archive of $package $version not found';
}

/// A verified archive in the cache, ready to be streamed from [key].
class CachedArchive {
  final String key;
  final int size;

  /// Lowercase hex SHA-256 of the archive bytes.
  final String sha256;

  /// Whether the request was served without its own upstream download
  /// (already cached, or it joined another request's download).
  final bool fromCache;

  const CachedArchive(
    this.key,
    this.size,
    this.sha256, {
    required this.fromCache,
  });
}

/// The archive cache of one upstream.
class ArchiveCache {
  final UpstreamConfig upstream;
  final BlobStore _store;
  final UpstreamClient _client;
  final UpstreamStats _stats;

  /// One download per archive at a time: concurrent misses (several CI
  /// runners resolving the same lockfile) all wait for the same download.
  final InFlight<String, CachedArchive> _downloads = InFlight();

  /// Archives whose bytes were hashed and matched their record during this
  /// process, keyed by blob key, with the size and modification time seen
  /// then. With `verify_on_read`, an archive is re-hashed only when its file
  /// changed since, so hot archives are not hashed on every request while
  /// any later modification (corruption, tampering) is still caught.
  final Map<String, (int, DateTime)> _verifiedCache = {};

  ArchiveCache(this.upstream, this._store, this._client, this._stats);

  CachePolicy get _policy => upstream.cache;

  /// The cached archive of [package] [version], downloading it on a miss.
  ///
  /// [resolve] provides the upstream location and published hash (from the
  /// package listing); it is called only on a miss. [clientAuthorization]
  /// is forwarded in passthrough mode.
  ///
  /// Throws [ArchiveNotFound], [UpstreamAccessDenied], [UpstreamException]
  /// or [BlobStoreException].
  Future<CachedArchive> get(
    String package,
    String version, {
    required Future<ArchiveRef?> Function() resolve,
    String? clientAuthorization,
  }) async {
    final key = archiveKey(upstream.id, package, version);
    final cached = await _validCached(package, version, key);
    if (cached != null) {
      _stats.archiveHits++;
      return cached;
    }
    final joined = _downloads.isPending(key);
    final CachedArchive result;
    try {
      result = await _downloads.run(
        key,
        () => _download(package, version, key, resolve, clientAuthorization),
      );
    } on UpstreamException {
      if (!joined) _stats.downloadFailures++;
      rethrow;
    }
    if (joined) {
      _stats.archiveHits++;
      return CachedArchive(
        result.key,
        result.size,
        result.sha256,
        fromCache: true,
      );
    }
    _stats.archiveMisses++;
    return result;
  }

  /// Whether a committed archive of [package] [version] exists (it is not
  /// verified here).
  Future<bool> contains(String package, String version) async =>
      await _store.stat(archiveKey(upstream.id, package, version)) != null;

  /// The cached archive if it is present and intact. A corrupt entry
  /// (wrong size or hash) is deleted so the caller re-downloads it.
  Future<CachedArchive?> _validCached(
    String package,
    String version,
    String key,
  ) async {
    final recordKey = archiveRecordKey(upstream.id, package, version);
    final BlobInfo? info;
    final _ArchiveRecord? record;
    try {
      info = await _store.stat(key);
      if (info == null) return null;
      record = _ArchiveRecord.tryParse(await _store.readAll(recordKey));
    } on BlobStoreException catch (e) {
      _log.warning('Cannot read cached archive $key: $e');
      return null;
    }
    if (record == null || record.size != info.size) {
      await _discardCorrupt(
        key,
        recordKey,
        record == null ? 'missing or unreadable record' : 'size mismatch',
      );
      return null;
    }
    if (_policy.verifyOnRead) {
      final verified = _verifiedCache[key];
      if (verified == null ||
          verified.$1 != info.size ||
          verified.$2 != info.modified) {
        final String actual;
        try {
          actual = (await sha256.bind(_store.openRead(key)).first).toString();
        } on BlobNotFoundException {
          return null;
        } on BlobStoreException catch (e) {
          _log.warning('Cannot verify cached archive $key: $e');
          return null;
        }
        if (actual != record.sha256) {
          await _discardCorrupt(key, recordKey, 'SHA-256 mismatch');
          return null;
        }
        _verifiedCache[key] = (info.size, info.modified);
      }
    }
    return CachedArchive(key, info.size, record.sha256, fromCache: true);
  }

  Future<void> _discardCorrupt(String key, String recordKey, String why) async {
    _log.warning('Cached archive $key is corrupt ($why); re-downloading');
    _stats.corruptedCacheEntries++;
    _verifiedCache.remove(key);
    try {
      await _store.delete(key);
      await _store.delete(recordKey);
    } on BlobStoreException catch (e) {
      _log.severe('Cannot delete corrupt archive $key: $e');
    }
  }

  Future<CachedArchive> _download(
    String package,
    String version,
    String key,
    Future<ArchiveRef?> Function() resolve,
    String? clientAuthorization,
  ) async {
    final ref = await resolve();
    if (ref == null) throw ArchiveNotFound(package, version);
    final recordKey = archiveRecordKey(upstream.id, package, version);
    final maxBytes = _policy.maxArchiveBytes;

    return _client.send(
      ref.url,
      clientAuthorization: clientAuthorization,
      headers: const {HttpHeaders.acceptHeader: '*/*'},
      handle: (response) async {
        final status = response.statusCode;
        if (status != 200) {
          await response.body.drain<void>().catchError((_) {});
          if (status == 404 || status == 410) {
            throw ArchiveNotFound(package, version);
          }
          if (status == 401 || status == 403) {
            throw UpstreamAccessDenied(upstream.id, status);
          }
          throw UpstreamException(
            upstream.id,
            UpstreamFailure.status,
            'unexpected HTTP $status for archive of $package $version',
            statusCode: status,
          );
        }
        if (response.contentLength > maxBytes) {
          await response.body.drain<void>().catchError((_) {});
          throw UpstreamException(
            upstream.id,
            UpstreamFailure.tooLarge,
            'archive of $package $version is ${response.contentLength} '
            'bytes, over the $maxBytes-byte limit',
          );
        }

        final writer = await _store.beginWrite(key);
        try {
          final digestSink = _DigestCapture();
          final hasher = sha256.startChunkedConversion(digestSink);
          await for (final chunk in response.body) {
            if (writer.length + chunk.length > maxBytes) {
              throw UpstreamException(
                upstream.id,
                UpstreamFailure.tooLarge,
                'archive of $package $version exceeds the $maxBytes-byte '
                'limit',
              );
            }
            hasher.add(chunk);
            await writer.add(chunk);
          }
          hasher.close();
          final actual = digestSink.digest.toString();
          final size = writer.length;

          if (response.contentLength >= 0 && size != response.contentLength) {
            _stats.integrityFailures++;
            throw UpstreamException(
              upstream.id,
              UpstreamFailure.invalidResponse,
              'archive of $package $version truncated ($size of '
              '${response.contentLength} bytes)',
            );
          }
          if (size == 0) {
            _stats.integrityFailures++;
            throw UpstreamException(
              upstream.id,
              UpstreamFailure.invalidResponse,
              'archive of $package $version is empty',
            );
          }
          if (ref.sha256 != null && actual != ref.sha256) {
            _stats.integrityFailures++;
            throw UpstreamException(
              upstream.id,
              UpstreamFailure.invalidResponse,
              'archive of $package $version failed integrity check '
              '(SHA-256 $actual, published ${ref.sha256})',
            );
          }

          // Record first, then the archive: a crash in between leaves a
          // record without archive, which reads as a plain miss.
          await writeBlob(
            _store,
            recordKey,
            utf8.encode(
              jsonEncode(
                _ArchiveRecord(
                  sha256: actual,
                  size: size,
                  publishedSha256: ref.sha256,
                ).toJson(),
              ),
            ),
          );
          await writer.commit();
          _verifiedCache.remove(key);
          _log.fine(
            'Cached $package $version from ${upstream.id} ($size bytes)',
          );
          return CachedArchive(key, size, actual, fromCache: false);
        } catch (_) {
          await writer.abort();
          rethrow;
        }
      },
    );
  }
}

/// The stored record of a cached archive.
class _ArchiveRecord {
  final String sha256;
  final int size;

  /// The hash the upstream published, when it published one.
  final String? publishedSha256;

  _ArchiveRecord({
    required this.sha256,
    required this.size,
    this.publishedSha256,
  });

  Map<String, Object?> toJson() => {
    'version': 1,
    'sha256': sha256,
    'size': size,
    'published_sha256': ?publishedSha256,
    'cached_at': DateTime.now().toUtc().toIso8601String(),
  };

  static _ArchiveRecord? tryParse(List<int>? bytes) {
    if (bytes == null) return null;
    try {
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, Object?>) return null;
      final sha = json['sha256'];
      final size = json['size'];
      if (sha is! String || size is! int) return null;
      return _ArchiveRecord(
        sha256: sha,
        size: size,
        publishedSha256: json['published_sha256'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Receives the single [Digest] a chunked hash conversion produces.
class _DigestCapture implements Sink<Digest> {
  Digest? _digest;

  Digest get digest => _digest!;

  @override
  void add(Digest data) => _digest = data;

  @override
  void close() {}
}
