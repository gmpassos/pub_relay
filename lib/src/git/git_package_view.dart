/// A Hosted Pub repository built from git repositories (OnePub-style, backed
/// by a git host).
///
/// For each package, a persistent **registry** records every version the
/// view has listed and the commit it is bound to:
/// - tags matching the package's tag pattern become versions, once the
///   commit's pubspec confirms the name and version;
/// - heads of snapshot branches become prerelease versions
///   (`1.5.0-dev.main.20261216221030.ga1b2c3d`);
/// - a listed version is **frozen**: it always serves its first commit, so
///   archives and the `sha256` in lockfiles never change. A moved or
///   deleted tag, or a superseded snapshot, only marks the version
///   `retracted`, which new resolutions avoid while locked builds keep
///   working.
///
/// Archives are built from the commit's tree with pub's file selection
/// (`pub_ignore.dart`), deterministically (`deterministic_tar_gz.dart`), and
/// cached permanently.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:logging/logging.dart';
import 'package:yaml/yaml.dart';

import '../cache/archive_cache.dart';
import '../cache/blob_store.dart';
import '../cache/cache_layout.dart';
import '../config/relay_config.dart';
import '../pub/pub_paths.dart';
import '../pub/semver.dart';
import '../stats/relay_stats.dart';
import '../util/in_flight.dart';
import '../util/semaphore.dart';
import 'deterministic_tar_gz.dart';
import 'git_runner.dart';
import 'mirror_manager.dart';
import 'pub_ignore.dart';

final Logger _log = Logger('pub_relay.git_view');

/// Placeholder base for `archive_url`s in a view listing; the server
/// rewrites every `archive_url` to the relay route before serving.
final Uri gitViewListingBase = Uri.parse('https://git-view.invalid/');

/// The view could not produce something (e.g. an archive over the size
/// limit, or an unreadable tree). [message] is safe to show to clients.
class GitViewException implements Exception {
  final String message;
  GitViewException(this.message);

  @override
  String toString() => message;
}

/// One listed version and the commit it is frozen to.
class GitVersionEntry {
  final String version;
  final String sha;

  /// `tag` or `snapshot`.
  final String kind;

  /// The tag (`v1.4.0`) or branch (`main`) it came from.
  final String ref;
  final DateTime listedAt;
  bool retracted;
  DateTime? retractedAt;
  bool downloaded;
  String? archiveSha256;
  final Map<String, Object?> pubspec;

  GitVersionEntry({
    required this.version,
    required this.sha,
    required this.kind,
    required this.ref,
    required this.listedAt,
    required this.pubspec,
    this.retracted = false,
    this.retractedAt,
    this.downloaded = false,
    this.archiveSha256,
  });

  Map<String, Object?> toJson() => {
    'sha': sha,
    'kind': kind,
    'ref': ref,
    'listed_at': listedAt.toUtc().toIso8601String(),
    'retracted': retracted,
    'retracted_at': ?retractedAt?.toUtc().toIso8601String(),
    'downloaded': downloaded,
    'archive_sha256': ?archiveSha256,
    'pubspec': pubspec,
  };

  static GitVersionEntry fromJson(String version, Map<String, Object?> json) =>
      GitVersionEntry(
        version: version,
        sha: json['sha'] as String,
        kind: json['kind'] as String,
        ref: json['ref'] as String,
        listedAt: DateTime.parse(json['listed_at'] as String),
        pubspec: (json['pubspec'] as Map).cast<String, Object?>(),
        retracted: json['retracted'] == true,
        retractedAt: json['retracted_at'] == null
            ? null
            : DateTime.parse(json['retracted_at'] as String),
        downloaded: json['downloaded'] == true,
        archiveSha256: json['archive_sha256'] as String?,
      );
}

/// A package's persistent registry.
class GitPackageRegistry {
  DateTime? checkedAt;
  final Map<String, GitVersionEntry> versions;

  /// Refs whose commit was rejected (`ref` to sha), so each is examined
  /// only once per commit.
  final Map<String, String> skipped;

  GitPackageRegistry({
    this.checkedAt,
    Map<String, GitVersionEntry>? versions,
    Map<String, String>? skipped,
  }) : versions = versions ?? {},
       skipped = skipped ?? {};

  Map<String, Object?> toJson() => {
    'version': 1,
    'checked_at': ?checkedAt?.toUtc().toIso8601String(),
    'versions': {for (final e in versions.entries) e.key: e.value.toJson()},
    'skipped': skipped,
  };

  static GitPackageRegistry? tryParse(List<int> bytes) {
    try {
      final json = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
      if (json['version'] != 1) return null;
      final versions = (json['versions'] as Map).cast<String, Object?>();
      return GitPackageRegistry(
        checkedAt: json['checked_at'] == null
            ? null
            : DateTime.parse(json['checked_at'] as String),
        versions: {
          for (final e in versions.entries)
            e.key: GitVersionEntry.fromJson(
              e.key,
              (e.value as Map).cast<String, Object?>(),
            ),
        },
        skipped: (json['skipped'] as Map? ?? {}).cast<String, String>(),
      );
    } catch (_) {
      return null;
    }
  }
}

/// A Hosted Pub view of git repositories.
class GitPackageView {
  final GitViewConfig config;
  final GitSourceConfig source;
  final MirrorManager mirrors;
  final GitRunner git;
  final BlobStore store;
  final UpstreamStats stats;
  final GitViewStats viewStats;
  final DateTime Function() _now;

  /// Concurrent refreshes of one package share one scan.
  final InFlight<String, GitPackageRegistry?> _refreshes = InFlight();

  /// Concurrent builds of one archive share one build.
  final InFlight<String, CachedArchive> _builds = InFlight();

  /// One registry writer per package (refreshes and archive builds both
  /// update it). By package name.
  final Map<String, Semaphore> _registryLocksCache = {};

  /// Registries read this process, by package (the stored copy is the
  /// source of truth; this spares re-reading it on every request).
  final Map<String, GitPackageRegistry> _registryCache = {};

  /// Archives verified against their recorded hash this process, by blob
  /// key, with the size seen then.
  final Map<String, int> _verifiedCache = {};

  GitPackageView({
    required this.config,
    required this.source,
    required this.mirrors,
    required this.git,
    required this.store,
    required this.stats,
    required this.viewStats,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  String _registryKey(String package) => '${config.id}/registry/$package.json';

  Semaphore _lock(String package) =>
      _registryLocksCache.putIfAbsent(package, () => Semaphore(1));

  /// The listing of [package] (Pub v2 JSON, with placeholder archive URLs
  /// the server rewrites), or `null` when the view has no such package.
  ///
  /// [forceRefresh] rescans git even within the metadata TTL (used when a
  /// requested version is unknown).
  Future<Map<String, Object?>?> listing(
    String package, {
    String? clientAuthorization,
    bool forceRefresh = false,
  }) async {
    final registry = await _fresh(
      package,
      clientAuthorization: clientAuthorization,
      forceRefresh: forceRefresh,
    );
    if (registry == null || registry.versions.isEmpty) return null;
    return _listingJson(package, registry);
  }

  /// The archive of [package] [version], built on first request.
  ///
  /// Throws [ArchiveNotFound] when the version is not listed.
  Future<CachedArchive> archive(
    String package,
    String version, {
    String? clientAuthorization,
  }) async {
    final spec = config.specFor(package);
    if (spec == null) throw ArchiveNotFound(package, version);
    if (!await _authorize(spec, clientAuthorization)) {
      throw ArchiveNotFound(package, version);
    }
    // A listed version is frozen, so its archive never needs the git host:
    // a known version is served (or built from the mirror) even while the
    // host is down. Only an unknown version triggers a rescan.
    var entry = (await _load(package))?.versions[version];
    if (entry == null) {
      final registry = await _fresh(
        package,
        clientAuthorization: clientAuthorization,
        forceRefresh: true,
      );
      entry = registry?.versions[version];
    }
    if (entry == null) throw ArchiveNotFound(package, version);

    final key = archiveKey(config.id, package, version);
    final cached = await _cachedArchive(key, entry);
    if (cached != null) {
      stats.archiveHits++;
      return cached;
    }
    final joined = _builds.isPending(key);
    final built = await _builds.run(
      key,
      () => _build(package, spec, entry!, key),
    );
    if (joined) {
      stats.archiveHits++;
      return CachedArchive(
        built.key,
        built.size,
        built.sha256,
        fromCache: true,
      );
    }
    stats.archiveMisses++;
    return built;
  }

  Future<CachedArchive?> _cachedArchive(
    String key,
    GitVersionEntry entry,
  ) async {
    final expected = entry.archiveSha256;
    if (expected == null) return null;
    final info = await store.stat(key);
    if (info == null) return null;
    if (_verifiedCache[key] != info.size) {
      final actual = (await sha256.bind(store.openRead(key)).first).toString();
      if (actual != expected) {
        _log.warning('Cached archive $key is corrupt; rebuilding');
        stats.corruptedCacheEntries++;
        await store.delete(key);
        return null;
      }
      _verifiedCache[key] = info.size;
    }
    return CachedArchive(key, info.size, expected, fromCache: true);
  }

  // -------------------------------------------------------------- registry

  Future<GitPackageRegistry?> _load(String package) async {
    final cached = _registryCache[package];
    if (cached != null) return cached;
    final bytes = await store.readAll(_registryKey(package));
    if (bytes == null) return null;
    final registry = GitPackageRegistry.tryParse(bytes);
    if (registry == null) {
      _log.severe(
        'Registry of ${config.id}/$package is unreadable; versions will be '
        'rescanned (frozen commits of earlier versions may be lost)',
      );
      return null;
    }
    _registryCache[package] = registry;
    return registry;
  }

  Future<void> _save(String package, GitPackageRegistry registry) async {
    _registryCache[package] = registry;
    await writeBlob(
      store,
      _registryKey(package),
      utf8.encode(jsonEncode(registry.toJson())),
    );
  }

  /// The registry of [package], rescanned when the metadata TTL expired.
  /// `null` when the view does not own the package or its repository does
  /// not exist.
  Future<GitPackageRegistry?> _fresh(
    String package, {
    String? clientAuthorization,
    bool forceRefresh = false,
  }) async {
    final spec = config.specFor(package);
    if (spec == null) return null;
    if (!await _authorize(spec, clientAuthorization)) return null;
    final registry = await _load(package);
    final checkedAt = registry?.checkedAt;
    final fresh =
        checkedAt != null &&
        !_now().difference(checkedAt).isNegative &&
        _now().difference(checkedAt) < config.metadataTtl;
    if (fresh && !forceRefresh) {
      stats.metadataHits++;
      return registry;
    }
    final joined = _refreshes.isPending(package);
    final result = await _refreshes.run(
      package,
      () => _rescan(package, spec, clientAuthorization),
    );
    if (joined) {
      stats.metadataHits++;
    } else {
      stats.metadataMisses++;
    }
    return result;
  }

  /// In passthrough mode, checks that [clientAuthorization] may read the
  /// package's repository (cached per credential for `auth_cache_ttl`;
  /// never updates the mirror). Returns `false` when the repository does not
  /// exist for that credential. Throws [GitAccessDenied] when refused.
  /// Always `true` in other modes, where relay tokens decide.
  Future<bool> _authorize(
    GitPackageSpec spec,
    String? clientAuthorization,
  ) async {
    if (source.auth.mode != UpstreamAuthMode.passthrough) return true;
    try {
      await mirrors.ensureFresh(
        source,
        spec.repository,
        clientAuthorization: clientAuthorization,
        fetch: false,
      );
      return true;
    } on GitRepositoryNotFound {
      return false;
    }
  }

  Future<GitPackageRegistry?> _rescan(
    String package,
    GitPackageSpec spec,
    String? clientAuthorization,
  ) async {
    final MirrorHandle mirror;
    try {
      mirror = await mirrors.ensureFresh(
        source,
        spec.repository,
        clientAuthorization: clientAuthorization,
      );
    } on GitRepositoryNotFound {
      return null;
    }
    return _lock(package).withPermit(() async {
      final registry = await _load(package) ?? GitPackageRegistry();
      await _scan(package, spec, mirror.path, registry);
      // Saved even when no version changed: checked_at moves, which keeps
      // the TTL across restarts.
      registry.checkedAt = _now();
      await _save(package, registry);
      return registry;
    });
  }

  /// Updates [registry] from the mirror at [path]; returns whether
  /// versions changed.
  Future<bool> _scan(
    String package,
    GitPackageSpec spec,
    String path,
    GitPackageRegistry registry,
  ) async {
    var changed = false;
    final now = _now();
    final pattern = _tagRegex(spec.tagPattern ?? config.tagPattern);

    // Tags: name -> commit (annotated tags peeled).
    final tags = <String, String>{};
    for (final line in (await git.run([
      'for-each-ref',
      '--format=%(refname:strip=2) %(objectname) %(*objectname)',
      'refs/tags',
    ], gitDir: path)).lines) {
      final parts = line.split(' ');
      if (parts.length < 2) continue;
      tags[parts[0]] = parts.length > 2 && parts[2].isNotEmpty
          ? parts[2]
          : parts[1];
    }

    // Existing tag versions: moved or deleted tags retract their version.
    for (final entry in registry.versions.values) {
      if (entry.kind != 'tag' || entry.retracted) continue;
      final current = tags[entry.ref];
      if (current == entry.sha) continue;
      entry
        ..retracted = true
        ..retractedAt = now;
      viewStats.tagChanges++;
      changed = true;
      _log.warning(
        '${config.id}/$package ${entry.version}: tag ${entry.ref} '
        '${current == null ? 'was deleted' : 'moved to $current'} upstream; '
        'the version stays at ${entry.sha} and is now retracted',
      );
    }

    for (final MapEntry(key: tag, value: sha) in tags.entries) {
      final match = pattern.firstMatch(tag);
      if (match == null) continue;
      final version = match.group(1)!;
      if (registry.versions.containsKey(version)) continue;
      if (registry.skipped['refs/tags/$tag'] == sha) continue;
      final pubspec = await _validPubspec(
        package,
        spec,
        path,
        sha,
        expectedVersion: version,
        ref: 'tag $tag',
      );
      if (pubspec == null) {
        registry.skipped['refs/tags/$tag'] = sha;
        viewStats.skippedVersions++;
        changed = true;
        continue;
      }
      registry.versions[version] = GitVersionEntry(
        version: version,
        sha: sha,
        kind: 'tag',
        ref: tag,
        listedAt: now,
        pubspec: pubspec,
      );
      changed = true;
    }

    // Branch snapshots.
    final branches = spec.snapshotBranches ?? config.snapshotBranches;
    for (final branch in branches) {
      final String head;
      try {
        head = (await git.run([
          'rev-parse',
          '--verify',
          '--quiet',
          'refs/heads/$branch^{commit}',
        ], gitDir: path)).stdoutText.trim();
      } on GitCommandException {
        continue; // No such branch.
      }
      final existing = registry.versions.values
          .where(
            (e) => e.kind == 'snapshot' && e.ref == branch && e.sha == head,
          )
          .firstOrNull;
      if (existing != null) {
        // The branch came back to a commit it had before (e.g. a revert
        // force-push): that snapshot is the live one again.
        if (existing.retracted) {
          existing
            ..retracted = false
            ..retractedAt = null;
          for (final e in registry.versions.values) {
            if (e.kind == 'snapshot' &&
                e.ref == branch &&
                !identical(e, existing) &&
                !e.retracted) {
              e
                ..retracted = true
                ..retractedAt = now;
            }
          }
          changed = true;
        }
        continue;
      }
      if (registry.skipped['refs/heads/$branch'] == head) continue;
      final pubspec = await _validPubspec(
        package,
        spec,
        path,
        head,
        ref: 'branch $branch',
      );
      if (pubspec == null) {
        registry.skipped['refs/heads/$branch'] = head;
        viewStats.skippedVersions++;
        changed = true;
        continue;
      }
      final commitTime = DateTime.fromMillisecondsSinceEpoch(
        int.parse(
              (await git.run([
                'show',
                '-s',
                '--format=%ct',
                head,
              ], gitDir: path)).stdoutText.trim(),
            ) *
            1000,
        isUtc: true,
      );
      final version = snapshotVersion(
        pubspec['version'] as String,
        branch,
        commitTime,
        head,
      );
      if (!isValidVersion(version)) {
        viewStats.skippedVersions++;
        continue;
      }
      for (final e in registry.versions.values) {
        if (e.kind == 'snapshot' && e.ref == branch && !e.retracted) {
          e
            ..retracted = true
            ..retractedAt = now;
        }
      }
      registry.versions[version] = GitVersionEntry(
        version: version,
        sha: head,
        kind: 'snapshot',
        ref: branch,
        listedAt: now,
        pubspec: {...pubspec, 'version': version},
      );
      changed = true;
    }

    // Retention: superseded snapshots nobody downloaded.
    registry.versions.removeWhere((_, e) {
      final drop =
          e.kind == 'snapshot' &&
          e.retracted &&
          !e.downloaded &&
          e.retractedAt != null &&
          now.difference(e.retractedAt!) > config.snapshotRetention;
      if (drop) changed = true;
      return drop;
    });
    return changed;
  }

  /// The pubspec at [sha] when it names [package] (and, for tags, has
  /// [expectedVersion]) and has no path dependencies; otherwise `null`
  /// (logged).
  Future<Map<String, Object?>?> _validPubspec(
    String package,
    GitPackageSpec spec,
    String path,
    String sha, {
    String? expectedVersion,
    required String ref,
  }) async {
    final file = spec.path.isEmpty
        ? 'pubspec.yaml'
        : '${spec.path}/pubspec.yaml';
    String reason;
    try {
      final text = (await git.run([
        'cat-file',
        'blob',
        '$sha:$file',
      ], gitDir: path)).stdoutText;
      final json = _plain(loadYaml(text));
      if (json is! Map<String, Object?>) {
        reason = 'pubspec.yaml is not a mapping';
      } else if (json['name'] != package) {
        reason = 'pubspec name is "${json['name']}"';
      } else if (json['version'] is! String ||
          !isValidVersion(json['version'] as String)) {
        reason = 'pubspec has no valid version';
      } else if (expectedVersion != null &&
          json['version'] != expectedVersion) {
        reason = 'pubspec version is ${json['version']}, not $expectedVersion';
      } else if (_hasPathDependency(json['dependencies'])) {
        reason = 'it has path dependencies';
      } else {
        return json;
      }
    } on GitCommandException {
      reason = 'it has no $file';
    } on YamlException catch (e) {
      reason = 'pubspec.yaml is invalid (${e.message})';
    }
    _log.warning('${config.id}/$package: skipping $ref ($sha): $reason');
    return null;
  }

  static bool _hasPathDependency(Object? dependencies) =>
      dependencies is Map &&
      dependencies.values.any((d) => d is Map && d.containsKey('path'));

  /// Converts YAML nodes to plain JSON-encodable values.
  static Object? _plain(Object? node) => switch (node) {
    YamlMap() || Map() => {
      for (final e in (node as Map).entries) '${e.key}': _plain(e.value),
    },
    YamlList() || List() => [for (final v in node as List) _plain(v)],
    _ => node,
  };

  RegExp _tagRegex(String pattern) {
    final parts = pattern.split('{{version}}');
    return RegExp(
      '^${RegExp.escape(parts[0])}(.+)${RegExp.escape(parts[1])}\$',
    );
  }

  Map<String, Object?> _listingJson(
    String package,
    GitPackageRegistry registry,
  ) {
    final entries = registry.versions.values.toList()
      ..sort((a, b) => compareVersions(a.version, b.version));
    Map<String, Object?> versionJson(GitVersionEntry e) => {
      'version': e.version,
      if (e.retracted) 'retracted': true,
      'archive_url': gitViewListingBase
          .resolve('packages/$package/versions/${e.version}.tar.gz')
          .toString(),
      'archive_sha256': ?e.archiveSha256,
      'pubspec': e.pubspec,
    };
    // latest: the highest stable, non-retracted version; else the highest
    // non-retracted; else the highest.
    final live = entries.where((e) => !e.retracted).toList();
    final stable = live.where((e) => !isPrerelease(e.version)).toList();
    final latest = stable.isNotEmpty
        ? stable.last
        : (live.isNotEmpty ? live.last : entries.last);
    return {
      'name': package,
      'latest': versionJson(latest),
      'versions': [for (final e in entries) versionJson(e)],
    };
  }

  // -------------------------------------------------------------- archives

  Future<CachedArchive> _build(
    String package,
    GitPackageSpec spec,
    GitVersionEntry entry,
    String key,
  ) async {
    final mirror = mirrors.mirrorPath(source, spec.repository);
    final bytes = await _buildArchive(
      mirror,
      entry.sha,
      spec.path,
      // A snapshot's commit still says its base version (1.5.0); the
      // archive must carry the version it is published as, or pub's cache
      // would hold a "1.5.0" that is really a snapshot.
      pubspecVersion: entry.kind == 'snapshot' ? entry.version : null,
    );
    final digest = sha256.convert(bytes).toString();
    await writeBlob(store, key, bytes);
    viewStats.archivesBuilt++;
    await _lock(package).withPermit(() async {
      final registry = await _load(package) ?? GitPackageRegistry();
      final stored = registry.versions[entry.version];
      if (stored != null) {
        if (stored.archiveSha256 != null && stored.archiveSha256 != digest) {
          _log.severe(
            '${config.id}/$package ${entry.version}: rebuilt archive differs '
            'from the one served before (sha256 ${stored.archiveSha256} → '
            '$digest); clients with lockfiles will see a hash mismatch. Was '
            'the archive cache lost?',
          );
        }
        stored
          ..archiveSha256 = digest
          ..downloaded = true;
        await _save(package, registry);
      }
    });
    _verifiedCache[key] = bytes.length;
    return CachedArchive(key, bytes.length, digest, fromCache: false);
  }

  /// Builds the archive of [packagePath] at [sha] in the mirror [mirror].
  /// [pubspecVersion], when given, replaces the top-level `version:` of the
  /// archived pubspec.yaml (branch snapshots).
  Future<Uint8List> _buildArchive(
    String mirror,
    String sha,
    String packagePath, {
    String? pubspecVersion,
  }) async {
    final prefix = packagePath.isEmpty ? '' : '$packagePath/';
    // All entries under the package directory.
    final listing = await git.run([
      'ls-tree',
      '-r',
      '-z',
      '--full-tree',
      sha,
      if (packagePath.isNotEmpty) '--',
      if (packagePath.isNotEmpty) packagePath,
    ], gitDir: mirror);
    final entries =
        <({String mode, String type, String object, String path})>[];
    for (final record in listing.stdoutText.split('\x00')) {
      if (record.isEmpty) continue;
      final tab = record.indexOf('\t');
      final meta = record.substring(0, tab).split(' ');
      entries.add((
        mode: meta[0],
        type: meta[1],
        object: meta[2],
        path: record.substring(tab + 1),
      ));
    }

    // Ignore files: in the package and below (from the listing), and in
    // every ancestor directory up to the repository root.
    final ignoreObjects = <String, String>{}; // path -> blob
    for (final e in entries) {
      final name = e.path.split('/').last;
      if (e.type == 'blob' && (name == '.pubignore' || name == '.gitignore')) {
        ignoreObjects[e.path] = e.object;
      }
    }
    if (packagePath.isNotEmpty) {
      final segments = packagePath.split('/');
      final candidates = <String>[];
      for (var i = 0; i < segments.length; i++) {
        final dir = segments.take(i).join('/');
        final base = dir.isEmpty ? '' : '$dir/';
        candidates.addAll(['$base.pubignore', '$base.gitignore']);
      }
      final ancestors = await git.run([
        'ls-tree',
        '-z',
        '--full-tree',
        sha,
        '--',
        ...candidates,
      ], gitDir: mirror);
      for (final record in ancestors.stdoutText.split('\x00')) {
        if (record.isEmpty) continue;
        final tab = record.indexOf('\t');
        final meta = record.substring(0, tab).split(' ');
        if (meta[1] == 'blob') {
          ignoreObjects[record.substring(tab + 1)] = meta[2];
        }
      }
    }
    final ignoreContents = await _readBlobs(mirror, ignoreObjects.values);
    final ruleSets = <String, List<IgnoreRule>>{};
    final directories = <String>{
      for (final path in ignoreObjects.keys) _dirname(path),
    };
    for (final dir in directories) {
      final base = dir.isEmpty ? '' : '$dir/';
      final chosen =
          ignoreObjects['$base.pubignore'] ?? ignoreObjects['$base.gitignore'];
      if (chosen == null) continue;
      ruleSets[dir] = parseIgnoreRules(
        utf8
            .decode(ignoreContents[chosen]!, allowMalformed: true)
            .split(RegExp(r'\r?\n')),
      );
    }
    // pub's basic rules lead the package root's rule set.
    ruleSets[packagePath] = [
      ...parseIgnoreRules(pubBasicIgnoreRules),
      ...?ruleSets[packagePath],
    ];
    final selector = PubFileSelector([
      for (final e in ruleSets.entries) IgnoreRuleSet(e.key, e.value),
    ]);

    final selected = <({String path, String object, bool executable})>[];
    for (final e in entries) {
      if (!e.path.startsWith(prefix)) continue;
      if (e.type != 'blob') continue; // Submodules.
      if (e.mode == '120000') {
        _log.warning('Skipping symbolic link ${e.path} in $sha');
        continue;
      }
      if (!selector.includes(e.path)) continue;
      selected.add((
        path: e.path.substring(prefix.length),
        object: e.object,
        executable: e.mode == '100755',
      ));
    }
    if (!selected.any((f) => f.path == 'pubspec.yaml')) {
      throw GitViewException('the package has no pubspec.yaml');
    }
    final blobs = await _readBlobs(
      mirror,
      selected.map((f) => f.object),
      maxBytes: config.maxArchiveBytes,
    );
    final archive = buildDeterministicTarGz([
      for (final f in selected)
        TarFile(
          f.path,
          f.path == 'pubspec.yaml' && pubspecVersion != null
              ? withPubspecVersion(blobs[f.object]!, pubspecVersion)
              : blobs[f.object]!,
          executable: f.executable,
        ),
    ]);
    if (archive.length > config.maxArchiveBytes) {
      throw GitViewException(
        'archive exceeds the ${config.maxArchiveBytes}-byte limit',
      );
    }
    return archive;
  }

  static String _dirname(String path) {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? '' : path.substring(0, slash);
  }

  /// Reads blobs with one `git cat-file --batch`, failing past [maxBytes].
  Future<Map<String, List<int>>> _readBlobs(
    String mirror,
    Iterable<String> objects, {
    int? maxBytes,
  }) async {
    final unique = objects.toSet().toList();
    final result = <String, List<int>>{};
    if (unique.isEmpty) return result;
    final process = await git.start(['cat-file', '--batch'], gitDir: mirror);
    unawaited(process.stderr.drain<void>());
    process.stdin.write('${unique.join('\n')}\n');
    unawaited(process.stdin.close());
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in process.stdout) {
      buffer.add(chunk);
      if (maxBytes != null && buffer.length > maxBytes + unique.length * 100) {
        process.kill();
        throw GitViewException('archive exceeds the $maxBytes-byte limit');
      }
    }
    await process.exitCode;
    final data = buffer.takeBytes();
    var offset = 0;
    for (final object in unique) {
      final newline = data.indexOf(10, offset);
      final header = ascii.decode(data.sublist(offset, newline)).split(' ');
      if (header.length < 3 || header[1] != 'blob') {
        throw GitViewException('cannot read object $object');
      }
      final size = int.parse(header[2]);
      final start = newline + 1;
      result[header[0]] = Uint8List.sublistView(data, start, start + size);
      offset = start + size + 1; // Trailing newline.
    }
    return result;
  }
}

/// [pubspec] (pubspec.yaml bytes) with its top-level `version:` set to
/// [version]. Only that line changes; formatting and comments are kept.
List<int> withPubspecVersion(List<int> pubspec, String version) {
  final text = utf8.decode(pubspec, allowMalformed: true);
  final updated = text.replaceFirst(
    RegExp(r'^version:[^\r\n]*', multiLine: true),
    'version: $version',
  );
  return utf8.encode(updated);
}

/// The prerelease version of a branch snapshot: the pubspec version plus
/// `dev.<branch>.<commit time>.g<sha7>` (appended to an existing
/// prerelease, before any build metadata). The same commit always yields
/// the same version.
String snapshotVersion(
  String baseVersion,
  String branch,
  DateTime commitTime,
  String sha,
) {
  final plus = baseVersion.indexOf('+');
  final build = plus < 0 ? '' : baseVersion.substring(plus);
  final core = plus < 0 ? baseVersion : baseVersion.substring(0, plus);
  var name = branch.replaceAll(RegExp(r'[^0-9A-Za-z-]'), '-');
  if (name.isEmpty) name = 'branch';
  if (RegExp(r'^\d+$').hasMatch(name)) name = 'b$name';
  final t = commitTime.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${t.year}${two(t.month)}${two(t.day)}${two(t.hour)}${two(t.minute)}${two(t.second)}';
  final ids = '$name.$stamp.g${sha.substring(0, 7)}';
  return core.contains('-') ? '$core.$ids$build' : '$core-dev.$ids$build';
}
