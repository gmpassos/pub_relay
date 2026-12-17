/// Inspecting and maintaining a relay's cache directory, for the
/// `pub_relay cache` commands.
///
/// These work on the files directly (see `cache_layout.dart` for the
/// layout), not through a running relay. The CLI makes the commands that
/// change the cache take the relay's cache lock first (`cache_lock.dart`),
/// so they never run under a live relay unless forced.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../git/deterministic_tar_gz.dart';
import '../pub/pub_paths.dart' show isValidPackageName, isValidVersion;
import '../pub/semver.dart';
import '../util/tar.dart';
import 'archive_cache.dart' show ArchiveRecord;
import 'blob_store.dart' show checkBlobKey;
import 'cache_layout.dart';
import 'file_system_blob_store.dart' show FileSystemBlobStore;
import 'metadata_cache.dart' show MetadataEntry;

/// One cached archive found on disk.
class CachedArchiveFile {
  /// The upstream id.
  final String upstream;
  final String package;

  /// The version: from the record, else from the file name (which is
  /// lowercased, with a hash suffix, for a version with uppercase letters).
  final String version;

  /// The archive (`<version>.tar.gz`) and its record (`<version>.json`).
  final File archive;
  final File recordFile;

  /// The archive's size on disk.
  final int size;

  /// The parsed record, or `null` when it is missing or unreadable.
  final ArchiveRecord? record;

  /// When the archive was last served: its record's modification time,
  /// which the relay renews on cache hits (at most hourly).
  final DateTime lastServed;

  const CachedArchiveFile({
    required this.upstream,
    required this.package,
    required this.version,
    required this.archive,
    required this.recordFile,
    required this.size,
    required this.record,
    required this.lastServed,
  });
}

/// The contents of one upstream's cache.
class UpstreamCacheSummary {
  final String id;

  /// The URL recorded in `upstream.json`, when present.
  final String? url;
  final int packages;
  final int archives;
  final int archiveBytes;
  final int rebuiltArchives;
  final int listings;
  final int advisories;
  final int otherBytes;
  final DateTime? oldestCached;
  final DateTime? newestCached;

  const UpstreamCacheSummary({
    required this.id,
    required this.url,
    required this.packages,
    required this.archives,
    required this.archiveBytes,
    required this.rebuiltArchives,
    required this.listings,
    required this.advisories,
    required this.otherBytes,
    required this.oldestCached,
    required this.newestCached,
  });

  int get totalBytes => archiveBytes + otherBytes;

  Map<String, Object?> toJson() => {
    'id': id,
    'url': url,
    'packages': packages,
    'archives': archives,
    'archive_bytes': archiveBytes,
    'rebuilt_archives': rebuiltArchives,
    'listings': listings,
    'advisories': advisories,
    'total_bytes': totalBytes,
    'oldest_cached': oldestCached?.toUtc().toIso8601String(),
    'newest_cached': newestCached?.toUtc().toIso8601String(),
  };
}

/// A problem `verify` found.
enum CacheIssueKind {
  /// The archive's bytes do not match its record's SHA-256.
  hashMismatch('hash mismatch'),

  /// The archive's size differs from its record's.
  sizeMismatch('size mismatch'),

  /// An archive without a (readable) record.
  orphanArchive('archive without record'),

  /// A record without its archive.
  orphanRecord('record without archive');

  final String label;

  const CacheIssueKind(this.label);
}

class CacheIssue {
  final CacheIssueKind kind;
  final String upstream;
  final String package;
  final String version;

  /// The files concerned (deleted by `--fix`).
  final List<File> files;

  const CacheIssue(
    this.kind,
    this.upstream,
    this.package,
    this.version,
    this.files,
  );
}

/// What a removal freed.
class RemovalResult {
  final int files;
  final int bytes;

  const RemovalResult(this.files, this.bytes);

  RemovalResult operator +(RemovalResult other) =>
      RemovalResult(files + other.files, bytes + other.bytes);

  static const RemovalResult none = RemovalResult(0, 0);
}

/// What `cache prune` evicts.
class PrunePolicy {
  /// Evict archives not served for longer than this.
  final Duration? olderThan;

  /// Keep only the newest N versions of each package.
  final int? keepVersions;

  /// Evict least recently served archives until the archives of the pruned
  /// upstreams fit in this many bytes.
  final int? maxBytes;

  const PrunePolicy({this.olderThan, this.keepVersions, this.maxBytes});

  bool get isEmpty =>
      olderThan == null && keepVersions == null && maxBytes == null;
}

/// The outcome of importing archives (from the pub cache or a bundle).
class ImportResult {
  int imported = 0;
  int skipped = 0;
  int failed = 0;
  int bytes = 0;

  /// Package listings imported (`import-pub-cache`).
  int listings = 0;
  final List<String> messages = [];
}

/// The name of the bundle manifest, the first entry of an export.
const String bundleManifestName = 'pub_relay-bundle.json';

/// Valid upstream ids, as the configuration accepts them (and so the only
/// names a bundle's entries may start with).
final RegExp _upstreamIdPattern = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');

/// A cache directory being inspected or maintained.
class CacheAdmin {
  /// The cache directory.
  final String root;

  CacheAdmin(String root) : root = p.normalize(p.absolute(root));

  /// The directory of the git mirrors (not an upstream).
  String get gitMirrorsPath => p.join(root, '.git-mirrors');

  /// The upstream ids with a directory in the cache, sorted. Top-level
  /// entries starting with "." are the relay's own (git mirrors, lock).
  List<String> upstreamIds() {
    final dir = Directory(root);
    if (!dir.existsSync()) return const [];
    return [
      for (final entry in dir.listSync(followLinks: false))
        if (entry is Directory && !p.basename(entry.path).startsWith('.'))
          p.basename(entry.path),
    ]..sort();
  }

  /// The URL recorded for [upstream] (`upstream.json`), or `null`.
  String? upstreamUrl(String upstream) {
    try {
      final json = jsonDecode(
        File(p.join(root, upstream, 'upstream.json')).readAsStringSync(),
      );
      return json is Map ? json['url'] as String? : null;
    } on Object {
      return null;
    }
  }

  File _keyFile(String key) {
    checkBlobKey(key);
    return File(p.joinAll([root, ...key.split('/')]));
  }

  /// The cached archives of [upstream] (all upstreams when `null`), of
  /// [package] when given. Records without an archive are not included
  /// (see [orphanRecords]).
  List<CachedArchiveFile> archives({String? upstream, String? package}) {
    final result = <CachedArchiveFile>[];
    for (final id in upstream == null ? upstreamIds() : [upstream]) {
      final archivesDir = Directory(p.join(root, id, 'archives'));
      if (!archivesDir.existsSync()) continue;
      for (final packageDir in archivesDir.listSync().whereType<Directory>()) {
        final name = p.basename(packageDir.path);
        if (package != null && name != package) continue;
        for (final file in packageDir.listSync().whereType<File>()) {
          final base = p.basename(file.path);
          if (!base.endsWith('.tar.gz') ||
              base.contains(FileSystemBlobStore.partialMarker)) {
            continue;
          }
          final segment = base.substring(0, base.length - '.tar.gz'.length);
          final recordFile = File(p.join(packageDir.path, '$segment.json'));
          ArchiveRecord? record;
          DateTime? recordModified;
          if (recordFile.existsSync()) {
            record = ArchiveRecord.tryParse(recordFile.readAsBytesSync());
            recordModified = recordFile.lastModifiedSync();
          }
          result.add(
            CachedArchiveFile(
              upstream: id,
              package: name,
              version: record?.version ?? segment,
              archive: file,
              recordFile: recordFile,
              size: file.lengthSync(),
              record: record,
              lastServed: recordModified ?? file.lastModifiedSync(),
            ),
          );
        }
      }
    }
    return result;
  }

  /// Records (`<version>.json`) whose archive is missing.
  List<CacheIssue> orphanRecords({String? upstream}) {
    final result = <CacheIssue>[];
    for (final id in upstream == null ? upstreamIds() : [upstream]) {
      final archivesDir = Directory(p.join(root, id, 'archives'));
      if (!archivesDir.existsSync()) continue;
      for (final packageDir in archivesDir.listSync().whereType<Directory>()) {
        for (final file in packageDir.listSync().whereType<File>()) {
          final base = p.basename(file.path);
          if (!base.endsWith('.json') || base == 'rebuilt.json') continue;
          final segment = base.substring(0, base.length - '.json'.length);
          if (File(p.join(packageDir.path, '$segment.tar.gz')).existsSync()) {
            continue;
          }
          result.add(
            CacheIssue(
              CacheIssueKind.orphanRecord,
              id,
              p.basename(packageDir.path),
              segment,
              [file],
            ),
          );
        }
      }
    }
    return result;
  }

  /// The files under [upstream]'s directory named [section] (`metadata`,
  /// `advisories`).
  List<File> _sectionFiles(String upstream, String section) {
    final dir = Directory(p.join(root, upstream, section));
    if (!dir.existsSync()) return const [];
    return [
      for (final f in dir.listSync().whereType<File>())
        if (!p.basename(f.path).contains(FileSystemBlobStore.partialMarker)) f,
    ];
  }

  /// A summary of [upstream]'s cache.
  UpstreamCacheSummary summarize(String upstream) {
    final archives = this.archives(upstream: upstream);
    var archiveBytes = 0;
    var rebuilt = 0;
    DateTime? oldest;
    DateTime? newest;
    for (final a in archives) {
      archiveBytes += a.size;
      if (a.record?.rebuilt ?? false) rebuilt++;
      final cached = a.record?.cachedAt ?? a.archive.lastModifiedSync();
      if (oldest == null || cached.isBefore(oldest)) oldest = cached;
      if (newest == null || cached.isAfter(newest)) newest = cached;
    }
    final total = directorySize(Directory(p.join(root, upstream)));
    return UpstreamCacheSummary(
      id: upstream,
      url: upstreamUrl(upstream),
      packages: {for (final a in archives) a.package}.length,
      archives: archives.length,
      archiveBytes: archiveBytes,
      rebuiltArchives: rebuilt,
      listings: _sectionFiles(upstream, 'metadata').length,
      advisories: _sectionFiles(upstream, 'advisories').length,
      otherBytes: total - archiveBytes,
      oldestCached: oldest,
      newestCached: newest,
    );
  }

  /// Interrupted writes (`*.partial-*`) in the upstream directories.
  List<File> partialFiles() => [
    for (final id in upstreamIds())
      for (final entity in Directory(
        p.join(root, id),
      ).listSync(recursive: true, followLinks: false))
        if (entity is File &&
            p.basename(entity.path).contains(FileSystemBlobStore.partialMarker))
          entity,
  ];

  /// Re-hashes every archive of [upstream] (all when `null`) against its
  /// record. With [fix], the files of every problem found are deleted (the
  /// relay re-downloads such archives on the next request).
  List<CacheIssue> verify({String? upstream, bool fix = false}) {
    final issues = <CacheIssue>[];
    for (final a in archives(upstream: upstream)) {
      final record = a.record;
      CacheIssueKind? kind;
      if (record == null) {
        kind = CacheIssueKind.orphanArchive;
      } else if (record.size != a.size) {
        kind = CacheIssueKind.sizeMismatch;
      } else if (_sha256(a.archive) != record.sha256) {
        kind = CacheIssueKind.hashMismatch;
      }
      if (kind != null) {
        issues.add(
          CacheIssue(kind, a.upstream, a.package, a.version, [
            a.archive,
            if (a.recordFile.existsSync()) a.recordFile,
          ]),
        );
      }
    }
    issues.addAll(orphanRecords(upstream: upstream));
    if (fix) {
      for (final issue in issues) {
        for (final file in issue.files) {
          _deleteFile(file);
        }
        _dropFromRebuiltIndex(issue.upstream, issue.package, issue.version);
      }
    }
    return issues;
  }

  /// Removes [version] of [package] from [upstream] (archive and record),
  /// or with no [version] the whole package: its archives, listing and
  /// advisories.
  RemovalResult remove(String upstream, String package, {String? version}) {
    if (version != null) {
      final result =
          _deleteFile(_keyFile(archiveKey(upstream, package, version))) +
          _deleteFile(_keyFile(archiveRecordKey(upstream, package, version)));
      _dropFromRebuiltIndex(upstream, package, version);
      return result;
    }
    return _deleteDirectory(
          Directory(p.join(root, upstream, 'archives', package)),
        ) +
        _deleteFile(_keyFile(listingKey(upstream, package))) +
        _deleteFile(_keyFile(advisoriesKey(upstream, package)));
  }

  /// Deletes [upstream]'s whole cache directory. The relay recreates it,
  /// recording the upstream's URL again, at its next start.
  RemovalResult clearUpstream(String upstream) =>
      _deleteDirectory(Directory(p.join(root, upstream)));

  /// Deletes every upstream's cache and the git mirrors. The lock file is
  /// kept: a relay that is starting may hold it.
  RemovalResult clearAll() {
    var result = RemovalResult.none;
    for (final id in upstreamIds()) {
      result += clearUpstream(id);
    }
    return result + _deleteDirectory(Directory(gitMirrorsPath));
  }

  /// The archives [policy] evicts from [upstream] (all when `null`), oldest
  /// served first. They are deleted unless [dryRun].
  List<CachedArchiveFile> prune(
    PrunePolicy policy, {
    String? upstream,
    bool dryRun = false,
  }) {
    final all = archives(upstream: upstream);
    final evict = <CachedArchiveFile>{};
    final olderThan = policy.olderThan;
    if (olderThan != null) {
      final cutoff = DateTime.now().subtract(olderThan);
      evict.addAll(all.where((a) => a.lastServed.isBefore(cutoff)));
    }
    final keep = policy.keepVersions;
    if (keep != null) {
      final byPackage = <String, List<CachedArchiveFile>>{};
      for (final a in all) {
        byPackage.putIfAbsent('${a.upstream}/${a.package}', () => []).add(a);
      }
      for (final versions in byPackage.values) {
        versions.sort((a, b) => _compareVersions(b.version, a.version));
        evict.addAll(versions.skip(keep));
      }
    }
    final maxBytes = policy.maxBytes;
    if (maxBytes != null) {
      var total = all
          .where((a) => !evict.contains(a))
          .fold<int>(0, (sum, a) => sum + a.size);
      final byAge = all.where((a) => !evict.contains(a)).toList()
        ..sort((a, b) => a.lastServed.compareTo(b.lastServed));
      for (final a in byAge) {
        if (total <= maxBytes) break;
        evict.add(a);
        total -= a.size;
      }
    }
    final result = evict.toList()
      ..sort((a, b) => a.lastServed.compareTo(b.lastServed));
    if (!dryRun) {
      for (final a in result) {
        _deleteFile(a.archive);
        _deleteFile(a.recordFile);
        _dropFromRebuiltIndex(a.upstream, a.package, a.version);
      }
    }
    return result;
  }

  /// Housekeeping that never touches a valid archive: interrupted writes,
  /// records without archives, archives without records, rebuilt-index
  /// entries for missing archives, and listings not fetched for longer
  /// than [listingMaxAge] (packages no longer asked for; the relay fetches
  /// a listing again when it is). A listing merely past its TTL is kept:
  /// the relay revalidates it cheaply, and serves it when the upstream is
  /// down (`stale_if_error`).
  /// Returns what was (or with [dryRun], would be) removed, by kind.
  Map<String, List<File>> clean({
    Duration listingMaxAge = const Duration(days: 30),
    bool dryRun = false,
  }) {
    final found = <String, List<File>>{
      'interrupted writes': partialFiles(),
      'records without archive': [
        for (final issue in orphanRecords()) ...issue.files,
      ],
      'archives without record': [
        for (final a in archives())
          if (a.record == null) a.archive,
      ],
      'unused listings': [
        for (final id in upstreamIds())
          for (final file in _sectionFiles(id, 'metadata'))
            if (_listingAge(file) case final Duration age
                when age > listingMaxAge)
              file,
      ],
    };
    if (!dryRun) {
      for (final files in found.values) {
        files.forEach(_deleteFile);
      }
      for (final id in upstreamIds()) {
        _pruneRebuiltIndexes(id);
      }
    }
    return found;
  }

  /// How long ago the cached listing [file] was fetched, or `null` when it
  /// cannot be told.
  Duration? _listingAge(File file) {
    try {
      final json = jsonDecode(file.readAsStringSync());
      final fetched = json is Map
          ? DateTime.tryParse('${json['fetched_at']}')
          : null;
      return fetched == null ? null : DateTime.now().difference(fetched);
    } on Object {
      return null;
    }
  }

  // ---------------------------------------------------- import-pub-cache

  /// Builds [upstream]'s cached archives from the packages unpacked in a
  /// pub cache's hosted directory [hostedDirectory] (such as
  /// `~/.pub-cache/hosted/pub.dev`), for the [packages] given (all when
  /// empty).
  ///
  /// pub keeps no archive, only the unpacked files and the original
  /// archive's SHA-256 (`hosted-hashes/`). The archives built here have the
  /// same files but other bytes, so they are recorded as rebuilt, with the
  /// original hash as the published one, and indexed in
  /// `archives/<package>/rebuilt.json`: the relay puts their hashes in the
  /// listings it serves (see `ArchiveCache.rebuiltHashes`). Versions already
  /// cached are skipped unless [overwrite].
  ///
  /// [upstreamUrl], when given, is recorded as the upstream's identity
  /// (`upstream.json`) if none is, as the relay would: the cache then says
  /// which repository it holds, for `export` and the relay's own check.
  ImportResult importPubCache(
    String upstream,
    String hostedDirectory, {
    Set<String> packages = const {},
    bool overwrite = false,
    bool dryRun = false,
    String? upstreamUrl,
  }) {
    final result = ImportResult();
    final identity = File(p.join(root, upstream, 'upstream.json'));
    if (!dryRun && upstreamUrl != null && !identity.existsSync()) {
      _writeAtomic(
        identity,
        utf8.encode(jsonEncode({'id': upstream, 'url': upstreamUrl})),
      );
    }
    final hashesDirectory = p.join(
      p.dirname(p.dirname(hostedDirectory)),
      'hosted-hashes',
      p.basename(hostedDirectory),
    );
    final dirs =
        Directory(hostedDirectory).listSync().whereType<Directory>().toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    final seenPackages = <String>{};
    for (final dir in dirs) {
      final name = p.basename(dir.path);
      // `<package>-<version>`: package names have no "-", versions may.
      final dash = name.indexOf('-');
      if (dash <= 0) continue;
      final package = name.substring(0, dash);
      final version = name.substring(dash + 1);
      if (packages.isNotEmpty && !packages.contains(package)) continue;
      if (!isValidPackageName(package) || !isValidVersion(version)) {
        result.messages.add('$name: not a package directory; skipped');
        result.skipped++;
        continue;
      }
      seenPackages.add(package);
      final archiveFile = _keyFile(archiveKey(upstream, package, version));
      if (archiveFile.existsSync() && !overwrite) {
        result.skipped++;
        continue;
      }
      try {
        final files = <TarFile>[
          for (final f in dir.listSync(recursive: true).whereType<File>())
            TarFile(
              p.posix.joinAll(p.split(p.relative(f.path, from: dir.path))),
              f.readAsBytesSync(),
              executable: !Platform.isWindows && f.statSync().mode & 0x49 != 0,
            ),
        ];
        if (files.isEmpty) {
          result.messages.add('$package $version: no files; skipped');
          result.skipped++;
          continue;
        }
        final archive = buildDeterministicTarGz(files);
        final sha = sha256.convert(archive).toString();
        final publishedFile = File(p.join(hashesDirectory, '$name.sha256'));
        final published = publishedFile.existsSync()
            ? publishedFile.readAsStringSync().trim()
            : null;
        if (!dryRun) {
          _writeAtomic(
            _keyFile(archiveRecordKey(upstream, package, version)),
            utf8.encode(
              jsonEncode(
                ArchiveRecord(
                  sha256: sha,
                  size: archive.length,
                  publishedSha256: published,
                  package: package,
                  version: version,
                  rebuilt: true,
                ).toJson(),
              ),
            ),
          );
          _writeAtomic(archiveFile, archive);
          _updateRebuiltIndex(upstream, package, {version: sha});
        }
        result.imported++;
        result.bytes += archive.length;
        result.messages.add(
          '$package $version: ${files.length} files, ${archive.length} bytes',
        );
      } on FileSystemException catch (e) {
        result.failed++;
        result.messages.add('$package $version: ${e.message} (${e.path})');
      }
    }
    for (final package in seenPackages) {
      _importPubListing(upstream, hostedDirectory, package, result, dryRun);
    }
    return result;
  }

  /// Imports pub's cached listing of [package] (`.cache/<package>-versions.json`
  /// in the hosted directory), when the relay has none: `dart pub get` asks
  /// for the listing before any archive, so without one the imported
  /// archives could not be reached while the upstream is unreachable.
  ///
  /// The listing keeps pub's fetch time and the upstream's ETag, so a
  /// reachable upstream revalidates it cheaply. Once older than the
  /// upstream's `metadata_ttl`, the relay serves it while the upstream is
  /// unreachable only within `stale_if_error`.
  void _importPubListing(
    String upstream,
    String hostedDirectory,
    String package,
    ImportResult result,
    bool dryRun,
  ) {
    final target = _keyFile(listingKey(upstream, package));
    if (target.existsSync()) return;
    final source = File(
      p.join(hostedDirectory, '.cache', '$package-versions.json'),
    );
    if (!source.existsSync()) return;
    final Object? json;
    try {
      json = jsonDecode(source.readAsStringSync());
    } on FormatException {
      result.messages.add('$package: pub\'s cached listing is not JSON');
      return;
    }
    if (json is! Map<String, Object?> || json['versions'] is! List) return;
    // pub's own fields start with "_"; the rest is the upstream's listing.
    final fetchedAt =
        DateTime.tryParse('${json['_fetchedAt']}') ?? source.lastModifiedSync();
    final etag = json['_etag'];
    final body = {
      for (final MapEntry(:key, :value) in json.entries)
        if (!key.startsWith('_')) key: value,
    };
    if (!dryRun) {
      _writeAtomic(
        target,
        utf8.encode(
          jsonEncode(
            MetadataEntry(
              status: 200,
              fetchedAt: fetchedAt,
              etag: etag is String ? etag : null,
              body: jsonEncode(body),
            ).toJson(),
          ),
        ),
      );
    }
    result.listings++;
    result.messages.add('$package: listing from pub\'s cache');
  }

  // ------------------------------------------------------- export/import

  /// Writes [upstreams]' caches (all when empty) to the bundle [path]: a
  /// tar of the cache files (archives stay as they are; they are already
  /// compressed), led by a manifest. Interrupted writes and the git
  /// mirrors are left out. Returns the number of files written.
  ///
  /// The bundle is written to a temporary file and renamed to [path] only
  /// once complete, so a failure never leaves a well-formed but partial
  /// bundle. A file that disappears while exporting (a relay deleted or
  /// replaced it) is left out.
  ///
  /// [knownUrls] gives the URL of an upstream whose `upstream.json` is
  /// missing (filled only by `import-pub-cache`, say), for the manifest.
  int exportBundle(
    String path, {
    List<String> upstreams = const [],
    Map<String, String?> knownUrls = const {},
    required String producer,
  }) {
    final ids = upstreams.isEmpty ? upstreamIds() : upstreams;
    final temp = File(
      '$path${FileSystemBlobStore.partialMarker}'
      '${DateTime.now().microsecondsSinceEpoch}',
    );
    final writer = TarFileWriter.create(temp.path);
    var count = 0;
    var complete = false;
    try {
      writer.addBytes(
        bundleManifestName,
        utf8.encode(
          const JsonEncoder.withIndent('  ').convert({
            'format': 1,
            'producer': producer,
            'created_at': DateTime.now().toUtc().toIso8601String(),
            'upstreams': [
              for (final id in ids)
                {'id': id, 'url': upstreamUrl(id) ?? knownUrls[id]},
            ],
          }),
        ),
      );
      for (final id in ids) {
        final base = Directory(p.join(root, id));
        if (!base.existsSync()) continue;
        final files =
            base
                .listSync(recursive: true, followLinks: false)
                .whereType<File>()
                .where(
                  (f) => !p
                      .basename(f.path)
                      .contains(FileSystemBlobStore.partialMarker),
                )
                .toList()
              // A record sorts before its archive (".json" < ".tar.gz"), so
              // an import can check each archive as it reads it.
              ..sort((a, b) => a.path.compareTo(b.path));
        for (final file in files) {
          final relative = p.posix.joinAll(
            p.split(p.relative(file.path, from: root)),
          );
          try {
            writer.addFile(relative, file);
            count++;
          } on PathNotFoundException {
            // Removed by a running relay since it was listed: left out.
          }
        }
      }
      complete = true;
    } finally {
      writer.close();
      if (complete) {
        temp.renameSync(path);
      } else if (temp.existsSync()) {
        temp.deleteSync();
      }
    }
    return count;
  }

  /// The upstreams a bundle at [path] holds, from its manifest:
  /// `{id: url}`. Throws [FormatException] when it is not a bundle.
  static Map<String, String?> bundleUpstreams(String path) {
    Map<String, String?>? found;
    try {
      readTarFile(path, (entry) {
        if (found != null) return;
        if (entry.path != bundleManifestName) {
          throw const FormatException('not a pub_relay cache bundle');
        }
        final json = jsonDecode(utf8.decode(entry.readAll()));
        if (json is! Map || json['format'] != 1 || json['upstreams'] is! List) {
          throw const FormatException('unsupported pub_relay bundle');
        }
        found = {
          for (final u in json['upstreams'] as List)
            if (u is Map && u['id'] is String)
              u['id'] as String: u['url'] as String?,
        };
        // Only upstream ids name bundle entries: an id such as
        // ".git-mirrors" would let a bundle write into the relay's own
        // directories (a git mirror's config runs commands on fetch).
        for (final id in found!.keys) {
          if (!_upstreamIdPattern.hasMatch(id)) {
            throw FormatException('invalid upstream id "$id" in the bundle');
          }
        }
      });
    } on TarFormatException catch (e) {
      throw FormatException('not a pub_relay cache bundle ($e)');
    }
    final result = found;
    if (result == null) throw const FormatException('empty bundle');
    return result;
  }

  /// Loads the bundle at [path] into the cache.
  ///
  /// Every archive is checked against its record before it is written, and
  /// archives already cached are kept unless [overwrite]. Listings and
  /// advisories are written when missing (or with [overwrite]). The caller
  /// checks first, with [bundleUpstreams], that no upstream id of the
  /// bundle is cached here for another URL.
  ImportResult importBundle(String path, {bool overwrite = false}) {
    final result = ImportResult();
    final upstreams = bundleUpstreams(path);
    final pendingRecords = <String, List<int>>{};
    readTarFile(path, (entry) {
      if (entry.path == bundleManifestName) return;
      final segments = entry.path.split('/');
      try {
        checkBlobKey(entry.path);
      } on ArgumentError {
        result.messages.add('${entry.path}: unsafe path; skipped');
        result.skipped++;
        return;
      }
      if (!upstreams.containsKey(segments.first) || segments.length < 2) {
        result.messages.add('${entry.path}: not in the manifest; skipped');
        result.skipped++;
        return;
      }
      final target = _keyFile(entry.path);
      final name = segments.last;
      final isArchives = segments.length == 4 && segments[1] == 'archives';
      if (isArchives && name.endsWith('.json') && name != 'rebuilt.json') {
        pendingRecords[entry.path] = entry.readAll();
        return;
      }
      if (isArchives && name == 'rebuilt.json') {
        final index = jsonDecode(utf8.decode(entry.readAll()));
        if (index is Map) {
          _updateRebuiltIndex(segments[0], segments[2], {
            for (final MapEntry(:key, :value) in index.entries)
              if (key is String && value is String) key: value,
          });
        }
        return;
      }
      if (isArchives && name.endsWith('.tar.gz')) {
        final recordPath =
            '${entry.path.substring(0, entry.path.length - '.tar.gz'.length)}.json';
        final recordBytes = pendingRecords.remove(recordPath);
        final record = ArchiveRecord.tryParse(recordBytes);
        if (record == null) {
          result.messages.add('${entry.path}: no record; skipped');
          result.failed++;
          return;
        }
        if (target.existsSync() && !overwrite) {
          result.skipped++;
          return;
        }
        final temp = _tempFor(target);
        final sink = temp.openSync(mode: FileMode.write);
        final digest = _DigestSink();
        final hasher = sha256.startChunkedConversion(digest);
        try {
          for (final chunk in entry.chunks()) {
            hasher.add(chunk);
            sink.writeFromSync(chunk);
          }
        } finally {
          hasher.close();
          sink.closeSync();
        }
        if (entry.size != record.size ||
            digest.value.toString() != record.sha256) {
          temp.deleteSync();
          result.messages.add(
            '${entry.path}: does not match its record; skipped',
          );
          result.failed++;
          return;
        }
        _writeAtomic(_keyFile(recordPath), recordBytes!);
        temp.renameSync(target.path);
        result.imported++;
        result.bytes += entry.size;
        return;
      }
      // upstream.json, listings, advisories.
      if (target.existsSync() && !overwrite) {
        result.skipped++;
        return;
      }
      _writeAtomic(target, entry.readAll());
      result.imported++;
    });
    return result;
  }

  // ------------------------------------------------------------- helpers

  /// Keeps `archives/<package>/rebuilt.json` in step with a removed
  /// [version] (see [rebuiltIndexKey]).
  void _dropFromRebuiltIndex(String upstream, String package, String version) {
    final file = _keyFile(rebuiltIndexKey(upstream, package));
    final index = _readIndex(file);
    if (index.remove(version) == null) return;
    if (index.isEmpty) {
      _deleteFile(file);
    } else {
      _writeAtomic(file, utf8.encode(jsonEncode(index)));
    }
  }

  /// Adds [entries] (version → SHA-256) to [package]'s rebuilt index.
  void _updateRebuiltIndex(
    String upstream,
    String package,
    Map<String, String> entries,
  ) {
    final file = _keyFile(rebuiltIndexKey(upstream, package));
    final index = _readIndex(file)..addAll(entries);
    _writeAtomic(file, utf8.encode(jsonEncode(index)));
  }

  /// Drops rebuilt-index entries of [upstream] whose archive is gone.
  void _pruneRebuiltIndexes(String upstream) {
    final archivesDir = Directory(p.join(root, upstream, 'archives'));
    if (!archivesDir.existsSync()) return;
    for (final packageDir in archivesDir.listSync().whereType<Directory>()) {
      final package = p.basename(packageDir.path);
      final file = File(p.join(packageDir.path, 'rebuilt.json'));
      if (!file.existsSync()) continue;
      final index = _readIndex(file);
      index.removeWhere((version, _) {
        try {
          return !_keyFile(archiveKey(upstream, package, version)).existsSync();
        } on ArgumentError {
          return true;
        }
      });
      if (index.isEmpty) {
        _deleteFile(file);
      } else {
        _writeAtomic(file, utf8.encode(jsonEncode(index)));
      }
    }
  }

  Map<String, String> _readIndex(File file) {
    if (!file.existsSync()) return {};
    try {
      final json = jsonDecode(file.readAsStringSync());
      if (json is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in json.entries)
          if (key is String && value is String) key: value,
      };
    } on FormatException {
      return {};
    }
  }

  /// A temporary file beside [target], named like the relay's own
  /// interrupted writes so its startup sweep removes leftovers.
  File _tempFor(File target) {
    target.parent.createSync(recursive: true);
    return File(
      '${target.path}${FileSystemBlobStore.partialMarker}'
      '${DateTime.now().microsecondsSinceEpoch}',
    );
  }

  /// Writes [bytes] to [target] through a temporary file and a rename, so
  /// a reader (or a relay starting) never sees a partial file.
  void _writeAtomic(File target, List<int> bytes) {
    final temp = _tempFor(target)..writeAsBytesSync(bytes, flush: true);
    temp.renameSync(target.path);
  }

  /// Deletes [file]: nothing freed when it does not exist. Any other
  /// failure (permissions: the cache may belong to the relay's service
  /// user) is thrown, so nothing is reported as freed that was not.
  RemovalResult _deleteFile(File file) {
    try {
      final size = file.lengthSync();
      file.deleteSync();
      return RemovalResult(1, size);
    } on PathNotFoundException {
      return RemovalResult.none;
    }
  }

  RemovalResult _deleteDirectory(Directory dir) {
    if (!dir.existsSync()) return RemovalResult.none;
    var files = 0;
    var bytes = 0;
    for (final f in dir.listSync(recursive: true).whereType<File>()) {
      files++;
      bytes += f.lengthSync();
    }
    dir.deleteSync(recursive: true);
    return RemovalResult(files, bytes);
  }
}

/// The total size of the files under [dir].
int directorySize(Directory dir) {
  if (!dir.existsSync()) return 0;
  var total = 0;
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is File) total += entity.lengthSync();
  }
  return total;
}

/// Semantic order when both are valid versions, text order otherwise.
int _compareVersions(String a, String b) {
  try {
    return compareVersions(a, b);
  } on Object {
    return a.compareTo(b);
  }
}

String _sha256(File file) {
  final digest = _DigestSink();
  final input = sha256.startChunkedConversion(digest);
  final raf = file.openSync();
  try {
    while (true) {
      final chunk = raf.readSync(64 * 1024);
      if (chunk.isEmpty) break;
      input.add(chunk);
    }
  } finally {
    raf.closeSync();
  }
  input.close();
  return digest.value.toString();
}

/// Captures the single digest a chunked hash conversion produces.
class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// The directory name pub gives the hosted repository [hostedUrl] in its
/// cache (`~/.pub-cache/hosted/<name>`), following pub's own encoding:
/// `https://` dropped, a loopback host written `localhost`, and the
/// characters `<>:"\/|?*%` written as `%` and their character code.
/// `https://pub.dev` gives `pub.dev`, `http://127.0.0.1:8888` gives
/// `localhost%588888`.
String pubCacheDirectoryName(String hostedUrl) {
  final url = hostedUrl.replaceAllMapped(
    RegExp(r'^(https?://)(127\.0\.0\.1|\[::1\]|localhost)?'),
    (m) {
      final localhost = m[2] == null ? '' : 'localhost';
      final scheme = m[1] == 'https://' || localhost.isNotEmpty ? '' : m[1]!;
      return '$scheme$localhost';
    },
  );
  return url.replaceAllMapped(
    RegExp(r'[<>:"\\/|?*%]'),
    (m) => '%${m[0]!.codeUnitAt(0)}',
  );
}
