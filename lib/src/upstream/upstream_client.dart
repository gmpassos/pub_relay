/// HTTP access to one upstream repository: connection limits, timeouts,
/// retries, guarded redirects and credential scoping.
library;

import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';

import '../config/relay_config.dart';
import '../stats/relay_stats.dart';
import '../util/semaphore.dart';
import '../version.dart';
import 'retry_backoff.dart';

final Logger _log = Logger('pub_relay.upstream');

/// Why an upstream operation failed.
enum UpstreamFailure {
  /// Could not connect, or the connection broke mid-response.
  network,

  /// No response (or no next body chunk) within the configured timeout.
  timeout,

  /// The upstream answered with an error status after all retries.
  status,

  /// The response was malformed (bad JSON, wrong package, short body, hash
  /// mismatch).
  invalidResponse,

  /// The response exceeded the configured size limit.
  tooLarge,

  /// The upstream pointed somewhere the relay may not go (a host outside
  /// `allowed_hosts`, an https→http downgrade, too many redirects).
  forbiddenRedirect,
}

/// An upstream operation failed. [message] is safe to log and to show to
/// clients: it never contains credentials.
class UpstreamException implements Exception {
  final String upstreamId;
  final UpstreamFailure failure;
  final String message;

  /// The upstream status code, for [UpstreamFailure.status].
  final int? statusCode;

  UpstreamException(
    this.upstreamId,
    this.failure,
    this.message, {
    this.statusCode,
  });

  /// Whether trying again might succeed.
  bool get isRetryable => switch (failure) {
    UpstreamFailure.network || UpstreamFailure.timeout => true,
    UpstreamFailure.status =>
      statusCode != null && isRetryableStatus(statusCode!),
    // A truncated or corrupt download may well be a transient network fault.
    UpstreamFailure.invalidResponse => true,
    UpstreamFailure.tooLarge || UpstreamFailure.forbiddenRedirect => false,
  };

  @override
  String toString() => 'Upstream "$upstreamId": $message';
}

/// An upstream response handed to a [UpstreamClient.send] handler. The
/// handler must consume or cancel [body].
class UpstreamResponse {
  final int statusCode;
  final HttpHeaders headers;

  /// The URL that produced this response (after redirects).
  final Uri url;

  /// The body; stalls longer than the idle timeout raise an
  /// [UpstreamException] with [UpstreamFailure.timeout], broken connections
  /// one with [UpstreamFailure.network].
  final Stream<List<int>> body;

  /// Length of the (decoded) body, or `-1` when unknown (chunked, or
  /// compressed in transit).
  final int contentLength;

  UpstreamResponse(
    this.statusCode,
    this.headers,
    this.url,
    this.body,
    this.contentLength,
  );
}

/// Talks to one upstream repository.
class UpstreamClient {
  final UpstreamConfig config;
  final UpstreamStats _stats;
  final HttpClient _http;
  final Semaphore _connections;

  /// Overridable sleep, so tests can run retries without real delays.
  final Future<void> Function(Duration) _sleep;

  /// Most redirects followed for one request.
  static const int maxRedirects = 5;

  UpstreamClient(
    this.config,
    this._stats, {
    HttpClient? httpClient,
    Future<void> Function(Duration)? sleep,
  }) : _http = httpClient ?? HttpClient(),
       _connections = Semaphore(config.maxConnections),
       _sleep = sleep ?? Future<void>.delayed {
    _http
      ..connectionTimeout = config.timeouts.connect
      ..maxConnectionsPerHost = config.maxConnections
      ..autoUncompress = true
      ..userAgent =
          'pub_relay/$pubRelayVersion (+https://pub.dev/packages/pub_relay)';
  }

  /// The URL of [relativePath] (no leading `/`) under the upstream's hosted
  /// URL, e.g. `api/packages/http`.
  Uri resolve(String relativePath) => config.baseUrl.resolve(relativePath);

  /// Sends a GET to [url] and gives the response to [handle], retrying the
  /// whole exchange (request and [handle]) under the upstream's retry policy
  /// when it fails transiently.
  ///
  /// [handle] receives every non-retryable status (2xx, 304, 4xx other than
  /// 408/429) and must be safe to run again on a retry. A retryable status on
  /// the last attempt throws [UpstreamException] with
  /// [UpstreamFailure.status].
  ///
  /// [clientAuthorization] is the client's `Authorization` header, forwarded
  /// in passthrough mode. Credentials (relay-held or forwarded) are only
  /// ever sent to the upstream's own origin, never to a redirect target on
  /// another host.
  Future<T> send<T>(
    Uri url, {
    Map<String, String> headers = const {},
    String? clientAuthorization,
    required Future<T> Function(UpstreamResponse response) handle,
  }) async {
    final policy = config.retry;
    for (var attempt = 1; ; attempt++) {
      Duration? retryAfter;
      try {
        return await _connections.withPermit(() async {
          final response = await _open(url, headers, clientAuthorization);
          if (isRetryableStatus(response.statusCode)) {
            retryAfter = parseRetryAfter(response.headers);
            await _drain(response.body);
            _stats.upstreamErrors++;
            throw UpstreamException(
              config.id,
              UpstreamFailure.status,
              'HTTP ${response.statusCode} from ${_describe(response.url)}',
              statusCode: response.statusCode,
            );
          }
          return await handle(response);
        });
      } on UpstreamException catch (e) {
        // Status failures were already counted where they were detected.
        if (e.failure != UpstreamFailure.status) _stats.upstreamErrors++;
        if (!e.isRetryable || attempt >= policy.maxAttempts) rethrow;
        final delay = backoffDelay(policy, attempt, retryAfter: retryAfter);
        _log.info(
          'Upstream ${config.id}: ${e.message}; retry $attempt of '
          '${policy.maxAttempts - 1} in ${delay.inMilliseconds}ms',
        );
        _stats.upstreamRetries++;
        await _sleep(delay);
      }
    }
  }

  /// Performs one request, following redirects within the allowlist.
  Future<UpstreamResponse> _open(
    Uri url,
    Map<String, String> headers,
    String? clientAuthorization,
  ) async {
    var current = url;
    for (var hop = 0; ; hop++) {
      _checkAllowed(current, isRedirect: hop > 0);
      _stats.upstreamRequests++;
      final started = Stopwatch()..start();
      final HttpClientResponse response;
      try {
        final request = await _http
            .getUrl(current)
            .timeout(config.timeouts.connect + config.timeouts.response);
        request.followRedirects = false;
        headers.forEach(request.headers.set);
        final authorization = _authorizationFor(current, clientAuthorization);
        if (authorization != null) {
          request.headers.set(HttpHeaders.authorizationHeader, authorization);
        }
        response = await request.close().timeout(config.timeouts.response);
      } on TimeoutException {
        throw UpstreamException(
          config.id,
          UpstreamFailure.timeout,
          'no response from ${_describe(current)} within '
          '${config.timeouts.response.inSeconds}s',
        );
      } on SocketException catch (e) {
        throw UpstreamException(
          config.id,
          UpstreamFailure.network,
          'cannot reach ${_describe(current)}: ${e.osError?.message ?? e.message}',
        );
      } on HttpException catch (e) {
        throw UpstreamException(
          config.id,
          UpstreamFailure.network,
          'HTTP error talking to ${_describe(current)}: ${e.message}',
        );
      } on HandshakeException catch (e) {
        throw UpstreamException(
          config.id,
          UpstreamFailure.network,
          'TLS handshake with ${_describe(current)} failed: ${e.message}',
        );
      }
      _stats.upstreamLatency.record(started.elapsed);

      if (response.isRedirect) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await _drain(response);
        if (location == null) {
          throw UpstreamException(
            config.id,
            UpstreamFailure.invalidResponse,
            'redirect without Location from ${_describe(current)}',
          );
        }
        if (hop + 1 > maxRedirects) {
          throw UpstreamException(
            config.id,
            UpstreamFailure.forbiddenRedirect,
            'too many redirects from ${_describe(url)}',
          );
        }
        current = current.resolve(location);
        continue;
      }

      // With autoUncompress, a body with `Content-Encoding: gzip` is decoded
      // on the fly, but `contentLength` still reports the *encoded* size,
      // so it cannot be compared with the decoded bytes: treat the length as
      // unknown. A truncated encoded body still fails, as a gzip decoding
      // error.
      //
      // Archives are decoded the same way on purpose: pub's own HTTP client
      // (dart:io with autoUncompress) does exactly this, so the relay stores
      // the very bytes pub would get from the upstream directly, and the
      // published archive_sha256 is checked against those. A server that
      // gzips a .tar.gz on the fly (nginx `gzip_types` covering
      // octet-stream) yields the original archive. Most archive servers send
      // no Content-Encoding, and then the length is checked too.
      final encoding = response.headers.value(
        HttpHeaders.contentEncodingHeader,
      );
      final decodedLength =
          encoding == null || encoding.toLowerCase() == 'identity'
          ? response.contentLength
          : -1;
      return UpstreamResponse(
        response.statusCode,
        response.headers,
        current,
        _guardBody(response, current),
        decodedLength,
      );
    }
  }

  /// Refuses URLs outside the upstream's allowlist, and https→http
  /// downgrades.
  void _checkAllowed(Uri url, {required bool isRedirect}) {
    final what = isRedirect ? 'redirect to' : 'request to';
    if (!(url.scheme == 'https' || url.scheme == 'http')) {
      throw UpstreamException(
        config.id,
        UpstreamFailure.forbiddenRedirect,
        'refused $what non-http URL scheme "${url.scheme}"',
      );
    }
    if (url.scheme == 'http' && config.baseUrl.scheme == 'https') {
      throw UpstreamException(
        config.id,
        UpstreamFailure.forbiddenRedirect,
        'refused $what plain http ${_describe(url)} (https upstream)',
      );
    }
    if (url.userInfo.isNotEmpty || !isHostAllowed(url.host)) {
      throw UpstreamException(
        config.id,
        UpstreamFailure.forbiddenRedirect,
        'refused $what ${url.host}: not in allowed_hosts of upstream '
        '"${config.id}"',
      );
    }
  }

  /// Whether [host] is in `allowed_hosts` (exact names, or `*.domain`
  /// wildcards covering subdomains only).
  bool isHostAllowed(String host) {
    final lower = host.toLowerCase();
    for (final allowed in config.allowedHosts) {
      if (allowed == lower) return true;
      if (allowed.startsWith('*.') && lower.endsWith(allowed.substring(1))) {
        return true;
      }
    }
    return false;
  }

  /// The `Authorization` value for a request to [url]: the relay token or
  /// the forwarded client header, only when [url] shares the upstream's
  /// origin.
  String? _authorizationFor(Uri url, String? clientAuthorization) {
    final base = config.baseUrl;
    final sameOrigin =
        url.scheme == base.scheme &&
        url.host.toLowerCase() == base.host.toLowerCase() &&
        url.port == base.port;
    if (!sameOrigin) return null;
    return switch (config.auth.mode) {
      UpstreamAuthMode.none => null,
      UpstreamAuthMode.token => 'Bearer ${config.auth.token!.value}',
      UpstreamAuthMode.passthrough => clientAuthorization,
    };
  }

  /// Wraps the body: counts downloaded bytes and turns stalls and broken
  /// connections into [UpstreamException]s.
  Stream<List<int>> _guardBody(HttpClientResponse response, Uri url) async* {
    try {
      await for (final chunk in response.timeout(config.timeouts.idle)) {
        _stats.bytesDownloaded += chunk.length;
        yield chunk;
      }
    } on TimeoutException {
      throw UpstreamException(
        config.id,
        UpstreamFailure.timeout,
        'download from ${_describe(url)} stalled for '
        '${config.timeouts.idle.inSeconds}s',
      );
    } on SocketException catch (e) {
      throw UpstreamException(
        config.id,
        UpstreamFailure.network,
        'connection to ${_describe(url)} broke: '
        '${e.osError?.message ?? e.message}',
      );
    } on HttpException catch (e) {
      throw UpstreamException(
        config.id,
        UpstreamFailure.network,
        'download from ${_describe(url)} was interrupted: ${e.message}',
      );
    }
  }

  Future<void> _drain(Stream<List<int>> body) async {
    try {
      await body.drain<void>().timeout(config.timeouts.idle);
    } catch (_) {
      // The body is being discarded anyway.
    }
  }

  /// A URL as shown in logs and errors: scheme, host and path only (query
  /// strings of signed storage URLs can carry access tokens).
  static String _describe(Uri url) => Uri(
    scheme: url.scheme,
    host: url.host,
    port: url.hasPort ? url.port : null,
    path: url.path,
  ).toString();

  /// Closes idle connections; in-flight requests are aborted.
  void close({bool force = false}) => _http.close(force: force);
}
