/// A caching proxy for Dart and Flutter package repositories.
///
/// `pub_relay` speaks the Hosted Pub Repository Specification v2, relays one
/// or more upstream repositories (pub.dev, OnePub, private hosted
/// repositories) under path prefixes, and caches metadata and verified
/// archives so CI builds download each package version once.
///
/// Most users run the `pub_relay` executable. To embed the server:
///
/// ```dart
/// final config = loadRelayConfig(File('pub_relay.yaml'));
/// final relay = await PubRelayServer.start(config);
/// print('Listening on ${relay.localUrl}');
/// ```
library;

export 'src/cache/blob_store.dart';
export 'src/cache/file_system_blob_store.dart' show FileSystemBlobStore;
export 'src/config/config_loader.dart'
    show
        ConfigException,
        ConfigOverrides,
        defaultPubDevUpstreamId,
        loadRelayConfig,
        logLevelNames,
        parseLogLevel,
        parseRelayConfig,
        pubDevHosts;
export 'src/config/relay_config.dart';
export 'src/config/units.dart' show formatBytes, formatDuration;
export 'src/server/relay_server.dart'
    show CacheIdentityException, PubRelayServer;
export 'src/stats/relay_stats.dart';
export 'src/util/ip_network.dart' show IpNetwork;
export 'src/util/redactor.dart' show Redactor;
export 'src/util/user_home.dart'
    show configFileName, homeCacheDirName, pubRelayHome, pubRelayHomeEnvVar;
export 'src/version.dart';
