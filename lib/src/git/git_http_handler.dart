/// Serves mirrors over git's smart-HTTP protocol (read-only), under
/// `/git/{host}/{owner}/{repo}[.git]/…`, so clients redirected with
/// `git config url."https://relay/git/github.com/acme/".insteadOf
/// "https://github.com/acme/"` clone and fetch through the relay.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';

import '../config/relay_config.dart';
import '../stats/relay_stats.dart';
import 'git_runner.dart';
import 'mirror_manager.dart';

final Logger _log = Logger('pub_relay.git_http');

/// Path prefix of the git endpoints.
const String gitPathPrefix = '/git/';

/// Largest `git-upload-pack` request body accepted (wants and haves; large
/// repositories with long histories send many haves).
const int maxUploadPackRequestBytes = 64 * 1024 * 1024;

/// A parsed git request path.
class GitRequestPath {
  /// The host segment (`github.com`, or `host:port`).
  final String host;

  /// Repository path without `.git` (`acme/tools`).
  final String repository;

  /// `info/refs`, `git-upload-pack` or `git-receive-pack`.
  final String service;

  GitRequestPath(this.host, this.repository, this.service);
}

final RegExp _segmentPattern = RegExp(r'^[A-Za-z0-9._-]+$');

/// Parses `/git/<host>/<repo…>/<service>`; `null` when malformed.
GitRequestPath? parseGitRequestPath(List<String> segments) {
  // segments: ['git', host, ...repo, service...]
  if (segments.length < 4 || segments.first != 'git') return null;
  final host = segments[1];
  final rest = segments.sublist(2);
  String service;
  List<String> repo;
  if (rest.length >= 3 &&
      rest[rest.length - 2] == 'info' &&
      rest.last == 'refs') {
    service = 'info/refs';
    repo = rest.sublist(0, rest.length - 2);
  } else if (rest.last == 'git-upload-pack' ||
      rest.last == 'git-receive-pack') {
    service = rest.last;
    repo = rest.sublist(0, rest.length - 1);
  } else {
    return null;
  }
  if (repo.isEmpty || host.isEmpty || host.contains('/')) return null;
  if (repo.last.endsWith('.git')) {
    repo = [
      ...repo.sublist(0, repo.length - 1),
      repo.last.substring(0, repo.last.length - 4),
    ];
  }
  for (final s in repo) {
    if (!_segmentPattern.hasMatch(s) || s == '.' || s == '..') return null;
  }
  return GitRequestPath(host, repo.join('/'), service);
}

/// Decides whether a client may use a git source: returns `true` when
/// allowed; otherwise writes the refusal (401 with a Basic challenge, so git
/// asks its credential helper, or 403) and returns `false`.
typedef GitAuthorizer =
    Future<bool> Function(HttpRequest request, GitSourceConfig source);

/// Handles git smart-HTTP requests.
class GitHttpHandler {
  final GitRunner git;
  final MirrorManager mirrors;

  /// Sources in configuration order (the first allowing a repository wins).
  final List<GitSourceConfig> sources;
  final Map<String, GitSourceStats> stats;

  /// Checks relay credentials (non-passthrough sources); writes the 401/403
  /// itself and returns `false` when refused.
  final GitAuthorizer authorize;

  GitHttpHandler({
    required this.git,
    required this.mirrors,
    required this.sources,
    required this.stats,
    required this.authorize,
  });

  /// The source serving [repository] on [host], or `null`.
  GitSourceConfig? sourceFor(String host, String repository) {
    for (final source in sources) {
      if (source.baseUrl.authority.toLowerCase() == host.toLowerCase() &&
          source.allows(repository)) {
        return source;
      }
    }
    return null;
  }

  /// Requests being handled, including work that continues after the
  /// response (recording keep-refs), so shutdown can wait for git processes
  /// to finish before the cache directory goes away.
  final Set<Future<void>> _active = {};

  /// Completes when every request being handled has finished.
  Future<void> idle() => Future.wait(_active.toList());

  /// Handles [request] (its path starts with [gitPathPrefix]). Returns a
  /// short outcome label for the access log.
  Future<String> handle(HttpRequest request) {
    final result = _handle(request);
    final tracked = result.then<void>((_) {}, onError: (Object _) {});
    _active.add(tracked);
    tracked.whenComplete(() => _active.remove(tracked)).ignore();
    return result;
  }

  Future<String> _handle(HttpRequest request) async {
    final parsed = parseGitRequestPath(request.uri.pathSegments);
    if (parsed == null) {
      await _plain(request, HttpStatus.notFound, 'not a git repository path');
      return '';
    }
    final source = sourceFor(parsed.host, parsed.repository);
    if (source == null) {
      // Not allowlisted: indistinguishable from a missing repository.
      await _plain(request, HttpStatus.notFound, 'repository not found');
      return '';
    }
    final sourceStats = stats[source.id]!;
    sourceStats.requests++;

    final service = parsed.service == 'info/refs'
        ? request.uri.queryParameters['service']
        : parsed.service;
    if (service == 'git-receive-pack') {
      await _plain(
        request,
        HttpStatus.forbidden,
        'pub_relay is read-only: push to the upstream repository',
      );
      return '';
    }
    if (service != 'git-upload-pack') {
      await _plain(
        request,
        HttpStatus.forbidden,
        'only the smart HTTP protocol is supported',
      );
      return '';
    }
    final isAdvertisement = parsed.service == 'info/refs';
    if (isAdvertisement ? request.method != 'GET' : request.method != 'POST') {
      await _plain(request, HttpStatus.methodNotAllowed, 'method not allowed');
      return '';
    }

    final passthrough = source.auth.mode == UpstreamAuthMode.passthrough;
    if (!passthrough && !await authorize(request, source)) return '';
    final clientAuthorization = passthrough
        ? request.headers.value(HttpHeaders.authorizationHeader)
        : null;

    final MirrorHandle mirror;
    try {
      // POSTs reuse the mirror the advertisement prepared (refreshing in
      // between could change refs mid-session); only a missing mirror or a
      // passthrough credential check needs the upstream.
      mirror = await mirrors.ensureFresh(
        source,
        parsed.repository,
        clientAuthorization: clientAuthorization,
        fetch: isAdvertisement,
      );
    } on GitRepositoryNotFound {
      await _plain(request, HttpStatus.notFound, 'repository not found');
      return '';
    } on GitAccessDenied {
      if (passthrough) {
        // Make git ask its credential helper and retry.
        request.response.headers.set(
          HttpHeaders.wwwAuthenticateHeader,
          'Basic realm="pub_relay"',
        );
        await _plain(
          request,
          clientAuthorization == null
              ? HttpStatus.unauthorized
              : HttpStatus.forbidden,
          'the git host refused your credentials',
        );
      } else {
        _log.severe(
          'Git source "${source.id}" rejected the relay credentials for '
          '${parsed.repository}',
        );
        await _plain(
          request,
          HttpStatus.badGateway,
          'the git host rejected pub_relay\'s credentials',
        );
      }
      return '';
    } on GitCommandException catch (e) {
      _log.warning('Git source "${source.id}": ${e.message}');
      await _plain(
        request,
        e.failure == GitFailure.timeout
            ? HttpStatus.gatewayTimeout
            : HttpStatus.badGateway,
        'the git host is unavailable',
      );
      return 'ERROR';
    }

    final gitProtocol = request.headers.value('git-protocol');
    if (isAdvertisement) {
      await _advertise(request, mirror, gitProtocol, sourceStats);
    } else {
      await _uploadPack(request, mirror, gitProtocol, sourceStats);
    }
    return mirror.outcome.name.toUpperCase();
  }

  /// Config for serving: the private upstream-tags namespace is hidden.
  static const Map<String, String> _serveConfig = {
    'uploadpack.hideRefs': upstreamTagsNamespace,
  };

  Future<void> _advertise(
    HttpRequest request,
    MirrorHandle mirror,
    String? gitProtocol,
    GitSourceStats sourceStats,
  ) async {
    final result = await git.run(
      ['upload-pack', '--stateless-rpc', '--advertise-refs', mirror.path],
      config: _serveConfig,
      timeout: const Duration(minutes: 2),
      // Modern clients ask for protocol v2 here; upload-pack must know, or
      // it answers with a v0 advertisement.
      gitProtocol: gitProtocol,
    );
    final response = request.response;
    response.statusCode = HttpStatus.ok;
    response.headers
      ..contentType = ContentType(
        'application',
        'x-git-upload-pack-advertisement',
      )
      ..set(
        HttpHeaders.cacheControlHeader,
        'no-cache, max-age=0, must-revalidate',
      )
      ..set('x-pub-relay-cache', mirror.outcome.name.toUpperCase());
    final v2 = gitProtocol?.contains('version=2') ?? false;
    final body = BytesBuilder(copy: false);
    if (!v2) {
      // Protocol v0/v1 over HTTP starts with the service announcement.
      body
        ..add(_pktLine('# service=git-upload-pack\n'))
        ..add(ascii.encode('0000'));
    }
    body.add(result.stdout);
    final bytes = body.takeBytes();
    response.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
    sourceStats.bytesServed += bytes.length;
  }

  Future<void> _uploadPack(
    HttpRequest request,
    MirrorHandle mirror,
    String? gitProtocol,
    GitSourceStats sourceStats,
  ) async {
    Uint8List requestBody;
    try {
      requestBody = await _readBody(request);
    } on _TooLarge {
      await _plain(
        request,
        HttpStatus.requestEntityTooLarge,
        'request too large',
      );
      return;
    } on FormatException {
      await _plain(request, HttpStatus.badRequest, 'invalid gzip body');
      return;
    }
    final wants = parseWants(requestBody);

    final process = await git.start(
      ['upload-pack', '--stateless-rpc', mirror.path],
      config: _serveConfig,
      gitProtocol: gitProtocol,
    );
    final stderr = StringBuffer();
    final stderrDone = process.stderr
        .transform(utf8.decoder)
        .forEach(stderr.write);
    process.stdin.add(requestBody);
    unawaited(process.stdin.close().catchError((Object _) {}));

    final response = request.response;
    response.statusCode = HttpStatus.ok;
    response.headers
      ..contentType = ContentType('application', 'x-git-upload-pack-result')
      ..set(
        HttpHeaders.cacheControlHeader,
        'no-cache, max-age=0, must-revalidate',
      );
    var sent = 0;
    try {
      await response.addStream(
        process.stdout.map((chunk) {
          sent += chunk.length;
          return chunk;
        }),
      );
      final exitCode = await process.exitCode;
      await stderrDone;
      await response.close();
      sourceStats.bytesServed += sent;
      if (exitCode != 0) {
        _log.warning(
          'upload-pack for ${mirror.repository} exited $exitCode: '
          '${stderr.toString().trim()}',
        );
        return;
      }
    } catch (e) {
      process.kill();
      _log.warning('Serving ${mirror.repository} failed: $e');
      try {
        await response.close();
      } catch (_) {
        // Connection already gone.
      }
      return;
    }
    if (wants.isNotEmpty) {
      await mirrors.keepCommits(mirror.path, wants);
    }
  }

  /// Reads the request body, decoding gzip incrementally with the limit
  /// applied to the *decoded* size (a small compressed body could otherwise
  /// expand without bound in memory).
  ///
  /// Past the limit, decoded output is discarded but the raw body is still
  /// drained (it is bounded by the same limit), so the client receives the
  /// 413 instead of a connection reset.
  Future<Uint8List> _readBody(HttpRequest request) async {
    final encoding = request.headers.value(HttpHeaders.contentEncodingHeader);
    final gzipped = encoding != null && encoding.toLowerCase().contains('gzip');
    final output = _LimitedSink(maxUploadPackRequestBytes);
    final ByteConversionSink input = gzipped
        ? gzip.decoder.startChunkedConversion(output)
        : ByteConversionSink.from(output);
    var raw = 0;
    var rawTooLarge = false;
    FormatException? invalid;
    await for (final chunk in request) {
      raw += chunk.length;
      if (raw > maxUploadPackRequestBytes) {
        rawTooLarge = true;
        break; // Stop reading a body that is too large even compressed.
      }
      // After a decode error or an overflow, keep draining (bounded) so the
      // client gets the error response rather than a connection reset.
      if (output.overflowed || invalid != null) continue;
      try {
        input.add(chunk);
      } on FormatException catch (e) {
        invalid = e;
      }
    }
    if (rawTooLarge || output.overflowed) throw _TooLarge();
    if (invalid != null) throw invalid;
    input.close();
    if (output.overflowed) throw _TooLarge();
    return output.bytes.takeBytes();
  }

  static Future<void> _plain(
    HttpRequest request,
    int status,
    String message,
  ) async {
    final response = request.response;
    response.statusCode = status;
    response.headers.contentType = ContentType.text;
    response.write('$message\n');
    await response.close();
  }
}

class _TooLarge implements Exception {}

/// Collects bytes up to [limit]; beyond it, sets [overflowed] and discards
/// further data (used by `_readBody`).
class _LimitedSink implements Sink<List<int>> {
  final int limit;
  final BytesBuilder bytes = BytesBuilder(copy: false);
  bool overflowed = false;

  _LimitedSink(this.limit);

  @override
  void add(List<int> data) {
    if (overflowed) return;
    if (bytes.length + data.length > limit) {
      overflowed = true;
      bytes.clear();
      return;
    }
    bytes.add(data);
  }

  @override
  void close() {}
}

/// A pkt-line carrying [text].
List<int> _pktLine(String text) {
  final data = utf8.encode(text);
  return [
    ...ascii.encode((data.length + 4).toRadixString(16).padLeft(4, '0')),
    ...data,
  ];
}

/// The object ids in the `want` lines of an upload-pack request (protocol
/// v0/v1 and v2): the commits the client is about to receive.
List<String> parseWants(List<int> body) {
  final wants = <String>[];
  var offset = 0;
  while (offset + 4 <= body.length) {
    final length = int.tryParse(
      ascii.decode(body.sublist(offset, offset + 4), allowInvalid: true),
      radix: 16,
    );
    if (length == null) break;
    if (length < 4) {
      offset += 4; // flush (0000), delim (0001), response-end (0002)
      continue;
    }
    if (offset + length > body.length) break;
    final line = latin1.decode(body.sublist(offset + 4, offset + length));
    if (line.startsWith('want ')) {
      final id = line.substring(5).split(RegExp(r'[\s\x00]')).first;
      if (RegExp(r'^[0-9a-f]{40}([0-9a-f]{24})?$').hasMatch(id)) wants.add(id);
    }
    offset += length;
  }
  return wants;
}
