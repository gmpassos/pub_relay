// Embeds pub_relay in a Dart program: start a relay for pub.dev on a local
// port, point a `dart pub get` at it, then print the cache statistics.
//
//   dart run example/pub_relay_example.dart
//
// Most deployments use the `pub_relay` executable with a YAML file instead
// (see example/pub_relay.yaml).
import 'dart:convert';
import 'dart:io';

import 'package:pub_relay/pub_relay.dart';

Future<void> main() async {
  final cacheDir = await Directory.systemTemp.createTemp('pub_relay_example_');

  // The YAML text is the same format as a configuration file; an empty
  // document would also work (pub.dev only, with defaults).
  final config = parseRelayConfig(
    '''
cache:
  metadata_ttl: 5m
upstreams:
  - id: pub-dev
    url: https://pub.dev
''',
    overrides: ConfigOverrides(
      host: '127.0.0.1',
      port: 0, // Any free port.
      cacheDirectory: cacheDir.path,
    ),
  );

  final relay = await PubRelayServer.start(config);
  final url = relay.localUrl.toString().replaceFirst(RegExp(r'/$'), '');
  print('pub_relay listening on $url');
  print('Try:  PUB_HOSTED_URL=$url dart pub get');

  // Fetch one listing through the relay, as `dart pub` would.
  final client = HttpClient();
  final request = await client.getUrl(Uri.parse('$url/api/packages/path'));
  request.headers.set('accept', 'application/vnd.pub.v2+json');
  final response = await request.close();
  final listing = jsonDecode(await utf8.decodeStream(response)) as Map;
  final latest = listing['latest'] as Map;
  print('path ${latest['version']} → ${latest['archive_url']}');
  client.close();

  final stats = relay.stats.upstream('pub-dev');
  print(
    'metadata hits ${stats.metadataHits}, misses ${stats.metadataMisses}, '
    'downloaded ${formatBytes(stats.bytesDownloaded)}',
  );

  await relay.close();
  await cacheDir.delete(recursive: true);
}
