/// Smoke test against the real pub.dev. Skipped by default (see
/// dart_test.yaml); run with `dart test -t network --run-skipped`.
@Tags(['network'])
library;

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../support/relay_harness.dart';

void main() {
  test('relays pub.dev metadata and verified archives', () async {
    final relay = await RelayHarness.start('');

    final listing = await relay.get(
      'api/packages/path',
      headers: {'accept': 'application/vnd.pub.v2+json'},
    );
    expect(listing.status, 200, reason: listing.text);
    final latest = (listing.json as Map)['latest'] as Map;
    final archiveUrl = latest['archive_url'] as String;
    expect(archiveUrl, startsWith(relay.url.toString()));

    final archive = await fetch(Uri.parse(archiveUrl));
    expect(archive.status, 200);
    expect(sha256.convert(archive.body).toString(), latest['archive_sha256']);

    final again = await fetch(Uri.parse(archiveUrl));
    expect(again.header('x-pub-relay-cache'), 'HIT');
  });
}
