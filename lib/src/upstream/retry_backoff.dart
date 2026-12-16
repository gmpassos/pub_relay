import 'dart:io';
import 'dart:math';

import '../config/relay_config.dart';

/// The delay before retry number [retry] (1 for the first retry) under
/// [policy]: exponential backoff from [RetryPolicy.initialDelay], capped at
/// [RetryPolicy.maxDelay], with jitter so many relays (or many waiting
/// requests) do not retry in lockstep.
///
/// When the upstream sent `Retry-After` ([retryAfter]), that delay is used
/// instead, still capped at [RetryPolicy.maxDelay] so a hostile or confused
/// upstream cannot park requests for hours.
Duration backoffDelay(
  RetryPolicy policy,
  int retry, {
  Duration? retryAfter,
  Random? random,
}) {
  final maxMicros = policy.maxDelay.inMicroseconds;
  if (retryAfter != null) {
    return Duration(microseconds: min(retryAfter.inMicroseconds, maxMicros));
  }
  final exponent = min(retry - 1, 30);
  final base = min(
    policy.initialDelay.inMicroseconds * (1 << exponent),
    maxMicros,
  );
  // "Equal jitter": half fixed, half random. Keeps a meaningful minimum wait
  // while still spreading retries out.
  final jitter = (random ?? _random).nextDouble() * base / 2;
  return Duration(microseconds: (base / 2 + jitter).round());
}

final Random _random = Random();

/// Parses a `Retry-After` header given in seconds. HTTP dates are not
/// supported (rare for APIs) and yield `null`, falling back to backoff.
Duration? parseRetryAfter(HttpHeaders headers) {
  final value = headers.value(HttpHeaders.retryAfterHeader);
  if (value == null) return null;
  final seconds = int.tryParse(value.trim());
  return seconds == null || seconds < 0 ? null : Duration(seconds: seconds);
}

/// Whether an upstream answer with [statusCode] is worth retrying: server
/// errors and rate limiting. Other 4xx answers are definitive.
bool isRetryableStatus(int statusCode) =>
    statusCode == 429 || statusCode == 408 || statusCode >= 500;
