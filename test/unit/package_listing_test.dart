import 'package:pub_relay/src/cache/cache_layout.dart';
import 'package:pub_relay/src/pub/package_listing.dart';
import 'package:test/test.dart';

const sha = 'aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899';

Map<String, Object?> listingJson() => {
  'name': 'foo',
  'isDiscontinued': true,
  'replacedBy': 'bar',
  'latest': {
    'version': '1.1.0',
    'archive_url': 'https://pub.dev/api/archives/foo-1.1.0.tar.gz',
    'archive_sha256': sha,
    'pubspec': {'name': 'foo', 'version': '1.1.0'},
  },
  'versions': [
    {
      'version': '1.0.0',
      'retracted': true,
      'archive_url': '/api/archives/foo-1.0.0.tar.gz',
      'pubspec': {'name': 'foo', 'version': '1.0.0'},
    },
    {
      'version': '1.1.0',
      'archive_url': 'https://pub.dev/api/archives/foo-1.1.0.tar.gz',
      'archive_sha256': sha.toUpperCase(),
      'pubspec': {'name': 'foo', 'version': '1.1.0'},
    },
  ],
};

void main() {
  final listingUrl = Uri.parse('https://pub.dev/api/packages/foo');
  final routeBase = Uri.parse('https://relay.example.com/onepub/');

  test('parses archive locations and hashes', () {
    final listing = PackageListing.parse('foo', listingJson(), listingUrl);
    expect(listing.versions, ['1.0.0', '1.1.0']);
    // Relative archive URLs resolve against the listing URL.
    expect(
      listing.archiveFor('1.0.0')!.url.toString(),
      'https://pub.dev/api/archives/foo-1.0.0.tar.gz',
    );
    expect(listing.archiveFor('1.0.0')!.sha256, isNull);
    expect(
      listing.archiveFor('1.1.0')!.sha256,
      sha,
      reason: 'normalized to lowercase',
    );
    expect(listing.archiveFor('2.0.0'), isNull);
  });

  test('rewrites only archive_url', () {
    final original = listingJson();
    final listing = PackageListing.parse('foo', original, listingUrl);
    final rewritten = listing.rewritten(routeBase);

    final versions = (rewritten['versions'] as List)
        .cast<Map<String, Object?>>();
    expect(
      versions[0]['archive_url'],
      'https://relay.example.com/onepub/packages/foo/versions/1.0.0.tar.gz',
    );
    expect(versions[0]['retracted'], isTrue);
    expect(
      versions[1]['archive_sha256'],
      sha.toUpperCase(),
      reason: 'passed through verbatim',
    );
    expect(versions[1]['pubspec'], {'name': 'foo', 'version': '1.1.0'});
    expect(
      (rewritten['latest'] as Map)['archive_url'],
      'https://relay.example.com/onepub/packages/foo/versions/1.1.0.tar.gz',
    );
    expect(rewritten['isDiscontinued'], isTrue);
    expect(rewritten['replacedBy'], 'bar');
    // The cached original is not mutated.
    expect(
      ((original['versions'] as List)[0] as Map)['archive_url'],
      '/api/archives/foo-1.0.0.tar.gz',
    );
  });

  test('rewrittenVersion returns one entry', () {
    final listing = PackageListing.parse('foo', listingJson(), listingUrl);
    expect(listing.rewrittenVersion('1.1.0', routeBase)!['version'], '1.1.0');
    expect(listing.rewrittenVersion('9.9.9', routeBase), isNull);
  });

  test('archive URLs keep build metadata and encode unsafe characters', () {
    final base = Uri.parse('http://localhost:8080/');
    expect(
      relayArchiveUrl(base, 'foo', '1.0.0+2').toString(),
      'http://localhost:8080/packages/foo/versions/1.0.0+2.tar.gz',
    );
    expect(relayArchiveUrl(base, 'foo', '1/2').path, contains('1%2F2'));
  });

  group('rejects invalid listings', () {
    void expectInvalid(Object? json) => expect(
      () => PackageListing.parse('foo', json, listingUrl),
      throwsA(isA<InvalidUpstreamResponse>()),
    );

    test('wrong shapes', () {
      expectInvalid([]);
      expectInvalid({'name': 'foo'});
      expectInvalid({'name': 'foo', 'versions': 'x'});
      expectInvalid({
        'name': 'foo',
        'versions': [
          {'version': '1.0.0'},
        ],
      });
    });

    test('a listing for another package', () {
      expectInvalid({...listingJson(), 'name': 'bar'});
    });

    test('malformed hashes', () {
      final json = listingJson();
      ((json['versions'] as List)[0] as Map)['archive_sha256'] = 'abc';
      expectInvalid(json);
    });
  });

  test('cache keys are namespaced by upstream and case-safe', () {
    expect(
      archiveKey('pub-dev', 'foo', '1.0.0'),
      'pub-dev/archives/foo/1.0.0.tar.gz',
    );
    expect(
      archiveKey('acme', 'foo', '1.0.0'),
      isNot(archiveKey('pub-dev', 'foo', '1.0.0')),
    );
    // Versions differing only in case must not share a file on
    // case-insensitive filesystems.
    final upper = archiveKey('a', 'foo', '1.0.0-Beta');
    final lower = archiveKey('a', 'foo', '1.0.0-beta');
    expect(upper.toLowerCase(), isNot(lower.toLowerCase()));
    expect(listingKey('a', 'foo'), 'a/metadata/foo.json');
  });
}
