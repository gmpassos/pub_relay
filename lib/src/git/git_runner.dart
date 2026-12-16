/// Runs the `git` executable for mirroring and serving repositories, in a
/// locked-down environment.
///
/// Every invocation:
/// - ignores the user's and the system's git configuration (`HOME` points at
///   an empty directory owned by the relay, `GIT_CONFIG_NOSYSTEM=1`), so a
///   developer's or the host's settings cannot change what the relay does;
/// - never prompts (`GIT_TERMINAL_PROMPT=0`, no credential helpers);
/// - allows only https (plus http when a source opts in), never `file://`,
///   and does not follow redirects (credentials must not leak to another
///   host);
/// - receives configuration, including credentials, through
///   `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n` environment
///   variables, never on the command line, where `ps` would show it.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Oldest supported git: 2.31 added `GIT_CONFIG_COUNT`, which keeps
/// credentials off the command line.
const List<int> minimumGitVersion = [2, 31];

/// `git` is missing or too old.
class GitUnavailableException implements Exception {
  final String message;
  GitUnavailableException(this.message);

  @override
  String toString() => message;
}

/// Why a git command failed.
enum GitFailure {
  /// The host rejected the credentials (or demanded some).
  authDenied,

  /// The repository does not exist (or is invisible with these credentials).
  notFound,

  /// The host could not be reached.
  network,

  /// The command ran longer than allowed.
  timeout,

  /// Anything else.
  other,
}

/// A git command failed. [message] is safe to log: it holds git's stderr,
/// which never contains the credentials (they travel in headers).
class GitCommandException implements Exception {
  final GitFailure failure;
  final String message;
  final int? exitCode;

  GitCommandException(this.failure, this.message, {this.exitCode});

  @override
  String toString() => 'git failed (${failure.name}): $message';
}

/// The output of a finished git command.
class GitResult {
  final List<int> stdout;
  final String stderr;

  GitResult(this.stdout, this.stderr);

  String get stdoutText => utf8.decode(stdout, allowMalformed: true);

  /// Non-empty stdout lines.
  List<String> get lines =>
      stdoutText.split('\n').where((l) => l.trim().isNotEmpty).toList();
}

/// Runs git commands with the relay's sanitized environment.
class GitRunner {
  /// The git executable.
  final String executable;

  /// `git --version` output, for health and logs.
  final String version;

  /// The empty home directory git runs with (see library docs).
  final String homeDirectory;

  GitRunner._(this.executable, this.version, this.homeDirectory);

  /// Finds git and checks its version. [homeDirectory] is created when
  /// missing.
  ///
  /// Throws [GitUnavailableException] when git is missing or older than
  /// [minimumGitVersion].
  static Future<GitRunner> detect({
    String executable = 'git',
    required String homeDirectory,
  }) async {
    final ProcessResult result;
    try {
      result = await Process.run(executable, ['--version']);
    } on ProcessException catch (e) {
      throw GitUnavailableException(
        'git sources need the git executable, but "$executable" could not '
        'be run (${e.message})',
      );
    }
    final text = '${result.stdout}'.trim();
    final match = RegExp(r'git version (\d+)\.(\d+)').firstMatch(text);
    if (result.exitCode != 0 || match == null) {
      throw GitUnavailableException('unexpected `git --version` output: $text');
    }
    final major = int.parse(match.group(1)!);
    final minor = int.parse(match.group(2)!);
    if (major < minimumGitVersion[0] ||
        (major == minimumGitVersion[0] && minor < minimumGitVersion[1])) {
      throw GitUnavailableException(
        'git sources need git ${minimumGitVersion.join('.')} or newer; '
        'found "$text"',
      );
    }
    await Directory(p.join(homeDirectory, 'hooks')).create(recursive: true);
    return GitRunner._(executable, text, homeDirectory);
  }

  /// Environment variables passed through from the relay's environment:
  /// what git needs to run and to reach the network (proxies, CA bundles),
  /// nothing that could reconfigure it.
  static const List<String> _passThrough = [
    'PATH',
    'SYSTEMROOT',
    'TEMP',
    'TMP',
    'TMPDIR',
    'HTTPS_PROXY',
    'https_proxy',
    'HTTP_PROXY',
    'http_proxy',
    'NO_PROXY',
    'no_proxy',
    'ALL_PROXY',
    'all_proxy',
    'SSL_CERT_FILE',
    'SSL_CERT_DIR',
    'GIT_SSL_CAINFO',
    'GIT_SSL_CAPATH',
  ];

  /// The environment for one git command. [config] entries are applied as
  /// `git -c` would, but through the environment. [allowHttp] permits plain
  /// http transport (test or internal hosts). [gitProtocol] is a client's
  /// `Git-Protocol` header, forwarded to `upload-pack`.
  Map<String, String> environment({
    Map<String, String> config = const {},
    bool allowHttp = false,
    String? gitProtocol,
  }) {
    final parent = Platform.environment;
    final allConfig = <String, String>{
      'protocol.file.allow': 'never',
      'http.followRedirects': 'false',
      'credential.helper': '',
      'core.askPass': '',
      'core.hooksPath': p.join(homeDirectory, 'hooks'),
      // Never delete unreachable objects: a commit some client locked must
      // stay available even after a force-push upstream.
      'gc.pruneExpire': 'never',
      'gc.reflogExpireUnreachable': 'never',
      ...config,
    };
    final keys = allConfig.keys.toList();
    return {
      for (final name in _passThrough)
        if (parent[name] != null) name: parent[name]!,
      'HOME': homeDirectory,
      'XDG_CONFIG_HOME': homeDirectory,
      'GIT_CONFIG_NOSYSTEM': '1',
      'GIT_TERMINAL_PROMPT': '0',
      'GIT_ASKPASS': '',
      'SSH_ASKPASS': '',
      'GIT_ALLOW_PROTOCOL': allowHttp ? 'https:http' : 'https',
      'LANG': 'C',
      'LC_ALL': 'C',
      'GIT_PROTOCOL': ?gitProtocol,
      'GIT_CONFIG_COUNT': '${keys.length}',
      for (var i = 0; i < keys.length; i++) ...{
        'GIT_CONFIG_KEY_$i': keys[i],
        'GIT_CONFIG_VALUE_$i': allConfig[keys[i]]!,
      },
    };
  }

  /// Runs `git <args>` to completion.
  ///
  /// Throws [GitCommandException] on a non-zero exit, or when [timeout]
  /// passes (the process is killed).
  Future<GitResult> run(
    List<String> args, {
    String? gitDir,
    Map<String, String> config = const {},
    bool allowHttp = false,
    Duration timeout = const Duration(minutes: 10),
    List<int>? stdin,
    String? gitProtocol,
  }) async {
    final process = await _start(args, gitDir, config, allowHttp, gitProtocol);
    final stdout = <int>[];
    final stderr = StringBuffer();
    final done = Future.wait([
      process.stdout.forEach(stdout.addAll),
      process.stderr.transform(utf8.decoder).forEach(stderr.write),
    ]);
    if (stdin != null) process.stdin.add(stdin);
    unawaited(process.stdin.close().catchError((Object _) {}));
    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(timeout);
      await done;
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      throw GitCommandException(
        GitFailure.timeout,
        'git ${_describe(args)} ran longer than ${timeout.inSeconds}s',
      );
    }
    if (exitCode != 0) {
      final message = stderr.toString().trim();
      throw GitCommandException(
        classifyGitError(message),
        'git ${_describe(args)}: ${message.isEmpty ? 'exit code $exitCode' : message}',
        exitCode: exitCode,
      );
    }
    return GitResult(stdout, stderr.toString());
  }

  /// Starts `git <args>` for streaming (the caller owns the process).
  Future<Process> start(
    List<String> args, {
    String? gitDir,
    Map<String, String> config = const {},
    bool allowHttp = false,
    String? gitProtocol,
  }) => _start(args, gitDir, config, allowHttp, gitProtocol);

  Future<Process> _start(
    List<String> args,
    String? gitDir,
    Map<String, String> config,
    bool allowHttp,
    String? gitProtocol,
  ) => Process.start(
    executable,
    [if (gitDir != null) '--git-dir=$gitDir', ...args],
    environment: environment(
      config: config,
      allowHttp: allowHttp,
      gitProtocol: gitProtocol,
    ),
    includeParentEnvironment: false,
    workingDirectory: homeDirectory,
  );

  /// The command for messages: the subcommand and its options, without
  /// URLs (they are named elsewhere) or long argument lists.
  static String _describe(List<String> args) {
    final shown = args.where((a) => !a.contains('://')).take(4).join(' ');
    return shown;
  }
}

/// Classifies git's stderr into a [GitFailure].
GitFailure classifyGitError(String stderr) {
  final text = stderr.toLowerCase();
  if (text.contains('authentication failed') ||
      text.contains('could not read username') ||
      text.contains('could not read password') ||
      text.contains('terminal prompts disabled') ||
      text.contains('returned error: 401') ||
      text.contains('returned error: 403') ||
      text.contains('permission denied')) {
    return GitFailure.authDenied;
  }
  if (text.contains('not found') ||
      text.contains('returned error: 404') ||
      text.contains('does not appear to be a git repository')) {
    return GitFailure.notFound;
  }
  if (text.contains('could not resolve host') ||
      text.contains('failed to connect') ||
      text.contains('connection refused') ||
      text.contains('timed out') ||
      text.contains('connection reset') ||
      text.contains('returned error: 5') ||
      text.contains('the remote end hung up')) {
    return GitFailure.network;
  }
  return GitFailure.other;
}
