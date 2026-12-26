import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'safe_file.dart';

/// One period during which a device was visible on the network.
class DeviceSession {
  DeviceSession(this.start, this.end, this.address);
  final DateTime start;
  DateTime end;
  final String address;

  Duration get length => end.difference(start);

  Map<String, Object> toJson() => {'s': start.millisecondsSinceEpoch, 'e': end.millisecondsSinceEpoch, 'a': address};

  static DeviceSession? fromJson(Object? raw) {
    if (raw is! Map) return null;
    try {
      return DeviceSession(
        DateTime.fromMillisecondsSinceEpoch((raw['s'] as num).toInt()),
        DateTime.fromMillisecondsSinceEpoch((raw['e'] as num).toInt()),
        raw['a'] as String? ?? '',
      );
    } catch (_) {
      return null;
    }
  }
}

/// Everything SUDOSEND has learned about a device it has seen.
class DeviceProfile {
  DeviceProfile({
    required this.fingerprint,
    required this.name,
    required this.platform,
    required this.firstSeen,
    required this.lastSeen,
    this.lastAddress,
    this.lastPort,
  });

  final String fingerprint;

  /// Name the device announces (its own setting).
  String name;
  String platform;
  final DateTime firstSeen;
  DateTime lastSeen;
  String? lastAddress;
  int? lastPort;

  /// True once this device has completed a handshake with us. Until then the
  /// profile is only what an unauthenticated beacon claimed.
  bool handshaken = false;
  final List<DeviceSession> sessions = [];

  Map<String, Object?> toJson() => {
        'name': name,
        'platform': platform,
        'first': firstSeen.millisecondsSinceEpoch,
        'last': lastSeen.millisecondsSinceEpoch,
        if (lastAddress != null) 'addr': lastAddress,
        if (lastPort != null) 'port': lastPort,
        if (handshaken) 'hs': true,
        'sessions': [for (final s in sessions) s.toJson()],
      };

  static DeviceProfile? fromJson(String fp, Object? raw) {
    if (raw is! Map) return null;
    try {
      final d = DeviceProfile(
        fingerprint: fp,
        name: raw['name'] as String? ?? '?',
        platform: raw['platform'] as String? ?? 'unknown',
        firstSeen: DateTime.fromMillisecondsSinceEpoch((raw['first'] as num).toInt()),
        lastSeen: DateTime.fromMillisecondsSinceEpoch((raw['last'] as num).toInt()),
        lastAddress: raw['addr'] as String?,
        lastPort: (raw['port'] as num?)?.toInt(),
      );
      d.handshaken = raw['hs'] == true;
      d.sessions.addAll((raw['sessions'] as List<dynamic>? ?? const []).map(DeviceSession.fromJson).whereType<DeviceSession>());
      return d;
    } catch (_) {
      return null;
    }
  }
}

/// Device profiles and connection history (devices.json in app data).
class DeviceRegistry {
  DeviceRegistry._(this._file);
  final File _file;
  final Map<String, DeviceProfile> profiles = {};
  static const int maxSessions = 200;

  /// Gaps shorter than this merge into one session (discovery blips).
  static const Duration mergeGap = Duration(minutes: 2);

  static Future<DeviceRegistry> load(Directory dir) async {
    final r = DeviceRegistry._(File(p.join(dir.path, 'devices.json')));
    try {
      {
        final m = await SafeFile.readJson(r._file, (j) => j as Map<String, dynamic>) ?? const <String, dynamic>{};
        for (final e in m.entries) {
          final d = DeviceProfile.fromJson(e.key, e.value);
          if (d != null) r.profiles[e.key] = d;
        }
      }
    } catch (_) {}
    return r;
  }

  DeviceProfile? operator [](String fp) => profiles[fp];

  /// Most device profiles kept. Discovery beacons are unauthenticated, so a
  /// fingerprint costs an attacker nothing: without a cap, spoofed beacons
  /// grow devices.json without limit.
  static const int maxProfiles = 512;

  /// Records that [fp] is visible right now. Returns true if it just came online.
  ///
  /// [confirmed] must be true only when the fingerprint came from a completed
  /// handshake, not from a beacon. A beacon claiming a *trusted* device's
  /// fingerprint used to rewrite that device's stored name, address and port
  /// — which then fed outbox delivery, chat targets and the unicast
  /// announcements sent to "remembered" addresses, so an attacker could point
  /// them at an address of their choosing.
  bool seen(String fp,
      {required String name,
      required String platform,
      String? address,
      int? port,
      bool confirmed = false}) {
    final now = DateTime.now();
    final existing = profiles[fp];
    if (existing == null && profiles.length >= maxProfiles) {
      // Full: drop the least recently seen rather than grow.
      final oldest = profiles.values.reduce((a, b) => a.lastSeen.isBefore(b.lastSeen) ? a : b);
      if (oldest.lastSeen.isAfter(now.subtract(const Duration(minutes: 5)))) return false;
      profiles.remove(oldest.fingerprint);
    }
    final d = profiles.putIfAbsent(
      fp,
      () => DeviceProfile(fingerprint: fp, name: name, platform: platform, firstSeen: now, lastSeen: now),
    );
    // An unconfirmed beacon may refresh "last seen", but it may not rewrite
    // the identity of a profile this device has actually talked to.
    final mayRewrite = confirmed || !d.handshaken;
    if (confirmed) d.handshaken = true;
    if (mayRewrite) {
      d
        ..name = name
        ..platform = platform == 'unknown' ? d.platform : platform
        ..lastAddress = address ?? d.lastAddress
        ..lastPort = port ?? d.lastPort;
    }
    final last = d.sessions.lastOrNull;
    var fresh = false;
    if (last != null && now.difference(last.end) <= mergeGap) {
      last.end = now;
    } else {
      d.sessions.add(DeviceSession(now, now, address ?? ''));
      if (d.sessions.length > maxSessions) d.sessions.removeAt(0);
      fresh = true;
    }
    d.lastSeen = now;
    return fresh;
  }

  /// Known devices, most recently seen first.
  List<DeviceProfile> get sorted => profiles.values.toList()..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));

  void forget(String fp) => profiles.remove(fp);

  Future<void> _pending = Future<void>.value();

  Future<void> save() => _pending = _pending.then((_) async {
        try {
          await _file.parent.create(recursive: true);
          await SafeFile.write(_file, jsonEncode({for (final e in profiles.entries) e.key: e.value.toJson()}));
        } catch (_) {}
      });
}
