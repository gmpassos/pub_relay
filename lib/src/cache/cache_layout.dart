/// Blob keys of the relay's caches. Every key starts with the upstream id,
/// so repositories never share entries: `http` 1.2.0 from pub.dev and `http`
/// 1.2.0 from a private repository live under different keys.
///
/// ```text
/// <upstream>/upstream.json                        identity fingerprint
/// <upstream>/metadata/<package>.json              version listing
/// <upstream>/advisories/<package>.json            security advisories
/// <upstream>/archives/<package>/<version>.json    archive record (hash, size)
/// <upstream>/archives/<package>/<version>.tar.gz  archive
/// <upstream>/archives/<package>/rebuilt.json      rebuilt archives' hashes
/// ```
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Key of [upstreamId]'s identity fingerprint.
String fingerprintKey(String upstreamId) => '$upstreamId/upstream.json';

/// Key of [package]'s cached version listing.
String listingKey(String upstreamId, String package) =>
    '$upstreamId/metadata/$package.json';

/// Key of [package]'s cached advisories.
String advisoriesKey(String upstreamId, String package) =>
    '$upstreamId/advisories/$package.json';

/// Key of the archive of [package] [version].
String archiveKey(String upstreamId, String package, String version) =>
    '$upstreamId/archives/$package/${_versionSegment(version)}.tar.gz';

/// Key of the record (hash, size, source) of the archive of [package]
/// [version].
String archiveRecordKey(String upstreamId, String package, String version) =>
    '$upstreamId/archives/$package/${_versionSegment(version)}.json';

/// Key of the index of [package]'s rebuilt archives (`pub_relay cache
/// import-pub-cache`): a JSON object of version to SHA-256. A version never reads
/// `rebuilt`, so the key cannot clash with a version's record.
String rebuiltIndexKey(String upstreamId, String package) =>
    '$upstreamId/archives/$package/rebuilt.json';

/// The key segment for [version]. Versions are case-sensitive
/// (`1.0.0-Beta` and `1.0.0-beta` are different versions) but filesystems
/// such as macOS's and Windows' default ones are not, so a version with
/// uppercase letters gets a hash suffix that tells the two apart. The `~`
/// separator cannot occur in a version, so the result never equals another
/// version's segment.
String _versionSegment(String version) {
  final lower = version.toLowerCase();
  if (lower == version) return version;
  final hash = sha256.convert(utf8.encode(version)).toString().substring(0, 12);
  return '$lower~$hash';
}
