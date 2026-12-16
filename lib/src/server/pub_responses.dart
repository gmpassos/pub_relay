/// Writing responses in the shapes pub expects.
library;

import 'dart:convert';
import 'dart:io';

import '../pub/media_types.dart';

/// Responses shorter than this are not worth compressing.
const int _gzipThreshold = 1024;

/// Writes [body] as a Pub v2 JSON response and returns the number of body
/// bytes sent (after compression).
///
/// Sets an `ETag` derived from [etagSeed] (which must identify the exact
/// body) and answers `304 Not Modified` when the client already has it. Bodies are gzip-compressed when the client accepts it.
Future<int> writeJson(
  HttpRequest request,
  Object? body, {
  int status = HttpStatus.ok,
  String? etagSeed,
  String cacheControl = 'no-cache',
  Map<String, String> extraHeaders = const {},
}) async {
  final response = request.response;
  response.statusCode = status;
  response.headers
    ..contentType = pubV2ContentType
    ..set(HttpHeaders.cacheControlHeader, cacheControl)
    ..set(HttpHeaders.varyHeader, 'Accept-Encoding, Authorization');
  extraHeaders.forEach(response.headers.set);

  if (etagSeed != null) {
    // Weak: the same validator covers the gzip and identity encodings.
    final etag = 'W/"$etagSeed"';
    response.headers.set(HttpHeaders.etagHeader, etag);
    if (_matchesEtag(
      request.headers.value(HttpHeaders.ifNoneMatchHeader),
      '"$etagSeed"',
    )) {
      response.statusCode = HttpStatus.notModified;
      response.contentLength = 0;
      await response.close();
      return 0;
    }
  }

  List<int> bytes = utf8.encode(jsonEncode(body));
  if (bytes.length >= _gzipThreshold && _acceptsGzip(request)) {
    bytes = gzip.encode(bytes);
    response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
  }
  response.contentLength = bytes.length;
  if (request.method != 'HEAD') response.add(bytes);
  await response.close();
  return request.method == 'HEAD' ? 0 : bytes.length;
}

/// Writes a pub API error: `{"error": {"code": ..., "message": ...}}`.
///
/// For 401/403, a `WWW-Authenticate: Bearer realm="pub", message="..."`
/// header makes `dart pub` print [message] and suggest `dart pub token add`.
Future<void> writeError(
  HttpRequest request,
  int status,
  String code,
  String message, {
  Map<String, String> extraHeaders = const {},
}) async {
  final response = request.response;
  if (status == HttpStatus.unauthorized || status == HttpStatus.forbidden) {
    response.headers.set(
      HttpHeaders.wwwAuthenticateHeader,
      'Bearer realm="pub", message="${message.replaceAll('"', "'")}"',
    );
  }
  await writeJson(
    request,
    {
      'error': {'code': code, 'message': message},
    },
    status: status,
    cacheControl: 'no-store',
    extraHeaders: extraHeaders,
  );
}

bool _acceptsGzip(HttpRequest request) =>
    (request.headers.value(HttpHeaders.acceptEncodingHeader) ?? '')
        .toLowerCase()
        .contains('gzip');

bool _matchesEtag(String? ifNoneMatch, String etag) {
  if (ifNoneMatch == null) return false;
  if (ifNoneMatch.trim() == '*') return true;
  return ifNoneMatch
      .split(',')
      .map((e) => e.trim().replaceFirst(RegExp('^W/'), ''))
      .contains(etag);
}
