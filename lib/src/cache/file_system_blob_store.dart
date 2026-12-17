import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'blob_store.dart';

final Logger _log = Logger('pub_relay.storage');

/// A [BlobStore] on the local filesystem.
///
/// Each blob is a file at `<root>/<key>`. Writes go to a sibling
/// `<file>.partial-<random>` file that is flushed to disk and then renamed
/// over the target, which is atomic on POSIX filesystems and on NTFS, so a
/// reader sees either the old blob or the complete new one. Partial files
/// left by a crash are deleted by [open].
class FileSystemBlobStore implements BlobStore {
  /// Marks in-progress write files; such files are never treated as blobs.
  static const String partialMarker = '.partial-';

  final Directory root;

  /// Committed sizes per key, resolved by scanning the directory in [open]
  /// and kept current by commits and deletes; it backs [totalSize] and
  /// [blobCount] without rescanning the disk on every stats request.
  final Map<String, int> _sizesCache = {};

  int _totalSize = 0;
  final Random _random = Random.secure();

  FileSystemBlobStore(String rootPath)
    : root = Directory(p.normalize(p.absolute(rootPath)));

  @override
  int get totalSize => _totalSize;

  @override
  int get blobCount => _sizesCache.length;

  @override
  int sizeUnder(String keyPrefix) {
    var total = 0;
    _sizesCache.forEach((key, size) {
      if (key.startsWith(keyPrefix)) total += size;
    });
    return total;
  }

  @override
  Future<void> open() async {
    try {
      await root.create(recursive: true);
    } on FileSystemException catch (e) {
      throw BlobStoreException('cannot create cache directory ${root.path}', e);
    }
    _sizesCache.clear();
    _totalSize = 0;
    var swept = 0;
    // Top-level entries whose name starts with "." are not blobs (keys
    // never start with "."): the relay keeps git mirrors in
    // `.git-mirrors` and its lock in `.pub_relay.lock`, which must be
    // neither counted nor swept.
    Stream<FileSystemEntity> entities() async* {
      await for (final top in root.list(followLinks: false)) {
        if (p.basename(top.path).startsWith('.')) continue;
        if (top is Directory) {
          yield* top.list(recursive: true, followLinks: false);
        } else {
          yield top;
        }
      }
    }

    await for (final entity in entities()) {
      if (entity is! File) continue;
      if (p.basename(entity.path).contains(partialMarker)) {
        try {
          await entity.delete();
          swept++;
        } on FileSystemException catch (e) {
          _log.warning('Cannot delete interrupted write ${entity.path}: $e');
        }
        continue;
      }
      final key = p.split(p.relative(entity.path, from: root.path)).join('/');
      try {
        final size = await entity.length();
        _sizesCache[key] = size;
        _totalSize += size;
      } on FileSystemException {
        // Vanished during the scan; ignore.
      }
    }
    if (swept > 0) {
      _log.info('Removed $swept interrupted cache write(s) from ${root.path}');
    }
  }

  File _file(String key) {
    checkBlobKey(key);
    return File(p.joinAll([root.path, ...key.split('/')]));
  }

  @override
  Future<BlobInfo?> stat(String key) async {
    final file = _file(key);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) return null;
    return BlobInfo(key, stat.size, stat.modified);
  }

  @override
  Stream<List<int>> openRead(String key) {
    final file = _file(key);
    // File errors surface as stream errors once listened to; translate them
    // to the BlobStore contract's exceptions.
    return file.openRead().handleError((Object error) {
      if (error is PathNotFoundException) throw BlobNotFoundException(key);
      if (error is FileSystemException) {
        throw BlobStoreException('cannot read $key', error);
      }
      throw error;
    });
  }

  @override
  Future<Uint8List?> readAll(String key) async {
    final file = _file(key);
    try {
      return await file.readAsBytes();
    } on PathNotFoundException {
      return null;
    } on FileSystemException catch (e) {
      throw BlobStoreException('cannot read $key', e);
    }
  }

  @override
  Future<BlobWriter> beginWrite(String key) async {
    final target = _file(key);
    final suffix = _random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0');
    final temp = File('${target.path}$partialMarker$suffix');
    try {
      await target.parent.create(recursive: true);
      final handle = await temp.open(mode: FileMode.writeOnly);
      return _FileBlobWriter(this, key, target, temp, handle);
    } on FileSystemException catch (e) {
      throw BlobStoreException('cannot write $key', e);
    }
  }

  @override
  Future<void> delete(String key) async {
    final file = _file(key);
    try {
      await file.delete();
    } on PathNotFoundException {
      // Already gone.
    } on FileSystemException catch (e) {
      throw BlobStoreException('cannot delete $key', e);
    }
    _forget(key);
  }

  @override
  Future<void> touch(String key) async {
    final file = _file(key);
    try {
      await file.setLastModified(DateTime.now());
    } on PathNotFoundException {
      // Gone: nothing to mark.
    } on FileSystemException catch (e) {
      throw BlobStoreException('cannot touch $key', e);
    }
  }

  @override
  Future<bool> isWritable() async {
    try {
      const probeKey = '.health-probe';
      await writeBlob(this, probeKey, const [1]);
      await delete(probeKey);
      return true;
    } catch (e) {
      _log.warning('Cache directory ${root.path} is not writable: $e');
      return false;
    }
  }

  void _recordCommit(String key, int size) {
    _totalSize += size - (_sizesCache[key] ?? 0);
    _sizesCache[key] = size;
  }

  void _forget(String key) {
    final previous = _sizesCache.remove(key);
    if (previous != null) _totalSize -= previous;
  }
}

class _FileBlobWriter implements BlobWriter {
  final FileSystemBlobStore _store;
  final String _key;
  final File _target;
  final File _temp;
  RandomAccessFile? _handle;
  int _length = 0;
  bool _done = false;

  _FileBlobWriter(
    this._store,
    this._key,
    this._target,
    this._temp,
    this._handle,
  );

  @override
  int get length => _length;

  @override
  Future<void> add(List<int> chunk) async {
    final handle = _handle;
    if (_done || handle == null) throw StateError('writer is closed');
    try {
      await handle.writeFrom(chunk);
      _length += chunk.length;
    } on FileSystemException catch (e) {
      throw BlobStoreException('cannot write $_key', e);
    }
  }

  @override
  Future<void> commit() async {
    final handle = _handle;
    if (_done || handle == null) throw StateError('writer is closed');
    _done = true;
    try {
      // Flush to disk before the rename, so a crash after the rename cannot
      // expose a blob whose bytes never reached the disk.
      await handle.flush();
      await handle.close();
      _handle = null;
      await _temp.rename(_target.path);
    } on FileSystemException catch (e) {
      await _cleanup();
      throw BlobStoreException('cannot commit $_key', e);
    }
    _store._recordCommit(_key, _length);
  }

  @override
  Future<void> abort() async {
    _done = true;
    await _cleanup();
  }

  Future<void> _cleanup() async {
    try {
      await _handle?.close();
    } on FileSystemException {
      // Best effort.
    }
    _handle = null;
    try {
      await _temp.delete();
    } on FileSystemException {
      // Already gone, or renamed.
    }
  }
}
