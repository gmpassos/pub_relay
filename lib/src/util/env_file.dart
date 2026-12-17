/// The pub_relay env file: `<home>/pub_relay.env`, a `KEY=VALUE` file that
/// supplies environment variables (typically the secrets named by
/// `token_env:`) to a relay that does not inherit a shell environment, such
/// as one run by a service manager.
///
/// Secrets live in this file, readable only by its owner, rather than in the
/// service definition (a launchd plist, systemd unit or scheduled task),
/// which is often world-readable and gets printed by `service info`.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// Name of the env file inside the pub_relay home directory.
const String envFileName = 'pub_relay.env';

/// Valid variable names: what POSIX shells accept.
final RegExp _envNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// Whether [name] is a valid environment variable name.
bool isValidEnvName(String name) => _envNamePattern.hasMatch(name);

/// An env file that was read: its [path], its [values], and the 1-based
/// numbers of the lines that could not be understood ([malformedLines]).
class EnvFile {
  final String path;
  final Map<String, String> values;
  final List<int> malformedLines;

  const EnvFile({
    required this.path,
    required this.values,
    this.malformedLines = const [],
  });

  /// The variable names, sorted (what may be shown; values never are).
  List<String> get names => values.keys.toList()..sort();
}

/// The env file path inside the pub_relay [home] directory.
String envFilePath(String home) => p.join(home, envFileName);

/// Parses env file [content].
///
/// - One `KEY=VALUE` per line; an optional leading `export ` is ignored.
/// - Blank lines and lines starting with `#` are ignored.
/// - The value is trimmed, then one pair of surrounding single or double
///   quotes is removed. Nothing inside is interpreted: no escapes, no
///   `$VAR` interpolation and no inline comments, since a token may contain
///   any of `#`, `$` or `\`.
/// - A line without `=` or with an invalid name is reported through
///   [onMalformed] with its 1-based number and skipped.
/// - A later line wins over an earlier one with the same name.
Map<String, String> parseEnvFile(
  String content, {
  void Function(int lineNumber)? onMalformed,
}) {
  final values = <String, String>{};
  final lines = content.split(RegExp(r'\r?\n'));
  for (var i = 0; i < lines.length; i++) {
    final entry = _parseLine(lines[i]);
    switch (entry) {
      case null:
        continue;
      case (final String name, final String value):
        values[name] = value;
      case _MalformedLine():
        onMalformed?.call(i + 1);
    }
  }
  return values;
}

/// Marks a line [_parseLine] could not understand.
final class _MalformedLine {
  const _MalformedLine();
}

/// Parses one env file line: `null` for a blank or comment line, a
/// `(name, value)` record for an assignment, or [_MalformedLine].
///
/// Shared by [parseEnvFile] and [updateEnvFile], so the writer recognizes
/// exactly the assignments the reader does.
Object? _parseLine(String line) {
  var text = line.trim();
  if (text.isEmpty || text.startsWith('#')) return null;
  if (text.startsWith('export ')) text = text.substring(7).trimLeft();
  final equals = text.indexOf('=');
  if (equals <= 0) return const _MalformedLine();
  final name = text.substring(0, equals).trim();
  if (!isValidEnvName(name)) return const _MalformedLine();
  return (name, _unquote(text.substring(equals + 1).trim()));
}

/// [value] without one pair of matching surrounding quotes.
String _unquote(String value) {
  if (value.length >= 2) {
    final first = value[0];
    if ((first == '"' || first == "'") && value[value.length - 1] == first) {
      return value.substring(1, value.length - 1);
    }
  }
  return value;
}

/// [value] written so that [parseEnvFile] reads it back unchanged: quoted
/// when trimming or unquoting would otherwise alter it.
String _quoteForFile(String value) {
  final needsQuotes =
      value.isEmpty ||
      value.trim() != value ||
      value.startsWith('"') ||
      value.startsWith("'");
  return needsQuotes ? '"$value"' : value;
}

/// Reads the env file at [path], or returns `null` when it does not exist.
EnvFile? readEnvFile(String path) {
  final file = File(path);
  if (!file.existsSync()) return null;
  final malformed = <int>[];
  final values = parseEnvFile(
    file.readAsStringSync(),
    onMalformed: malformed.add,
  );
  return EnvFile(path: path, values: values, malformedLines: malformed);
}

/// Sets [values] in the env file at [path], creating it (and its directory)
/// when missing.
///
/// Existing assignments of those names are replaced in place; every other
/// line, comments included, is kept. New names are appended.
///
/// The file is written to a temporary file in the same directory, restricted
/// to its owner (see [restrictToOwner]) before any secret is written to it,
/// then renamed over [path], so a reader never sees a partial file and the
/// secrets are never readable by others, even briefly.
///
/// Throws [ArgumentError] for an invalid name or a value with a line break,
/// which this format cannot hold.
Future<void> updateEnvFile(String path, Map<String, String> values) async {
  for (final MapEntry(:key, :value) in values.entries) {
    if (!isValidEnvName(key)) {
      throw ArgumentError.value(key, 'name', 'not a valid variable name');
    }
    if (value.contains('\n') || value.contains('\r')) {
      throw ArgumentError.value(
        key,
        'value',
        'a value with a line break cannot be stored in $envFileName',
      );
    }
  }
  final file = File(path);
  final existing = file.existsSync()
      ? file.readAsStringSync().split(RegExp(r'\r?\n'))
      : <String>[];
  // A trailing newline leaves an empty last element; it is re-added below.
  if (existing.isNotEmpty && existing.last.isEmpty) existing.removeLast();

  // The first assignment of a name is replaced in place; later assignments
  // of it are dropped, since the reader lets the last one win and would
  // otherwise keep the old value.
  final written = <String>{};
  final lines = <String>[
    for (final line in existing)
      ...switch (_parseLine(line)) {
        (final String name, String _) when values.containsKey(name) =>
          written.add(name) ? ['$name=${_quoteForFile(values[name]!)}'] : [],
        _ => [line],
      },
    for (final MapEntry(:key, :value) in values.entries)
      if (!written.contains(key)) '$key=${_quoteForFile(value)}',
  ];

  await file.parent.create(recursive: true);
  final temp = File(
    p.join(
      file.parent.path,
      '.$envFileName.partial-${DateTime.now().microsecondsSinceEpoch}',
    ),
  );
  try {
    // Created empty and restricted first: the secrets are only written once
    // the file is private.
    await temp.writeAsString('');
    await restrictToOwner(temp.path);
    await temp.writeAsString('${lines.join('\n')}\n', flush: true);
    await temp.rename(file.path);
  } finally {
    if (temp.existsSync()) await temp.delete();
  }
}

/// Makes [path] readable and writable by its owner only.
///
/// - POSIX: mode 600.
/// - Windows: the inherited access rules are removed and full control is
///   granted only to the current user, SYSTEM and Administrators (by their
///   well-known SIDs, which do not depend on the system language).
///   Inheritance matters there: a file under `%ProgramData%`, the home of a
///   `--system` service, would otherwise inherit read access for every
///   local user (`BUILTIN\Users`).
Future<void> restrictToOwner(
  String path, {
  Map<String, String>? environment,
}) async {
  final ProcessResult result;
  if (Platform.isWindows) {
    final env = environment ?? Platform.environment;
    final user = env['USERNAME'];
    final domain = env['USERDOMAIN'];
    result = await Process.run('icacls', [
      path,
      '/inheritance:r',
      '/grant:r',
      if (user != null && user.isNotEmpty)
        '${domain == null || domain.isEmpty ? '' : '$domain\\'}$user:F',
      '*S-1-5-18:F', // SYSTEM
      '*S-1-5-32-544:F', // Administrators
    ]);
  } else {
    result = await Process.run('chmod', ['600', path]);
  }
  if (result.exitCode != 0) {
    throw FileSystemException(
      'cannot restrict permissions: '
      '${'${result.stderr}'.trim()}${'${result.stdout}'.trim()}',
      path,
    );
  }
}
