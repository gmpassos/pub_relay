/// Collapses concurrent requests for the same resource into one operation.
///
/// When several CI runners miss the same archive at once, the first call to
/// [run] starts the download and every overlapping call for that key gets
/// the same [Future]: one upstream request, many waiters. The key is
/// forgotten once the operation settles, so a later call (for instance after
/// a failure) starts afresh.
class InFlight<K, V> {
  /// Operations currently running, by key.
  final Map<K, Future<V>> _pending = {};

  /// Whether an operation for [key] is running.
  bool isPending(K key) => _pending.containsKey(key);

  /// Number of operations running.
  int get length => _pending.length;

  /// Returns the running operation for [key], or starts [operation].
  Future<V> run(K key, Future<V> Function() operation) {
    final existing = _pending[key];
    if (existing != null) return existing;
    final future = Future.sync(operation);
    _pending[key] = future;
    // Remove the entry whatever the outcome; `ignore` stops this derived
    // future from reporting the error a second time as unhandled (callers
    // awaiting `future` still receive it).
    future.whenComplete(() => _pending.remove(key)).ignore();
    return future;
  }
}
