/// Reading the tokens `dart pub token add` stores (and `onepub login`, which
/// stores its token the same way), so the relay can use a repository token
/// the machine already has instead of a copy in its own configuration.
///
/// The store is `pub-tokens.json` in Dart's configuration directory:
///
/// ```json
/// {"version": 1, "hosted": [
///   {"url": "https://onepub.dev/api/<org>/", "token": "…"},
///   {"url": "https://pub.example.com/", "env": "EXAMPLE_TOKEN"}
/// ]}
/// ```
///
/// A credential holds the token itself (`token`) or the name of an
/// environment variable that holds it (`env`, from `dart pub token add
/// --env-var`).
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Name of pub's token store file.
const String pubTokensFileName = 'pub-tokens.json';

/// Dart's configuration directory, where pub keeps `pub-tokens.json`, or
/// `null` when the variable it is derived from is not set. The same rules as
/// `package:cli_util`'s `BaseDirectories('dart').configHome`, which pub and
/// `onepub` use:
///
/// - Windows: `%APPDATA%\dart`
/// - macOS: `$HOME/Library/Application Support/dart`
/// - Linux and others: `$XDG_CONFIG_HOME/dart`, else `$HOME/.config/dart`
///
/// [environment] and [operatingSystem] default to the current process's.
String? dartConfigDirectory({
  Map<String, String>? environment,
  String? operatingSystem,
}) {
  final env = environment ?? Platform.environment;
  final os = operatingSystem ?? Platform.operatingSystem;
  String? nonEmpty(String? value) =>
      value == null || value.isEmpty ? null : value;
  if (os == 'windows') {
    final appData = nonEmpty(env['APPDATA']);
    return appData == null ? null : p.windows.join(appData, 'dart');
  }
  final home = nonEmpty(env['HOME']);
  if (os == 'macos') {
    return home == null
        ? null
        : p.posix.join(home, 'Library', 'Application Support', 'dart');
  }
  final xdg = nonEmpty(env['XDG_CONFIG_HOME']);
  if (xdg != null) return p.posix.join(xdg, 'dart');
  return home == null ? null : p.posix.join(home, '.config', 'dart');
}

/// Why a token could not be read from the pub token store: [message] says
/// what was missing, without any secret.
class PubTokenException implements Exception {
  final String message;

  const PubTokenException(this.message);

  @override
  String toString() => message;
}

/// A token found in the pub token store.
class PubToken {
  /// The token.
  final String value;

  /// The store file it came from.
  final String file;

  /// The environment variable it was read from, for an `env` credential.
  final String? environmentVariable;

  const PubToken(this.value, {required this.file, this.environmentVariable});
}

/// [url] in the form pub compares repository URLs in: lowercase scheme and
/// host, no default port, and a path ending in `/`.
String normalizeHostedUrl(Uri url) {
  final scheme = url.scheme.toLowerCase();
  final defaultPort = scheme == 'https' ? 443 : 80;
  final path = url.path.endsWith('/') ? url.path : '${url.path}/';
  return Uri(
    scheme: scheme,
    host: url.host.toLowerCase(),
    port: url.hasPort && url.port != defaultPort ? url.port : null,
    path: path,
  ).toString();
}

/// The token stored for the repository at [url] in the pub token store of
/// [environment]'s user (see [dartConfigDirectory]).
///
/// Throws [PubTokenException] when the store, an entry for [url], or (for an
/// `env` credential) its variable is missing. [loginHint] is appended to
/// those messages, e.g. "run `onepub login`".
PubToken readPubToken(
  Uri url, {
  Map<String, String>? environment,
  String? operatingSystem,
  String loginHint = 'add one with `dart pub token add <url>`',
}) {
  final env = environment ?? Platform.environment;
  final dir = dartConfigDirectory(
    environment: env,
    operatingSystem: operatingSystem,
  );
  if (dir == null) {
    throw const PubTokenException(
      'cannot locate Dart\'s configuration directory (HOME, or APPDATA on '
      'Windows, is not set)',
    );
  }
  final file = p.join(dir, pubTokensFileName);
  final Object? json;
  try {
    json = jsonDecode(File(file).readAsStringSync());
  } on PathNotFoundException {
    throw PubTokenException('no pub token store at $file; $loginHint');
  } on FileSystemException catch (e) {
    throw PubTokenException(
      'cannot read $file (${e.osError?.message ?? e.message})',
    );
  } on FormatException {
    throw PubTokenException('$file is not valid JSON');
  }
  final hosted = json is Map ? json['hosted'] : null;
  if (hosted is! List) {
    throw PubTokenException('$file has no hosted tokens; $loginHint');
  }
  final wanted = normalizeHostedUrl(url);
  for (final entry in hosted) {
    if (entry is! Map) continue;
    final entryUrl = Uri.tryParse('${entry['url']}');
    if (entryUrl == null || normalizeHostedUrl(entryUrl) != wanted) continue;
    final token = entry['token'];
    if (token is String && token.trim().isNotEmpty) {
      return PubToken(token.trim(), file: file);
    }
    final variable = entry['env'];
    if (variable is String && variable.isNotEmpty) {
      final value = env[variable]?.trim();
      if (value == null || value.isEmpty) {
        throw PubTokenException(
          'the token for $wanted in $file is read from the environment '
          'variable $variable, which is not set',
        );
      }
      return PubToken(value, file: file, environmentVariable: variable);
    }
  }
  throw PubTokenException('no token for $wanted in $file; $loginHint');
}
