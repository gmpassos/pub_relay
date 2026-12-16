/// Bare mirrors of upstream git repositories, kept fresh on demand.
///
/// Objects are immutable (content-addressed), so only refs need freshness:
/// - within [GitSourceConfig.branchTtl] a mirror is served as is;
/// - then one `git ls-remote` compares the upstream refs with the mirror's;
///   only when they differ does a `git fetch` run, transferring only new
///   objects;
/// - upstream tags land in a private namespace first
///   (`refs/pub-relay/upstream-tags/*`) and are copied to `refs/tags/*`
///   under the source's [TagPolicy];
/// - every commit a client has received is kept alive by a
///   `refs/pub-relay/keep/<sha>` ref, so a force-push or a deleted tag
///   upstream never breaks a lockfile.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../config/relay_config.dart';
import '../stats/relay_stats.dart';
import '../util/in_flight.dart';
import '../util/semaphore.dart';
import 'git_runner.dart';

final Logger _log = Logger('pub_relay.git');

/// Namespace of the upstream's tags as last fetched (hidden from clients).
const String upstreamTagsNamespace = 'refs/pub-relay/upstream-tags';

/// Namespace of refs that keep served commits alive (advertised to clients,
/// so pub's mirror fetch receives the commits they point to).
const String keepNamespace = 'refs/pub-relay/keep';

/// How a mirror request was satisfied.
enum MirrorOutcome {
  /// Within the TTL; upstream not contacted.
  hit,

  /// `ls-remote` showed no change.
  revalidated,

  /// Upstream changed; fetched.
  refreshed,

  /// First request: mirror created.
  created,

  /// Upstream failed; the mirror's last state was served (stale_if_error).
  stale,
}

/// The repository is not allowed, does not exist, or is not visible with
/// the credentials used.
class GitRepositoryNotFound implements Exception {
  final String repository;
  GitRepositoryNotFound(this.repository);

  @override
  String toString() => 'Repository $repository not found';
}

/// The git host refused the credentials used.
class GitAccessDenied implements Exception {
  final String sourceId;
  final String repository;
  GitAccessDenied(this.sourceId, this.repository);

  @override
  String toString() => 'Git source "$sourceId" denied access to $repository';
}

/// A mirror ready to serve.
class MirrorHandle {
  final GitSourceConfig source;
  final String repository;
  final String path;
  final MirrorOutcome outcome;

  MirrorHandle(this.source, this.repository, this.path, this.outcome);
}

/// Refs of a repository: `refs/heads/*` and `refs/tags/*` to object ids,
/// plus the branch `HEAD` points at.
class RefSnapshot {
  final Map<String, String> refs;
  final String? head;

  RefSnapshot(this.refs, this.head);

  bool sameAs(RefSnapshot other) {
    if (head != other.head || refs.length != other.refs.length) return false;
    for (final entry in refs.entries) {
      if (other.refs[entry.key] != entry.value) return false;
    }
    return true;
  }
}

/// Manages the mirrors of every git source.
class MirrorManager {
  final GitRunner git;

  /// Root directory: mirrors live at `<root>/<source id>/<repository>.git`.
  final String root;

  final Map<String, GitSourceConfig> sources;
  final Map<String, GitSourceStats> _stats;

  /// One refresh per mirror at a time; concurrent requests share it.
  final InFlight<String, MirrorHandle> _refreshes = InFlight();

  /// Bounds concurrent upstream git commands per source.
  final Map<String, Semaphore> _limits;

  /// One writer per mirror: refreshes deduplicated under different keys
  /// (per credential in passthrough mode) still never fetch into the same
  /// mirror at once, and never race to create it. By mirror path.
  final Map<String, Semaphore> _pathLocksCache = {};

  /// When each mirror's refs were last confirmed against the upstream, by
  /// mirror path (also persisted in the mirror's `pub-relay.json`, so a
  /// restart does not revalidate everything at once).
  final Map<String, DateTime> _checkedAtCache = {};

  /// Keep-refs known to exist, by mirror path: avoids rewriting them for
  /// every clone of an already-kept commit.
  final Map<String, Set<String>> _keptCache = {};

  /// Passthrough authorizations: `mirror|credential hash` to the time the
  /// upstream last accepted that credential for that repository.
  final Map<String, DateTime> _passthroughAuthCache = {};

  /// On-disk size of each mirror, refreshed after each fetch (for stats).
  final Map<String, int> _sizeCache = {};

  final DateTime Function() _now;

  MirrorManager({
    required this.git,
    required this.root,
    required this.sources,
    required Map<String, GitSourceStats> stats,
    DateTime Function()? now,
  }) : _stats = stats,
       _limits = {
         for (final s in sources.values)
           s.id: Semaphore(s.maxConcurrentFetches),
       },
       _now = now ?? DateTime.now;

  /// Total on-disk size of mirrors of [sourceId] known to this process.
  int sizeOf(String sourceId) {
    final prefix = p.join(root, sourceId) + p.separator;
    return _sizeCache.entries
        .where((e) => e.key.startsWith(prefix))
        .fold(0, (sum, e) => sum + e.value);
  }

  /// Path of [repository]'s mirror under [source].
  String mirrorPath(GitSourceConfig source, String repository) =>
      p.joinAll([root, source.id, ...'$repository.git'.split('/')]);

  /// The `Authorization` header sent upstream: the source's token as Basic
  /// auth, or the client's own header in passthrough mode.
  String? _upstreamAuthorization(
    GitSourceConfig source,
    String? clientAuthorization,
  ) => switch (source.auth.mode) {
    UpstreamAuthMode.none => null,
    UpstreamAuthMode.token =>
      'Basic ${base64.encode(utf8.encode('${source.auth.username}:${source.auth.token!.value}'))}',
    UpstreamAuthMode.passthrough => _asGitCredential(
      source,
      clientAuthorization,
    ),
  };

  /// A forwarded client credential in the form git hosts accept on
  /// smart-HTTP: Basic stays as is; a Bearer token (what `dart pub` sends
  /// for git views) becomes Basic with the source's username, since hosts
  /// like GitHub expect `x-access-token:<token>` there.
  static String? _asGitCredential(
    GitSourceConfig source,
    String? authorization,
  ) {
    if (authorization == null) return null;
    final bearer = RegExp(
      r'^Bearer\s+(\S+)\s*$',
      caseSensitive: false,
    ).firstMatch(authorization);
    if (bearer == null) return authorization;
    return 'Basic ${base64.encode(utf8.encode('${source.auth.username}:${bearer.group(1)}'))}';
  }

  /// Git config for upstream commands: the credential, scoped to the
  /// source's base URL (git applies `http.<url>.*` only to matching URLs).
  Map<String, String> _upstreamConfig(
    GitSourceConfig source,
    String? clientAuthorization,
  ) {
    final authorization = _upstreamAuthorization(source, clientAuthorization);
    return {
      if (authorization != null)
        'http.${source.baseUrl}.extraHeader': 'Authorization: $authorization',
      'http.lowSpeedLimit': '1',
      'http.lowSpeedTime': '60',
    };
  }

  /// Returns [repository]'s mirror, created or refreshed as its freshness
  /// requires.
  ///
  /// Throws [GitRepositoryNotFound], [GitAccessDenied] or
  /// [GitCommandException].
  ///
  /// With [fetch] `false`, an existing mirror is never updated: only a
  /// passthrough credential is checked (with an `ls-remote`, unless recently
  /// accepted). Used for upload-pack POSTs, which must see the refs the
  /// advertisement showed, and for immutable content (archives of known
  /// versions). A missing mirror is still created.
  Future<MirrorHandle> ensureFresh(
    GitSourceConfig source,
    String repository, {
    String? clientAuthorization,
    bool fetch = true,
  }) async {
    final stats = _stats[source.id]!;
    final path = mirrorPath(source, repository);
    final passthrough = source.auth.mode == UpstreamAuthMode.passthrough;
    final credentialKey = passthrough
        ? '$path|${sha256.convert(utf8.encode(clientAuthorization ?? ''))}'
        : null;
    final exists = await Directory(path).exists();

    if (passthrough && !_isAuthorized(source, credentialKey!)) {
      // Every credential must be accepted upstream before it is served the
      // shared mirror; the ls-remote doubles as revalidation.
      return _refreshes.run(
        '$path#$credentialKey#${fetch || !exists}',
        () => _refresh(
          source,
          repository,
          path,
          clientAuthorization,
          stats,
          credentialKey: credentialKey,
          authorizeOnly: !fetch,
        ),
      );
    }

    if (exists && !fetch) {
      return MirrorHandle(source, repository, path, MirrorOutcome.hit);
    }
    if (exists) {
      final checkedAt = await _checkedAt(path);
      if (checkedAt != null &&
          !_now().difference(checkedAt).isNegative &&
          _now().difference(checkedAt) < source.branchTtl) {
        stats.refHits++;
        return MirrorHandle(source, repository, path, MirrorOutcome.hit);
      }
    }
    return _refreshes.run(
      path,
      () => _refresh(source, repository, path, clientAuthorization, stats),
    );
  }

  bool _isAuthorized(GitSourceConfig source, String key) {
    final at = _passthroughAuthCache[key];
    return at != null && _now().difference(at) < source.auth.authCacheTtl;
  }

  Future<MirrorHandle> _refresh(
    GitSourceConfig source,
    String repository,
    String path,
    String? clientAuthorization,
    GitSourceStats stats, {
    String? credentialKey,
    bool authorizeOnly = false,
  }) async {
    final config = _upstreamConfig(source, clientAuthorization);
    final url = source.repositoryUrl(repository).toString();
    final allowHttp = source.baseUrl.scheme == 'http';
    final lock = _pathLocksCache.putIfAbsent(path, () => Semaphore(1));
    return lock.withPermit(
      () => _refreshLocked(
        source,
        repository,
        path,
        config,
        url,
        allowHttp,
        stats,
        credentialKey,
        authorizeOnly,
      ),
    );
  }

  /// [authorizeOnly]: check the credential with `ls-remote` but leave an
  /// existing mirror untouched (see `ensureFresh(fetch: false)`).
  Future<MirrorHandle> _refreshLocked(
    GitSourceConfig source,
    String repository,
    String path,
    Map<String, String> config,
    String url,
    bool allowHttp,
    GitSourceStats stats,
    String? credentialKey,
    bool authorizeOnly,
  ) async {
    final exists = await Directory(path).exists();

    try {
      return await _limits[source.id]!.withPermit(() async {
        final RefSnapshot upstream;
        stats.lsRemotes++;
        final started = Stopwatch()..start();
        try {
          upstream = _parseLsRemote(
            (await git.run(
              ['ls-remote', '--symref', url],
              config: config,
              allowHttp: allowHttp,
              timeout: source.commandTimeout,
            )).lines,
          );
        } finally {
          stats.upstreamLatency.record(started.elapsed);
        }
        if (credentialKey != null) {
          _passthroughAuthCache[credentialKey] = _now();
          _prunePassthroughCache(source);
        }

        if (!exists) {
          await _create(path);
          await _fetch(source, path, url, config, allowHttp, upstream, stats);
          stats.mirrorsCreated++;
          await _markChecked(path);
          _log.info('Mirrored ${source.id}:$repository');
          return MirrorHandle(source, repository, path, MirrorOutcome.created);
        }
        if (authorizeOnly) {
          return MirrorHandle(source, repository, path, MirrorOutcome.hit);
        }

        final local = await _mirrorUpstreamState(path);
        if (local.sameAs(upstream)) {
          stats.refRevalidations++;
          await _markChecked(path);
          return MirrorHandle(
            source,
            repository,
            path,
            MirrorOutcome.revalidated,
          );
        }
        await _fetch(source, path, url, config, allowHttp, upstream, stats);
        stats.refRefreshes++;
        await _markChecked(path);
        return MirrorHandle(source, repository, path, MirrorOutcome.refreshed);
      });
    } on GitCommandException catch (e) {
      if (!exists) {
        await _deleteQuietly(path);
      }
      switch (e.failure) {
        case GitFailure.authDenied:
          throw GitAccessDenied(source.id, repository);
        case GitFailure.notFound:
          throw GitRepositoryNotFound(repository);
        case GitFailure.network || GitFailure.timeout || GitFailure.other:
          stats.upstreamErrors++;
          final checkedAt = exists ? await _checkedAt(path) : null;
          if (checkedAt != null &&
              credentialKey == null &&
              source.auth.mode != UpstreamAuthMode.passthrough &&
              source.staleIfError > Duration.zero &&
              _now().difference(checkedAt) <=
                  source.branchTtl + source.staleIfError) {
            _log.warning(
              'Serving stale mirror ${source.id}:$repository: ${e.message}',
            );
            stats.staleServed++;
            return MirrorHandle(source, repository, path, MirrorOutcome.stale);
          }
          rethrow;
      }
    }
  }

  void _prunePassthroughCache(GitSourceConfig source) {
    if (_passthroughAuthCache.length <= 10000) return;
    final cutoff = _now().subtract(source.auth.authCacheTtl);
    _passthroughAuthCache.removeWhere((_, at) => at.isBefore(cutoff));
  }

  Future<void> _create(String path) async {
    await Directory(p.dirname(path)).create(recursive: true);
    await git.run(['init', '--bare', '--quiet', path]);
  }

  /// Fetches branches and the upstream's tags, then applies the tag policy
  /// and the upstream's `HEAD`.
  Future<void> _fetch(
    GitSourceConfig source,
    String path,
    String url,
    Map<String, String> config,
    bool allowHttp,
    RefSnapshot upstream,
    GitSourceStats stats,
  ) async {
    final sizeBefore = await _directorySize(path);
    stats.fetches++;
    final started = Stopwatch()..start();
    try {
      await git.run(
        [
          'fetch',
          '--prune',
          '--no-tags',
          '--quiet',
          url,
          '+refs/heads/*:refs/heads/*',
          '+refs/tags/*:$upstreamTagsNamespace/*',
        ],
        gitDir: path,
        config: config,
        allowHttp: allowHttp,
        timeout: source.commandTimeout,
      );
    } finally {
      stats.upstreamLatency.record(started.elapsed);
    }
    await _applyTagPolicy(source, path, stats);
    final head = upstream.head;
    if (head != null && head.startsWith('refs/heads/')) {
      try {
        await git.run(['symbolic-ref', 'HEAD', head], gitDir: path);
      } on GitCommandException catch (e) {
        _log.warning('Cannot set HEAD of $path: ${e.message}');
      }
    }
    final sizeAfter = await _directorySize(path);
    _sizeCache[path] = sizeAfter;
    if (sizeAfter > sizeBefore) stats.bytesDownloaded += sizeAfter - sizeBefore;
  }

  /// Copies upstream tags into `refs/tags/*` under [GitSourceConfig.tagPolicy]
  /// and counts moved or deleted tags.
  Future<void> _applyTagPolicy(
    GitSourceConfig source,
    String path,
    GitSourceStats stats,
  ) async {
    final upstreamTags = await _refs(path, upstreamTagsNamespace);
    final servedTags = await _refs(path, 'refs/tags');
    final commands = <String>[];
    upstreamTags.forEach((name, sha) {
      final served = servedTags[name];
      if (served == null) {
        commands.add('update refs/tags/$name $sha');
      } else if (served != sha) {
        stats.tagChanges++;
        if (source.tagPolicy == TagPolicy.follow) {
          _log.warning(
            'Tag $name of $path moved upstream ($served → $sha); following',
          );
          commands.add('update refs/tags/$name $sha');
        } else {
          _log.warning(
            'Tag $name of $path moved upstream ($served → $sha); kept at '
            '$served (tag_policy: pin)',
          );
        }
      }
    });
    for (final name in servedTags.keys) {
      if (upstreamTags.containsKey(name)) continue;
      stats.tagChanges++;
      if (source.tagPolicy == TagPolicy.follow) {
        _log.warning('Tag $name of $path was deleted upstream; following');
        commands.add('delete refs/tags/$name');
      } else {
        _log.warning(
          'Tag $name of $path was deleted upstream; kept (tag_policy: pin)',
        );
      }
    }
    if (commands.isEmpty) return;
    await git.run(
      ['update-ref', '--stdin'],
      gitDir: path,
      stdin: utf8.encode('${commands.join('\n')}\n'),
    );
  }

  /// Refs under [namespace] (without the namespace prefix) to object ids.
  Future<Map<String, String>> _refs(String path, String namespace) async {
    final result = await git.run([
      'for-each-ref',
      '--format=%(objectname) %(refname)',
      namespace,
    ], gitDir: path);
    final refs = <String, String>{};
    final prefix = '$namespace/';
    for (final line in result.lines) {
      final space = line.indexOf(' ');
      if (space < 0) continue;
      final name = line.substring(space + 1);
      if (name.startsWith(prefix)) {
        refs[name.substring(prefix.length)] = line.substring(0, space);
      }
    }
    return refs;
  }

  /// The mirror's view of the upstream at the last fetch, comparable with
  /// [_parseLsRemote]: branches, upstream tags (as `refs/tags/*`) and HEAD.
  Future<RefSnapshot> _mirrorUpstreamState(String path) async {
    final refs = <String, String>{};
    (await _refs(path, 'refs/heads')).forEach((name, sha) {
      refs['refs/heads/$name'] = sha;
    });
    (await _refs(path, upstreamTagsNamespace)).forEach((name, sha) {
      refs['refs/tags/$name'] = sha;
    });
    String? head;
    try {
      head = (await git.run([
        'symbolic-ref',
        'HEAD',
      ], gitDir: path)).stdoutText.trim();
    } on GitCommandException {
      head = null;
    }
    return RefSnapshot(refs, head);
  }

  /// Parses `git ls-remote --symref` output (heads, tags and HEAD only;
  /// peeled `^{}` entries and other namespaces such as GitHub's pull
  /// requests are ignored).
  static RefSnapshot _parseLsRemote(List<String> lines) {
    final refs = <String, String>{};
    String? head;
    for (final line in lines) {
      if (line.startsWith('ref: ')) {
        final parts = line.substring(5).split('\t');
        if (parts.length == 2 && parts[1] == 'HEAD') head = parts[0];
        continue;
      }
      final parts = line.split('\t');
      if (parts.length != 2) continue;
      final name = parts[1];
      if (name.endsWith('^{}')) continue;
      if (name.startsWith('refs/heads/') || name.startsWith('refs/tags/')) {
        refs[name] = parts[0];
      }
    }
    return RefSnapshot(refs, head);
  }

  /// Keeps the commits in [wants] alive with keep-refs. Failures are logged:
  /// serving already succeeded.
  Future<void> keepCommits(String path, Iterable<String> wants) async {
    final kept = _keptCache[path] ??= (await _refs(
      path,
      keepNamespace,
    )).keys.toSet();
    final fresh = wants
        .where((sha) => RegExp(r'^[0-9a-f]{40}([0-9a-f]{24})?$').hasMatch(sha))
        .where((sha) => !kept.contains(sha))
        .toSet();
    if (fresh.isEmpty) return;
    try {
      await git.run(
        ['update-ref', '--stdin'],
        gitDir: path,
        stdin: utf8.encode(
          '${fresh.map((sha) => 'update $keepNamespace/$sha $sha').join('\n')}\n',
        ),
      );
      kept.addAll(fresh);
    } on GitCommandException catch (e) {
      _log.warning('Cannot record served commits in $path: ${e.message}');
    }
  }

  Future<DateTime?> _checkedAt(String path) async {
    final cached = _checkedAtCache[path];
    if (cached != null) return cached;
    try {
      final json =
          jsonDecode(await File(p.join(path, 'pub-relay.json')).readAsString())
              as Map<String, Object?>;
      final at = DateTime.tryParse('${json['checked_at']}');
      if (at != null) _checkedAtCache[path] = at;
      return at;
    } catch (_) {
      return null;
    }
  }

  Future<void> _markChecked(String path) async {
    final now = _now();
    _checkedAtCache[path] = now;
    final file = File(p.join(path, 'pub-relay.json'));
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      jsonEncode({'checked_at': now.toUtc().toIso8601String()}),
    );
    await temp.rename(file.path);
  }

  Future<int> _directorySize(String path) async {
    var total = 0;
    final objects = Directory(p.join(path, 'objects'));
    if (!await objects.exists()) return 0;
    await for (final entity in objects.list(recursive: true)) {
      if (entity is File) {
        try {
          total += await entity.length();
        } on FileSystemException {
          // Removed concurrently (repack); ignore.
        }
      }
    }
    return total;
  }

  Future<void> _deleteQuietly(String path) async {
    try {
      await Directory(path).delete(recursive: true);
    } on FileSystemException {
      // Nothing to clean.
    }
    _checkedAtCache.remove(path);
  }
}
