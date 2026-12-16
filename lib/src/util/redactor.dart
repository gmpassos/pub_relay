import '../config/relay_config.dart';

/// Scrubs credentials from text before it is logged or returned to a client.
///
/// Error messages are built so they do not contain secrets in the first
/// place (tokens travel in headers, never URLs); this is the safety net for
/// text the relay does not control, such as exception messages from the
/// platform or an upstream.
class Redactor {
  /// Known secret values, longest first so a secret containing another is
  /// replaced whole.
  final List<String> _secrets;

  Redactor(Iterable<Secret> secrets)
    : _secrets =
          secrets
              .map((s) => s.value)
              .where((v) => v.length >= 4)
              .toSet()
              .toList()
            ..sort((a, b) => b.length - a.length);

  /// A redactor that only applies the generic patterns.
  Redactor.none() : _secrets = const [];

  static final RegExp _authorizationPattern = RegExp(
    r'(Bearer|Basic|Token)\s+[A-Za-z0-9._~+/=-]+',
    caseSensitive: false,
  );

  static final RegExp _userInfoPattern = RegExp(r'(https?://)[^/@\s]+@');

  /// Query parameters that commonly carry credentials in signed URLs.
  static final RegExp _sensitiveQueryPattern = RegExp(
    r'([?&](?:token|access_token|signature|sig|x-goog-signature|'
    r'x-amz-signature|key|api_key)=)[^&\s]+',
    caseSensitive: false,
  );

  /// [text] with secrets replaced by `***`.
  String redact(String text) {
    var out = text;
    for (final secret in _secrets) {
      out = out.replaceAll(secret, '***');
    }
    return out
        .replaceAllMapped(_authorizationPattern, (m) => '${m[1]} ***')
        .replaceAllMapped(_userInfoPattern, (m) => '${m[1]}***@')
        .replaceAllMapped(_sensitiveQueryPattern, (m) => '${m[1]}***');
  }
}
