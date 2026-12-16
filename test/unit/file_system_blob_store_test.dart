import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late FileSystemBlobStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pub_relay_store_');
    addTearDown(() => dir.delete(recursive: true));
    store = FileSystemBlobStore(dir.path);
    await store.open();
  });

  test('writes become visible only on commit', () async {
    final writer = await store.beginWrite('a/b/c.bin');
    await writer.add([1, 2, 3]);
    expect(await store.stat('a/b/c.bin'), isNull);
    await writer.commit();
    final info = await store.stat('a/b/c.bin');
    expect(info!.size, 3);
    expect(await store.readAll('a/b/c.bin'), [1, 2, 3]);
    expect(await store.openRead('a/b/c.bin').expand((c) => c).toList(), [
      1,
      2,
      3,
    ]);
  });

  test('abort leaves nothing behind', () async {
    final writer = await store.beginWrite('x.bin');
    await writer.add([1]);
    await writer.abort();
    expect(await store.stat('x.bin'), isNull);
    expect(dir.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('commit replaces atomically and tracks sizes', () async {
    await writeBlob(store, 'u1/a', List.filled(10, 1));
    await writeBlob(store, 'u1/a', List.filled(4, 2));
    await writeBlob(store, 'u2/b', List.filled(7, 3));
    expect(await store.readAll('u1/a'), List.filled(4, 2));
    expect(store.totalSize, 11);
    expect(store.blobCount, 2);
    expect(store.sizeUnder('u1/'), 4);
    expect(store.sizeUnder('u2/'), 7);
    await store.delete('u1/a');
    expect(store.totalSize, 7);
    await store.delete('u1/a'); // no-op
  });

  test('open measures existing blobs and sweeps partial writes', () async {
    await writeBlob(store, 'keep.bin', utf8.encode('hello'));
    File(
      p.join(dir.path, 'x.bin${FileSystemBlobStore.partialMarker}1234'),
    ).writeAsStringSync('junk');
    final reopened = FileSystemBlobStore(dir.path);
    await reopened.open();
    expect(reopened.totalSize, 5);
    expect(reopened.blobCount, 1);
    expect(
      dir.listSync().map((e) => p.basename(e.path)),
      isNot(contains(contains(FileSystemBlobStore.partialMarker))),
    );
  });

  test('reading a missing blob', () async {
    expect(await store.readAll('missing'), isNull);
    await expectLater(
      store.openRead('missing').toList(),
      throwsA(isA<BlobNotFoundException>()),
    );
  });

  test('keys cannot escape the store', () async {
    for (final key in [
      '../x',
      'a/../../x',
      '/abs',
      'a//b',
      'a/./b',
      r'a\b',
      '',
    ]) {
      expect(() => store.stat(key), throwsArgumentError, reason: key);
    }
  });

  test('health probe', () async {
    expect(await store.isWritable(), isTrue);
    expect(store.blobCount, 0, reason: 'probe cleans up after itself');
  });
}
