part of 'cli.dart';

// `pub_relay update`: updates this installation the way it was installed
// (`dart install` or `dart pub global activate`, from the same source), then
// refreshes the installed service so it runs the new version. Ported from
// omnyshell's `update` command, for pub_relay's single service; omnyshell's
// detached refresh (for an update run inside the service's own session) has
// no counterpart here.

/// `pub_relay update`.
///
/// The service is refreshed by the *new* binary (`update
/// --refresh-services`): a service records the executable that installed
/// it, and only the new one records itself. A system service needs
/// administrator rights: unless already elevated, `sudo` (POSIX) or a UAC
/// prompt (Windows) asks for them, or the command to run as administrator
/// is printed.
class _UpdateCommand extends Command<int> {
  final _CliContext context;

  _UpdateCommand(this.context) {
    argParser
      ..addFlag(
        'check',
        negatable: false,
        help:
            'Only report the installed and latest versions and the installed '
            'service; change nothing.',
      )
      ..addOption(
        'to',
        valueHelp: 'version',
        help:
            'Install this version rather than the latest (a package from '
            'pub.dev or another repository).',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Reinstall even when already up to date.',
      )
      ..addFlag(
        'service',
        defaultsTo: true,
        help: 'Refresh the installed service to the new version.',
      )
      ..addFlag(
        'elevate',
        defaultsTo: true,
        help:
            'Ask for administrator rights (sudo, or the Windows UAC prompt) to '
            'refresh a system service. With --no-elevate, print the command '
            'to run as administrator instead.',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'Print what would be run, and run nothing.',
      )
      ..addFlag(
        'yes',
        abbr: 'y',
        negatable: false,
        help: 'Do not ask for confirmation.',
      )
      // Internal: the step the updated binary runs to refresh the service.
      ..addFlag('refresh-services', negatable: false, hide: true)
      ..addOption('log', hide: true);
  }

  @override
  String get name => 'update';

  @override
  String get description =>
      'Update pub_relay the way it was installed (dart install or dart pub '
      'global activate), and the service running it.';

  StringSink get out => context.out;
  StringSink get err => context.err;
  UpdateProcesses get processes => context.updateProcesses;

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args['refresh-services'] as bool) {
      return _refreshService(logPath: args['log'] as String?);
    }

    final install = context.detectInstall();
    if (install == null) {
      err.writeln(
        'This pub_relay was not installed with `dart install` or `dart pub '
        'global activate` (it runs from ${Platform.script.toFilePath()}), so '
        'it cannot be updated in place. Update it the way it was installed, '
        'or install it with `dart pub global activate pub_relay`.',
      );
      return ExitCodes.failure;
    }
    out.writeln(
      'Installed: ${install.package} ${install.version}, via '
      '`${install.method.command}` from ${install.source}.',
    );
    final misuse = sudoMisuse(install, environment: context.baseEnvironment);
    if (misuse != null) {
      err.writeln(misuse);
      return ExitCodes.usage;
    }

    final to = args['to'] as String?;
    if (to != null && !install.canTargetVersion) {
      err.writeln(
        '--to needs a package from pub.dev or another repository; this one '
        'comes from ${install.source}.',
      );
      return ExitCodes.usage;
    }
    String? target = to;
    var latestUnknown = false;
    if (install.source case final HostedSource hosted) {
      final latest = await context.latestVersion(install.package, hosted);
      latestUnknown = latest == null;
      out.writeln(
        latest == null
            ? 'Latest:    unknown (could not ask $hosted).'
            : 'Latest:    $latest',
      );
      target ??= latest;
    } else {
      out.writeln(
        'Its source has no version list: updating reinstalls from it.',
      );
    }
    final upToDate =
        target != null &&
        (target == install.version ||
            (to == null && !isNewerVersion(target, install.version)));

    // Found even with --no-service, to warn about leaving it behind.
    final withService = args['service'] as bool;
    final service = await findInstalledService(
      context.serviceManager(verbose: false),
    );
    if (service != null) out.writeln('Service:   $service');

    final force = args['force'] as bool;
    if (args['check'] as bool) {
      out.writeln(
        upToDate
            ? 'pub_relay is up to date.'
            : latestUnknown && to == null
            ? 'Could not tell whether an update is available.'
            : (target == null
                  ? 'Run `pub_relay update` to reinstall from its source.'
                  : 'Update available: run `pub_relay update`.'),
      );
      return ExitCodes.ok;
    }
    if (upToDate && !force) {
      out.writeln('pub_relay is up to date (--force reinstalls anyway).');
      return ExitCodes.ok;
    }
    // Without the latest version there is no telling whether anything would
    // change: reinstalling blindly would restart the service every time (a
    // repository that needs a token answers no one but pub).
    if (latestUnknown && to == null && !force) {
      err.writeln(
        'Could not tell the latest version (offline, or a repository that '
        'needs a token); nothing changed. Use --to <version>, or --force to '
        'reinstall anyway.',
      );
      return ExitCodes.unavailable;
    }

    final dart = install.method == InstallMethod.pubGlobal
        ? Platform.resolvedExecutable
        : _findOnPath('dart');
    if (dart == null) {
      err.writeln('`dart` is not on PATH; it is needed to run `dart install`.');
      return ExitCodes.unavailable;
    }
    final command = install.updateCommand(dart: dart, version: to);
    final elevated = await processes.isElevated();

    out
      ..writeln()
      ..writeln('Will run:  ${displayCommand(command)}');
    if (withService && service != null) {
      out.writeln(
        'Then refresh the "$serviceName" service (${service.scope.name} scope'
        '${service.needsElevation && !elevated ? ', needs administrator rights' : ''}).',
      );
    } else if (service != null) {
      _warnStaleService(install, service);
    }
    if (args['dry-run'] as bool) return ExitCodes.ok;
    if (!(args['yes'] as bool) && processes.hasTerminal()) {
      out.write('Continue? [Y/n] ');
      final answer = stdin.readLineSync()?.trim().toLowerCase() ?? '';
      if (answer == 'n' || answer == 'no') {
        out.writeln('Cancelled; nothing changed.');
        return ExitCodes.ok;
      }
    }

    final code = await processes.runInherited(command);
    if (code != 0) {
      err.writeln(
        '`${displayCommand(command.skip(1).toList())}` failed (exit $code); '
        'the installation and service were left as they were.'
        '${Platform.isWindows && install.method == InstallMethod.dartInstall ? ' If Windows reported a file in use, run that command from a terminal while no pub_relay is running, then `pub_relay service reinstall`.' : ''}',
      );
      return ExitCodes.failure;
    }

    final launcher = install.directLauncher(dart: dart, version: target);
    if (launcher == null) {
      out.writeln('Updated, but the new pub_relay could not be located.');
      if (service != null) _warnStaleService(install, service);
      return ExitCodes.ok;
    }
    final now = await processes.versionOf(launcher);
    out.writeln('Now:       pub_relay ${now ?? '?'}');
    if (target != null && now != null && now != target) {
      out.writeln(
        'warning: expected pub_relay $target, but the installation reports '
        '$now.',
      );
    }
    if (service != null && withService) {
      return _refreshInstalled(
        install,
        service,
        launcher,
        elevated: elevated,
        mayElevate: args['elevate'] as bool,
      );
    }
    return ExitCodes.ok;
  }

  /// Warns that [service] still runs the version installed before: with
  /// `dart install`, from a binary the update replaced (it fails to start
  /// until refreshed); with `dart pub global activate`, the old version
  /// until restarted. Prints how to refresh it.
  void _warnStaleService(Installation install, InstalledService service) {
    out
      ..writeln(
        install.method == InstallMethod.dartInstall
            ? 'warning: the service runs the binary `dart install` replaces; '
                  'it fails to start (at the next restart or reboot) until '
                  'refreshed:'
            : 'note: the service keeps running the old version until '
                  'refreshed:',
      )
      ..writeln(
        '  ${service.needsElevation ? (Platform.isWindows ? '(as Administrator) ' : 'sudo ') : ''}'
        'pub_relay service reinstall',
      );
  }

  /// Refreshes [service] by running the new binary ([launcher]) for it: a
  /// user service directly, a system service with administrator rights:
  /// already held, asked for, or left to the user with the command printed.
  Future<int> _refreshInstalled(
    Installation install,
    InstalledService service,
    List<String> launcher, {
    required bool elevated,
    required bool mayElevate,
  }) async {
    final home = pubRelayHome(environment: context.baseEnvironment);
    final logDir = home ?? Directory.systemTemp.path;
    final logFile = File(p.join(logDir, 'update.log'));
    // The elevated run logs apart: as root it would create the user's log
    // root-owned, and later unelevated runs could not append to it.
    final adminLogFile = File(p.join(logDir, 'update-admin.log'));
    logFile.parent.createSync(recursive: true);

    List<String> refresh(File log) => [
      ...launcher,
      'update',
      '--refresh-services',
      '--log',
      log.path,
    ];

    var refreshed = false;
    if (!service.needsElevation) {
      refreshed = await processes.runInherited(refresh(logFile)) == 0;
    } else {
      final command = refresh(elevated ? logFile : adminLogFile);
      if (elevated) {
        refreshed = await processes.runInherited(command) == 0;
      } else if (mayElevate && processes.hasTerminal()) {
        out.writeln(
          Platform.isWindows
              ? 'The system service needs administrator rights: approve the '
                    'Windows prompt.'
              : 'The system service needs administrator rights: sudo asks '
                    'for your password.',
        );
        final before = adminLogFile.existsSync()
            ? adminLogFile.lengthSync()
            : 0;
        final code = await processes.runInherited(elevatedCommand(command));
        if (Platform.isWindows && adminLogFile.existsSync()) {
          // The elevated run had its own window; show what it did.
          final raf = adminLogFile.openSync()..setPositionSync(before);
          out.write(utf8.decode(raf.readSync(1 << 20)));
          raf.closeSync();
        }
        if (code == uacDeclinedExitCode && Platform.isWindows) {
          out.writeln('The administrator prompt was declined.');
        }
        refreshed = code == 0;
        if (!refreshed) _printAdminCommand(command);
      } else {
        _printAdminCommand(command);
      }
    }
    if (!refreshed) {
      _warnStaleService(install, service);
      err.writeln(
        'pub_relay was updated, but the service was not refreshed (see '
        'above, ${logFile.path} and ${adminLogFile.path}).',
      );
      return ExitCodes.failure;
    }
    return ExitCodes.ok;
  }

  void _printAdminCommand(List<String> command) {
    out
      ..writeln('Refresh the system service as administrator:')
      ..writeln(
        Platform.isWindows
            ? '  ${displayCommand(command)}   (in a terminal run as Administrator)'
            : '  ${displayCommand(['sudo', ...command])}',
      );
  }

  /// The worker the new binary runs: reinstalls the service for this
  /// executable from its recorded configuration, restarting it only if it
  /// was running. Progress also goes to [logPath], best effort.
  Future<int> _refreshService({String? logPath}) async {
    // The log is best effort: a log that cannot be written (say, left
    // root-owned by an older run) must not fail a refresh that worked.
    var logWarned = false;
    void say(String message) {
      out.writeln(message);
      if (logPath == null) return;
      try {
        File(logPath).writeAsStringSync(
          '${DateTime.now().toIso8601String()} $message\n',
          mode: FileMode.append,
          flush: true,
        );
      } on FileSystemException catch (e) {
        if (!logWarned) {
          logWarned = true;
          err.writeln('warning: cannot write $logPath: ${e.message}');
        }
      }
    }

    final manager = context.serviceManager(verbose: false);
    try {
      final (:descriptor, :status) = await _installedServiceForThisExecutable(
        manager,
        context,
      );
      final problem = _configProblemOf(descriptor, context);
      if (problem != null) {
        say(
          'Did not refresh the "$serviceName" service: its configuration is '
          'not valid for pub_relay $pubRelayVersion, so it would fail to '
          'start.\n$problem\nFix the configuration, then run `pub_relay '
          'service reinstall` (or `service reconfigure` with new options).',
        );
        return ExitCodes.config;
      }
      final wasRunning = status == svc.ServiceStatus.running;
      await manager.reinstall(descriptor, startNow: wasRunning);
      say(
        'Refreshed the "$serviceName" service (${descriptor.scope.name} '
        'scope, pub_relay $pubRelayVersion)'
        '${wasRunning ? ' and restarted it' : '; it stays stopped'}.',
      );
      return ExitCodes.ok;
    } on Object catch (e) {
      say('Could not refresh the "$serviceName" service: $e');
      return ExitCodes.failure;
    }
  }
}

/// Runs [argv] with this terminal as its stdin/stdout/stderr (so `sudo` and
/// the installers can prompt and show progress); returns its exit code.
Future<int> _runInherited(List<String> argv) async {
  final process = await Process.start(
    argv.first,
    argv.skip(1).toList(),
    mode: ProcessStartMode.inheritStdio,
    // A Windows `.bat`/`.cmd` shim (`dart.bat` from some installers) only
    // runs through the shell.
    runInShell:
        Platform.isWindows &&
        RegExp(r'\.(bat|cmd)$', caseSensitive: false).hasMatch(argv.first),
  );
  return process.exitCode;
}

/// The version `pub_relay --version` reports through [launcher], or `null`.
Future<String?> _versionOf(List<String> launcher) async {
  try {
    final r = await Process.run(launcher.first, [
      ...launcher.skip(1),
      '--version',
    ]);
    return RegExp(r'pub_relay (\S+)').firstMatch('${r.stdout}')?.group(1);
  } on Object {
    return null;
  }
}

/// The full path of [name] on `PATH`, or `null`.
String? _findOnPath(String name) {
  try {
    final r = Process.runSync(Platform.isWindows ? 'where' : 'which', [name]);
    if (r.exitCode != 0) return null;
    final first = '${r.stdout}'.split(RegExp(r'\r?\n')).first.trim();
    return first.isEmpty ? null : first;
  } on ProcessException {
    return null;
  }
}

/// Whether this process runs as root/Administrator.
Future<bool> _isElevated() async {
  try {
    return await const svc.SystemPrivilegeChecker().isElevated();
  } on Object {
    return false;
  }
}
