import 'package:pub_relay/src/pub/pub_paths.dart';
import 'package:test/test.dart';

PubRequest? parse(String path) => parsePubRequest(Uri(path: path).pathSegments);

void main() {
  test('recognizes the Pub API endpoints', () {
    expect(
      parse('api/packages/http'),
      isA<PackageListingRequest>().having((r) => r.package, 'package', 'http'),
    );
    expect(
      parse('api/packages/http/versions/1.2.0'),
      isA<VersionInfoRequest>()
          .having((r) => r.package, 'package', 'http')
          .having((r) => r.version, 'version', '1.2.0'),
    );
    expect(parse('api/packages/http/advisories'), isA<AdvisoriesRequest>());
    expect(
      parse('packages/http/versions/1.2.0-dev.1+build.5.tar.gz'),
      isA<ArchiveRequest>().having(
        (r) => r.version,
        'version',
        '1.2.0-dev.1+build.5',
      ),
    );
    expect(
      parse('api/archives/http_parser-4.0.2.tar.gz'),
      isA<ArchiveRequest>()
          .having((r) => r.package, 'package', 'http_parser')
          .having((r) => r.version, 'version', '4.0.2'),
    );
  });

  test('publishing and administration are unsupported', () {
    expect(parse('api/packages/versions/new'), isA<UnsupportedPubRequest>());
    expect(
      parse('api/packages/versions/newUploadFinish'),
      isA<UnsupportedPubRequest>(),
    );
    expect(parse('api/packages/http/uploaders'), isA<UnsupportedPubRequest>());
    expect(parse('api/packages/http/options'), isA<UnsupportedPubRequest>());
  });

  test('rejects invalid names, versions and traversal', () {
    for (final path in [
      'api/packages/Http',
      'api/packages/1http',
      'api/packages/ht-tp',
      'api/packages/a%2Fb',
      'api/packages/a%5Cb',
      'packages/http/versions/1.0.tar.gz',
      'packages/http/versions/..%2F..%2Fx.tar.gz',
      'packages/http/versions/1.0.0%2F..%2Fx.tar.gz',
      'api/archives/-1.0.0.tar.gz',
    ]) {
      expect(parse(path), isA<InvalidPubRequest>(), reason: path);
    }
  });

  test('dot segments never reach a handler', () {
    // URI parsing removes them before segments are matched.
    expect(parse('api/packages/..'), isNull);
    expect(
      parsePubRequest(['api', 'packages', '..']),
      isA<InvalidPubRequest>(),
    );
  });

  test('other paths are not Pub API paths', () {
    expect(parse(''), isNull);
    expect(parse('index.html'), isNull);
    expect(parse('api/packages'), isNull);
    expect(parse('packages/http'), isNull);
    expect(parse('packages/http/versions/1.0.0.zip'), isNull);
  });

  test('version validation', () {
    expect(isValidVersion('1.0.0'), isTrue);
    expect(isValidVersion('0.0.1-alpha.1+2'), isTrue);
    expect(isValidVersion('1.0.0-Beta'), isTrue);
    expect(isValidVersion('1.0'), isFalse);
    expect(isValidVersion('1.0.0+'), isFalse);
    expect(isValidVersion('1.0.0/x'), isFalse);
    expect(isValidVersion('1.0.0-..'), isFalse);
  });
}
