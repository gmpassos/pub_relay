part of 'cli.dart';

// `pub_relay cache …`: inspect and maintain the relay's cache directory.
//
// The commands work on the directory itself. Those that change it (verify
// --fix, remove, clear, prune, clean, import-pub-cache, import) first take
// the cache lock a running relay holds (`CacheLock`), so they refuse to run
// under a live relay unless --force; the read-only ones (info, list, export)
// and `warm`, which goes through the running relay, never need it.
//
// The configuration is loaded without reading any token
// (`resolveSecrets: false`): the commands need the cache directory and the
// upstreams, not credentials.

/// Adds `--config` and `--cache-dir`, which select the cache like `serve`.
void _addCacheLocationOptions(ArgParser parser) {
  parser
    ..addOption(
      'config',
      abbr: 'c',
      help:
          'Configuration whose cache to use (found like `serve` finds it, '
          'by default).',
      valueHelp: 'path',
    )
    ..addOption(
      'cache-dir',
      help: 'Cache directory (overrides the configuration\'s).',
      valueHelp: 'path',
    );
}

/// Adds `--force`, for the commands that change the cache.
void _addForceFlag(ArgParser parser) {
  parser.addFlag(
    'force',
    negatable: false,
    help:
        'Change the cache even while a relay uses it (the relay may then '
        'serve or keep stale entries until it restarts).',
  );
}

/// The configuration and cache selected by [args], or `null` after printing
/// why it cannot be loaded.
({RelayConfig config, CacheAdmin cache})? _openCache(
  ArgResults args,
  _CliContext context,
) {
  final loaded = _loadConfig(args, context, resolveSecrets: false);
  if (loaded == null) return null;
  return (
    config: loaded.config,
    cache: CacheAdmin(loaded.config.cache.directory),
  );
}

/// Runs [action] holding [cache]'s lock, or refuses when a relay (or
/// another cache command) holds it, unless `--force`.
Future<int> _withCacheLock(
  ArgResults args,
  _CliContext context,
  CacheAdmin cache,
  Future<int> Function() action,
) async {
  // A file the user may not change (a cache owned by the relay's service
  // user) stops the command with a message rather than a stack trace.
  Future<int> guarded() async {
    try {
      return await action();
    } on FileSystemException catch (e) {
      context.err.writeln(
        'Cannot change the cache: ${e.message}'
        '${e.path == null ? '' : ' (${e.path})'}'
        '${e.osError == null ? '' : ': ${e.osError!.message}'}. '
        'Run as the user that owns ${cache.root}.',
      );
      return ExitCodes.failure;
    }
  }

  if (args['force'] as bool) {
    return guarded();
  }
  final CacheLock? lock;
  try {
    lock = CacheLock.tryAcquire(
      cache.root,
      holder: {
        'pid': pid,
        'command': 'pub_relay cache ${args.name ?? ''}'.trim(),
        'started_at': DateTime.now().toUtc().toIso8601String(),
      },
    );
  } on FileSystemException catch (e) {
    context.err.writeln('Cannot lock ${cache.root}: ${e.message}');
    return ExitCodes.unavailable;
  }
  if (lock == null) {
    context.err.writeln(
      'The cache ${cache.root} is in use '
      '(${CacheLock.describe(CacheLock.holderOf(cache.root))}). Stop the '
      'relay first (`pub_relay service stop` for the service), or pass '
      '--force.',
    );
    return ExitCodes.unavailable;
  }
  try {
    return await guarded();
  } finally {
    lock.release();
  }
}

/// Whether [cache] is in use by a relay right now, and its record.
({bool inUse, Map<String, Object?>? holder}) _cacheUse(CacheAdmin cache) {
  if (!Directory(cache.root).existsSync()) {
    return (inUse: false, holder: null);
  }
  final CacheLock? lock;
  try {
    lock = CacheLock.tryAcquire(cache.root);
  } on FileSystemException {
    return (inUse: false, holder: null);
  }
  if (lock == null) {
    return (inUse: true, holder: CacheLock.holderOf(cache.root));
  }
  lock.release();
  return (inUse: false, holder: null);
}

/// The URL the relay records for upstream [id] of [config] in the cache's
/// `upstream.json` (see `PubRelayServer`'s identity check), or `null` when
/// [config] has no such upstream.
String? _identityUrl(RelayConfig config, String id) {
  final upstream = config.upstreams[id];
  if (upstream != null) return upstream.baseUrl.toString();
  final view = config.gitViews[id];
  if (view == null) return null;
  final source = config.gitSources[view.sourceId];
  return source == null ? null : 'git-view:${source.baseUrl}';
}

/// "3 days ago" style age of [time].
String _ago(DateTime time) {
  final age = DateTime.now().difference(time);
  if (age.inDays >= 1) return '${age.inDays}d ago';
  if (age.inHours >= 1) return '${age.inHours}h ago';
  if (age.inMinutes >= 1) return '${age.inMinutes}m ago';
  return 'just now';
}

/// Parses `<package>` or `<package>@<version>`.
(String, String?) _packageAndVersion(String spec) {
  final at = spec.indexOf('@');
  return at < 0
      ? (spec, null)
      : (spec.substring(0, at), spec.substring(at + 1));
}

class _CacheCommand extends Command<int> {
  _CacheCommand(_CliContext context) {
    addSubcommand(_CacheInfoCommand(context));
    addSubcommand(_CacheListCommand(context));
    addSubcommand(_CacheVerifyCommand(context));
    addSubcommand(_CacheRemoveCommand(context));
    addSubcommand(_CacheClearCommand(context));
    addSubcommand(_CachePruneCommand(context));
    addSubcommand(_CacheCleanCommand(context));
    addSubcommand(_CacheImportPubCacheCommand(context));
    addSubcommand(_CacheWarmCommand(context));
    addSubcommand(_CacheExportCommand(context));
    addSubcommand(_CacheImportCommand(context));
  }

  @override
  String get name => 'cache';

  @override
  String get description =>
      'Inspect and maintain the relay\'s cache: list, verify, remove, prune, '
      'warm, import and export.';
}

/// Base of the cache subcommands: the location options and the opened
/// cache.
abstract class _CacheSubcommand extends Command<int> {
  final _CliContext context;

  _CacheSubcommand(this.context) {
    _addCacheLocationOptions(argParser);
  }

  StringSink get out => context.out;
  StringSink get err => context.err;

  /// The positional arguments, checked to number between [min] and [max].
  List<String> rest({int min = 0, int? max}) {
    final rest = argResults!.rest;
    if (rest.length < min) usageException('missing arguments');
    if (max != null && rest.length > max) {
      usageException('unexpected arguments: ${rest.skip(max).join(' ')}');
    }
    return rest;
  }

  /// Exits with a usage error unless [upstream] has a directory in [cache].
  void requireCachedUpstream(CacheAdmin cache, String upstream) {
    if (!cache.upstreamIds().contains(upstream)) {
      usageException(
        'no upstream "$upstream" in ${cache.root} (cached: '
        '${cache.upstreamIds().join(', ')})',
      );
    }
  }
}

class _CacheInfoCommand extends _CacheSubcommand {
  _CacheInfoCommand(super.context) {
    argParser.addFlag('json', negatable: false, help: 'Print JSON.');
  }

  @override
  String get name => 'info';

  @override
  String get description =>
      'Show where the cache is, whether a relay is using it, and what each '
      'upstream holds.';

  @override
  Future<int> run() async {
    rest(max: 0);
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final (:config, :cache) = opened;
    final use = _cacheUse(cache);
    final summaries = [
      for (final id in cache.upstreamIds()) cache.summarize(id),
    ];
    final mirrors = Directory(cache.gitMirrorsPath);
    final mirrorBytes = directorySize(mirrors);
    final mirrorCount = mirrors.existsSync()
        ? mirrors.listSync().whereType<Directory>().length
        : 0;
    final partials = cache.partialFiles().length;
    final unconfigured = [
      for (final s in summaries)
        if (!config.upstreams.containsKey(s.id) &&
            !config.gitViews.containsKey(s.id))
          s.id,
    ];
    final total =
        summaries.fold<int>(0, (sum, s) => sum + s.totalBytes) + mirrorBytes;
    if (argResults!['json'] as bool) {
      out.writeln(
        const JsonEncoder.withIndent('  ').convert({
          'directory': cache.root,
          'total_bytes': total,
          'in_use': use.inUse,
          'holder': use.holder,
          'upstreams': [for (final s in summaries) s.toJson()],
          'git_mirrors': {'repositories': mirrorCount, 'bytes': mirrorBytes},
          'interrupted_writes': partials,
          'not_configured': unconfigured,
        }),
      );
      return ExitCodes.ok;
    }
    out
      ..writeln('Cache: ${cache.root} (${formatBytes(total)})')
      ..writeln(
        use.inUse
            ? 'In use: ${CacheLock.describe(use.holder)}'
            : 'In use: no relay is running on it',
      );
    if (summaries.isEmpty) out.writeln('  (empty)');
    for (final s in summaries) {
      out
        ..writeln('  ${s.id}${s.url == null ? '' : '  ${s.url}'}')
        ..writeln(
          '    ${s.packages} package(s), ${s.archives} archive(s) '
          '(${formatBytes(s.archiveBytes)}'
          '${s.rebuiltArchives > 0 ? ', ${s.rebuiltArchives} rebuilt' : ''}), '
          '${s.listings} listing(s), ${s.advisories} advisory file(s)',
        );
      if (s.oldestCached != null) {
        out.writeln(
          '    cached between ${s.oldestCached!.toUtc().toIso8601String()} '
          'and ${s.newestCached!.toUtc().toIso8601String()}',
        );
      }
    }
    if (mirrorCount > 0) {
      out.writeln(
        '  git mirrors: $mirrorCount repository(ies), '
        '${formatBytes(mirrorBytes)}',
      );
    }
    if (partials > 0) {
      out.writeln(
        '  $partials interrupted write(s): `pub_relay cache clean` removes '
        'them',
      );
    }
    if (unconfigured.isNotEmpty) {
      out.writeln(
        '  not in the configuration: ${unconfigured.join(', ')} '
        '(`pub_relay cache clear <id>` frees them)',
      );
    }
    return ExitCodes.ok;
  }
}

class _CacheListCommand extends _CacheSubcommand {
  _CacheListCommand(super.context) {
    argParser.addFlag('json', negatable: false, help: 'Print JSON.');
  }

  @override
  String get name => 'list';

  @override
  String get description =>
      'List the cached archives, optionally of one upstream and package.';

  @override
  String get invocation => 'pub_relay cache list [<upstream> [<package>]]';

  @override
  Future<int> run() async {
    final args = rest(max: 2);
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    final upstream = args.isNotEmpty ? args[0] : null;
    if (upstream != null) requireCachedUpstream(cache, upstream);
    final archives =
        cache.archives(
          upstream: upstream,
          package: args.length > 1 ? args[1] : null,
        )..sort(
          (a, b) => '${a.upstream} ${a.package} ${a.version}'.compareTo(
            '${b.upstream} ${b.package} ${b.version}',
          ),
        );
    if (argResults!['json'] as bool) {
      out.writeln(
        const JsonEncoder.withIndent('  ').convert([
          for (final a in archives)
            {
              'upstream': a.upstream,
              'package': a.package,
              'version': a.version,
              'size': a.size,
              'sha256': a.record?.sha256,
              'published_sha256': a.record?.publishedSha256,
              'rebuilt': a.record?.rebuilt ?? false,
              'cached_at': a.record?.cachedAt?.toUtc().toIso8601String(),
              'last_served': a.lastServed.toUtc().toIso8601String(),
            },
        ]),
      );
      return ExitCodes.ok;
    }
    if (archives.isEmpty) {
      out.writeln('No cached archives.');
      return ExitCodes.ok;
    }
    var total = 0;
    for (final a in archives) {
      total += a.size;
      out.writeln(
        '${a.upstream}  ${a.package} ${a.version}  ${formatBytes(a.size)}  '
        'served ${_ago(a.lastServed)}'
        '${a.record?.rebuilt ?? false ? '  (rebuilt)' : ''}'
        '${a.record == null ? '  (no record)' : ''}',
      );
    }
    out.writeln('${archives.length} archive(s), ${formatBytes(total)}');
    return ExitCodes.ok;
  }
}

class _CacheVerifyCommand extends _CacheSubcommand {
  _CacheVerifyCommand(super.context) {
    _addForceFlag(argParser);
    argParser.addFlag(
      'fix',
      negatable: false,
      help:
          'Delete what is broken; the relay downloads those archives again '
          'when asked.',
    );
  }

  @override
  String get name => 'verify';

  @override
  String get description =>
      'Re-hash every cached archive against its record. Exits 1 when '
      'something is broken (and not fixed).';

  @override
  String get invocation => 'pub_relay cache verify [<upstream>] [--fix]';

  @override
  Future<int> run() async {
    final args = rest(max: 1);
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    final upstream = args.isEmpty ? null : args.first;
    if (upstream != null) requireCachedUpstream(cache, upstream);
    final fix = argResults!['fix'] as bool;
    Future<int> verify() async {
      final checked = cache.archives(upstream: upstream).length;
      final issues = cache.verify(upstream: upstream, fix: fix);
      for (final issue in issues) {
        out.writeln(
          '${issue.upstream}  ${issue.package} ${issue.version}: '
          '${issue.kind.label}${fix ? ' (removed)' : ''}',
        );
      }
      out.writeln(
        'Checked $checked archive(s): '
        '${issues.isEmpty ? 'all intact' : '${issues.length} problem(s)${fix ? ' fixed' : '; run with --fix to remove them'}'}.',
      );
      return issues.isEmpty || fix ? ExitCodes.ok : ExitCodes.failure;
    }

    // Read-only unless fixing.
    return fix ? _withCacheLock(argResults!, context, cache, verify) : verify();
  }
}

class _CacheRemoveCommand extends _CacheSubcommand {
  _CacheRemoveCommand(super.context) {
    _addForceFlag(argParser);
  }

  @override
  String get name => 'remove';

  @override
  String get description =>
      'Remove one version of a package (`<package>@<version>`), or the whole '
      'package with its listing.';

  @override
  String get invocation =>
      'pub_relay cache remove <upstream> <package>[@<version>]...';

  @override
  Future<int> run() async {
    final args = rest(min: 2);
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    final upstream = args.first;
    requireCachedUpstream(cache, upstream);
    return _withCacheLock(argResults!, context, cache, () async {
      var total = RemovalResult.none;
      for (final spec in args.skip(1)) {
        final (package, version) = _packageAndVersion(spec);
        if (!isValidPackageName(package) ||
            (version != null && !isValidVersion(version))) {
          err.writeln('$spec: not a valid package or version');
          return ExitCodes.usage;
        }
        final removed = cache.remove(upstream, package, version: version);
        out.writeln(
          removed.files == 0
              ? '$spec: not cached'
              : '$spec: removed ${removed.files} file(s), '
                    '${formatBytes(removed.bytes)}',
        );
        total += removed;
      }
      if (args.length > 2) {
        out.writeln('Freed ${formatBytes(total.bytes)}.');
      }
      return ExitCodes.ok;
    });
  }
}

class _CacheClearCommand extends _CacheSubcommand {
  _CacheClearCommand(super.context) {
    _addForceFlag(argParser);
    argParser
      ..addFlag(
        'all',
        negatable: false,
        help: 'Clear every upstream and the git mirrors.',
      )
      ..addFlag(
        'yes',
        abbr: 'y',
        negatable: false,
        help: 'Do not ask for confirmation.',
      );
  }

  @override
  String get name => 'clear';

  @override
  String get description =>
      'Delete everything cached for the upstreams given (or --all). The '
      'relay downloads again what clients ask for.';

  @override
  String get invocation => 'pub_relay cache clear (<upstream>... | --all)';

  @override
  Future<int> run() async {
    final args = rest();
    final all = argResults!['all'] as bool;
    if (all == args.isNotEmpty) {
      usageException('name the upstreams to clear, or pass --all');
    }
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    for (final id in args) {
      requireCachedUpstream(cache, id);
    }
    final what = all
        ? 'everything in ${cache.root}'
        : 'the cache of ${args.join(', ')}';
    if (!(argResults!['yes'] as bool)) {
      if (!context.updateProcesses.hasTerminal()) {
        err.writeln('Refusing to delete $what without --yes.');
        return ExitCodes.usage;
      }
      out.write('Delete $what? [y/N] ');
      final answer = stdin.readLineSync()?.trim().toLowerCase() ?? '';
      if (answer != 'y' && answer != 'yes') {
        out.writeln('Nothing deleted.');
        return ExitCodes.ok;
      }
    }
    return _withCacheLock(argResults!, context, cache, () async {
      final removed = all
          ? cache.clearAll()
          : args.fold(
              RemovalResult.none,
              (sum, id) => sum + cache.clearUpstream(id),
            );
      out.writeln(
        'Deleted ${removed.files} file(s), ${formatBytes(removed.bytes)}.',
      );
      return ExitCodes.ok;
    });
  }
}

class _CachePruneCommand extends _CacheSubcommand {
  _CachePruneCommand(super.context) {
    _addForceFlag(argParser);
    argParser
      ..addOption(
        'older-than',
        valueHelp: 'duration',
        help: 'Evict archives not served for this long (e.g. 90d).',
      )
      ..addOption(
        'keep-versions',
        valueHelp: 'count',
        help: 'Keep only the newest N cached versions of each package.',
      )
      ..addOption(
        'max-size',
        valueHelp: 'size',
        help:
            'Evict the least recently served archives until the archives fit '
            'in this size (e.g. 5GB).',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'List what would be evicted, and delete nothing.',
      );
  }

  @override
  String get name => 'prune';

  @override
  String get description =>
      'Evict archives by age, by count per package, or down to a size. The '
      'last-served time is renewed by the relay on cache hits (at most '
      'hourly).';

  @override
  String get invocation =>
      'pub_relay cache prune [<upstream>] [--older-than <d>] '
      '[--keep-versions <n>] [--max-size <size>]';

  @override
  Future<int> run() async {
    final args = rest(max: 1);
    final a = argResults!;
    Duration? olderThan;
    if (a['older-than'] case final String text) {
      olderThan = parseDuration(text);
      if (olderThan == null) usageException('--older-than: invalid duration');
    }
    int? keepVersions;
    if (a['keep-versions'] case final String text) {
      keepVersions = int.tryParse(text);
      if (keepVersions == null || keepVersions < 1) {
        usageException('--keep-versions: must be a number of 1 or more');
      }
    }
    int? maxBytes;
    if (a['max-size'] case final String text) {
      maxBytes = parseByteSize(text);
      if (maxBytes == null) usageException('--max-size: invalid size');
    }
    final policy = PrunePolicy(
      olderThan: olderThan,
      keepVersions: keepVersions,
      maxBytes: maxBytes,
    );
    if (policy.isEmpty) {
      usageException(
        'say what to evict: --older-than, --keep-versions or --max-size',
      );
    }
    final opened = _openCache(a, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    final upstream = args.isEmpty ? null : args.first;
    if (upstream != null) requireCachedUpstream(cache, upstream);
    final dryRun = a['dry-run'] as bool;
    Future<int> prune() async {
      final evicted = cache.prune(policy, upstream: upstream, dryRun: dryRun);
      var bytes = 0;
      for (final e in evicted) {
        bytes += e.size;
        out.writeln(
          '${dryRun ? 'would evict' : 'evicted'}  ${e.upstream}  '
          '${e.package} ${e.version}  ${formatBytes(e.size)}  served '
          '${_ago(e.lastServed)}',
        );
      }
      out.writeln(
        '${dryRun ? 'Would free' : 'Freed'} ${formatBytes(bytes)} '
        '(${evicted.length} archive(s)).',
      );
      return ExitCodes.ok;
    }

    return dryRun ? prune() : _withCacheLock(a, context, cache, prune);
  }
}

class _CacheCleanCommand extends _CacheSubcommand {
  _CacheCleanCommand(super.context) {
    _addForceFlag(argParser);
    argParser
      ..addOption(
        'listing-age',
        defaultsTo: '30d',
        valueHelp: 'duration',
        help:
            'Remove listings not fetched for this long (packages no longer '
            'asked for).',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'List what would be removed, and delete nothing.',
      );
  }

  @override
  String get name => 'clean';

  @override
  String get description =>
      'Remove leftovers, never a valid archive: interrupted writes, records '
      'and archives missing their pair, and listings unused for '
      '--listing-age.';

  /// How many files of each kind are listed before "… and N more".
  static const int _shownPerKind = 10;

  @override
  Future<int> run() async {
    rest(max: 0);
    final listingAge = parseDuration(argResults!['listing-age']);
    if (listingAge == null) usageException('--listing-age: invalid duration');
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    final dryRun = argResults!['dry-run'] as bool;
    Future<int> clean() async {
      final found = cache.clean(listingMaxAge: listingAge, dryRun: dryRun);
      var count = 0;
      found.forEach((kind, files) {
        if (files.isEmpty) return;
        count += files.length;
        out.writeln('$kind: ${files.length}');
        for (final f in files.take(_shownPerKind)) {
          out.writeln('  ${p.relative(f.path, from: cache.root)}');
        }
        if (files.length > _shownPerKind) {
          out.writeln('  … and ${files.length - _shownPerKind} more');
        }
      });
      out.writeln(
        count == 0
            ? 'Nothing to clean.'
            : '${dryRun ? 'Would remove' : 'Removed'} $count file(s).',
      );
      return ExitCodes.ok;
    }

    return dryRun
        ? clean()
        : _withCacheLock(argResults!, context, cache, clean);
  }
}

class _CacheImportPubCacheCommand extends _CacheSubcommand {
  _CacheImportPubCacheCommand(super.context) {
    _addForceFlag(argParser);
    argParser
      ..addMultiOption(
        'package',
        abbr: 'p',
        valueHelp: 'name',
        splitCommas: false,
        help: 'Import only this package (repeatable). Default: all.',
      )
      ..addOption(
        'from',
        valueHelp: 'url-or-dir',
        help:
            'The repository URL the packages were fetched from (default: the '
            'upstream\'s), or a directory under the pub cache\'s hosted/.',
      )
      ..addOption(
        'pub-cache',
        valueHelp: 'path',
        help: 'The pub cache (default: \$PUB_CACHE or ~/.pub-cache).',
      )
      ..addFlag(
        'overwrite',
        negatable: false,
        help: 'Replace versions that are already cached.',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help: 'Build and report, and write nothing.',
      );
  }

  @override
  String get name => 'import-pub-cache';

  @override
  String get description =>
      'Fill an upstream\'s cache from packages already unpacked in the local '
      'pub cache, so they need no download. The archives are rebuilt: same '
      'files, other bytes, so their SHA-256 differs from the published one '
      '(the relay serves the rebuilt hash in its listings).';

  @override
  String get invocation =>
      'pub_relay cache import-pub-cache <upstream> [--package <name>]...';

  @override
  Future<int> run() async {
    final upstream = rest(min: 1, max: 1).first;
    final a = argResults!;
    final opened = _openCache(a, context);
    if (opened == null) return ExitCodes.config;
    final (:config, :cache) = opened;
    final configured = config.upstreams[upstream];
    final from = a['from'] as String?;
    if (configured == null && from == null) {
      usageException(
        'no upstream "$upstream" in the configuration (configured: '
        '${config.upstreams.keys.join(', ')})',
      );
    }
    final pubCache =
        a['pub-cache'] as String? ??
        defaultPubCache(environment: context.environment);
    final hosted = p.join(pubCache, 'hosted');
    final String directory;
    if (from != null && Directory(from).existsSync()) {
      directory = p.absolute(from);
    } else if (from != null && Directory(p.join(hosted, from)).existsSync()) {
      directory = p.join(hosted, from);
    } else {
      final url = from ?? configured!.baseUrl.toString();
      // pub names the directory after the URL as dependencies give it: with
      // or without the trailing slash.
      final candidates = {
        pubCacheDirectoryName(url),
        pubCacheDirectoryName(url.replaceFirst(RegExp(r'/+$'), '')),
      };
      final found = candidates
          .map((name) => p.join(hosted, name))
          .where((path) => Directory(path).existsSync())
          .firstOrNull;
      if (found == null) {
        err.writeln(
          'No packages from $url in $hosted (looked for '
          '${candidates.join(' and ')}). Pass --from with the URL or '
          'directory they were fetched from.',
        );
        return ExitCodes.failure;
      }
      directory = found;
    }
    final dryRun = a['dry-run'] as bool;
    Future<int> import() async {
      out.writeln('Importing from $directory into "$upstream"…');
      final result = cache.importPubCache(
        upstream,
        directory,
        packages: (a['package'] as List<String>).toSet(),
        overwrite: a['overwrite'] as bool,
        dryRun: dryRun,
        upstreamUrl: _identityUrl(config, upstream),
      );
      for (final message in result.messages) {
        out.writeln('  $message');
      }
      out.writeln(
        '${dryRun ? 'Would import' : 'Imported'} ${result.imported} '
        'version(s) (${formatBytes(result.bytes)}) and ${result.listings} '
        'listing(s); ${result.skipped} skipped (already cached or not a '
        'package), ${result.failed} failed.',
      );
      if (result.imported > 0 && !dryRun) {
        out.writeln(
          'These archives are rebuilt: a pubspec.lock that recorded the '
          'published hash gets a content-hash warning once, and pub updates '
          'it. While the upstream is unreachable, a listing older than '
          'metadata_ttl is served only within cache.stale_if_error.',
        );
      }
      return result.failed == 0 ? ExitCodes.ok : ExitCodes.failure;
    }

    return dryRun ? import() : _withCacheLock(a, context, cache, import);
  }
}

class _CacheWarmCommand extends _CacheSubcommand {
  _CacheWarmCommand(super.context) {
    _addClientOptions(argParser);
    argParser
      ..addOption(
        'token',
        help:
            'Relay token, when the relay requires one (default: '
            '\$$tokenEnvVar).',
        valueHelp: 'token',
      )
      ..addOption(
        'concurrency',
        defaultsTo: '8',
        valueHelp: 'count',
        help: 'Downloads at a time.',
      );
  }

  @override
  String get name => 'warm';

  @override
  String get description =>
      'Make a running relay cache every hosted package of the lockfiles '
      'given, ahead of the builds that need them.';

  @override
  String get invocation =>
      'pub_relay cache warm <pubspec.lock>... [--url <relay>]';

  @override
  Future<int> run() async {
    final lockfiles = rest(min: 1);
    final a = argResults!;
    final timeout = parseDuration(a['timeout']);
    final concurrency = int.tryParse(a['concurrency'] as String);
    if (timeout == null) usageException('--timeout: invalid duration');
    if (concurrency == null || concurrency < 1) {
      usageException('--concurrency: must be a number of 1 or more');
    }
    final opened = _openCache(a, context);
    if (opened == null) return ExitCodes.config;
    final config = opened.config;
    // The relay this configuration describes, unless --url or
    // $PUB_RELAY_URL names another.
    final Uri? relayUrl;
    if (a['url'] == null && context.environment[urlEnvVar] == null) {
      final host = switch (config.server.host) {
        '0.0.0.0' => '127.0.0.1',
        '::' => '::1',
        final other => other,
      };
      relayUrl =
          config.server.publicUrl ??
          Uri(scheme: 'http', host: host, port: config.server.port, path: '/');
    } else {
      relayUrl = _relayUrl(a, context);
    }
    if (relayUrl == null) return ExitCodes.usage;
    final base = relayUrl;
    final token = a['token'] as String? ?? context.environment[tokenEnvVar];

    // Every hosted package of the lockfiles, once.
    final wanted = <(String, String, String)>{};
    var notHosted = 0;
    for (final path in lockfiles) {
      final Object? lock;
      try {
        lock = loadYaml(File(path).readAsStringSync());
      } on Object catch (e) {
        err.writeln('Cannot read $path: $e');
        return ExitCodes.failure;
      }
      final packages = lock is Map ? lock['packages'] : null;
      if (packages is! Map) {
        err.writeln('$path: not a pubspec.lock');
        return ExitCodes.failure;
      }
      for (final MapEntry(:key, :value) in packages.entries) {
        if (value is! Map || value['source'] != 'hosted') {
          notHosted++;
          continue;
        }
        final description = value['description'];
        final url = description is Map ? '${description['url']}' : null;
        final version = value['version'];
        if (url == null || version is! String) continue;
        wanted.add(('$key', version, url));
      }
    }

    final relayBase = normalizeHostedUrl(base);
    String? routeFor(String lockUrl) {
      final parsed = Uri.tryParse(lockUrl);
      if (parsed == null) return null;
      var url = normalizeHostedUrl(parsed);
      if (url == 'https://pub.dartlang.org/') url = 'https://pub.dev/';
      if (url.startsWith(relayBase)) return url.substring(relayBase.length);
      for (final route in config.routes) {
        for (final id in route.upstreamIds) {
          final upstream = config.upstreams[id];
          if (upstream != null && normalizeHostedUrl(upstream.baseUrl) == url) {
            return route.prefix.substring(1);
          }
        }
      }
      return null;
    }

    final client = HttpClient()
      ..connectionTimeout = timeout
      ..maxConnectionsPerHost = concurrency;
    final counts = <String, int>{};
    var failures = 0;
    final queue = wanted.toList()
      ..sort((x, y) => '${x.$1} ${x.$2}'.compareTo('${y.$1} ${y.$2}'));
    Future<void> warmOne((String, String, String) package) async {
      final (name, version, lockUrl) = package;
      final route = routeFor(lockUrl);
      if (route == null) {
        counts['not relayed'] = (counts['not relayed'] ?? 0) + 1;
        out.writeln('skip  $name $version: $lockUrl is not relayed here');
        return;
      }
      Future<(int, String?)> get(Uri url) async {
        final request = await client.getUrl(url).timeout(timeout);
        request.headers.set(
          HttpHeaders.acceptHeader,
          'application/vnd.pub.v2+json',
        );
        if (token != null) {
          request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        }
        final response = await request.close().timeout(timeout);
        await response.drain<void>();
        return (
          response.statusCode,
          response.headers.value('x-pub-relay-cache'),
        );
      }

      try {
        final listing = await get(base.resolve('${route}api/packages/$name'));
        final archive = listing.$1 == 200
            ? await get(
                base.resolve(
                  '${route}packages/$name/versions/'
                  '${Uri.encodeComponent(version)}.tar.gz',
                ),
              )
            : listing;
        if (archive.$1 != 200) {
          failures++;
          out.writeln('fail  $name $version: HTTP ${archive.$1}');
          return;
        }
        final outcome = (archive.$2 ?? 'unknown').toUpperCase();
        counts[outcome] = (counts[outcome] ?? 0) + 1;
        out.writeln('${outcome.toLowerCase().padRight(5)} $name $version');
      } on Exception catch (e) {
        failures++;
        out.writeln('fail  $name $version: $e');
      }
    }

    try {
      var next = 0;
      await Future.wait([
        for (var i = 0; i < concurrency; i++)
          () async {
            while (next < queue.length) {
              await warmOne(queue[next++]);
            }
          }(),
      ]);
    } finally {
      client.close(force: true);
    }
    final summary = [
      for (final MapEntry(:key, :value) in counts.entries)
        '$value ${key.toLowerCase()}',
      if (failures > 0) '$failures failed',
      if (notHosted > 0) '$notHosted not hosted (git, path, sdk)',
    ];
    out.writeln(
      '${queue.length} hosted package(s): '
      '${summary.isEmpty ? 'none' : summary.join(', ')}.',
    );
    // Nothing relayed at all usually means the wrong relay (--url): warming
    // nothing must not look like success.
    final skipped = counts['not relayed'] ?? 0;
    if (queue.isNotEmpty && skipped == queue.length) {
      err.writeln(
        'None of the packages is relayed by $base: check --url (or '
        '\$$urlEnvVar) and the configuration.',
      );
      return ExitCodes.failure;
    }
    return failures == 0 ? ExitCodes.ok : ExitCodes.failure;
  }
}

class _CacheExportCommand extends _CacheSubcommand {
  _CacheExportCommand(super.context);

  @override
  String get name => 'export';

  @override
  String get description =>
      'Write the cache of the upstreams given (default: all) to one bundle '
      'file, for `pub_relay cache import` on another machine (offline '
      'machines, seeding a CI cache). Git mirrors are not included.';

  @override
  String get invocation => 'pub_relay cache export <file> [<upstream>...]';

  @override
  Future<int> run() async {
    final args = rest(min: 1);
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    final upstreams = args.skip(1).toList();
    for (final id in upstreams) {
      requireCachedUpstream(cache, id);
    }
    final file = File(args.first).absolute;
    final int count;
    try {
      count = cache.exportBundle(
        file.path,
        upstreams: upstreams,
        knownUrls: {
          for (final id in cache.upstreamIds())
            id: _identityUrl(opened.config, id),
        },
        producer: 'pub_relay $pubRelayVersion',
      );
    } on FileSystemException catch (e) {
      err.writeln(
        'Cannot export: ${e.message}${e.path == null ? '' : ' (${e.path})'}. '
        'Nothing was written to ${file.path}.',
      );
      return ExitCodes.failure;
    }
    out.writeln(
      'Exported $count file(s) to ${file.path} '
      '(${formatBytes(file.lengthSync())}).',
    );
    return ExitCodes.ok;
  }
}

class _CacheImportCommand extends _CacheSubcommand {
  _CacheImportCommand(super.context) {
    _addForceFlag(argParser);
    argParser.addFlag(
      'overwrite',
      negatable: false,
      help: 'Replace entries that are already cached.',
    );
  }

  @override
  String get name => 'import';

  @override
  String get description =>
      'Load a bundle written by `pub_relay cache export`. Every archive is '
      'checked against its record first.';

  @override
  String get invocation => 'pub_relay cache import <file>';

  @override
  Future<int> run() async {
    final path = rest(min: 1, max: 1).first;
    final opened = _openCache(argResults!, context);
    if (opened == null) return ExitCodes.config;
    final cache = opened.cache;
    final Map<String, String?> upstreams;
    try {
      upstreams = CacheAdmin.bundleUpstreams(path);
    } on FileSystemException catch (e) {
      err.writeln('Cannot read $path: ${e.message}');
      return ExitCodes.failure;
    } on FormatException catch (e) {
      err.writeln('$path: ${e.message}');
      return ExitCodes.failure;
    }
    // Every upstream of the bundle must be this configuration's upstream of
    // that id, with the same URL, and not cached here for another URL: the
    // relay would otherwise refuse to start (its identity check), or serve
    // one repository's packages as another's.
    final config = opened.config;
    for (final MapEntry(key: id, value: url) in upstreams.entries) {
      final expected = _identityUrl(config, id);
      if (expected == null) {
        err.writeln(
          'The bundle holds "$id", which this configuration does not have. '
          'Export only the upstreams both sides share '
          '(`pub_relay cache export <file> <upstream>...`).',
        );
        return ExitCodes.failure;
      }
      if (url != expected) {
        err.writeln(
          'The bundle\'s "$id" is ${url ?? 'of an unknown URL'}, but this '
          'configuration has "$id" at $expected.',
        );
        return ExitCodes.failure;
      }
      final existing = cache.upstreamUrl(id);
      if (existing != null && existing != expected) {
        err.writeln(
          'This cache holds "$id" for $existing. Clear it first '
          '(`pub_relay cache clear $id`).',
        );
        return ExitCodes.failure;
      }
    }
    return _withCacheLock(argResults!, context, cache, () async {
      final result = cache.importBundle(
        path,
        overwrite: argResults!['overwrite'] as bool,
      );
      for (final message in result.messages) {
        out.writeln('  $message');
      }
      out.writeln(
        'Imported ${result.imported} file(s) '
        '(${formatBytes(result.bytes)} of archives) into ${cache.root}; '
        '${result.skipped} already cached or skipped, ${result.failed} '
        'failed.',
      );
      return result.failed == 0 ? ExitCodes.ok : ExitCodes.failure;
    });
  }
}
