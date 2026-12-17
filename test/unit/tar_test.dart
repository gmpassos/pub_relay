import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/src/cache/cache_admin.dart';
import 'package:pub_relay/src/cache/cache_lock.dart';
import 'package:pub_relay/src/util/tar.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('pub_relay_tar_'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('writes and reads back files, long paths included', () {
    final archive = p.join(dir.path, 'a.tar');
    final big = File(p.join(dir.path, 'big.bin'))
      ..writeAsBytesSync(List.generate(200000, (i) => i % 251));
    // Over 100 bytes with a "/" split that fits ustar's prefix, and one
    // with no such split (a PAX record carries it).
    final splittable = '${'d' * 60}/${'e' * 60}/file.txt';
    final unsplittable = 'x' * 180;
    TarFileWriter.create(archive)
      ..addBytes('short.txt', utf8.encode('hello'))
      ..addBytes(splittable, utf8.encode('split'))
      ..addBytes(unsplittable, utf8.encode('pax'))
      ..addFile('dir/big.bin', big)
      ..close();

    final read = <String, List<int>>{};
    readTarFile(archive, (entry) {
      read[entry.path] = entry.size > 1000
          ? [for (final chunk in entry.chunks(chunkSize: 4096)) ...chunk]
          : entry.readAll();
    });
    expect(read.keys, ['short.txt', splittable, unsplittable, 'dir/big.bin']);
    expect(utf8.decode(read['short.txt']!), 'hello');
    expect(utf8.decode(read[splittable]!), 'split');
    expect(utf8.decode(read[unsplittable]!), 'pax');
    expect(read['dir/big.bin'], big.readAsBytesSync());
  });

  test('reports a damaged or truncated archive', () {
    final archive = p.join(dir.path, 'a.tar');
    TarFileWriter.create(archive)
      ..addBytes('a.txt', utf8.encode('content'))
      ..close();
    final bytes = File(archive).readAsBytesSync();
    final damaged = File(p.join(dir.path, 'damaged.tar'))
      ..writeAsBytesSync([...bytes]..[0] ^= 0xff);
    expect(
      () => readTarFile(damaged.path, (_) {}),
      throwsA(isA<TarFormatException>()),
    );
    final truncated = File(p.join(dir.path, 'truncated.tar'))
      ..writeAsBytesSync(bytes.sublist(0, 100));
    expect(
      () => readTarFile(truncated.path, (_) {}),
      throwsA(isA<TarFormatException>()),
    );
  });

  test('pubCacheDirectoryName follows pub', () {
    expect(pubCacheDirectoryName('https://pub.dev'), 'pub.dev');
    expect(
      pubCacheDirectoryName('https://onepub.dev/api/org/'),
      'onepub.dev%47api%47org%47',
    );
    expect(pubCacheDirectoryName('http://127.0.0.1:8888'), 'localhost%588888');
    expect(
      pubCacheDirectoryName('http://localhost:8080/onepub/'),
      'localhost%588080%47onepub%47',
    );
    expect(
      pubCacheDirectoryName('http://example.com:81'),
      'http%58%47%47example.com%5881',
    );
  });

  test('the cache lock records its holder and is released', () {
    final cache = p.join(dir.path, 'cache');
    final lock = CacheLock.tryAcquire(cache, holder: {'pid': 42, 'url': 'u'})!;
    expect(CacheLock.holderOf(cache), {'pid': 42, 'url': 'u'});
    expect(CacheLock.describe(CacheLock.holderOf(cache)), 'pid 42, u');
    expect(CacheLock.describe(null), 'another process');
    lock.release();
    expect(CacheLock.holderOf(cache), isNull);
    CacheLock.tryAcquire(cache)!.release();
  });
}
