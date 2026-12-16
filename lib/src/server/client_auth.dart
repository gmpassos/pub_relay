import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../config/relay_config.dart';

/// Result of checking a client's relay credentials.
sealed class ClientAuthResult {
  const ClientAuthResult();
}

/// The client may proceed; [token] is the matching token, or `null` when
/// authentication is not required.
final class ClientAuthorized extends ClientAuthResult {
  final ClientToken? token;
  const ClientAuthorized(this.token);
}

/// No credentials, or unknown credentials (HTTP 401).
final class ClientUnauthenticated extends ClientAuthResult {
  final String message;
  const ClientUnauthenticated(this.message);
}

/// Valid credentials that do not grant this access (HTTP 403).
final class ClientForbidden extends ClientAuthResult {
  final String message;
  const ClientForbidden(this.message);
}

/// Checks the relay's own bearer tokens.
class ClientAuthenticator {
  final SecurityConfig _security;

  /// SHA-256 of each configured token, so the lookup compares fixed-length
  /// digests in constant time instead of comparing secrets directly.
  final List<(List<int>, ClientToken)> _tokenDigests;

  ClientAuthenticator(this._security)
    : _tokenDigests = [
        for (final token in _security.tokens)
          (sha256.convert(utf8.encode(token.token.value)).bytes, token),
      ];

  /// The token in [request]'s `Authorization` header, if any: a `Bearer`
  /// token (dart pub, `http.extraHeader`), or the password of `Basic`
  /// credentials (git credential helpers; the user name is ignored).
  static String? bearerToken(HttpRequest request) {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header == null) return null;
    final bearer = RegExp(
      r'^Bearer\s+(\S+)\s*$',
      caseSensitive: false,
    ).firstMatch(header);
    if (bearer != null) return bearer.group(1);
    final basic = RegExp(
      r'^Basic\s+([A-Za-z0-9+/=]+)\s*$',
      caseSensitive: false,
    ).firstMatch(header);
    if (basic == null) return null;
    try {
      final decoded = utf8.decode(base64.decode(basic.group(1)!));
      final colon = decoded.indexOf(':');
      if (colon < 0) return null;
      final password = decoded.substring(colon + 1);
      return password.isEmpty ? null : password;
    } on FormatException {
      return null;
    }
  }

  /// The configured token matching [presented], or `null`.
  ClientToken? _find(String presented) {
    final digest = sha256.convert(utf8.encode(presented)).bytes;
    ClientToken? found;
    for (final (candidate, token) in _tokenDigests) {
      // Check every token (no early exit) with a constant-time comparison.
      if (_constantTimeEquals(candidate, digest)) found = token;
    }
    return found;
  }

  /// May [request] use [upstreamId]?
  ClientAuthResult authorizeUpstream(HttpRequest request, String upstreamId) {
    final presented = bearerToken(request);
    if (presented == null) {
      return _security.authRequired
          ? const ClientUnauthenticated(
              'pub_relay requires a token: run `dart pub token add <relay url>`',
            )
          : const ClientAuthorized(null);
    }
    final token = _find(presented);
    if (token == null) {
      // A token was sent but is not ours. When auth is optional, ignore it
      // rather than failing (pub sends tokens it holds for the URL).
      return _security.authRequired
          ? const ClientUnauthenticated('pub_relay rejected the token')
          : const ClientAuthorized(null);
    }
    if (!token.allows(upstreamId)) {
      return ClientForbidden(
        'token "${token.name}" may not access repository "$upstreamId"',
      );
    }
    return ClientAuthorized(token);
  }

  /// May [request] use the relay at all (for endpoints not tied to one
  /// upstream, like `/-/client-config`)? With a valid token the result
  /// carries it, so callers can apply its scopes.
  ClientAuthResult authorizeAny(HttpRequest request) {
    final presented = bearerToken(request);
    final token = presented == null ? null : _find(presented);
    if (token != null) return ClientAuthorized(token);
    if (!_security.authRequired) return const ClientAuthorized(null);
    return ClientUnauthenticated(
      presented == null
          ? 'pub_relay requires a token'
          : 'pub_relay rejected the token',
    );
  }

  /// May [request] read statistics?
  ClientAuthResult authorizeStats(HttpRequest request) {
    if (!_security.statsRequireAdmin) return const ClientAuthorized(null);
    final presented = bearerToken(request);
    if (presented == null) {
      return const ClientUnauthenticated('statistics require an admin token');
    }
    final token = _find(presented);
    if (token == null) {
      return const ClientUnauthenticated('pub_relay rejected the token');
    }
    if (!token.admin) {
      return ClientForbidden('token "${token.name}" is not an admin token');
    }
    return ClientAuthorized(token);
  }
}

bool _constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
