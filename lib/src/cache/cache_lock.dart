/// The lock a relay holds on its cache directory while it runs, so that
/// `pub_relay cache` commands that change the cache refuse to run under it,
/// and a second relay refuses to share it.
///
/// It is an OS file lock on `<cache>/.pub_relay.lock`, so a relay that
/// crashes or is killed releases it with its process: there is no stale
/// lock to clean up. The file also records who holds the lock (process id,
/// address, start time), for the messages of whoever finds it taken.
///
/// The lock covers a byte range far past the file's content. On Windows a
/// locked range cannot be read by other processes, and the holder record
/// must stay readable.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Name of the lock file in the cache directory. It starts with "." so the
/// blob store never takes it for a cache entry.
const String cacheLockFileName = '.pub_relay.lock';

/// Where the lock range starts: past any holder record.
const int _lockOffset = 1 << 30;

/// A held lock on a cache directory.
class CacheLock {
  final RandomAccessFile _file;

  /// The lock file.
  final String path;

  CacheLock._(this._file, this.path);

  /// Locks the cache directory [cacheDirectory] (creating it when missing),
  /// or returns `null` when another process holds the lock. [holder] is
  /// recorded in the lock file for whoever finds it taken.
  static CacheLock? tryAcquire(
    String cacheDirectory, {
    Map<String, Object?>? holder,
  }) {
    Directory(cacheDirectory).createSync(recursive: true);
    final path = p.join(cacheDirectory, cacheLockFileName);
    // Append mode: opening must not truncate the record of a current holder.
    final file = File(path).openSync(mode: FileMode.append);
    try {
      file.lockSync(FileLock.exclusive, _lockOffset, _lockOffset + 1);
    } on FileSystemException {
      file.closeSync();
      return null;
    }
    final lock = CacheLock._(file, path);
    if (holder != null) lock.record(holder);
    return lock;
  }

  /// Replaces the holder record (e.g. once the relay knows its port).
  void record(Map<String, Object?> holder) {
    _file
      ..truncateSync(0)
      ..setPositionSync(0)
      ..writeStringSync(jsonEncode(holder))
      ..flushSync();
  }

  /// Releases the lock and clears the holder record.
  void release() {
    try {
      _file
        ..truncateSync(0)
        ..unlockSync(_lockOffset, _lockOffset + 1);
    } on FileSystemException {
      // Closing releases it anyway.
    }
    _file.closeSync();
  }

  /// The holder record of [cacheDirectory]'s lock, or `null` when there is
  /// none (or it cannot be read).
  static Map<String, Object?>? holderOf(String cacheDirectory) {
    try {
      final text = File(
        p.join(cacheDirectory, cacheLockFileName),
      ).readAsStringSync();
      final json = jsonDecode(text);
      return json is Map<String, Object?> ? json : null;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// A description of [holder] for messages: "pid 123, http://…, since …".
  static String describe(Map<String, Object?>? holder) {
    if (holder == null) return 'another process';
    return [
      if (holder['pid'] != null) 'pid ${holder['pid']}',
      if (holder['url'] != null) '${holder['url']}',
      if (holder['started_at'] != null) 'since ${holder['started_at']}',
    ].join(', ');
  }
}
