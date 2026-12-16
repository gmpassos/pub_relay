import 'dart:async';
import 'dart:collection';

/// A counting semaphore: at most [permits] holders at a time, others wait in
/// FIFO order. Bounds the concurrent connections opened to one upstream.
class Semaphore {
  final int permits;
  int _inUse = 0;
  final Queue<Completer<void>> _waiters = Queue();

  Semaphore(this.permits) : assert(permits > 0);

  /// Holders right now.
  int get inUse => _inUse;

  /// Callers waiting for a permit.
  int get waiting => _waiters.length;

  /// Runs [action] while holding a permit.
  Future<T> withPermit<T>(Future<T> Function() action) async {
    await acquire();
    try {
      return await action();
    } finally {
      release();
    }
  }

  /// Waits for a permit. Every successful [acquire] needs one [release].
  Future<void> acquire() {
    if (_inUse < permits) {
      _inUse++;
      return Future.value();
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  /// Returns a permit, handing it to the next waiter if any.
  void release() {
    if (_waiters.isNotEmpty) {
      // The permit passes directly to the waiter; _inUse is unchanged.
      _waiters.removeFirst().complete();
    } else {
      _inUse--;
    }
  }
}
