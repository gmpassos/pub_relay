/// The storage abstraction behind the relay's caches.
///
/// Caches address blobs by `/`-separated keys (`pub-dev/archives/http/1.2.0.tar.gz`)
/// and never touch files directly, so a different backend (S3, Google Cloud
/// Storage) can replace [FileSystemBlobStore] without changing cache logic.
///
/// Contract every implementation must honour:
/// - A blob becomes visible only when its [BlobWriter.commit] completes; a
///   reader never observes a partial blob.
/// - Committing replaces any previous blob at the key atomically.
/// - An aborted or crashed write leaves no visible blob.
library;

import 'dart:typed_data';

/// Size and modification time of a stored blob.
class BlobInfo {
  final String key;
  final int size;
  final DateTime modified;

  const BlobInfo(this.key, this.size, this.modified);
}

/// The blob does not exist (or vanished between [BlobStore.stat] and a read).
class BlobNotFoundException implements Exception {
  final String key;
  BlobNotFoundException(this.key);

  @override
  String toString() => 'Blob not found: $key';
}

/// A storage operation failed (disk full, permission denied, I/O error).
class BlobStoreException implements Exception {
  final String message;
  final Object? cause;
  BlobStoreException(this.message, [this.cause]);

  @override
  String toString() =>
      'Storage error: $message${cause == null ? '' : ' ($cause)'}';
}

/// An in-progress write. Data is invisible until [commit].
abstract interface class BlobWriter {
  /// Bytes written so far.
  int get length;

  /// Appends [chunk]. The returned future completes when the chunk was
  /// handed to storage, which gives the caller backpressure.
  Future<void> add(List<int> chunk);

  /// Makes the blob durable and visible, replacing any previous blob at the
  /// same key.
  Future<void> commit();

  /// Discards everything written. Safe to call after a failure, and more
  /// than once.
  Future<void> abort();
}

/// Key/value storage of immutable byte blobs.
abstract interface class BlobStore {
  /// Prepares the store (creating directories, cleaning up interrupted
  /// writes, measuring its size). Called once before use.
  Future<void> open();

  /// Information about the blob at [key], or `null` when absent.
  Future<BlobInfo?> stat(String key);

  /// Streams the blob at [key]. Throws [BlobNotFoundException] when absent.
  Stream<List<int>> openRead(String key);

  /// Reads the whole blob at [key] (for small blobs such as metadata), or
  /// returns `null` when absent.
  Future<Uint8List?> readAll(String key);

  /// Starts writing a new blob at [key].
  Future<BlobWriter> beginWrite(String key);

  /// Deletes the blob at [key]; no-op when absent.
  Future<void> delete(String key);

  /// Sets the modification time of the blob at [key] to now, without
  /// changing its content; no-op when absent. Marks when an archive was
  /// last served.
  Future<void> touch(String key);

  /// Total bytes of committed blobs.
  int get totalSize;

  /// Number of committed blobs.
  int get blobCount;

  /// Total bytes of committed blobs whose key starts with [keyPrefix]
  /// (per-upstream cache size, with `<upstream id>/`).
  int sizeUnder(String keyPrefix);

  /// Whether a small probe write succeeds right now (for health checks).
  Future<bool> isWritable();
}

/// Writes [bytes] to [key] through [store] in one committed write.
Future<void> writeBlob(BlobStore store, String key, List<int> bytes) async {
  final writer = await store.beginWrite(key);
  try {
    await writer.add(bytes);
    await writer.commit();
  } catch (_) {
    await writer.abort();
    rethrow;
  }
}

/// Validates a blob key: non-empty `/`-separated segments of safe
/// characters, no dot segments. Keys are built by the caches from validated
/// names, so a failure here is a programming error, not bad client input.
void checkBlobKey(String key) {
  if (key.isEmpty || key.length > 1024) {
    throw ArgumentError.value(key, 'key', 'invalid blob key');
  }
  for (final segment in key.split('/')) {
    if (segment.isEmpty ||
        segment == '.' ||
        segment == '..' ||
        !_keySegmentPattern.hasMatch(segment)) {
      throw ArgumentError.value(key, 'key', 'invalid blob key');
    }
  }
}

final RegExp _keySegmentPattern = RegExp(r'^[A-Za-z0-9._+~-]+$');
