import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// What happened. Kept short and stable: exported logs are read by people
/// and by scripts.
enum AuditKind {
  connectionRejected, // flood limits, blocked device
  requestAccepted,
  requestDeclined,
  transferDone,
  transferFailed,
  deviceTrusted,
  deviceUntrusted,
  deviceBlocked,
  deviceUnblocked,
  trustExpired,
  permissionDenied, // a device asked for something its profile does not allow
  fileDeleted,
  duplicateFound,
  riskyFile,
  storageLow,
  settingsChanged,
  recovered, // Smart Recovery repaired something after a crash
  trashed,
  restored,
  remoteSearch, // another device searched this one
  remoteFetch, // another device asked for a copy of a file
  appInstall, // a shared app was installed (or failed to)
}

class AuditEvent {
  AuditEvent(this.at, this.kind, {this.device, this.detail});
  final DateTime at;
  final AuditKind kind;
  final String? device;
  final String? detail;

  Map<String, Object?> toJson() => {
        'at': at.toIso8601String(),
        'event': kind.name,
        if (device != null) 'device': device,
        if (detail != null) 'detail': detail,
      };

  static AuditEvent? fromJson(Object? raw) {
    if (raw is! Map) return null;
    try {
      return AuditEvent(
        DateTime.parse(raw['at'] as String),
        AuditKind.values.byName(raw['event'] as String),
        device: raw['device'] as String?,
        detail: raw['detail'] as String?,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Append-only security log (audit.jsonl in app data), newest kept up to
/// [limit] events. One JSON object per line, so it is easy to grep or feed
/// to a SIEM.
class AuditLog {
  AuditLog._(this._file);
  final File _file;
  final List<AuditEvent> events = []; // newest first
  static const int limit = 5000;

  static Future<AuditLog> load(Directory dir) async {
    final log = AuditLog._(File(p.join(dir.path, 'audit.jsonl')));
    try {
      if (await log._file.exists()) {
        final lines = await log._file.readAsLines();
        for (final l in lines.reversed) {
          if (l.trim().isEmpty) continue;
          try {
            final e = AuditEvent.fromJson(jsonDecode(l));
            if (e != null) log.events.add(e);
          } catch (_) {}
          if (log.events.length >= limit) break;
        }
      }
    } catch (_) {}
    return log;
  }

  Future<void> _pending = Future<void>.value();
  int _sinceCompact = 0;

  /// Repeated events of the same kind from the same device are collapsed
  /// into one counted entry for this long.
  static const Duration _coalesceWindow = Duration(minutes: 1);
  final Map<String, (DateTime, int)> _repeats = {};

  /// Kinds a device on the network can trigger at will. Writing one line per
  /// occurrence let anyone flood the log: a few thousand refused connections
  /// pushed every earlier event out of the 5000-entry ring, and the next
  /// compaction wrote that truncated view over the file — erasing the trust
  /// changes and transfers the log exists to record.
  static const Set<AuditKind> _floodable = {
    AuditKind.connectionRejected,
    AuditKind.requestDeclined,
    AuditKind.permissionDenied,
    AuditKind.remoteSearch,
  };

  void add(AuditKind kind, {String? device, String? detail}) {
    if (_floodable.contains(kind)) {
      final key = '${kind.name}|${device ?? ''}';
      final now = DateTime.now();
      final seen = _repeats[key];
      if (seen != null && now.difference(seen.$1) < _coalesceWindow) {
        // Fold it into the entry already on top instead of adding a line.
        final count = seen.$2 + 1;
        _repeats[key] = (seen.$1, count);
        final at = events.indexWhere((e) => e.kind == kind && e.device == device);
        if (at >= 0) {
          events[at] = AuditEvent(now, kind, device: device, detail: '${detail ?? ''} (x$count)'.trim());
          return;
        }
      } else {
        _repeats[key] = (now, 1);
      }
      if (_repeats.length > 256) {
        _repeats.removeWhere((_, v) => now.difference(v.$1) >= _coalesceWindow);
      }
    }
    final e = AuditEvent(DateTime.now(), kind, device: device, detail: detail);
    events.insert(0, e);
    if (events.length > limit) events.removeRange(limit, events.length);
    _pending = _pending.then((_) async {
      try {
        await _file.parent.create(recursive: true);
        if (++_sinceCompact >= 500) {
          // Rewrite occasionally so the file stays bounded. Through a temp
          // file and a rename, so a crash here cannot leave a half-written
          // log — and never from a ring that may have dropped older events.
          _sinceCompact = 0;
          final tmp = File('${_file.path}.tmp');
          await tmp.writeAsString('${events.reversed.map((e) => jsonEncode(e.toJson())).join('\n')}\n', flush: true);
          await tmp.rename(_file.path);
        } else {
          await _file.writeAsString('${jsonEncode(e.toJson())}\n', mode: FileMode.append);
        }
      } catch (_) {}
    });
  }

  String exportJsonl() => '${events.reversed.map((e) => jsonEncode(e.toJson())).join('\n')}\n';

  /// Quotes one CSV cell, and defuses spreadsheet formula injection.
  ///
  /// Device and file names come from the network, and a cell starting with
  /// `=`, `+`, `-`, `@`, a tab or a CR is evaluated as a formula by Excel and
  /// LibreOffice when the export is opened. Prefixing with an apostrophe
  /// makes the spreadsheet treat it as text.
  static String csvCell(String? v) {
    var s = (v ?? '').replaceAll('"', '""');
    if (s.isNotEmpty && '=+-@\t\r'.contains(s[0])) s = "'$s";
    return '"$s"';
  }

  String exportCsv() {
    final b = StringBuffer('time,event,device,detail\n');
    for (final e in events.reversed) {
      b.writeln('${e.at.toIso8601String()},${e.kind.name},${csvCell(e.device)},${csvCell(e.detail)}');
    }
    return b.toString();
  }
}
