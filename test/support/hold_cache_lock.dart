/// Holds the cache lock of the directory given as the first argument until
/// stdin closes, as a running relay would. Tests run it as a separate
/// process: file locks are per process, so a lock taken by the test process
/// itself would not keep that process's own commands out.
library;

import 'dart:io';

import 'package:pub_relay/src/cache/cache_lock.dart';

Future<void> main(List<String> args) async {
  final lock = CacheLock.tryAcquire(
    args.first,
    holder: {'pid': pid, 'url': 'http://127.0.0.1:1/', 'started_at': 'test'},
  );
  if (lock == null) {
    stdout.writeln('busy');
    exit(1);
  }
  stdout.writeln('locked');
  await stdin.drain<void>();
  lock.release();
}
