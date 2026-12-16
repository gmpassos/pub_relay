/// Parsing and validation of Hosted Pub Repository API paths.
///
/// Every package name and version that reaches the cache or an upstream URL
/// has passed through here, so path traversal (`..`, encoded `/`) and other
/// unexpected input is rejected before it can name a file or a URL.
library;

import 'package:meta/meta.dart';

/// Valid package names: lowercase identifiers not starting with a digit,
/// bounded in length. Pub requires lowercase names; accepting only those
/// also keeps two names from sharing a cache file on case-insensitive
/// filesystems.
final RegExp packageNamePattern = RegExp(r'^[a-z_][a-z0-9_]{0,127}$');

/// Valid versions: semantic versions, as pub requires for hosted packages.
final RegExp versionPattern = RegExp(
  r'^\d{1,9}\.\d{1,9}\.\d{1,9}'
  r'(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?'
  r'(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
);

/// Whether [name] is a package name the relay accepts.
bool isValidPackageName(String name) => packageNamePattern.hasMatch(name);

/// Whether [version] is a version string the relay accepts.
bool isValidVersion(String version) =>
    version.length <= 128 && versionPattern.hasMatch(version);

/// A recognized Pub API request, relative to a route prefix.
@immutable
sealed class PubRequest {
  const PubRequest();
}

/// `GET api/packages/<package>`: the version listing.
final class PackageListingRequest extends PubRequest {
  final String package;
  const PackageListingRequest(this.package);
}

/// `GET api/packages/<package>/versions/<version>`: one version's metadata.
final class VersionInfoRequest extends PubRequest {
  final String package;
  final String version;
  const VersionInfoRequest(this.package, this.version);
}

/// `GET api/packages/<package>/advisories`: security advisories.
final class AdvisoriesRequest extends PubRequest {
  final String package;
  const AdvisoriesRequest(this.package);
}

/// `GET packages/<package>/versions/<version>.tar.gz` or
/// `GET api/archives/<package>-<version>.tar.gz`: the package archive.
final class ArchiveRequest extends PubRequest {
  final String package;
  final String version;
  const ArchiveRequest(this.package, this.version);
}

/// A Pub API endpoint the read-only relay does not serve (publishing,
/// uploaders, package options updates).
final class UnsupportedPubRequest extends PubRequest {
  final String reason;
  const UnsupportedPubRequest(this.reason);
}

/// The path is under the Pub API but names an invalid package or version.
final class InvalidPubRequest extends PubRequest {
  final String reason;
  const InvalidPubRequest(this.reason);
}

const String _archiveSuffix = '.tar.gz';

/// Parses [segments] (the decoded path segments after the route prefix).
///
/// Returns `null` when the path is not a Pub API path at all (the caller
/// answers 404).
PubRequest? parsePubRequest(List<String> segments) {
  if (segments.isEmpty) return null;
  // Segments must never contain a separator or be dot segments; decoding
  // `%2F` produces a "/" inside a segment, which is rejected here.
  for (final segment in segments) {
    if (segment.contains('/') ||
        segment.contains(r'\') ||
        segment == '.' ||
        segment == '..') {
      return const InvalidPubRequest('invalid path segment');
    }
  }

  switch (segments) {
    case ['api', 'packages', 'versions', 'new' || 'newUploadFinish', ...]:
      return const UnsupportedPubRequest(
        'publishing through pub_relay is not supported; publish to the '
        'upstream repository directly',
      );
    case ['api', 'packages', final package]:
      return _named(package, PackageListingRequest.new);
    case ['api', 'packages', final package, 'advisories']:
      return _named(package, AdvisoriesRequest.new);
    case ['api', 'packages', final package, 'versions', final version]:
      return _versioned(package, version, VersionInfoRequest.new);
    case ['api', 'packages', _, 'uploaders' || 'options' || 'publisher', ...]:
      return const UnsupportedPubRequest(
        'package administration through pub_relay is not supported',
      );
    case ['packages', final package, 'versions', final file]
        when file.endsWith(_archiveSuffix):
      return _versioned(
        package,
        file.substring(0, file.length - _archiveSuffix.length),
        ArchiveRequest.new,
      );
    case ['api', 'archives', final file] when file.endsWith(_archiveSuffix):
      // `<package>-<version>.tar.gz`: package names cannot contain "-", so
      // the first "-" separates them.
      final stem = file.substring(0, file.length - _archiveSuffix.length);
      final dash = stem.indexOf('-');
      if (dash <= 0) return const InvalidPubRequest('invalid archive name');
      return _versioned(
        stem.substring(0, dash),
        stem.substring(dash + 1),
        ArchiveRequest.new,
      );
    default:
      return null;
  }
}

PubRequest _named(String package, PubRequest Function(String) create) =>
    isValidPackageName(package)
    ? create(package)
    : const InvalidPubRequest('invalid package name');

PubRequest _versioned(
  String package,
  String version,
  PubRequest Function(String, String) create,
) {
  if (!isValidPackageName(package)) {
    return const InvalidPubRequest('invalid package name');
  }
  if (!isValidVersion(version)) {
    return const InvalidPubRequest('invalid version');
  }
  return create(package, version);
}
