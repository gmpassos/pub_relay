/// A real git smart-HTTP host for tests: bare repositories served by
/// `git http-backend` (git's own CGI server) behind a Dart HTTP server that
/// can require credentials and counts requests.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Whether `git` is available (tests skip otherwise).
bool get gitAvailable {
  try {
    return Process.runSync('git', ['--version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Runs git for test fixtures, isolated from the developer's configuration.
class TestGit {
  final String home;

  TestGit(this.home);

  Map<String, String> get environment => {
    'HOME': home,
    'XDG_CONFIG_HOME': home,
    'GIT_CONFIG_NOSYSTEM': '1',
    'GIT_CONFIG_GLOBAL': p.join(home, '.gitconfig'),
    'GIT_AUTHOR_NAME': 'Test',
    'GIT_AUTHOR_EMAIL': 'test@example.com',
    'GIT_COMMITTER_NAME': 'Test',
    'GIT_COMMITTER_EMAIL': 'test@example.com',
    'GIT_TERMINAL_PROMPT': '0',
  };

  /// Runs `git <args>` in [dir]; throws on failure.
  Future<String> call(
    List<String> args, {
    String? dir,
    Map<String, String> env = const {},
  }) async {
    final result = await Process.run(
      'git',
      args,
      workingDirectory: dir,
      environment: {...environment, ...env},
    );
    if (result.exitCode != 0) {
      throw StateError(
        'git ${args.join(' ')} failed (${result.exitCode}): ${result.stderr}',
      );
    }
    return '${result.stdout}'.trim();
  }
}

/// A working copy that pushes to a [MockGitHost] repository.
class WorkingRepo {
  final TestGit git;
  final String dir;
  final String remote;

  WorkingRepo(this.git, this.dir, this.remote);

  /// Writes [files] (path → content) and commits; returns the commit sha.
  Future<String> commit(
    Map<String, String> files, {
    String message = 'change',
    DateTime? date,
  }) async {
    files.forEach((path, content) {
      File(p.join(dir, path))
        ..createSync(recursive: true)
        ..writeAsStringSync(content);
    });
    await git(['add', '-A'], dir: dir);
    final stamp = date == null
        ? null
        : '${date.millisecondsSinceEpoch ~/ 1000} +0000';
    await git(
      ['commit', '-q', '--allow-empty', '-m', message],
      dir: dir,
      env: {'GIT_AUTHOR_DATE': ?stamp, 'GIT_COMMITTER_DATE': ?stamp},
    );
    return git(['rev-parse', 'HEAD'], dir: dir);
  }

  Future<void> tag(String name, {String? at, bool annotated = false}) => git([
    'tag',
    '-f',
    if (annotated) ...['-a', '-m', name],
    name,
    ?at,
  ], dir: dir);

  /// Pushes the branch and all tags (forced).
  Future<void> push({String branch = 'main'}) async {
    await git(['push', '-q', '--force', remote, branch], dir: dir);
    await git(['push', '-q', '--force', '--tags', remote], dir: dir);
  }

  Future<void> deleteRemoteTag(String name) =>
      git(['push', '-q', remote, ':refs/tags/$name'], dir: dir);

  /// Rewrites history: resets the branch to [sha] and force-pushes.
  Future<void> forcePushTo(String sha, {String branch = 'main'}) async {
    await git(['reset', '-q', '--hard', sha], dir: dir);
    await git(['push', '-q', '--force', remote, branch], dir: dir);
  }
}

class MockGitHost {
  final HttpServer _server;
  final String root;
  final TestGit git;

  /// When set, requests need `Authorization: Basic base64(<any>:<token>)`
  /// or `Bearer <token>` with one of these tokens.
  Set<String>? acceptedTokens;

  /// `Authorization` headers received.
  final List<String?> authorizationHeaders = [];

  /// Requests per service (`info/refs`, `git-upload-pack`).
  final Map<String, int> serviceCounts = {};

  MockGitHost._(this._server, this.root, this.git) {
    port; // Resolve while bound.
    _server.listen((request) {
      _handle(request).catchError((Object e) {
        try {
          request.response
            ..statusCode = 500
            ..write('$e');
          unawaited(request.response.close());
        } catch (_) {}
      });
    });
  }

  static Future<MockGitHost> start() async {
    final root = await Directory.systemTemp.createTemp('mock_git_host_');
    final home = Directory(p.join(root.path, '.home'))..createSync();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return MockGitHost._(server, root.path, TestGit(home.path));
  }

  /// Base URL (`http://127.0.0.1:<port>/`).
  Uri get url => Uri.parse('http://127.0.0.1:$port/');

  /// The port, kept after [close] (HttpServer.port throws once closed).
  late final int port = _server.port;

  /// `host:port`, the host segment in relay git URLs.
  String get authority => url.authority;

  int count(String service) => serviceCounts[service] ?? 0;

  Future<void> close() async {
    await _server.close(force: true);
    try {
      await Directory(root).delete(recursive: true);
    } on FileSystemException {
      // Best effort.
    }
  }

  /// Creates bare repository [name] (`owner/repo`) and a working copy that
  /// pushes to it.
  Future<WorkingRepo> createRepo(String name) async {
    final bare = p.join(root, '$name.git');
    Directory(bare).createSync(recursive: true);
    await git(['init', '-q', '--bare', '-b', 'main', bare]);
    final work = await Directory.systemTemp.createTemp('work_');
    await git(['init', '-q', '-b', 'main', work.path]);
    return WorkingRepo(git, work.path, bare);
  }

  Future<void> _handle(HttpRequest request) async {
    authorizationHeaders.add(request.headers.value('authorization'));
    final path = request.uri.path;
    final service = path.endsWith('/info/refs')
        ? 'info/refs'
        : path.split('/').last;
    serviceCounts[service] = (serviceCounts[service] ?? 0) + 1;

    final tokens = acceptedTokens;
    if (tokens != null && !_authorized(request, tokens)) {
      request.response
        ..statusCode = request.headers.value('authorization') == null
            ? 401
            : 403
        ..headers.set('www-authenticate', 'Basic realm="mock"');
      await request.response.close();
      return;
    }

    final body = await request.fold<List<int>>([], (a, b) => a..addAll(b));
    final process = await Process.start(
      'git',
      ['http-backend'],
      environment: {
        ...git.environment,
        'GIT_PROJECT_ROOT': root,
        'GIT_HTTP_EXPORT_ALL': '1',
        'PATH_INFO': path,
        'QUERY_STRING': request.uri.query,
        'REQUEST_METHOD': request.method,
        'CONTENT_TYPE': request.headers.value('content-type') ?? '',
        'CONTENT_LENGTH': '${body.length}',
        'REMOTE_ADDR': '127.0.0.1',
        'GIT_PROTOCOL': ?request.headers.value('git-protocol'),
        'HTTP_CONTENT_ENCODING': ?request.headers.value('content-encoding'),
      },
    );
    process.stdin.add(body);
    unawaited(process.stdin.close());
    unawaited(process.stderr.drain<void>());
    final output = await process.stdout.fold<List<int>>(
      [],
      (a, b) => a..addAll(b),
    );
    await process.exitCode;

    // CGI response: headers, blank line, body.
    var split = -1;
    for (var i = 0; i + 3 < output.length; i++) {
      if (output[i] == 13 &&
          output[i + 1] == 10 &&
          output[i + 2] == 13 &&
          output[i + 3] == 10) {
        split = i;
        break;
      }
    }
    final response = request.response;
    if (split < 0) {
      response.statusCode = 500;
      await response.close();
      return;
    }
    final headers = latin1.decode(output.sublist(0, split)).split('\r\n');
    for (final line in headers) {
      final colon = line.indexOf(':');
      if (colon < 0) continue;
      final name = line.substring(0, colon).trim();
      final value = line.substring(colon + 1).trim();
      if (name.toLowerCase() == 'status') {
        response.statusCode = int.parse(value.split(' ').first);
      } else {
        response.headers.set(name, value);
      }
    }
    response.add(output.sublist(split + 4));
    await response.close();
  }

  bool _authorized(HttpRequest request, Set<String> tokens) {
    final header = request.headers.value('authorization');
    if (header == null) return false;
    if (header.startsWith('Bearer ')) {
      return tokens.contains(header.substring(7));
    }
    if (header.startsWith('Basic ')) {
      final decoded = utf8.decode(base64.decode(header.substring(6)));
      return tokens.contains(decoded.substring(decoded.indexOf(':') + 1));
    }
    return false;
  }
}
