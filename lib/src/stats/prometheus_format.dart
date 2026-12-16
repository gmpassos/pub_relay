import 'relay_stats.dart';

/// Renders [stats] in the Prometheus text exposition format (version 0.0.4)
/// for `/-/metrics`. Per-upstream series carry an `upstream` label.
String formatPrometheus(
  RelayStats stats, {
  required int cacheSizeBytes,
  Map<String, int> upstreamCacheSizeBytes = const {},
}) {
  final out = StringBuffer();

  void metric(
    String name,
    String type,
    String help,
    List<(String, num)> samples,
  ) {
    out
      ..writeln('# HELP $name $help')
      ..writeln('# TYPE $name $type');
    for (final (labels, value) in samples) {
      out.writeln('$name$labels $value');
    }
  }

  String label(String upstream) => '{upstream="${_escape(upstream)}"}';

  List<(String, num)> perUpstream(num Function(UpstreamStats s) value) => [
    for (final s in stats.upstreams.values) (label(s.upstreamId), value(s)),
  ];

  metric('pub_relay_requests_total', 'counter', 'HTTP requests received.', [
    ('', stats.totalRequests),
  ]);
  metric(
    'pub_relay_upstream_route_requests_total',
    'counter',
    'Client requests routed to each upstream.',
    perUpstream((s) => s.requests),
  );
  metric(
    'pub_relay_rejected_requests_total',
    'counter',
    'Requests refused by authentication, authorization or network policy.',
    [('', stats.rejectedRequests)],
  );
  metric(
    'pub_relay_cache_hits_total',
    'counter',
    'Requests served without an upstream download.',
    [
      for (final s in stats.upstreams.values) ...[
        (
          '{upstream="${_escape(s.upstreamId)}",kind="metadata"}',
          s.metadataHits,
        ),
        ('{upstream="${_escape(s.upstreamId)}",kind="archive"}', s.archiveHits),
      ],
    ],
  );
  metric(
    'pub_relay_cache_misses_total',
    'counter',
    'Requests that needed an upstream download.',
    [
      for (final s in stats.upstreams.values) ...[
        (
          '{upstream="${_escape(s.upstreamId)}",kind="metadata"}',
          s.metadataMisses,
        ),
        (
          '{upstream="${_escape(s.upstreamId)}",kind="archive"}',
          s.archiveMisses,
        ),
      ],
    ],
  );
  metric(
    'pub_relay_served_bytes_total',
    'counter',
    'Response body bytes sent to clients.',
    perUpstream((s) => s.bytesServed),
  );
  metric(
    'pub_relay_served_from_cache_bytes_total',
    'counter',
    'Response body bytes served from the cache (bandwidth saved).',
    perUpstream((s) => s.bytesServedFromCache),
  );
  metric(
    'pub_relay_upstream_downloaded_bytes_total',
    'counter',
    'Body bytes downloaded from upstream.',
    perUpstream((s) => s.bytesDownloaded),
  );
  metric(
    'pub_relay_upstream_requests_total',
    'counter',
    'HTTP requests sent upstream, including retries.',
    perUpstream((s) => s.upstreamRequests),
  );
  metric(
    'pub_relay_upstream_errors_total',
    'counter',
    'Failed upstream attempts.',
    perUpstream((s) => s.upstreamErrors),
  );
  metric(
    'pub_relay_download_failures_total',
    'counter',
    'Archive downloads that failed after all retries.',
    perUpstream((s) => s.downloadFailures),
  );
  metric(
    'pub_relay_integrity_failures_total',
    'counter',
    'Downloads rejected for a hash mismatch or truncation.',
    perUpstream((s) => s.integrityFailures),
  );
  metric(
    'pub_relay_corrupted_cache_entries_total',
    'counter',
    'Cached archives found corrupt and re-downloaded.',
    perUpstream((s) => s.corruptedCacheEntries),
  );

  const histogram = 'pub_relay_upstream_latency_seconds';
  out
    ..writeln('# HELP $histogram Upstream response latency (time to headers).')
    ..writeln('# TYPE $histogram histogram');
  for (final s in stats.upstreams.values) {
    final h = s.upstreamLatency;
    final upstream = _escape(s.upstreamId);
    var cumulative = 0;
    for (var i = 0; i < LatencyHistogram.bucketBoundsMs.length; i++) {
      cumulative += h.bucketCounts[i];
      final le = LatencyHistogram.bucketBoundsMs[i] / 1000;
      out.writeln(
        '${histogram}_bucket{upstream="$upstream",le="$le"} $cumulative',
      );
    }
    out
      ..writeln(
        '${histogram}_bucket{upstream="$upstream",le="+Inf"} ${h.count}',
      )
      ..writeln('${histogram}_sum{upstream="$upstream"} ${h.sumMicros / 1e6}')
      ..writeln('${histogram}_count{upstream="$upstream"} ${h.count}');
  }

  metric('pub_relay_cache_size_bytes', 'gauge', 'Bytes stored in the cache.', [
    ('', cacheSizeBytes),
  ]);
  metric(
    'pub_relay_upstream_cache_size_bytes',
    'gauge',
    'Bytes stored in the cache for each upstream.',
    [
      for (final entry in upstreamCacheSizeBytes.entries)
        (label(entry.key), entry.value),
    ],
  );
  metric(
    'pub_relay_uptime_seconds',
    'gauge',
    'Seconds since the relay started.',
    [('', DateTime.now().difference(stats.startedAt).inSeconds)],
  );
  return out.toString();
}

String _escape(String value) => value
    .replaceAll(r'\', r'\\')
    .replaceAll('"', r'\"')
    .replaceAll('\n', r'\n');
