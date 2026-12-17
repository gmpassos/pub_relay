/// The `pub_relay` service installed on this machine, and how to run a
/// command with administrator rights to act on a system-scope one.
///
/// Ported from omnyshell (`lib/src/application/update/service_targets.dart`),
/// for pub_relay's single service.
library;

import 'dart:io';

import 'package:dart_service_manager/dart_service_manager.dart' as svc;

/// The package name `dart_service_manager` records the service under.
const String servicePackage = 'pub_relay';

/// The name of pub_relay's one service.
const String serviceName = 'relay';

/// An installed `pub_relay` service.
class InstalledService {
  final svc.ServiceScope scope;

  /// Whether this user's service registry has it. A system service installed
  /// with `sudo` is recorded in root's registry instead, and is found only
  /// by its OS definition; acting on it needs root, whose registry has it.
  final bool registered;

  /// Its live status, when [registered].
  final svc.ServiceStatus? status;

  const InstalledService({
    required this.scope,
    required this.registered,
    this.status,
  });

  /// Whether changing it needs root/Administrator.
  bool get needsElevation => scope == svc.ServiceScope.system;

  @override
  String toString() =>
      '$serviceName (${scope.name} scope'
      '${status == null ? '' : ', ${status!.name}'})';
}

/// The installed pub_relay service, or `null`: from this user's registry
/// ([manager]) and, for a system service recorded under another user (root),
/// from its OS definition: `/etc/systemd/system` (Linux) or
/// `/Library/LaunchDaemons` (macOS). On Windows an Administrator prompt runs
/// as the same user, so the registry already has it.
Future<InstalledService?> findInstalledService(
  svc.DartServiceManager manager, {
  String? operatingSystem,
  bool Function(String path)? exists,
}) async {
  final os = operatingSystem ?? Platform.operatingSystem;
  final fileExists = exists ?? (String path) => File(path).existsSync();
  try {
    final info = await manager.describe(servicePackage, serviceName);
    return InstalledService(
      scope: info.entry.scope,
      registered: true,
      status: info.status,
    );
  } on svc.ServiceNotFoundException {
    // Not in this user's registry; maybe a system service root installed.
  } on svc.ServiceManagerException {
    // An unreadable registry: fall through to the OS definition.
  }
  final definition = systemDefinitionPath(operatingSystem: os);
  if (definition != null && fileExists(definition)) {
    return const InstalledService(
      scope: svc.ServiceScope.system,
      registered: false,
    );
  }
  return null;
}

/// Where the system-scope pub_relay service is defined on
/// [operatingSystem], or `null` where that is not a file (Windows' Task
/// Scheduler).
String? systemDefinitionPath({String? operatingSystem}) {
  final d = svc.ServiceDescriptor(
    packageName: servicePackage,
    serviceName: serviceName,
    executablePath: '',
    scope: svc.ServiceScope.system,
  );
  return switch (operatingSystem ?? Platform.operatingSystem) {
    'linux' => '/etc/systemd/system/${d.systemName}.service',
    'macos' => '/Library/LaunchDaemons/${d.launchdLabel}.plist',
    _ => null,
  };
}

/// [argv] run with administrator rights by asking for them:
///
/// - POSIX: `sudo`, which prompts for the password.
/// - Windows: PowerShell's `Start-Process -Verb RunAs`, which shows the UAC
///   prompt and runs [argv] in a new elevated window, waiting for it and
///   passing its exit code on. Its output stays in that window, so the
///   command should write a log ([argv] is expected to). Declining the
///   prompt makes `Start-Process` fail; that exits [uacDeclinedExitCode],
///   never 0.
List<String> elevatedCommand(List<String> argv, {String? operatingSystem}) {
  final os = operatingSystem ?? Platform.operatingSystem;
  if (os == 'windows') {
    String ps(String s) => "'${s.replaceAll("'", "''")}'";
    final args = argv.skip(1).map(_windowsArg).join(' ');
    return [
      'powershell',
      '-NoProfile',
      '-Command',
      'try { \$p = Start-Process -FilePath ${ps(argv.first)} '
          '${args.isEmpty ? '' : '-ArgumentList ${ps(args)} '}'
          '-Verb RunAs -Wait -PassThru -ErrorAction Stop; exit \$p.ExitCode } '
          'catch { exit $uacDeclinedExitCode }',
    ];
  }
  return ['sudo', ...argv];
}

/// The exit code of [elevatedCommand] on Windows when the UAC prompt was
/// declined (or could not be shown): `ERROR_CANCELLED`.
const int uacDeclinedExitCode = 1223;

/// [argv] as one command line to show the user (POSIX shell quoting, or
/// Windows quoting on Windows).
String displayCommand(List<String> argv, {String? operatingSystem}) {
  final windows = (operatingSystem ?? Platform.operatingSystem) == 'windows';
  return argv
      .map(
        (a) => windows
            ? _windowsArg(a)
            : (RegExp(r'^[A-Za-z0-9_@%+=:,./-]+$').hasMatch(a)
                  ? a
                  : shellQuote(a)),
      )
      .join(' ');
}

/// [s] single-quoted for a POSIX shell.
String shellQuote(String s) => "'${s.replaceAll("'", r"'\''")}'";

/// [a] quoted for a Windows command line (`CommandLineToArgvW` rules).
String _windowsArg(String a) {
  if (a.isNotEmpty && !RegExp(r'[\s"]').hasMatch(a)) return a;
  final escaped = a
      .replaceAllMapped(RegExp(r'(\\*)"'), (m) => '${m[1]}${m[1]}\\"')
      .replaceAllMapped(RegExp(r'(\\+)$'), (m) => '${m[1]}${m[1]}');
  return '"$escaped"';
}
