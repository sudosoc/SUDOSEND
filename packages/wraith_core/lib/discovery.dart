import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'identity.dart';
import 'models.dart';
import 'util.dart';
import 'wraith.dart';

/// LAN discovery over UDP: multicast + limited broadcast + /24 directed
/// broadcast, so it works on most home routers, hotspots and campus Wi-Fi.
///
/// Announcements are unauthenticated by design — they are only hints.
/// The real identity is proven during the handshake, and a fingerprint
/// mismatch aborts the transfer.
class Discovery {
  Discovery({
    required this.identity,
    required this.transferPort,
    required this.onChanged,
    this.passive = false,
  });

  final DeviceIdentity identity;
  final int transferPort;
  final void Function() onChanged;

  /// Passive mode (CLI `send` / `devices`): find others without advertising
  /// ourselves as a receiver. Sends `probe` instead of `announce`.
  final bool passive;

  bool _stealth = false;

  /// Stealth: still see other devices, but never announce or answer. Peers
  /// can only reach this device by IP or QR.
  bool get stealth => _stealth;
  set stealth(bool value) {
    if (value == _stealth) return;
    if (value) _announce('bye');
    _stealth = value;
    if (!value) _announce('announce');
  }

  bool get _quiet => passive || _stealth;
  String get _beacon => _quiet ? 'probe' : 'announce';

  static final InternetAddress group = InternetAddress('239.255.77.23');
  static final RegExp _fpPattern = RegExp(r'^[0-9A-F]{32}$');
  static const Duration _interval = Duration(seconds: 3);
  static const Duration _stale = Duration(seconds: 10);

  /// Hard ceilings. Announcements are unauthenticated, so one device can
  /// claim as many fingerprints as it likes: without a cap the peer list and
  /// the "heard recently" map grow until the app is killed, and every forged
  /// packet costs a notify plus a re-sort of the whole list.
  static const int _maxPeers = 256;
  static const int _maxRecent = 512;
  static const int _maxPerSource = 8;
  static const Duration _recentTtl = Duration(minutes: 5);

  /// Smallest gap between two replies to the same address, so a spoofed
  /// `probe` cannot turn every device on the network into a reflector
  /// pointed at one victim.
  static const Duration _replyCooldown = Duration(seconds: 2);

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _pruneTimer;
  Timer? _changeTimer;
  int _ticks = 0;
  List<InternetAddress> _targets = [];
  final Map<String, Peer> _peers = {};
  final Map<String, DateTime> _repliedTo = {};
  List<Peer>? _sorted;

  List<Peer> get peers => _sorted ??= (_peers.values.toList()
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase())));

  /// Coalesces change notifications: a packet storm then costs one rebuild
  /// instead of one per datagram.
  void _changed() {
    _sorted = null;
    if (_changeTimer != null) return;
    _changeTimer = Timer(const Duration(milliseconds: 250), () {
      _changeTimer = null;
      onChanged();
    });
  }

  /// How many peers claim to come from [address].
  int _fromSource(String address) =>
      _peers.values.where((p) => p.address.address == address).length;

  /// True when a reply to [address] is allowed now.
  bool _mayReply(String address) {
    final now = DateTime.now();
    final last = _repliedTo[address];
    if (last != null && now.difference(last) < _replyCooldown) return false;
    if (_repliedTo.length > _maxRecent) {
      _repliedTo.removeWhere((_, t) => now.difference(t) > _replyCooldown);
      if (_repliedTo.length > _maxRecent) return false;
    }
    _repliedTo[address] = now;
    return true;
  }

  Future<void> start() async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      kDiscoveryPort,
      reuseAddress: true,
      reusePort: Platform.isLinux || Platform.isMacOS,
    );
    socket.broadcastEnabled = true;
    socket.multicastLoopback = false;
    try {
      socket.joinMulticast(group);
    } catch (_) {
      // Some interfaces refuse multicast; broadcast still works.
    }
    // An asynchronous socket error (an ICMP port-unreachable surfacing as a
    // SocketException on Windows, for instance) used to escape as an
    // unhandled error and silently end discovery for the rest of the run.
    socket.listen(_onEvent, onError: (Object _) {}, cancelOnError: false);
    _socket = socket;
    await _refreshTargets();
    _announce(_beacon);
    _announceTimer = Timer.periodic(_interval, (_) async {
      if (++_ticks % 5 == 0) await _refreshTargets();
      _announce(_beacon);
    });
    _pruneTimer = Timer.periodic(const Duration(seconds: 2), (_) => _prune());
  }

  /// Ask everyone to answer right now (pull-to-refresh).
  Future<void> rescan() async {
    await _refreshTargets();
    _announce(_beacon);
  }

  /// Unicast "are you there?" to one address. A live device answers with a
  /// `reply`, which puts it straight back in [peers]. Works where broadcast
  /// and multicast are filtered (guest Wi-Fi, Android in power-save).
  void probe(String address) {
    final socket = _socket;
    if (socket == null) return;
    try {
      socket.send(_payload('probe'), InternetAddress(address), kDiscoveryPort);
      if (!_quiet) socket.send(_payload('announce'), InternetAddress(address), kDiscoveryPort);
    } catch (_) {}
  }

  /// When [id] was last heard, even if it has since gone quiet.
  DateTime? lastHeard(String id) => _peers[id]?.lastSeen ?? _recent[id];
  final Map<String, DateTime> _recent = {};

  Future<void> stop() async {
    if (!_quiet) _announce('bye');
    _announceTimer?.cancel();
    _pruneTimer?.cancel();
    _changeTimer?.cancel();
    _changeTimer = null;
    _socket?.close();
    _socket = null;
  }

  /// Extra unicast addresses to announce to, e.g. the Wi-Fi Direct group
  /// owner (192.168.49.1), where broadcast is not always forwarded.
  final Set<String> extraTargets = {};

  Future<void> _refreshTargets() async {
    final targets = <String>{'255.255.255.255', group.address, ...extraTargets};
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final parts = addr.address.split('.');
          if (parts.length == 4) targets.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
        }
      }
    } catch (_) {}
    _targets = targets.map(InternetAddress.new).toList();
  }

  List<int> _payload(String type) => utf8.encode(jsonEncode({
        'wraith': 1,
        't': type,
        'id': identity.fingerprint,
        'name': identity.name,
        'platform': platformName(),
        'port': transferPort,
      }));

  void _announce(String type) {
    final socket = _socket;
    if (socket == null) return;
    final data = _payload(type);
    for (final target in _targets) {
      try {
        socket.send(data, target, kDiscoveryPort);
      } catch (_) {}
    }
  }

  void _onEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final socket = _socket;
    if (socket == null) return;
    while (true) {
      final Datagram? dg;
      try {
        dg = socket.receive();
      } catch (_) {
        // One unreadable datagram must not end the receive loop.
        return;
      }
      if (dg == null) return;
      _handle(dg);
    }
  }

  void _handle(Datagram dg) {
    if (dg.data.length > 2048) return;
    final Map<String, dynamic> m;
    try {
      final decoded = jsonDecode(utf8.decode(dg.data));
      if (decoded is! Map<String, dynamic>) return;
      m = decoded;
    } catch (_) {
      return;
    }
    if (m['wraith'] != 1) return;
    final id = m['id'];
    final type = m['t'];
    if (id is! String || !_fpPattern.hasMatch(id) || id == identity.fingerprint) return;

    if (type == 'probe') {
      // Someone is looking for receivers; answer unless we are passive too.
      // Rate-limited per address: the source of a datagram is unverified, so
      // an attacker can spoof a victim's address and have every device here
      // answer it at once.
      if (!_quiet && _mayReply(dg.address.address)) {
        try {
          _socket?.send(_payload('reply'), dg.address, kDiscoveryPort);
        } catch (_) {}
      }
      return;
    }
    if (type == 'bye') {
      // Only remember a goodbye for a peer we actually knew. Recording every
      // `bye` gave anyone on the network a free, permanent insert into
      // `_recent`, one datagram at a time.
      if (_peers.remove(id) != null) {
        _recent[id] = DateTime.now();
        _changed();
      }
      return;
    }
    // Anything other than an announce or a reply is not a presence claim, and
    // must not fall through to the peer-creation path below.
    if (type != 'announce' && type != 'reply') return;
    final port = m['port'];
    if (port is! int || port < 1 || port > 65535) return;
    final rawName = m['name'];
    final rawPlatform = m['platform'];
    final peer = Peer(
      id: id,
      name: sanitizeDeviceName(rawName is String ? rawName : 'Unknown device'),
      // Same content check as the handshake: only a known platform name is
      // kept, so an announcement cannot smuggle escape sequences into it.
      platform: rawPlatform is String && kKnownPlatforms.contains(rawPlatform) ? rawPlatform : 'unknown',
      address: dg.address,
      port: port,
      lastSeen: DateTime.now(),
    );
    final previous = _peers[id];
    if (previous == null) {
      // A fingerprint is free to invent, so cap both the list as a whole and
      // how many identities one address may claim. Without this a single
      // device can fill the list with thousands of forged peers, hiding the
      // real ones and costing a notify plus a re-sort per packet.
      if (_peers.length >= _maxPeers) return;
      if (_fromSource(dg.address.address) >= _maxPerSource) return;
    }
    _peers[id] = peer;
    final changed = previous == null ||
        previous.name != peer.name ||
        previous.address.address != peer.address.address ||
        previous.port != peer.port;
    if (changed) _changed();

    // Answer newcomers directly so they see us immediately.
    if (type == 'announce' && previous == null && !_quiet && _mayReply(dg.address.address)) {
      try {
        _socket?.send(_payload('reply'), dg.address, kDiscoveryPort);
      } catch (_) {}
    }
  }

  void _prune() {
    final now = DateTime.now();
    final before = _peers.length;
    _peers.removeWhere((id, p) {
      if (now.difference(p.lastSeen) <= _stale) return false;
      _recent[id] = p.lastSeen;
      return true;
    });
    // Age out `_recent` and, if it is still over the cap, drop the oldest
    // entries in one pass. Removing a single key per tick could not keep up
    // with a flood and the map grew without bound.
    _recent.removeWhere((_, t) => now.difference(t) > _recentTtl);
    if (_recent.length > _maxRecent) {
      final byAge = _recent.entries.toList()..sort((a, b) => a.value.compareTo(b.value));
      for (final e in byAge.take(_recent.length - _maxRecent)) {
        _recent.remove(e.key);
      }
    }
    _repliedTo.removeWhere((_, t) => now.difference(t) > _recentTtl);
    if (_peers.length != before) _changed();
  }
}
