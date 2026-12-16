import 'dart:io';

import '../config/relay_config.dart';

final RegExp _hostHeaderPattern = RegExp(
  r'^[A-Za-z0-9.\-]+(:\d{1,5})?$|^\[[0-9A-Fa-f:.]+\](:\d{1,5})?$',
);
final RegExp _prefixHeaderPattern = RegExp(r'^(/[A-Za-z0-9._~-]+)*/?$');

/// The externally visible base URL of the relay (ending with `/`) for
/// [request]. Archive URLs in rewritten metadata are built from it.
///
/// Uses `server.public_url` when configured. Otherwise the request's `Host`
/// header, and, when `trust_proxy_headers` is on, `X-Forwarded-Proto`,
/// `X-Forwarded-Host` and `X-Forwarded-Prefix`. Malformed headers fall back
/// to safe defaults rather than being echoed into URLs.
Uri publicBaseUrl(HttpRequest request, ServerConfig config, int boundPort) {
  final configured = config.publicUrl;
  if (configured != null) return configured;

  final headers = request.headers;
  var scheme = 'http';
  String? host;
  var prefix = '/';
  if (config.trustProxyHeaders) {
    final proto = _first(headers.value('x-forwarded-proto'))?.toLowerCase();
    if (proto == 'https' || proto == 'http') scheme = proto!;
    final forwardedHost = _first(headers.value('x-forwarded-host'));
    if (forwardedHost != null && _hostHeaderPattern.hasMatch(forwardedHost)) {
      host = forwardedHost;
    }
    final forwardedPrefix = _first(headers.value('x-forwarded-prefix'));
    if (forwardedPrefix != null &&
        forwardedPrefix.isNotEmpty &&
        _prefixHeaderPattern.hasMatch(forwardedPrefix)) {
      prefix = forwardedPrefix.endsWith('/')
          ? forwardedPrefix
          : '$forwardedPrefix/';
      if (!prefix.startsWith('/')) prefix = '/$prefix';
    }
  }
  final hostHeader = headers.value(HttpHeaders.hostHeader);
  if (host == null &&
      hostHeader != null &&
      _hostHeaderPattern.hasMatch(hostHeader)) {
    host = hostHeader;
  }
  host ??= 'localhost:$boundPort';
  return Uri.parse('$scheme://$host$prefix');
}

/// The first entry of a comma-separated forwarded header (the original
/// client side), trimmed.
String? _first(String? value) {
  if (value == null) return null;
  final first = value.split(',').first.trim();
  return first.isEmpty ? null : first;
}

/// The base URL of the route with [routePrefix] (`/` or `/name/`) under
/// [publicBase].
Uri routeBaseUrl(Uri publicBase, String routePrefix) =>
    publicBase.replace(path: '${publicBase.path}${routePrefix.substring(1)}');

/// The client address used for network restrictions: the socket peer, or
/// with `trust_proxy_headers` the **last** `X-Forwarded-For` entry.
///
/// Proxies append the address of the peer they received the request from
/// to the end of `X-Forwarded-For` (nginx's `$proxy_add_x_forwarded_for`,
/// cloud load balancers). Earlier entries were sent by the client and can be
/// forged, so only the entry added by the trusted proxy in front of the
/// relay is used. Repeated header lines are treated as one list.
InternetAddress? clientAddress(HttpRequest request, ServerConfig config) {
  if (config.trustProxyHeaders) {
    final lines = request.headers['x-forwarded-for'];
    if (lines != null && lines.isNotEmpty) {
      final entries = lines
          .expand((line) => line.split(','))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      if (entries.isNotEmpty) {
        // An unparsable last entry yields null, which denies access when
        // networks are restricted, rather than falling back to the proxy's
        // own (likely allowed) address.
        return InternetAddress.tryParse(entries.last);
      }
    }
  }
  return request.connectionInfo?.remoteAddress;
}
