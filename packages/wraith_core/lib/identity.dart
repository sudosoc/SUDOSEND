import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;

import 'util.dart';

/// 128-bit fingerprint of an Ed25519 identity key, uppercase hex.
String fingerprintOf(List<int> publicKey) =>
    crypto.sha256.convert(publicKey).toString().substring(0, 32).toUpperCase();

/// Protects the identity seed at rest with an OS key store
/// (Android Keystore, Windows DPAPI, …). Without one, the seed is stored in a
/// file readable only by the current user (like an SSH private key).
abstract class SeedVault {
  /// Stored in identity.json so a blob is only opened by the vault that made it.
  String get id;
  Future<List<int>> seal(List<int> secret);
  Future<List<int>> open(List<int> sealed);
}

/// Long-term device identity: an Ed25519 key pair generated on first run
/// and stored locally. The fingerprint is what users trust.
class DeviceIdentity {
  DeviceIdentity._(this.keyPair, this.publicKey, this.name, this._file, this._seed, this._vault)
      : fingerprint = fingerprintOf(publicKey);

  final SimpleKeyPair keyPair;
  final List<int> publicKey;
  final String fingerprint;
  String name;
  final File _file;
  final List<int> _seed;
  final SeedVault? _vault;

  /// True when a stored identity existed but could not be opened (for
  /// example the OS key store was reset), so a new one was generated.
  bool regenerated = false;

  /// How the private key is protected on disk: the vault id when it was
  /// sealed, 'file' when it is an owner-only file whose mode was verified,
  /// 'unprotected' when the mode could not be verified, or 'unsealed' when a
  /// key store exists but refused to seal (the key is then kept in memory
  /// only, never written in the clear).
  String protection = 'file';

  /// True when a key store was available but sealing failed, so this run's
  /// identity was not persisted. The app should warn: the device keeps its
  /// fingerprint only until it is restarted.
  bool sealFailed = false;

  String get shortId => fingerprint.substring(0, 8);

  static Future<DeviceIdentity> loadOrCreate(Directory dir, {SeedVault? vault}) async {
    await _securePermissions(dir, directory: true);
    final file = File(p.join(dir.path, 'identity.json'));
    final marker = File(p.join(dir.path, '.sealed'));
    final sealedBefore = await marker.exists();
    List<int>? storedSeed;
    String? storedName;
    var unreadable = false;
    if (await file.exists()) {
      try {
        final m = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        storedName = m['name'] as String?;
        if (m['sealed'] != null) {
          final vaultId = m['vault'] as String?;
          if (vault != null && vault.id == vaultId) {
            storedSeed = await vault.open(base64Decode(m['sealed'] as String));
          }
        } else if (m['seed'] != null) {
          // A bare seed is only acceptable on a device that has never sealed
          // one. Once a key store has been used, a plaintext file means the
          // identity was downgraded or swapped, so it is not adopted.
          if (sealedBefore) {
            unreadable = true;
          } else {
            storedSeed = base64Decode(m['seed'] as String);
          }
        }
        if (storedSeed == null || storedSeed.length != 32) {
          unreadable = true;
          storedSeed = null;
        }
      } catch (_) {
        unreadable = true;
        storedSeed = null;
      }
      if (unreadable) {
        // Keep one copy of the old file for forensics instead of overwriting
        // it. Owner-only, and never more than one: the copy can hold key
        // material and used to accumulate for ever with default permissions.
        try {
          final keep = File('${file.path}.unreadable');
          if (await keep.exists()) await keep.delete();
          await file.copy(keep.path);
          await _securePermissions(keep);
        } catch (_) {}
      }
    }
    final List<int> seed;
    if (storedSeed != null) {
      seed = storedSeed;
    } else {
      final rng = Random.secure();
      seed = List<int>.generate(32, (_) => rng.nextInt(256));
    }
    final keyPair = await Ed25519().newKeyPairFromSeed(seed);
    final publicKey = (await keyPair.extractPublicKey()).bytes;
    final identity = DeviceIdentity._(
      keyPair,
      publicKey,
      sanitizeDeviceName(storedName ?? _defaultName()),
      file,
      seed,
      vault,
    )..regenerated = unreadable;
    await identity._save();
    return identity;
  }

  Future<void> rename(String newName) async {
    name = sanitizeDeviceName(newName);
    await _save();
  }

  Future<void> _save() async {
    await _file.parent.create(recursive: true);
    final vault = _vault;
    final Map<String, Object?> body;
    if (vault != null) {
      List<int>? sealed;
      for (var attempt = 0; attempt < 2 && sealed == null; attempt++) {
        try {
          sealed = await vault.seal(_seed);
        } catch (_) {
          sealed = null;
        }
      }
      if (sealed == null) {
        // The key store is present but refused. Writing the raw seed here
        // would quietly undo the protection the platform promises, so the key
        // stays in memory for this run and the app is told to warn instead.
        sealFailed = true;
        protection = 'unsealed';
        return;
      }
      sealFailed = false;
      protection = vault.id;
      body = {'v': 2, 'vault': vault.id, 'sealed': base64Encode(sealed), 'name': name};
    } else {
      body = {'v': 1, 'seed': base64Encode(_seed), 'name': name};
    }
    final tmp = File('${_file.path}.tmp');
    // Create the file before writing into it, so its mode is tightened while
    // it is still empty rather than after the key is already on disk.
    await tmp.writeAsString('', flush: true);
    await _securePermissions(tmp);
    await tmp.writeAsString(jsonEncode(body), flush: true);
    final secured = await _securePermissions(tmp);
    await tmp.rename(_file.path);
    if (vault == null) protection = secured ? 'file' : 'unprotected';
    if (vault != null) {
      // Remember that this device seals its seed, so a plaintext file put
      // here later is rejected instead of adopted.
      try {
        await File(p.join(_file.parent.path, '.sealed')).writeAsString('1', flush: true);
      } catch (_) {}
    }
  }

  static String _defaultName() {
    if (Platform.isAndroid) return 'Android';
    if (Platform.isIOS) return 'iPhone';
    try {
      return Platform.localHostname;
    } catch (_) {
      return platformName();
    }
  }
}

/// Restricts [entity] to the current user and *verifies* the result.
///
/// Returns true only when the mode on disk is known to be 0600 (or 0700 for a
/// directory) afterwards. `chmod` is not reachable everywhere — a stripped
/// container, a Flatpak/snap sandbox with a restricted PATH, SELinux refusing
/// execve — and its failure used to pass unnoticed, leaving the identity file
/// at the umask default while the app reported it as owner-only.
Future<bool> _securePermissions(FileSystemEntity entity, {bool directory = false}) async {
  if (directory) {
    try {
      await (entity as Directory).create(recursive: true);
    } catch (_) {
      return false;
    }
  }
  if (!(Platform.isLinux || Platform.isMacOS)) return false;
  try {
    final r = await Process.run('chmod', [directory ? '700' : '600', entity.path]);
    if (r.exitCode != 0) return false;
  } catch (_) {
    return false;
  }
  try {
    final mode = (await entity.stat()).mode & 0x1FF;
    return mode == (directory ? 0x1C0 : 0x180);
  } catch (_) {
    return false;
  }
}

class KnownDevice {
  const KnownDevice({required this.fingerprint, required this.name, required this.addedAt});

  factory KnownDevice.fromJson(Map<String, dynamic> m) => KnownDevice(
        fingerprint: m['fp'] as String,
        name: m['name'] as String,
        addedAt: DateTime.parse(m['addedAt'] as String),
      );

  final String fingerprint;
  final String name;
  final DateTime addedAt;

  Map<String, Object> toJson() => {'fp': fingerprint, 'name': name, 'addedAt': addedAt.toIso8601String()};
}

typedef TrustedDevice = KnownDevice;

/// Devices the user trusts (verified once by code or QR) and devices the
/// user blocked (their requests are declined without asking).
class TrustStore {
  TrustStore._(this._trustedFile, this._blockedFile, this._trusted, this._blocked);

  final File _trustedFile;
  final File _blockedFile;
  final Map<String, KnownDevice> _trusted;
  final Map<String, KnownDevice> _blocked;

  /// True when the file behind the list existed but could not be read whole,
  /// so the list in memory is incomplete. An empty list must never be
  /// mistaken for "nothing was ever blocked": the caller is expected to warn
  /// and to stop handling requests automatically until it is sorted out.
  bool trustedUnreadable = false;
  bool blockedUnreadable = false;

  /// Reads one store. Returns the entries it could parse, plus whether
  /// anything was lost — a truncated file (a crash mid-write used to be
  /// enough) or a single malformed record no longer discards the whole list.
  static Future<(Map<String, KnownDevice>, bool)> _read(File file) async {
    final items = <String, KnownDevice>{};
    if (!await file.exists()) return (items, false);
    final String text;
    try {
      text = await file.readAsString();
    } catch (_) {
      return (items, true);
    }
    if (text.trim().isEmpty) return (items, false);
    final List<dynamic> list;
    try {
      list = jsonDecode(text) as List<dynamic>;
    } catch (_) {
      return (items, true);
    }
    var lost = false;
    for (final e in list) {
      try {
        final d = KnownDevice.fromJson(e as Map<String, dynamic>);
        if (d.fingerprint.isEmpty) {
          lost = true;
          continue;
        }
        items[d.fingerprint] = d;
      } catch (_) {
        lost = true;
      }
    }
    return (items, lost);
  }

  static Future<TrustStore> load(Directory dir) async {
    final trustedFile = File(p.join(dir.path, 'trusted.json'));
    final blockedFile = File(p.join(dir.path, 'blocked.json'));
    final (trusted, trustedLost) = await _read(trustedFile);
    final (blocked, blockedLost) = await _read(blockedFile);
    return TrustStore._(trustedFile, blockedFile, trusted, blocked)
      ..trustedUnreadable = trustedLost
      ..blockedUnreadable = blockedLost;
  }

  bool isTrusted(String fingerprint) => _trusted.containsKey(fingerprint);
  bool isBlocked(String fingerprint) => _blocked.containsKey(fingerprint);

  List<KnownDevice> get all => _sorted(_trusted);
  List<KnownDevice> get blocked => _sorted(_blocked);

  static List<KnownDevice> _sorted(Map<String, KnownDevice> m) =>
      m.values.toList()..sort((a, b) => b.addedAt.compareTo(a.addedAt));

  Future<void> add(String fingerprint, String name) async {
    _blocked.remove(fingerprint);
    _trusted[fingerprint] = KnownDevice(fingerprint: fingerprint, name: name, addedAt: DateTime.now());
    await _save();
  }

  Future<void> remove(String fingerprint) async {
    _trusted.remove(fingerprint);
    await _save();
  }

  Future<void> block(String fingerprint, String name) async {
    _trusted.remove(fingerprint);
    _blocked[fingerprint] = KnownDevice(fingerprint: fingerprint, name: name, addedAt: DateTime.now());
    await _save();
  }

  Future<void> unblock(String fingerprint) async {
    _blocked.remove(fingerprint);
    await _save();
  }

  Future<void> _save() async {
    await _trustedFile.parent.create(recursive: true);
    await _writeStore(_trustedFile, _trusted, trustedUnreadable);
    await _writeStore(_blockedFile, _blocked, blockedUnreadable);
  }

  /// Writes one store so that a crash can never leave it unparseable: the new
  /// list lands in a temporary file first and replaces the old one with a
  /// rename, keeping the previous contents as `.bak`. A plain write truncated
  /// the file first, and a crash in that window silently emptied the block
  /// list on the next launch.
  static Future<void> _writeStore(File file, Map<String, KnownDevice> items, bool unreadable) async {
    if (unreadable && await file.exists()) {
      // Keep what could not be parsed instead of erasing it on the next save.
      try {
        final corrupt = File('${file.path}.corrupt');
        if (!await corrupt.exists()) await file.copy(corrupt.path);
      } catch (_) {}
    }
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(items.values.map((d) => d.toJson()).toList()), flush: true);
    if (await file.exists()) {
      try {
        await file.copy('${file.path}.bak');
      } catch (_) {}
    }
    await tmp.rename(file.path);
    await _securePermissions(file);
  }
}
