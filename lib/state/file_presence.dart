import 'dart:io';

/// Short-lived cache for "is this file still on disk?".
///
/// The Transfers, Files and Recovery screens all asked the filesystem inside
/// `build()`, and every tab body rebuilds at the transfer progress rate
/// (about seven times a second). With a few hundred history entries — each
/// stat-ing its saved paths, on- and off-screen, since those lists build
/// eagerly — that is thousands of blocking syscalls per second on the UI
/// isolate, which is visible jank during the very transfer the screen exists
/// to show.
///
/// A file appearing or disappearing is not something the user needs to see
/// within one frame, so the answer is cached for a moment and shared by every
/// widget that asks.
class FilePresence {
  FilePresence._();

  static const Duration _ttl = Duration(seconds: 3);
  static final Map<String, (bool, DateTime)> _cache = {};

  /// Whether [path] exists, from the cache when it was checked recently.
  static bool exists(String path) {
    final now = DateTime.now();
    final hit = _cache[path];
    if (hit != null && now.difference(hit.$2) < _ttl) return hit.$1;
    bool value;
    try {
      value = File(path).existsSync();
    } catch (_) {
      value = false;
    }
    if (_cache.length > 4096) _cache.removeWhere((_, v) => now.difference(v.$2) >= _ttl);
    _cache[path] = (value, now);
    return value;
  }

  /// Forgets [path], so the next check hits the filesystem. Call after
  /// deleting, restoring or receiving a file.
  static void forget(String path) => _cache.remove(path);

  static void clear() => _cache.clear();
}
