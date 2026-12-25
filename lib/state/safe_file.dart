import 'dart:convert';
import 'dart:io';

/// Crash-safe storage for SUDOSEND's own data files (settings, history,
/// library, devices, chat, outbox). A save writes a temp file, keeps the
/// previous version as `.bak`, then renames the temp file into place, so a
/// crash or power cut mid-save never leaves a half-written file behind. A
/// load falls back to `.bak` when the main file is missing or unreadable.
class SafeFile {
  /// Files restored from their backup since the app started (Recovery screen).
  static final List<String> restored = [];

  static final Map<String, Future<void>> _chains = {};

  /// Paths whose last save failed, with the error. A caller that wants to
  /// tell the user "this did not reach disk" reads it from here; the Recovery
  /// screen shows it alongside [restored].
  static final Map<String, String> failed = {};

  /// Saves of the same file run one after another.
  ///
  /// The returned future reports a failure. It used to be swallowed by a
  /// `catchError` on the future handed back to the caller, so no caller could
  /// ever observe a full disk, a read-only volume or a Windows lock: the UI
  /// reported success, memory said the setting had changed, and the user
  /// found out at the next launch.
  static Future<void> write(File f, String content) {
    // The chain itself must survive a failed write, so it is kept separate
    // from the future the caller gets.
    final attempt = (_chains[f.path] ?? Future<void>.value()).then((_) => _write(f, content));
    _chains[f.path] = attempt.then((_) {
      failed.remove(f.path);
    }).catchError((Object e) {
      failed[f.path] = e.toString();
    });
    return attempt;
  }

  static Future<void> _write(File f, String content) async {
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(content, flush: true);
    final bak = File('${f.path}.bak');
    if (await f.exists()) {
      try {
        if (await bak.exists()) await bak.delete();
        await f.rename(bak.path);
      } catch (_) {}
    }
    await tmp.rename(f.path);
  }

  /// Reads and decodes [f]; on any failure tries `f.bak`. Null if neither works.
  static Future<T?> readJson<T>(File f, T Function(Object? json) parse) async {
    for (final candidate in [f, File('${f.path}.bak')]) {
      try {
        if (!await candidate.exists()) continue;
        final value = parse(jsonDecode(await candidate.readAsString()));
        if (!identical(candidate, f)) restored.add(f.path);
        return value;
      } catch (_) {}
    }
    return null;
  }
}
