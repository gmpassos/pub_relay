/// The commented starter configuration that `pub_relay config init` writes,
/// and that `config edit` and `config wizard` start from when the file does
/// not exist yet.
library;

/// An upstream for [starterConfig]: served at `/<id>/`.
typedef StarterUpstream = ({String id, String url});

/// Returns a commented starter configuration.
///
/// pub.dev is the default upstream, served at `/`. Each of [upstreams] is
/// added with its own route `/<id>/`. [host], [port], [cacheDirectory] and
/// [publicUrl] are written when given; otherwise the defaults apply and are
/// shown commented out, so the file documents them.
///
/// Values are quoted for YAML, so any string the caller passes stays a
/// string.
String starterConfig({
  String? host,
  int? port,
  String? cacheDirectory,
  String? publicUrl,
  List<StarterUpstream> upstreams = const [],
}) {
  final out = StringBuffer()
    ..writeln('# pub_relay configuration.')
    ..writeln('# Check it with `pub_relay config check`; edit it with')
    ..writeln('# `pub_relay config wizard` or `pub_relay config edit`.')
    ..writeln('# Reference: https://pub.dev/packages/pub_relay')
    ..writeln()
    ..writeln('server:')
    ..writeln(
      '  # 127.0.0.1 serves this machine only. Any other address makes the',
    )
    ..writeln('  # relay reachable by others, and then clients need a token')
    ..writeln('  # (auth.tokens below).')
    ..writeln(host == null ? '  # host: 127.0.0.1' : '  host: ${_quoted(host)}')
    ..writeln(port == null ? '  # port: 8080' : '  port: $port')
    ..writeln(
      publicUrl == null
          ? '  # public_url: https://pub-relay.example.com/'
          : '  public_url: ${_quoted(publicUrl)}',
    )
    ..writeln()
    ..writeln('cache:')
    ..writeln('  # Default: "cache" next to this file in the pub_relay home,')
    ..writeln('  # else ".pub_relay_cache" next to this file.')
    ..writeln(
      cacheDirectory == null
          ? '  # directory: /var/cache/pub_relay'
          : '  directory: ${_quoted(cacheDirectory)}',
    )
    ..writeln('  metadata_ttl: 10m')
    ..writeln()
    ..writeln('upstreams:')
    ..writeln('  - id: pub-dev')
    ..writeln('    url: https://pub.dev');
  // Ids are quoted too: whatever the caller passes stays one string, and
  // the loader then reports an invalid id instead of a YAML error.
  for (final u in upstreams) {
    out
      ..writeln()
      ..writeln('  - id: ${_quoted(u.id)}')
      ..writeln('    url: ${_quoted(u.url)}')
      ..writeln('    # auth:')
      ..writeln('    #   mode: token')
      ..writeln('    #   token_env: ${_envName(u.id)}_TOKEN');
  }
  out
    ..writeln()
    ..writeln('routes:')
    ..writeln('  - prefix: /')
    ..writeln('    upstream: pub-dev');
  for (final u in upstreams) {
    out
      ..writeln('  - prefix: ${_quoted('/${u.id}/')}')
      ..writeln('    upstream: ${_quoted(u.id)}');
  }
  out
    ..writeln()
    ..writeln('# Client tokens (needed when others can reach the relay):')
    ..writeln('# auth:')
    ..writeln('#   tokens:')
    ..writeln('#     - name: ci')
    ..writeln('#       token_env: PUB_RELAY_CI_TOKEN')
    ..writeln()
    ..writeln('logging:')
    ..writeln('  level: info');
  return out.toString();
}

/// [value] as a YAML double-quoted scalar.
String _quoted(String value) =>
    '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';

/// [id] as an environment variable name stem (`my-repo` → `MY_REPO`).
String _envName(String id) =>
    id.toUpperCase().replaceAll(RegExp('[^A-Z0-9_]'), '_');
