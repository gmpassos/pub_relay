/// In-memory operational counters, kept overall and per upstream.
///
/// Counters live for the process lifetime (they reset on restart); the cache
/// size is read live from the storage backend.
library;

/// Latency distribution with fixed buckets (milliseconds), compatible with
/// Prometheus histograms.
class LatencyHistogram {
  /// Upper bounds of the buckets, in milliseconds; an implicit `+Inf` bucket
  /// follows.
  static const List<int> bucketBoundsMs = [
    5,
    10,
    25,
    50,
    100,
    250,
    500,
    1000,
    2500,
    5000,
    10000,
    30000,
  ];

  /// Non-cumulative count per bucket; the last slot is `+Inf`.
  final List<int> bucketCounts = List.filled(bucketBoundsMs.length + 1, 0);
  int count = 0;
  int sumMicros = 0;
  int maxMicros = 0;

  void record(Duration elapsed) {
    final micros = elapsed.inMicroseconds;
    count++;
    sumMicros += micros;
    if (micros > maxMicros) maxMicros = micros;
    final ms = micros / 1000;
    var index = bucketBoundsMs.indexWhere((bound) => ms <= bound);
    if (index < 0) index = bucketBoundsMs.length;
    bucketCounts[index]++;
  }

  double get averageMs => count == 0 ? 0 : sumMicros / count / 1000;

  Map<String, Object?> toJson() => {
    'count': count,
    'average_ms': _round(averageMs),
    'max_ms': _round(maxMicros / 1000),
    'total_ms': _round(sumMicros / 1000),
  };
}

/// Counters for one upstream.
class UpstreamStats {
  final String upstreamId;

  /// Client requests routed to this upstream.
  int requests = 0;

  /// Metadata served without asking upstream (fresh cache, or a 304
  /// revalidation).
  int metadataHits = 0;

  /// Metadata that had to be (re)downloaded from upstream.
  int metadataMisses = 0;

  /// Expired metadata served under `stale_if_error` because upstream failed.
  int metadataStaleServed = 0;

  /// Upstream 304 answers to conditional revalidation.
  int metadataRevalidated = 0;

  int archiveHits = 0;
  int archiveMisses = 0;

  /// Response body bytes sent to clients from the cache (no full upstream
  /// download needed). Every such byte is bandwidth saved.
  int bytesServedFromCache = 0;

  /// All response body bytes sent to clients.
  int bytesServed = 0;

  /// Body bytes downloaded from upstream (metadata and archives).
  int bytesDownloaded = 0;

  /// HTTP requests sent upstream, including retries.
  int upstreamRequests = 0;

  /// Upstream attempts that failed (network error, timeout, 5xx/429).
  int upstreamErrors = 0;

  /// Attempts repeated by the retry policy.
  int upstreamRetries = 0;

  /// Archive downloads that failed after all retries.
  int downloadFailures = 0;

  /// Downloads rejected because their SHA-256 did not match the published
  /// hash, or truncated (fewer bytes than announced).
  int integrityFailures = 0;

  /// Cached archives found corrupt on read and repaired by re-downloading.
  int corruptedCacheEntries = 0;

  /// Upstream response latency (time to response headers).
  final LatencyHistogram upstreamLatency = LatencyHistogram();

  UpstreamStats(this.upstreamId);

  int get hits => metadataHits + archiveHits;
  int get misses => metadataMisses + archiveMisses;

  Map<String, Object?> toJson({int? cacheSizeBytes}) => {
    'requests': requests,
    'cache_hits': hits,
    'cache_misses': misses,
    'cache_hit_ratio': hitRatio(hits, misses),
    'metadata': {
      'hits': metadataHits,
      'misses': metadataMisses,
      'revalidated': metadataRevalidated,
      'stale_served': metadataStaleServed,
    },
    'archives': {'hits': archiveHits, 'misses': archiveMisses},
    'bytes_served': bytesServed,
    'bytes_served_from_cache': bytesServedFromCache,
    'bytes_downloaded_from_upstream': bytesDownloaded,
    'bandwidth_saved_bytes': bytesServedFromCache,
    'upstream_requests': upstreamRequests,
    'upstream_errors': upstreamErrors,
    'upstream_retries': upstreamRetries,
    'upstream_latency': upstreamLatency.toJson(),
    'download_failures': downloadFailures,
    'integrity_failures': integrityFailures,
    'corrupted_cache_entries': corruptedCacheEntries,
    'cache_size_bytes': ?cacheSizeBytes,
  };
}

/// Counters for one git source (repositories relayed over git smart-HTTP).
class GitSourceStats {
  final String sourceId;

  /// Git HTTP requests routed to this source (`info/refs`, `upload-pack`).
  int requests = 0;

  /// Ref advertisements served from a mirror within the branch TTL.
  int refHits = 0;

  /// Advertisements after an `ls-remote` that showed no upstream change.
  int refRevalidations = 0;

  /// Advertisements after a fetch of upstream changes.
  int refRefreshes = 0;

  /// Mirrors created (first request for a repository).
  int mirrorsCreated = 0;

  /// Mirrors served stale because the upstream failed (`stale_if_error`).
  int staleServed = 0;

  int lsRemotes = 0;
  int fetches = 0;

  /// Failed upstream git commands (network, timeouts).
  int upstreamErrors = 0;

  /// Upstream git command durations.
  final LatencyHistogram upstreamLatency = LatencyHistogram();

  /// Pack data sent to clients.
  int bytesServed = 0;

  /// Object data added to mirrors by fetches.
  int bytesDownloaded = 0;

  /// Upstream tags seen moved or deleted.
  int tagChanges = 0;

  GitSourceStats(this.sourceId);

  /// Pack bytes clients received beyond what was downloaded upstream.
  int get bandwidthSaved =>
      bytesServed > bytesDownloaded ? bytesServed - bytesDownloaded : 0;

  Map<String, Object?> toJson({int? mirrorSizeBytes}) => {
    'requests': requests,
    'ref_hits': refHits,
    'ref_revalidations': refRevalidations,
    'ref_refreshes': refRefreshes,
    'mirrors_created': mirrorsCreated,
    'stale_served': staleServed,
    'ls_remotes': lsRemotes,
    'fetches': fetches,
    'upstream_errors': upstreamErrors,
    'upstream_latency': upstreamLatency.toJson(),
    'bytes_served': bytesServed,
    'bytes_downloaded_from_upstream': bytesDownloaded,
    'bandwidth_saved_bytes': bandwidthSaved,
    'tag_changes': tagChanges,
    'mirror_size_bytes': ?mirrorSizeBytes,
  };
}

/// Extra counters for a git view (hosted packages built from git).
class GitViewStats {
  /// Tags of already-listed versions seen moved or deleted (the versions
  /// stay frozen and get retracted).
  int tagChanges = 0;

  /// Tags or snapshots skipped (pubspec name/version mismatch, invalid
  /// version, path dependencies).
  int skippedVersions = 0;

  /// Archives built from git trees.
  int archivesBuilt = 0;

  Map<String, Object?> toJson() => {
    'tag_changes': tagChanges,
    'skipped_versions': skippedVersions,
    'archives_built': archivesBuilt,
  };
}

/// All counters of a relay.
class RelayStats {
  final DateTime startedAt;

  /// Every request received, including health/stats and rejected ones.
  int totalRequests = 0;

  /// Requests answered with a 4xx status.
  int clientErrors = 0;

  /// Requests answered with a 5xx status.
  int serverErrors = 0;

  /// Requests refused for authentication, authorization or network policy.
  int rejectedRequests = 0;

  /// Per hosted upstream and per git view (both serve the Pub API).
  final Map<String, UpstreamStats> upstreams;

  /// Extra counters of git views, by view id (also present in [upstreams]).
  final Map<String, GitViewStats> gitViews;

  /// Per git source.
  final Map<String, GitSourceStats> gitSources;

  RelayStats(
    Iterable<String> upstreamIds, {
    Iterable<String> gitViewIds = const [],
    Iterable<String> gitSourceIds = const [],
    DateTime? startedAt,
  }) : startedAt = startedAt ?? DateTime.now(),
       upstreams = {
         for (final id in [...upstreamIds, ...gitViewIds])
           id: UpstreamStats(id),
       },
       gitViews = {for (final id in gitViewIds) id: GitViewStats()},
       gitSources = {for (final id in gitSourceIds) id: GitSourceStats(id)};

  UpstreamStats upstream(String id) => upstreams[id]!;

  /// Sum of one counter over every upstream.
  int total(int Function(UpstreamStats s) counter) =>
      upstreams.values.fold(0, (sum, s) => sum + counter(s));

  /// JSON for `/-/stats`. [cacheSizeBytes] maps upstream ids to their
  /// on-disk size; [totalCacheSizeBytes] is the whole store.
  Map<String, Object?> toJson({
    required int totalCacheSizeBytes,
    required int cacheEntries,
    Map<String, int> cacheSizeBytes = const {},
    Map<String, int> mirrorSizeBytes = const {},
    DateTime? now,
  }) {
    final hits = total((s) => s.hits);
    final misses = total((s) => s.misses);
    final latencyCount = total((s) => s.upstreamLatency.count);
    final latencyMicros = total((s) => s.upstreamLatency.sumMicros);
    final latencyMax = upstreams.values.fold(
      0,
      (max, s) =>
          s.upstreamLatency.maxMicros > max ? s.upstreamLatency.maxMicros : max,
    );
    return {
      'started_at': startedAt.toUtc().toIso8601String(),
      'uptime_seconds': (now ?? DateTime.now()).difference(startedAt).inSeconds,
      'total_requests': totalRequests,
      'client_errors': clientErrors,
      'server_errors': serverErrors,
      'rejected_requests': rejectedRequests,
      'cache_hits': hits,
      'cache_misses': misses,
      'cache_hit_ratio': hitRatio(hits, misses),
      'bytes_served': total((s) => s.bytesServed),
      'bytes_served_from_cache': total((s) => s.bytesServedFromCache),
      'bytes_downloaded_from_upstream': total((s) => s.bytesDownloaded),
      'bandwidth_saved_bytes': total((s) => s.bytesServedFromCache),
      'upstream_requests': total((s) => s.upstreamRequests),
      'upstream_errors': total((s) => s.upstreamErrors),
      'upstream_latency': {
        'count': latencyCount,
        'average_ms': latencyCount == 0
            ? 0
            : _round(latencyMicros / latencyCount / 1000),
        'max_ms': _round(latencyMax / 1000),
      },
      'download_failures': total((s) => s.downloadFailures),
      'integrity_failures': total((s) => s.integrityFailures),
      'corrupted_cache_entries': total((s) => s.corruptedCacheEntries),
      'cache_size_bytes': totalCacheSizeBytes,
      'cache_entries': cacheEntries,
      'upstreams': {
        for (final entry in upstreams.entries)
          entry.key: {
            ...entry.value.toJson(cacheSizeBytes: cacheSizeBytes[entry.key]),
            if (gitViews[entry.key] case final view?) 'git': view.toJson(),
          },
      },
      if (gitSources.isNotEmpty)
        'git_sources': {
          for (final entry in gitSources.entries)
            entry.key: entry.value.toJson(
              mirrorSizeBytes: mirrorSizeBytes[entry.key],
            ),
        },
    };
  }
}

/// Hits over lookups, rounded to 4 decimals; `0` before any lookup.
double hitRatio(int hits, int misses) {
  final total = hits + misses;
  return total == 0 ? 0 : _round(hits / total, 4);
}

double _round(num value, [int decimals = 2]) =>
    double.parse(value.toStringAsFixed(decimals));
