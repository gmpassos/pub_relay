/// Loads, defaults and validates the YAML configuration into a [RelayConfig].
///
/// Every problem found is collected (with its YAML path, such as
/// `upstreams[1].url`) and reported together in one [ConfigException], so a
/// broken config file can be fixed in one pass.
library;

import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../util/ip_network.dart';
import 'relay_config.dart';
import 'units.dart';

/// The configuration is invalid; [problems] lists each issue with its path.
class ConfigException implements Exception {
  final List<String> problems;

  ConfigException(this.problems);

  @override
  String toString() =>
      'Invalid pub_relay configuration:\n${problems.map((e) => '  - $e').join('\n')}';
}

/// Values given on the command line; each one, when set, replaces the value
/// from the configuration file.
class ConfigOverrides {
  final String? host;
  final int? port;
  final String? cacheDirectory;
  final String? logLevel;
  final String? publicUrl;

  const ConfigOverrides({
    this.host,
    this.port,
    this.cacheDirectory,
    this.logLevel,
    this.publicUrl,
  });
}

/// The id given to the built-in pub.dev upstream when no upstreams are
/// configured.
const String defaultPubDevUpstreamId = 'pub-dev';

/// Hosts pub.dev serves metadata and archives from (archives redirect to
/// Google Cloud Storage).
const Set<String> pubDevHosts = {
  'pub.dev',
  'pub.dartlang.org',
  'storage.googleapis.com',
};

/// Reads [file] and parses it with [parseRelayConfig]. Relative paths inside
/// the file (`cache.directory`, `token_file`) resolve against the file's
/// directory.
RelayConfig loadRelayConfig(
  File file, {
  ConfigOverrides overrides = const ConfigOverrides(),
  Map<String, String>? environment,
  String? defaultCacheDirectory,
}) {
  if (!file.existsSync()) {
    throw ConfigException(['configuration file not found: ${file.path}']);
  }
  return parseRelayConfig(
    file.readAsStringSync(),
    sourceUrl: file.uri,
    baseDirectory: p.dirname(file.absolute.path),
    overrides: overrides,
    environment: environment,
    defaultCacheDirectory: defaultCacheDirectory,
  );
}

/// Parses YAML configuration text into a validated [RelayConfig].
///
/// [yamlText] may be empty: the result is then a relay for pub.dev alone.
/// [environment] defaults to [Platform.environment] and is where `token_env`
/// values are looked up. [baseDirectory] (default: the current directory) is
/// what relative paths in the file resolve against.
///
/// [defaultCacheDirectory] is the cache directory used when neither the
/// text nor [overrides] set one; when `null`, `.pub_relay_cache` under
/// [baseDirectory]. The CLI passes `<pub_relay home>/cache` for the
/// configuration in the pub_relay home directory, and when there is no
/// configuration file at all.
RelayConfig parseRelayConfig(
  String yamlText, {
  Uri? sourceUrl,
  String? baseDirectory,
  ConfigOverrides overrides = const ConfigOverrides(),
  Map<String, String>? environment,
  String? defaultCacheDirectory,
}) {
  Object? document;
  try {
    document = loadYaml(yamlText, sourceUrl: sourceUrl);
  } on YamlException catch (e) {
    throw ConfigException([
      'YAML syntax error: ${e.message} (${e.span?.start.toolString ?? 'unknown location'})',
    ]);
  }
  final parser = _ConfigParser(
    environment: environment ?? Platform.environment,
    baseDirectory: baseDirectory ?? Directory.current.path,
    defaultCacheDirectory: defaultCacheDirectory,
  );
  final config = parser.parse(document, overrides);
  if (parser.problems.isNotEmpty) throw ConfigException(parser.problems);
  return config!;
}

/// Ids, prefixes and package-facing names share this character set: safe as
/// a directory name and as a URL segment.
final RegExp _idPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
final RegExp _prefixSegmentPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

/// First path segments a route prefix may not use, because the default route
/// serves the Pub API under them (`/api/...`, `/packages/...`) or the relay
/// reserves them (`/-/health`).
const Set<String> _reservedPrefixSegments = {'api', 'packages', '-'};

class _ConfigParser {
  final Map<String, String> environment;
  final String baseDirectory;

  /// Cache directory when the text and the overrides set none (see
  /// [parseRelayConfig]).
  final String? defaultCacheDirectory;

  final List<String> problems = [];

  /// Set from `security.allow_inline_secrets` before any secret is read.
  bool _allowInlineSecrets = false;

  _ConfigParser({
    required this.environment,
    required this.baseDirectory,
    this.defaultCacheDirectory,
  });

  RelayConfig? parse(Object? document, ConfigOverrides overrides) {
    final root = document == null ? <Object?, Object?>{} : _map(document, '');
    if (root == null) return null;
    _checkKeys(root, '', const {
      'server',
      'cache',
      'logging',
      'security',
      'auth',
      'upstreams',
      'default_upstream',
      'routes',
    });

    final securityMap = _optionalMap(root, 'security', '');
    _allowInlineSecrets = _bool(
      securityMap,
      'allow_inline_secrets',
      'security',
      false,
    );

    final server = _parseServer(_optionalMap(root, 'server', ''), overrides);
    final cache = _parseCache(_optionalMap(root, 'cache', ''), overrides);
    final logLevel = _parseLogging(
      _optionalMap(root, 'logging', ''),
      overrides,
    );
    final upstreams = _parseUpstreams(root['upstreams'], cache.defaults);
    final defaultUpstream = _parseDefaultUpstream(root, upstreams);
    final routes = _parseRoutes(root['routes'], upstreams, defaultUpstream);
    final security = _parseSecurity(
      securityMap,
      _optionalMap(root, 'auth', ''),
      upstreams,
    );

    if (problems.isNotEmpty) return null;
    return RelayConfig(
      server: server,
      cache: cache,
      security: security,
      logLevel: logLevel,
      upstreams: upstreams,
      routes: routes,
    );
  }

  // ---------------------------------------------------------------- sections

  ServerConfig _parseServer(Map<Object?, Object?> map, ConfigOverrides o) {
    const path = 'server';
    _checkKeys(map, path, const {
      'host',
      'port',
      'public_url',
      'trust_proxy_headers',
      'max_request_body',
      'max_url_length',
    });
    final host = o.host ?? _string(map, 'host', path) ?? '0.0.0.0';
    final port = o.port ?? _int(map, 'port', path, 8080, min: 0, max: 65535);
    if (o.port != null && (o.port! < 0 || o.port! > 65535)) {
      problems.add('--port: must be between 0 and 65535');
    }
    final publicUrlText = o.publicUrl ?? _string(map, 'public_url', path);
    Uri? publicUrl;
    if (publicUrlText != null) {
      publicUrl = _httpUrl(publicUrlText, '$path.public_url');
      if (publicUrl != null) {
        if (publicUrl.hasQuery || publicUrl.hasFragment) {
          problems.add('$path.public_url: must not have a query or fragment');
        }
        publicUrl = _withTrailingSlash(publicUrl);
      }
    }
    return ServerConfig(
      host: host,
      port: port,
      publicUrl: publicUrl,
      trustProxyHeaders: _bool(map, 'trust_proxy_headers', path, false),
      maxRequestBodyBytes: _size(map, 'max_request_body', path, 64 * 1024),
      maxUrlLength: _int(map, 'max_url_length', path, 4096, min: 256),
    );
  }

  CacheConfig _parseCache(Map<Object?, Object?> map, ConfigOverrides o) {
    const path = 'cache';
    _checkKeys(map, path, {'directory', ..._cachePolicyKeys});
    final configured = _string(map, 'directory', path);
    final directory =
        o.cacheDirectory ??
        (configured != null ? _resolvePath(configured) : null) ??
        defaultCacheDirectory ??
        _resolvePath('.pub_relay_cache');
    return CacheConfig(
      directory: p.normalize(p.absolute(directory)),
      defaults: _parseCachePolicy(map, path, const CachePolicy()),
    );
  }

  static const Set<String> _cachePolicyKeys = {
    'metadata_ttl',
    'negative_ttl',
    'stale_if_error',
    'verify_on_read',
    'max_archive_size',
    'max_metadata_size',
  };

  CachePolicy _parseCachePolicy(
    Map<Object?, Object?> map,
    String path,
    CachePolicy defaults,
  ) => CachePolicy(
    metadataTtl: _duration(map, 'metadata_ttl', path, defaults.metadataTtl),
    negativeTtl: _duration(map, 'negative_ttl', path, defaults.negativeTtl),
    staleIfError: _duration(map, 'stale_if_error', path, defaults.staleIfError),
    verifyOnRead: _bool(map, 'verify_on_read', path, defaults.verifyOnRead),
    maxArchiveBytes: _size(
      map,
      'max_archive_size',
      path,
      defaults.maxArchiveBytes,
    ),
    maxMetadataBytes: _size(
      map,
      'max_metadata_size',
      path,
      defaults.maxMetadataBytes,
    ),
  );

  Level _parseLogging(Map<Object?, Object?> map, ConfigOverrides o) {
    _checkKeys(map, 'logging', const {'level'});
    final name = o.logLevel ?? _string(map, 'level', 'logging') ?? 'info';
    final level = parseLogLevel(name);
    if (level == null) {
      problems.add(
        '${o.logLevel != null ? '--log-level' : 'logging.level'}: '
        'unknown level "$name" (use one of ${logLevelNames.join(', ')})',
      );
      return Level.INFO;
    }
    return level;
  }

  Map<String, UpstreamConfig> _parseUpstreams(
    Object? node,
    CachePolicy cacheDefaults,
  ) {
    final upstreams = <String, UpstreamConfig>{};
    if (node == null) {
      upstreams[defaultPubDevUpstreamId] = UpstreamConfig(
        id: defaultPubDevUpstreamId,
        baseUrl: Uri.parse('https://pub.dev/'),
        allowedHosts: pubDevHosts,
        cache: cacheDefaults,
      );
      return upstreams;
    }
    if (node is! List) {
      problems.add('upstreams: must be a list');
      return upstreams;
    }
    if (node.isEmpty) problems.add('upstreams: must define at least one');
    for (var i = 0; i < node.length; i++) {
      final path = 'upstreams[$i]';
      final map = _map(node[i], path);
      if (map == null) continue;
      final upstream = _parseUpstream(map, path, cacheDefaults);
      if (upstream == null) continue;
      if (upstreams.containsKey(upstream.id)) {
        problems.add('$path.id: duplicate upstream id "${upstream.id}"');
        continue;
      }
      upstreams[upstream.id] = upstream;
    }
    return upstreams;
  }

  UpstreamConfig? _parseUpstream(
    Map<Object?, Object?> map,
    String path,
    CachePolicy cacheDefaults,
  ) {
    _checkKeys(map, path, const {
      'id',
      'url',
      'allowed_hosts',
      'allow_http',
      'auth',
      'cache',
      'timeouts',
      'retry',
      'max_connections',
    });
    final id = _string(map, 'id', path);
    if (id == null) {
      problems.add('$path.id: is required');
    } else if (!_idPattern.hasMatch(id)) {
      problems.add(
        '$path.id: "$id" must be lowercase letters, digits, "-" or "_" '
        '(it names the cache directory)',
      );
    }
    final urlText = _string(map, 'url', path);
    Uri? baseUrl;
    if (urlText == null) {
      problems.add('$path.url: is required');
    } else {
      baseUrl = _httpUrl(urlText, '$path.url');
    }
    final allowHttp = _bool(map, 'allow_http', path, false);
    if (baseUrl != null) {
      if (baseUrl.userInfo.isNotEmpty) {
        problems.add(
          '$path.url: must not embed credentials; use auth.token_env instead',
        );
      }
      if (baseUrl.hasQuery || baseUrl.hasFragment) {
        problems.add('$path.url: must not have a query or fragment');
      }
      if (baseUrl.scheme == 'http' && !allowHttp) {
        problems.add(
          '$path.url: plain http is refused (credentials and packages would '
          'travel unencrypted); set allow_http: true to accept it',
        );
      }
      baseUrl = _withTrailingSlash(baseUrl);
    }

    final allowedHosts = <String>{
      if (baseUrl != null) baseUrl.host.toLowerCase(),
      if (baseUrl != null && pubDevHosts.contains(baseUrl.host.toLowerCase()))
        ...pubDevHosts,
    };
    final hostsNode = map['allowed_hosts'];
    if (hostsNode != null) {
      if (hostsNode is! List) {
        problems.add('$path.allowed_hosts: must be a list of host names');
      } else {
        for (final host in hostsNode) {
          if (host is! String || host.isEmpty || host.contains('/')) {
            problems.add('$path.allowed_hosts: invalid host "$host"');
          } else {
            allowedHosts.add(host.toLowerCase());
          }
        }
      }
    }

    final auth = _parseUpstreamAuth(_optionalMap(map, 'auth', path), path);
    final cacheMap = _optionalMap(map, 'cache', path);
    _checkKeys(cacheMap, '$path.cache', _cachePolicyKeys);
    final cache = _parseCachePolicy(cacheMap, '$path.cache', cacheDefaults);

    final timeoutsMap = _optionalMap(map, 'timeouts', path);
    const t = UpstreamTimeouts();
    _checkKeys(timeoutsMap, '$path.timeouts', const {
      'connect',
      'response',
      'idle',
    });
    final timeouts = UpstreamTimeouts(
      connect: _duration(timeoutsMap, 'connect', '$path.timeouts', t.connect),
      response: _duration(
        timeoutsMap,
        'response',
        '$path.timeouts',
        t.response,
      ),
      idle: _duration(timeoutsMap, 'idle', '$path.timeouts', t.idle),
    );

    final retryMap = _optionalMap(map, 'retry', path);
    const r = RetryPolicy();
    _checkKeys(retryMap, '$path.retry', const {
      'max_attempts',
      'initial_delay',
      'max_delay',
    });
    final retry = RetryPolicy(
      maxAttempts: _int(
        retryMap,
        'max_attempts',
        '$path.retry',
        r.maxAttempts,
        min: 1,
        max: 20,
      ),
      initialDelay: _duration(
        retryMap,
        'initial_delay',
        '$path.retry',
        r.initialDelay,
      ),
      maxDelay: _duration(retryMap, 'max_delay', '$path.retry', r.maxDelay),
    );

    if (id == null || baseUrl == null || auth == null) return null;
    return UpstreamConfig(
      id: id,
      baseUrl: baseUrl,
      allowedHosts: Set.unmodifiable(allowedHosts),
      auth: auth,
      cache: cache,
      timeouts: timeouts,
      retry: retry,
      maxConnections: _int(map, 'max_connections', path, 16, min: 1, max: 1024),
    );
  }

  UpstreamAuth? _parseUpstreamAuth(Map<Object?, Object?> map, String parent) {
    final path = '$parent.auth';
    _checkKeys(map, path, const {
      'mode',
      'token',
      'token_env',
      'token_file',
      'auth_cache_ttl',
    });
    final hasToken = _secretKeys.any(map.containsKey);
    final modeName =
        _string(map, 'mode', path) ?? (hasToken ? 'token' : 'none');
    final mode = UpstreamAuthMode.values
        .where((m) => m.name == modeName)
        .firstOrNull;
    if (mode == null) {
      problems.add(
        '$path.mode: unknown mode "$modeName" (use none, token or passthrough)',
      );
      return null;
    }
    Secret? token;
    if (mode == UpstreamAuthMode.token) {
      // On failure the problem is already recorded and no config will be
      // built; a placeholder keeps the upstream defined so routes and token
      // scopes naming it do not report follow-up errors.
      token = _secret(map, path) ?? const Secret('', source: 'invalid');
    } else if (hasToken) {
      problems.add('$path: a token is only used with mode: token');
    }
    return UpstreamAuth(
      mode: mode,
      token: token,
      authCacheTtl: _duration(
        map,
        'auth_cache_ttl',
        path,
        const Duration(seconds: 60),
      ),
    );
  }

  String? _parseDefaultUpstream(
    Map<Object?, Object?> root,
    Map<String, UpstreamConfig> upstreams,
  ) {
    final named = _string(root, 'default_upstream', '');
    if (named != null) {
      if (!upstreams.containsKey(named)) {
        problems.add('default_upstream: no upstream has id "$named"');
        return null;
      }
      return named;
    }
    if (upstreams.containsKey(defaultPubDevUpstreamId)) {
      return defaultPubDevUpstreamId;
    }
    return upstreams.keys.firstOrNull;
  }

  List<RouteConfig> _parseRoutes(
    Object? node,
    Map<String, UpstreamConfig> upstreams,
    String? defaultUpstream,
  ) {
    final routes = <String, RouteConfig>{};
    if (defaultUpstream != null) {
      routes['/'] = RouteConfig(prefix: '/', upstreamId: defaultUpstream);
    }
    if (node == null) {
      // No explicit routes: every non-default upstream is served at /<id>/.
      for (final id in upstreams.keys) {
        if (id == defaultUpstream) continue;
        final prefix = '/$id/';
        if (_validPrefix(prefix, 'upstreams.$id (implicit route $prefix)')) {
          routes[prefix] = RouteConfig(prefix: prefix, upstreamId: id);
        }
      }
      return routes.values.toList();
    }
    if (node is! List) {
      problems.add('routes: must be a list');
      return routes.values.toList();
    }
    for (var i = 0; i < node.length; i++) {
      final path = 'routes[$i]';
      final map = _map(node[i], path);
      if (map == null) continue;
      _checkKeys(map, path, const {'prefix', 'upstream'});
      final upstream = _string(map, 'upstream', path);
      var prefix = _string(map, 'prefix', path);
      if (upstream == null) problems.add('$path.upstream: is required');
      if (prefix == null) problems.add('$path.prefix: is required');
      if (upstream == null || prefix == null) continue;
      if (!upstreams.containsKey(upstream)) {
        problems.add('$path.upstream: no upstream has id "$upstream"');
        continue;
      }
      prefix = _normalizePrefix(prefix);
      if (prefix == '/') {
        // An explicit "/" route overrides the default upstream's route.
        routes['/'] = RouteConfig(prefix: '/', upstreamId: upstream);
        continue;
      }
      if (!_validPrefix(prefix, '$path.prefix')) continue;
      if (routes.containsKey(prefix)) {
        problems.add('$path.prefix: duplicate route prefix "$prefix"');
        continue;
      }
      routes[prefix] = RouteConfig(prefix: prefix, upstreamId: upstream);
    }
    return routes.values.toList();
  }

  SecurityConfig _parseSecurity(
    Map<Object?, Object?> security,
    Map<Object?, Object?> auth,
    Map<String, UpstreamConfig> upstreams,
  ) {
    _checkKeys(security, 'security', const {
      'allowed_networks',
      'allow_inline_secrets',
      'stats_require_admin',
    });
    _checkKeys(auth, 'auth', const {'required', 'tokens'});
    final networks = <IpNetwork>[];
    final networksNode = security['allowed_networks'];
    if (networksNode != null) {
      if (networksNode is! List) {
        problems.add('security.allowed_networks: must be a list of CIDRs');
      } else {
        for (final entry in networksNode) {
          try {
            networks.add(IpNetwork.parse('$entry'));
          } on FormatException catch (e) {
            problems.add(
              'security.allowed_networks: "$entry" is not a valid CIDR '
              '(${e.message})',
            );
          }
        }
      }
    }

    final tokens = <ClientToken>[];
    final tokensNode = auth['tokens'];
    if (tokensNode != null) {
      if (tokensNode is! List) {
        problems.add('auth.tokens: must be a list');
      } else {
        final names = <String>{};
        for (var i = 0; i < tokensNode.length; i++) {
          final path = 'auth.tokens[$i]';
          final map = _map(tokensNode[i], path);
          if (map == null) continue;
          _checkKeys(map, path, {'name', 'upstreams', 'admin', ..._secretKeys});
          final name = _string(map, 'name', path) ?? 'token-$i';
          if (!names.add(name)) {
            problems.add('$path.name: duplicate token name "$name"');
          }
          Set<String>? scope;
          final scopeNode = map['upstreams'];
          if (scopeNode != null) {
            if (scopeNode is! List) {
              problems.add('$path.upstreams: must be a list of upstream ids');
            } else {
              scope = {};
              for (final id in scopeNode) {
                if (!upstreams.containsKey(id)) {
                  problems.add('$path.upstreams: no upstream has id "$id"');
                } else {
                  scope.add(id as String);
                }
              }
            }
          }
          // On failure the problem is recorded; the placeholder keeps the
          // checks below (auth.required, admin tokens) from reporting
          // follow-up errors.
          final secret =
              _secret(map, path) ??
              const Secret('invalid-placeholder', source: 'invalid');
          if (secret.source != 'invalid' && secret.value.length < 16) {
            problems.add(
              '$path: token is too short (at least 16 characters required)',
            );
          }
          tokens.add(
            ClientToken(
              name: name,
              token: secret,
              upstreams: scope,
              admin: _bool(map, 'admin', path, false),
            ),
          );
        }
      }
    }

    final authRequired = _bool(auth, 'required', 'auth', tokens.isNotEmpty);
    if (authRequired && tokens.isEmpty) {
      final allPassthrough = upstreams.values.every(
        (u) => u.auth.mode == UpstreamAuthMode.passthrough,
      );
      if (!allPassthrough) {
        problems.add(
          'auth.required: is true but auth.tokens is empty, so no client '
          'could use the relay',
        );
      }
    }
    final statsRequireAdmin = _bool(
      security,
      'stats_require_admin',
      'security',
      false,
    );
    if (statsRequireAdmin && !tokens.any((t) => t.admin)) {
      problems.add(
        'security.stats_require_admin: is true but no auth.tokens entry has '
        'admin: true',
      );
    }
    return SecurityConfig(
      authRequired: authRequired,
      tokens: List.unmodifiable(tokens),
      allowedNetworks: List.unmodifiable(networks),
      statsRequireAdmin: statsRequireAdmin,
    );
  }

  // ----------------------------------------------------------------- secrets

  static const List<String> _secretKeys = ['token', 'token_env', 'token_file'];

  /// Reads exactly one of `token_env`, `token_file` or (when allowed)
  /// `token` from [map]. Values are trimmed, so a file with a trailing
  /// newline works.
  Secret? _secret(Map<Object?, Object?> map, String path) {
    final present = _secretKeys.where(map.containsKey).toList();
    if (present.length != 1) {
      problems.add(
        present.isEmpty
            ? '$path: needs one of token_env or token_file'
            : '$path: use only one of ${present.join(', ')}',
      );
      return null;
    }
    switch (present.single) {
      case 'token_env':
        final name = _string(map, 'token_env', path);
        if (name == null) return null;
        final value = environment[name]?.trim();
        if (value == null || value.isEmpty) {
          problems.add(
            '$path.token_env: environment variable $name is not set or empty',
          );
          return null;
        }
        return Secret(value, source: 'env:$name');
      case 'token_file':
        final file = _string(map, 'token_file', path);
        if (file == null) return null;
        final resolved = _resolvePath(file);
        try {
          final value = File(resolved).readAsStringSync().trim();
          if (value.isEmpty) {
            problems.add('$path.token_file: $resolved is empty');
            return null;
          }
          return Secret(value, source: 'file:$resolved');
        } on FileSystemException catch (e) {
          problems.add(
            '$path.token_file: cannot read $resolved (${e.osError?.message ?? e.message})',
          );
          return null;
        }
      default:
        if (!_allowInlineSecrets) {
          problems.add(
            '$path.token: inline secrets are refused (config files get '
            'committed and shared); use token_env or token_file, or set '
            'security.allow_inline_secrets: true',
          );
          return null;
        }
        final value = _string(map, 'token', path);
        return value == null ? null : Secret(value, source: 'inline');
    }
  }

  // ----------------------------------------------------------------- helpers

  String _normalizePrefix(String prefix) {
    var normalized = prefix.trim();
    if (!normalized.startsWith('/')) normalized = '/$normalized';
    if (!normalized.endsWith('/')) normalized = '$normalized/';
    return normalized;
  }

  bool _validPrefix(String prefix, String path) {
    final segments = prefix.substring(1, prefix.length - 1).split('/');
    for (final segment in segments) {
      if (!_prefixSegmentPattern.hasMatch(segment) ||
          segment == '.' ||
          segment == '..') {
        problems.add(
          '$path: invalid route prefix "$prefix" (segments may use letters, '
          'digits, ".", "_" and "-")',
        );
        return false;
      }
    }
    if (_reservedPrefixSegments.contains(segments.first)) {
      problems.add(
        '$path: route prefix "$prefix" is reserved (it would shadow '
        '/${segments.first}/ on the default route)',
      );
      return false;
    }
    return true;
  }

  Uri? _httpUrl(String text, String path) {
    final uri = Uri.tryParse(text.trim());
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      problems.add('$path: "$text" is not an absolute http(s) URL');
      return null;
    }
    return uri;
  }

  Uri _withTrailingSlash(Uri uri) =>
      uri.path.endsWith('/') ? uri : uri.replace(path: '${uri.path}/');

  String _resolvePath(String path) =>
      p.isAbsolute(path) ? path : p.normalize(p.join(baseDirectory, path));

  void _checkKeys(Map<Object?, Object?> map, String path, Set<String> known) {
    for (final key in map.keys) {
      if (!known.contains(key)) {
        problems.add(
          '${path.isEmpty ? '' : '$path.'}$key: unknown setting '
          '(expected one of ${known.join(', ')})',
        );
      }
    }
  }

  Map<Object?, Object?>? _map(Object? node, String path) {
    if (node is Map) return node.cast<Object?, Object?>();
    problems.add('${path.isEmpty ? '<root>' : path}: must be a mapping');
    return null;
  }

  Map<Object?, Object?> _optionalMap(
    Map<Object?, Object?> map,
    String key,
    String parent,
  ) {
    final node = map[key];
    if (node == null) return const {};
    return _map(node, parent.isEmpty ? key : '$parent.$key') ?? const {};
  }

  String _key(String parent, String key) =>
      parent.isEmpty ? key : '$parent.$key';

  String? _string(Map<Object?, Object?> map, String key, String parent) {
    final value = map[key];
    if (value == null) return null;
    if (value is String) return value;
    if (value is num || value is bool) return '$value';
    problems.add('${_key(parent, key)}: must be a string');
    return null;
  }

  bool _bool(
    Map<Object?, Object?> map,
    String key,
    String parent,
    bool fallback,
  ) {
    final value = map[key];
    if (value == null) return fallback;
    if (value is bool) return value;
    problems.add('${_key(parent, key)}: must be true or false');
    return fallback;
  }

  int _int(
    Map<Object?, Object?> map,
    String key,
    String parent,
    int fallback, {
    int? min,
    int? max,
  }) {
    final value = map[key];
    if (value == null) return fallback;
    if (value is! int ||
        (min != null && value < min) ||
        (max != null && value > max)) {
      problems.add(
        '${_key(parent, key)}: must be an integer'
        '${min != null ? ' >= $min' : ''}${max != null ? ' <= $max' : ''}',
      );
      return fallback;
    }
    return value;
  }

  Duration _duration(
    Map<Object?, Object?> map,
    String key,
    String parent,
    Duration fallback,
  ) {
    final value = map[key];
    if (value == null) return fallback;
    final parsed = parseDuration(value);
    if (parsed == null) {
      problems.add(
        '${_key(parent, key)}: "$value" is not a duration (e.g. 500ms, 30s, '
        '10m, 2h, 1d)',
      );
      return fallback;
    }
    return parsed;
  }

  int _size(
    Map<Object?, Object?> map,
    String key,
    String parent,
    int fallback,
  ) {
    final value = map[key];
    if (value == null) return fallback;
    final parsed = parseByteSize(value);
    if (parsed == null) {
      problems.add(
        '${_key(parent, key)}: "$value" is not a size (e.g. 4096, 64KB, 256MB, '
        '1GiB)',
      );
      return fallback;
    }
    return parsed;
  }
}

/// Log level names accepted by `logging.level` and `--log-level`.
const List<String> logLevelNames = [
  'all',
  'debug',
  'info',
  'warning',
  'error',
  'off',
];

/// Maps a [logLevelNames] entry to its [Level], or `null` when unknown.
Level? parseLogLevel(String name) => switch (name.toLowerCase()) {
  'all' || 'trace' => Level.ALL,
  'debug' || 'fine' => Level.FINE,
  'info' => Level.INFO,
  'warning' || 'warn' => Level.WARNING,
  'error' || 'severe' => Level.SEVERE,
  'off' || 'none' => Level.OFF,
  _ => null,
};
