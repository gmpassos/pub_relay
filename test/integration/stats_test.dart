@Tags(['integration'])
library;

import 'package:test/test.dart';

import '../support/mock_upstream.dart';
import '../support/relay_harness.dart';

void main() {
  late MockUpstream upstream;
  late RelayHarness relay;

  setUp(() async {
    upstream = await MockUpstream.start();
    addTearDown(upstream.close);
    relay = await RelayHarness.start('''
upstreams:
${upstreamYaml('main', upstream.url)}
''');
  });

  test('bandwidth accounting matches the bytes actually transferred', () async {
    final v = upstream.publish('alpha', '1.0.0');
    final size = v.archive.length;

    final listing = await relay.get('api/packages/alpha');
    await relay.get('packages/alpha/versions/1.0.0.tar.gz'); // miss
    await relay.get('packages/alpha/versions/1.0.0.tar.gz'); // hit
    await relay.get('packages/alpha/versions/1.0.0.tar.gz'); // hit
    final listing2 = await relay.get('api/packages/alpha'); // hit

    final stats = await relay.statsJson();
    final main = (stats['upstreams'] as Map)['main'] as Map;

    expect(stats['cache_hits'], 3);
    expect(stats['cache_misses'], 2);
    expect(stats['cache_hit_ratio'], 0.6);
    expect(main['bytes_served_from_cache'], 2 * size + listing2.body.length);
    expect(main['bandwidth_saved_bytes'], main['bytes_served_from_cache']);
    expect(
      main['bytes_served'],
      3 * size + listing.body.length + listing2.body.length,
    );
    // Downloaded: the archive once, plus the upstream's listing body.
    expect(main['bytes_downloaded_from_upstream'], greaterThan(size));
    expect(main['bytes_downloaded_from_upstream'], lessThan(2 * size + 4096));
    expect(main['upstream_requests'], 2);
    expect((main['upstream_latency'] as Map)['count'], 2);
    expect(stats['cache_size_bytes'], greaterThan(size));
    expect(main['cache_size_bytes'], greaterThan(size));
    expect(stats['total_requests'], 6, reason: 'includes this stats request');
  });

  test('failures are counted', () async {
    upstream.publish('alpha', '1.0.0');
    upstream.publishWrongHashes = true;
    await relay.get('packages/alpha/versions/1.0.0.tar.gz');
    final main = ((await relay.statsJson())['upstreams'] as Map)['main'] as Map;
    expect(main['download_failures'], 1);
    expect(main['integrity_failures'], 3);
    expect(main['upstream_retries'], 2);
  });

  test('Prometheus metrics expose per-upstream series', () async {
    upstream.publish('alpha', '1.0.0');
    await relay.get('packages/alpha/versions/1.0.0.tar.gz');
    await relay.get('packages/alpha/versions/1.0.0.tar.gz');
    final response = await relay.get('-/metrics');
    expect(response.status, 200);
    expect(response.header('content-type'), startsWith('text/plain'));
    final text = response.text;
    expect(
      text,
      contains('pub_relay_cache_hits_total{upstream="main",kind="archive"} 1'),
    );
    expect(
      text,
      contains(
        'pub_relay_cache_misses_total{upstream="main",kind="archive"} 1',
      ),
    );
    expect(
      text,
      contains('pub_relay_upstream_latency_seconds_count{upstream="main"} 2'),
    );
    expect(
      text,
      contains(
        'pub_relay_upstream_latency_seconds_bucket{upstream="main",le="+Inf"} 2',
      ),
    );
    expect(text, contains('# TYPE pub_relay_cache_size_bytes gauge'));
  });

  test('health reports status, version and routes', () async {
    final response = await relay.get('-/health');
    expect(response.status, 200);
    final json = response.json as Map;
    expect(json['status'], 'ok');
    expect(json['cache_writable'], isTrue);
    expect(json['routes'], {'/': 'main'});
  });
}
