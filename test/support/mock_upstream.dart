/// A programmable Hosted Pub Repository used as a deterministic upstream in
/// tests. It serves real package archives (tar.gz with a pubspec), counts
/// every request, and can inject failures: errors, delays, truncated or
/// corrupted downloads, wrong hashes, redirects and authentication.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';

/// One published version.
class MockVersion {
  final String package;
  final String version;
  final Map<String, Object?> pubspec;
  final List<int> archive;
  final String sha256;
  bool retracted = false;

  MockVersion(this.package, this.version, this.pubspec, this.archive)
    : sha256 = sha256Hex(archive);
}

String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Builds a minimal but real package archive that `dart pub get` accepts.
List<int> buildPackageArchive(
  String package,
  String version, {
  Map<String, String> dependencies = const {},
  String marker = '',
}) {
  final pubspec = StringBuffer()
    ..writeln('name: $package')
    ..writeln('version: $version')
    ..writeln('description: Test package $package.')
    ..writeln('environment:')
    ..writeln("  sdk: '>=3.0.0 <4.0.0'");
  if (dependencies.isNotEmpty) {
    pubspec.writeln('dependencies:');
    dependencies.forEach((name, constraint) {
      pubspec.writeln("  $name: '$constraint'");
    });
  }
  final archive = Archive()
    ..addFile(ArchiveFile.string('pubspec.yaml', pubspec.toString()))
    ..addFile(
      ArchiveFile.string(
        'lib/$package.dart',
        "/// $package $version $marker\nconst String ${package}Version = '$version';\n",
      ),
    );
  return gzip.encode(TarEncoder().encode(archive));
}

/// A failure to inject into matching requests.
class InjectedFailure {
  /// Matched against the request path.
  final Pattern path;

  /// How many matching requests fail; then the failure is spent.
  int remaining;

  /// HTTP status to answer with, or `null` to drop the connection.
  final int? status;

  /// Extra response headers (e.g. `retry-after`).
  final Map<String, String> headers;

  InjectedFailure(this.path, this.remaining, this.status, this.headers);
}

class MockUpstream {
  final HttpServer _server;

  /// Path under which the repository API lives (`/` or `/api/org/`), like
  /// OnePub's per-organization hosted URLs.
  final String basePath;

  final Map<String, List<MockVersion>> _packages = {};

  /// Requests per path.
  final Map<String, int> requestCounts = {};

  /// `Authorization` headers received, in order (null when absent).
  final List<String?> authorizationHeaders = [];

  /// `If-None-Match` headers received for listings.
  final List<String?> conditionalHeaders = [];

  final List<InjectedFailure> _failures = [];

  /// When set, only this bearer token is accepted (401 without, 403 wrong).
  String? requiredToken;

  /// Tokens accepted per package, for testing per-credential authorization;
  /// overrides [requiredToken] for the listed packages.
  final Map<String, Set<String>> packageTokens = {};

  /// Delay before answering any request.
  Duration delay = Duration.zero;

  /// Delay before answering archive requests only.
  Duration archiveDelay = Duration.zero;

  /// Archive requests get a `302` to this base URL (another server) instead
  /// of the bytes.
  Uri? redirectArchivesTo;

  /// Archive responses announce the full length but send only half, then
  /// close the connection.
  int truncateArchiveResponses = 0;

  /// Archive responses with one byte flipped.
  int corruptArchiveResponses = 0;

  /// Publish wrong `archive_sha256` values in listings.
  bool publishWrongHashes = false;

  /// Omit `archive_sha256` from listings (some private repositories do).
  bool omitHashes = false;

  /// Answer conditional listing requests with 304 when the ETag matches.
  bool supportEtags = true;

  /// Gzip listings (with the compressed Content-Length), as pub.dev does.
  bool gzipListings = true;

  /// Answer a wrong token with 404 instead of 403, as repositories that hide
  /// private packages from unauthorized users do.
  bool hideUnauthorizedAs404 = false;

  /// Send archives gzip-encoded in transit (`Content-Encoding: gzip` over
  /// the .tar.gz), like nginx with octet-stream in `gzip_types`.
  bool gzipArchiveTransfer = false;

  /// Answer archive requests with this status (and no body).
  int? archiveStatus;

  /// Serve archives with chunked transfer encoding (no Content-Length).
  bool chunkedArchives = false;

  /// Serve empty archives.
  bool emptyArchives = false;

  /// Send `Last-Modified` instead of `ETag` on listings and answer
  /// `If-Modified-Since` with 304.
  bool useLastModified = false;

  /// `If-Modified-Since` headers received for listings.
  final List<String?> ifModifiedSinceHeaders = [];

  /// Raw listing body to send instead of the real listing.
  String? listingBodyOverride;

  /// Raw advisories body to send instead of the real one.
  String? advisoriesBodyOverride;

  /// Archive requests get a redirect with no `Location` header.
  bool redirectWithoutLocation = false;

  /// Archive requests redirect to themselves (a redirect loop).
  bool redirectArchivesToSelf = false;

  /// Archive responses send headers and half the body, then stall for this
  /// long before finishing.
  Duration? stallArchives;

  /// Archive URLs in listings are served from this other mock (to test
  /// cross-host archive storage); null serves them here.
  MockUpstream? archiveHost;

  MockUpstream._(this._server, this.basePath) : port = _server.port {
    _server.listen((request) {
      _handle(request).catchError((Object e) {
        // A handler still running when the test closed the mock (e.g. one
        // waiting out an injected delay) may fail writing to the dead
        // connection; that is expected then. Otherwise it is a mock bug.
        if (!_closed) throw e;
      });
    });
  }

  static Future<MockUpstream> start({String basePath = '/'}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return MockUpstream._(server, basePath);
  }

  /// The port, kept after [close] (HttpServer.port throws once closed, and
  /// delayed handlers still build URLs from it).
  final int port;

  bool _closed = false;

  /// The hosted URL of this repository.
  Uri get url => Uri.parse('http://127.0.0.1:$port$basePath');

  Future<void> close() {
    _closed = true;
    return _server.close(force: true);
  }

  /// Publishes [package] [version] and returns it.
  MockVersion publish(
    String package,
    String version, {
    Map<String, String> dependencies = const {},
    String marker = '',
  }) {
    final pubspec = <String, Object?>{
      'name': package,
      'version': version,
      'description': 'Test package $package.',
      'environment': {'sdk': '>=3.0.0 <4.0.0'},
      if (dependencies.isNotEmpty) 'dependencies': dependencies,
    };
    final archive = buildPackageArchive(
      package,
      version,
      dependencies: dependencies,
      marker: marker,
    );
    final entry = MockVersion(package, version, pubspec, archive);
    final versions = _packages.putIfAbsent(package, () => []);
    versions.removeWhere((v) => v.version == version);
    versions.add(entry);
    (archiveHost ?? this)._archives['$package-$version'] = entry;
    return entry;
  }

  /// Archives this server serves, by `<package>-<version>`.
  final Map<String, MockVersion> _archives = {};

  /// Fails the next [count] requests whose path matches [path].
  void failNext(
    Pattern path, {
    int count = 1,
    int? status = 500,
    Map<String, String> headers = const {},
  }) => _failures.add(InjectedFailure(path, count, status, headers));

  /// Requests whose path contains [fragment].
  int countRequests(String fragment) => requestCounts.entries
      .where((e) => e.key.contains(fragment))
      .fold(0, (sum, e) => sum + e.value);

  /// Archive downloads of [package] [version] (successful or not).
  int archiveDownloads(String package, String version) =>
      requestCounts['${basePath}archives/$package-$version.tar.gz'] ?? 0;

  /// Listing requests for [package].
  int listingRequests(String package) =>
      requestCounts['${basePath}api/packages/$package'] ?? 0;

  Map<String, Object?> _versionJson(MockVersion v) => {
    'version': v.version,
    'retracted': v.retracted,
    'archive_url': (archiveHost ?? this).url
        .resolve('archives/${v.package}-${v.version}.tar.gz')
        .toString(),
    if (!omitHashes)
      'archive_sha256': publishWrongHashes
          ? sha256Hex(utf8.encode('wrong'))
          : v.sha256,
    'pubspec': v.pubspec,
  };

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    requestCounts[path] = (requestCounts[path] ?? 0) + 1;
    authorizationHeaders.add(request.headers.value('authorization'));
    final response = request.response;

    if (delay > Duration.zero) await Future<void>.delayed(delay);

    for (final failure in _failures) {
      if (failure.remaining > 0 && failure.path.allMatches(path).isNotEmpty) {
        failure.remaining--;
        if (failure.status == null) {
          final socket = await response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        response.statusCode = failure.status!;
        failure.headers.forEach(response.headers.set);
        response.write('{"error":{"code":"Injected","message":"injected"}}');
        await response.close();
        return;
      }
    }

    if (!path.startsWith(basePath)) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    final relative = path.substring(basePath.length);
    final segments = relative.split('/');

    // Authentication.
    String? package;
    if (segments.length >= 3 &&
        segments[0] == 'api' &&
        segments[1] == 'packages') {
      package = segments[2];
    } else if (segments.length == 2 && segments[0] == 'archives') {
      package = segments[1].split('-').first;
    }
    final tokens = package != null && packageTokens.containsKey(package)
        ? packageTokens[package]
        : (requiredToken == null ? null : {requiredToken!});
    if (tokens != null) {
      final header = request.headers.value('authorization');
      if (header == null) {
        response
          ..statusCode = 401
          ..headers.set(
            'www-authenticate',
            'Bearer realm="pub", message="token required"',
          );
        await response.close();
        return;
      }
      if (!tokens.contains(header.replaceFirst('Bearer ', ''))) {
        response.statusCode = hideUnauthorizedAs404 ? 404 : 403;
        await response.close();
        return;
      }
    }

    if (segments.length == 3 &&
        segments[0] == 'api' &&
        segments[1] == 'packages') {
      await _serveListing(request, segments[2]);
    } else if (segments.length == 4 &&
        segments[0] == 'api' &&
        segments[1] == 'packages' &&
        segments[3] == 'advisories') {
      if (!_packages.containsKey(segments[2])) {
        response.statusCode = 404;
      } else {
        response.headers.contentType = ContentType.json;
        response.write(
          advisoriesBodyOverride ??
              jsonEncode({'advisories': [], 'advisoriesUpdated': null}),
        );
      }
      await response.close();
    } else if (segments.length == 2 &&
        segments[0] == 'archives' &&
        segments[1].endsWith('.tar.gz')) {
      await _serveArchive(
        request,
        segments[1].substring(0, segments[1].length - 7),
      );
    } else {
      response.statusCode = 404;
      await response.close();
    }
  }

  Future<void> _serveListing(HttpRequest request, String package) async {
    final response = request.response;
    final versions = _packages[package];
    conditionalHeaders.add(request.headers.value('if-none-match'));
    if (versions == null) {
      response.statusCode = 404;
      response.write(
        '{"error":{"code":"NotFound","message":"no such package"}}',
      );
      await response.close();
      return;
    }
    final body =
        listingBodyOverride ??
        jsonEncode({
          'name': package,
          'latest': _versionJson(versions.last),
          'versions': [for (final v in versions) _versionJson(v)],
        });
    final etag = '"${sha256Hex(utf8.encode(body)).substring(0, 16)}"';
    const lastModified = 'Wed, 16 Dec 2026 10:00:00 GMT';
    ifModifiedSinceHeaders.add(request.headers.value('if-modified-since'));
    if (useLastModified) {
      if (request.headers.value('if-modified-since') == lastModified) {
        response.statusCode = 304;
        await response.close();
        return;
      }
      response.headers.set('last-modified', lastModified);
    } else if (supportEtags && request.headers.value('if-none-match') == etag) {
      response.statusCode = 304;
      await response.close();
      return;
    }
    response.headers.contentType = ContentType(
      'application',
      'vnd.pub.v2+json',
    );
    if (!useLastModified) response.headers.set('etag', etag);
    final accepts = request.headers.value('accept-encoding') ?? '';
    if (gzipListings && accepts.contains('gzip')) {
      // Like pub.dev: Content-Length is the *compressed* size.
      final compressed = gzip.encode(utf8.encode(body));
      response.headers
        ..set('content-encoding', 'gzip')
        ..contentLength = compressed.length;
      response.add(compressed);
    } else {
      response.write(body);
    }
    await response.close();
  }

  Future<void> _serveArchive(HttpRequest request, String name) async {
    final response = request.response;
    if (archiveDelay > Duration.zero) await Future<void>.delayed(archiveDelay);
    if (archiveStatus case final status?) {
      response.statusCode = status;
      await response.close();
      return;
    }
    if (redirectWithoutLocation) {
      response.statusCode = 302;
      await response.close();
      return;
    }
    if (redirectArchivesToSelf) {
      response
        ..statusCode = 302
        ..headers.set('location', request.uri.path);
      await response.close();
      return;
    }
    final redirect = redirectArchivesTo;
    if (redirect != null) {
      response
        ..statusCode = 302
        ..headers.set(
          'location',
          redirect.resolve('archives/$name.tar.gz').toString(),
        );
      await response.close();
      return;
    }
    final entry = _archives[name];
    if (entry == null) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    if (truncateArchiveResponses > 0) {
      truncateArchiveResponses--;
      // Write the response by hand on the raw socket, announcing the full
      // length but sending half, then cut the connection.
      final socket = await response.detachSocket(writeHeaders: false);
      socket.add(
        utf8.encode(
          'HTTP/1.1 200 OK\r\n'
          'content-type: application/octet-stream\r\n'
          'content-length: ${entry.archive.length}\r\n\r\n',
        ),
      );
      socket.add(entry.archive.sublist(0, entry.archive.length ~/ 2));
      await socket.flush();
      socket.destroy();
      return;
    }
    response.headers.contentType = ContentType('application', 'octet-stream');
    if (gzipArchiveTransfer) {
      final encoded = gzip.encode(entry.archive);
      response.headers
        ..set('content-encoding', 'gzip')
        ..contentLength = encoded.length;
      response.add(encoded);
      await response.close();
      return;
    }
    if (emptyArchives) {
      response.contentLength = 0;
      await response.close();
      return;
    }
    if (chunkedArchives) {
      // No Content-Length: the relay cannot know the size in advance.
      response.add(entry.archive);
      await response.close();
      return;
    }
    response.contentLength = entry.archive.length;
    if (stallArchives case final stall?) {
      response.add(entry.archive.sublist(0, entry.archive.length ~/ 2));
      await response.flush();
      await Future<void>.delayed(stall);
      response.add(entry.archive.sublist(entry.archive.length ~/ 2));
      await response.close().catchError((Object _) {});
      return;
    }
    if (corruptArchiveResponses > 0) {
      corruptArchiveResponses--;
      final corrupted = List<int>.of(entry.archive);
      corrupted[corrupted.length ~/ 2] ^= 0xff;
      response.add(corrupted);
      await response.close();
      return;
    }
    response.add(entry.archive);
    await response.close();
  }
}
