/// Locating the user's home directory and the pub_relay home directory
/// (default configuration file and cache).
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// Environment variable that overrides the pub_relay home directory.
const String pubRelayHomeEnvVar = 'PUB_RELAY_HOME';

/// Name of the configuration file inside the pub_relay home directory (and
/// the one looked up in the current directory).
const String configFileName = 'pub_relay.yaml';

/// Name of the cache directory inside the pub_relay home directory.
const String homeCacheDirName = 'cache';

/// The pub_relay home directory: `$PUB_RELAY_HOME` when set, otherwise
/// `~/.pub_relay` on macOS and Linux and `%USERPROFILE%\pub_relay` on
/// Windows (a dot-directory is the Unix convention for per-user state;
/// Windows has no such convention). `null` when no home directory can be
/// determined.
///
/// [isWindows] defaults to the current platform; tests pass it to check
/// both layouts.
String? pubRelayHome({Map<String, String>? environment, bool? isWindows}) {
  final env = environment ?? Platform.environment;
  final override = env[pubRelayHomeEnvVar];
  if (override != null && override.trim().isNotEmpty) {
    return p.normalize(p.absolute(override.trim()));
  }
  final windows = isWindows ?? Platform.isWindows;
  final home = resolveUserHome(environment: env, isWindows: windows);
  if (home == null) return null;
  final context = windows ? p.windows : p.posix;
  return context.join(home, windows ? 'pub_relay' : '.pub_relay');
}

/// The current user's home directory, or `null` when there is none.
///
/// On Windows that is `USERPROFILE` (falling back to `HOME`): Git Bash,
/// MSYS and Cygwin set `HOME` to other places, and the documented location
/// is under the user profile. On macOS and Linux it is `HOME`.
///
/// A relay started by a service manager often has no `HOME`: systemd gives
/// a system unit a minimal environment and sets `HOME` only when the unit
/// asks for it, and a bare container provides neither `HOME` nor `USER`.
/// Then the password database is consulted, by user name and then by uid
/// (`/etc/passwd` is read directly rather than shelling out to `getent`).
/// A home found there is used only if it is a real, existing directory:
/// system accounts often carry placeholders (`/nonexistent`, `/`), and
/// building a cache under those would fail or land in the wrong place, so
/// `null` is returned instead and callers keep their working-directory
/// fallback. [directoryExists] is overridable for tests.
///
/// Ported from omnyshell's `resolveUserHome`.
String? resolveUserHome({
  Map<String, String>? environment,
  bool? isWindows,
  String passwdPath = '/etc/passwd',
  String procStatusPath = '/proc/self/status',
  bool Function(String path)? directoryExists,
}) {
  final env = environment ?? Platform.environment;
  final windows = isWindows ?? Platform.isWindows;
  String? nonEmpty(String? value) =>
      value == null || value.isEmpty ? null : value;
  final home = windows
      ? nonEmpty(env['USERPROFILE']) ?? nonEmpty(env['HOME'])
      : nonEmpty(env['HOME']);
  if (home != null && home.isNotEmpty) return home;
  if (windows) return null;

  final exists =
      directoryExists ?? (String path) => Directory(path).existsSync();
  String? usable(String? path) =>
      path != null && !_placeholderHomes.contains(path) && exists(path)
      ? path
      : null;

  // systemd sets USER for a system unit even when it withholds HOME, so a
  // lookup by name is the common case.
  final user = env['USER'] ?? env['LOGNAME'];
  if (user != null && user.isNotEmpty) {
    final byName = usable(_passwdHome(passwdPath, (f) => f.first == user));
    if (byName != null) return byName;
  }

  // Otherwise the real uid, which is always available on Linux.
  final uid = _selfUid(procStatusPath);
  if (uid != null) {
    final byUid = usable(_passwdHome(passwdPath, (f) => f[2] == '$uid'));
    if (byUid != null) return byUid;
    // Trimmed images may lack a password database; root's home is standard.
    if (uid == 0) return usable('/root');
  }
  return user == 'root' ? usable('/root') : null;
}

/// Home fields that system accounts use to mean "no home directory".
const Set<String> _placeholderHomes = {
  '/',
  '/nonexistent',
  '/dev/null',
  '/var/empty',
};

/// The home field of the first password entry [matches] accepts, or `null`.
String? _passwdHome(String passwdPath, bool Function(List<String>) matches) {
  try {
    final file = File(passwdPath);
    if (!file.existsSync()) return null;
    for (final line in file.readAsLinesSync()) {
      // name:password:uid:gid:gecos:home:shell
      final fields = line.split(':');
      if (fields.length > 5 && matches(fields)) {
        return fields[5].isEmpty ? null : fields[5];
      }
    }
  } on Object {
    // An unreadable password database just means "unknown".
  }
  return null;
}

/// This process's real uid from `/proc` (Linux only; `null` elsewhere).
int? _selfUid(String procStatusPath) {
  try {
    final file = File(procStatusPath);
    if (!file.existsSync()) return null;
    for (final line in file.readAsLinesSync()) {
      // `Uid:\t<real>\t<effective>\t<saved>\t<fs>`
      if (!line.startsWith('Uid:')) continue;
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length > 1) return int.tryParse(parts[1]);
    }
  } on Object {
    // Not Linux, or /proc is not mounted.
  }
  return null;
}
