/// The package version listing (`GET api/packages/<package>`) as the relay
/// understands it: validated on arrival from upstream, kept verbatim in the
/// cache, and rewritten only at serve time.
library;

import 'package:meta/meta.dart';

/// The upstream sent something that is not a valid Pub API response.
class InvalidUpstreamResponse implements Exception {
  final String message;
  InvalidUpstreamResponse(this.message);

  @override
  String toString() => 'Invalid upstream response: $message';
}

/// Where the upstream serves one version's archive, and the hash it
/// published for it.
@immutable
class ArchiveRef {
  /// The upstream's absolute `archive_url`.
  final Uri url;

  /// Lowercase hex SHA-256 from `archive_sha256`, when the upstream
  /// provides it.
  final String? sha256;

  const ArchiveRef(this.url, this.sha256);
}

final RegExp _sha256Pattern = RegExp(r'^[0-9a-fA-F]{64}$');

/// A validated version listing.
class PackageListing {
  /// The package name, as requested and as stated by the upstream.
  final String package;

  /// The upstream JSON, unmodified.
  final Map<String, Object?> json;

  /// Archive location per version string.
  final Map<String, ArchiveRef> _archives;

  PackageListing._(this.package, this.json, this._archives);

  /// Validates [json] as the listing of [package] fetched from [listingUrl]
  /// (relative `archive_url`s resolve against it).
  ///
  /// Throws [InvalidUpstreamResponse] when the structure is not a Pub v2
  /// listing, names another package, or carries a malformed hash.
  factory PackageListing.parse(String package, Object? json, Uri listingUrl) {
    if (json is! Map<String, Object?>) {
      throw InvalidUpstreamResponse('listing is not a JSON object');
    }
    final name = json['name'];
    if (name != package) {
      throw InvalidUpstreamResponse(
        'listing for "$package" names package "$name"',
      );
    }
    final versions = json['versions'];
    if (versions is! List<Object?>) {
      throw InvalidUpstreamResponse('listing has no "versions" list');
    }
    final archives = <String, ArchiveRef>{};
    for (final entry in versions) {
      final ref = _parseVersion(entry, listingUrl);
      archives[ref.$1] = ref.$2;
    }
    final latest = json['latest'];
    if (latest != null) _parseVersion(latest, listingUrl);
    return PackageListing._(package, json, archives);
  }

  static (String, ArchiveRef) _parseVersion(Object? entry, Uri listingUrl) {
    if (entry is! Map<String, Object?>) {
      throw InvalidUpstreamResponse('version entry is not a JSON object');
    }
    final version = entry['version'];
    final archiveUrl = entry['archive_url'];
    if (version is! String || archiveUrl is! String) {
      throw InvalidUpstreamResponse(
        'version entry lacks "version" or "archive_url"',
      );
    }
    final url = Uri.tryParse(archiveUrl);
    if (url == null) {
      throw InvalidUpstreamResponse('invalid archive_url for $version');
    }
    final sha256 = entry['archive_sha256'];
    if (sha256 != null &&
        (sha256 is! String || !_sha256Pattern.hasMatch(sha256))) {
      throw InvalidUpstreamResponse('invalid archive_sha256 for $version');
    }
    return (
      version,
      ArchiveRef(
        listingUrl.resolveUri(url),
        (sha256 as String?)?.toLowerCase(),
      ),
    );
  }

  /// Versions in the listing.
  Iterable<String> get versions => _archives.keys;

  /// Where [version]'s archive lives upstream, or `null` when the listing
  /// does not contain it.
  ArchiveRef? archiveFor(String version) => _archives[version];

  /// The listing with every `archive_url` pointing at the relay route whose
  /// public base URL is [routeBase] (absolute, ending with `/`).
  ///
  /// Only `archive_url` changes: hashes, pubspecs, retraction and
  /// discontinuation fields are passed through untouched, except that a
  /// version in [archiveHashes] (the relay serves an archive rebuilt from an
  /// unpacked package for it, see `ArchiveCache.rebuiltHashes`) gets that
  /// hash as its `archive_sha256`, when the listing publishes one.
  Map<String, Object?> rewritten(
    Uri routeBase, {
    Map<String, String> archiveHashes = const {},
  }) {
    final out = Map<String, Object?>.of(json);
    out['versions'] = [
      for (final entry in json['versions'] as List<Object?>)
        _rewriteVersion(
          entry as Map<String, Object?>,
          routeBase,
          archiveHashes,
        ),
    ];
    final latest = json['latest'];
    if (latest is Map<String, Object?>) {
      out['latest'] = _rewriteVersion(latest, routeBase, archiveHashes);
    }
    return out;
  }

  /// One version's entry, rewritten like [rewritten], or `null` when the
  /// listing does not contain [version].
  Map<String, Object?>? rewrittenVersion(
    String version,
    Uri routeBase, {
    Map<String, String> archiveHashes = const {},
  }) {
    for (final entry in json['versions'] as List<Object?>) {
      final map = entry as Map<String, Object?>;
      if (map['version'] == version) {
        return _rewriteVersion(map, routeBase, archiveHashes);
      }
    }
    return null;
  }

  Map<String, Object?> _rewriteVersion(
    Map<String, Object?> entry,
    Uri routeBase,
    Map<String, String> archiveHashes,
  ) {
    final version = entry['version'] as String;
    final rebuiltHash = archiveHashes[version];
    return {
      ...entry,
      'archive_url': relayArchiveUrl(routeBase, package, version).toString(),
      if (rebuiltHash != null && entry.containsKey('archive_sha256'))
        'archive_sha256': rebuiltHash,
    };
  }
}

/// The relay URL of [package] [version]'s archive under the route whose
/// public base URL is [routeBase].
Uri relayArchiveUrl(Uri routeBase, String package, String version) {
  final base = routeBase.pathSegments.where((s) => s.isNotEmpty);
  return routeBase.replace(
    pathSegments: [
      ...base,
      'packages',
      package,
      'versions',
      // A version that is not valid semver cannot be fetched through the
      // relay (the archive route rejects it), but its URL is still built
      // safely: path segment encoding escapes any "/" in it.
      '$version.tar.gz',
    ],
  );
}
