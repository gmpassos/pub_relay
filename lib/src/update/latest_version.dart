/// The newest published version of a package, for `pub_relay update`.
///
/// Ported from omnyshell (`lib/src/application/update/latest_version.dart`),
/// on `dart:io`'s [HttpClient] instead of `package:http`.
library;

import 'dart:convert';
import 'dart:io';

import '../pub/semver.dart';
import 'installation.dart';

/// The newest stable version of [package] on the repository at [source]
/// (the pub.dev API, which private repositories implement too), or `null`
/// when it cannot be told: offline, a timeout, an error status, or an answer
/// without `latest.version`.
Future<String?> latestHostedVersion(
  String package,
  HostedSource source, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final base = source.url.endsWith('/')
      ? source.url.substring(0, source.url.length - 1)
      : source.url;
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    return await () async {
      final request = await client.getUrl(
        Uri.parse('$base/api/packages/$package'),
      );
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.pub.v2+json',
      );
      final response = await request.close();
      final body = await utf8.decoder.bind(response).join();
      if (response.statusCode != 200) return null;
      final json = jsonDecode(body);
      final latest = json is Map ? json['latest'] : null;
      final version = latest is Map ? latest['version'] : null;
      return version is String ? version : null;
    }().timeout(timeout);
  } on Object {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// A semantic version: `major.minor.patch`, with optional prerelease and
/// build parts.
final RegExp _semverPattern = RegExp(
  r'^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$',
);

/// Whether [candidate] is a newer version than [installed]. Versions that
/// are not valid semantic versions compare as not newer.
bool isNewerVersion(String candidate, String installed) {
  if (!_semverPattern.hasMatch(candidate) ||
      !_semverPattern.hasMatch(installed)) {
    return false;
  }
  return compareVersions(candidate, installed) > 0;
}
