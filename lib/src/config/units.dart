/// Parsing and formatting of the human-friendly durations and byte sizes used
/// in the YAML configuration (`10m`, `500ms`, `256MB`, `1GiB`).
library;

final RegExp _durationPattern = RegExp(r'^(\d+(?:\.\d+)?)\s*(ms|s|m|h|d)?$');

/// Parses a duration such as `500ms`, `30s`, `10m`, `2h`, `1d` or a bare
/// number of seconds (`30`, `0`).
///
/// Returns `null` when [input] is not a valid duration.
Duration? parseDuration(Object? input) {
  if (input is int) {
    return input < 0 ? null : Duration(seconds: input);
  }
  if (input is double) {
    return input < 0 ? null : Duration(microseconds: (input * 1e6).round());
  }
  if (input is! String) return null;
  final match = _durationPattern.firstMatch(input.trim().toLowerCase());
  if (match == null) return null;
  final value = double.parse(match.group(1)!);
  final microsPerUnit = switch (match.group(2)) {
    'ms' => 1000,
    's' || null => 1000000,
    'm' => 60 * 1000000,
    'h' => 3600 * 1000000,
    'd' => 86400 * 1000000,
    _ => throw StateError('unreachable'),
  };
  return Duration(microseconds: (value * microsPerUnit).round());
}

final RegExp _sizePattern = RegExp(
  r'^(\d+(?:\.\d+)?)\s*(b|kb|kib|mb|mib|gb|gib|tb|tib)?$',
);

/// Parses a byte size such as `512`, `64KB`, `256MB`, `1GiB`.
///
/// Decimal (`KB`, `MB`) and binary (`KiB`, `MiB`) suffixes are both accepted
/// with their standard meanings. Returns `null` when [input] is not a valid
/// size.
int? parseByteSize(Object? input) {
  if (input is int) return input < 0 ? null : input;
  if (input is! String) return null;
  final match = _sizePattern.firstMatch(input.trim().toLowerCase());
  if (match == null) return null;
  final value = double.parse(match.group(1)!);
  final multiplier = switch (match.group(2)) {
    'b' || null => 1,
    'kb' => 1000,
    'kib' => 1024,
    'mb' => 1000 * 1000,
    'mib' => 1024 * 1024,
    'gb' => 1000 * 1000 * 1000,
    'gib' => 1024 * 1024 * 1024,
    'tb' => 1000 * 1000 * 1000 * 1000,
    'tib' => 1024 * 1024 * 1024 * 1024,
    _ => throw StateError('unreachable'),
  };
  return (value * multiplier).round();
}

/// Formats [bytes] with a binary suffix (`1.5 MiB`), for logs and the CLI.
String formatBytes(num bytes) {
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value.abs() >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return unit == 0
      ? '${bytes.round()} B'
      : '${value.toStringAsFixed(value >= 100 ? 0 : 1)} ${units[unit]}';
}

/// Formats [duration] compactly (`250ms`, `10m`, `1h30m`), for logs.
String formatDuration(Duration duration) {
  if (duration == Duration.zero) return '0s';
  if (duration.inMilliseconds < 1000) return '${duration.inMilliseconds}ms';
  final parts = <String>[];
  var rest = duration;
  if (rest.inDays > 0) {
    parts.add('${rest.inDays}d');
    rest -= Duration(days: rest.inDays);
  }
  if (rest.inHours > 0) {
    parts.add('${rest.inHours}h');
    rest -= Duration(hours: rest.inHours);
  }
  if (rest.inMinutes > 0) {
    parts.add('${rest.inMinutes}m');
    rest -= Duration(minutes: rest.inMinutes);
  }
  if (rest.inSeconds > 0) parts.add('${rest.inSeconds}s');
  return parts.join();
}
