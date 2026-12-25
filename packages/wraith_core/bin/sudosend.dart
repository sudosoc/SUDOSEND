// SUDOSEND command-line client — same Wraith core as the app.
//
//   dart run bin/sudosend.dart --help
//   dart compile exe bin/sudosend.dart -o sudosend

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:qr/qr.dart';
import 'package:wraith_core/discovery.dart';
import 'package:wraith_core/identity.dart';
import 'package:wraith_core/models.dart';
import 'package:wraith_core/organize.dart';
import 'package:wraith_core/pairing.dart';
import 'package:wraith_core/risk.dart';
import 'package:wraith_core/receipt.dart';
import 'package:wraith_core/transfer.dart';
import 'package:wraith_core/util.dart';
import 'package:wraith_core/vault_windows.dart';
import 'package:wraith_core/web_share.dart';
import 'package:wraith_core/wraith.dart';

const _version = '0.12.1';

const _usage = '''
SUDOSEND $_version — secure local file sharing (Wraith Protocol)

Usage:
  sudosend send <file|folder>... --to <device|ip[:port]>
  sudosend send --text "message" --to <device|ip[:port]>
  sudosend receive [--dir PATH] [--yes] [--trust] [--once] [--qr] [--organize]
                   [--log PATH]   append a JSON Lines audit record per event
  sudosend devices [--wait SECONDS]
  sudosend id [--name NEW_NAME]
  sudosend verify <receipt.json>
  sudosend web [file|folder]... [--text T] [--upload] [--dir PATH]
               [--pin 1234] [--max N] [--minutes M]
               share with any device that has a browser (no app needed);
               --upload also lets visitors send files to you; --pin protects
               the link; --max stops after N downloads; --minutes sets expiry
  sudosend ring --to <device>      make a trusted device ring (find my phone)
  sudosend update                  check for a newer version
  sudosend speedtest --to <device> [--seconds 6]
               measure real encrypted throughput to a trusted device

Speed:
  --limit 5M     cap upload speed (bytes/s, K/M suffix) for send

Pipes:
  tar c dir | sudosend send - --name dir.tar --to laptop   (send stdin)

Receipts (signed proof of delivery):
  --receipts DIR   save the signed receipt of each finished transfer to DIR
  sudosend verify receipt.json   check one anywhere, offline

Targets:
  --to laptop        device name (case-insensitive prefix) or fingerprint prefix
  --to 192.168.1.20  IP address, optionally :port
  --to 'sudosend://pair?…'  pairing link (from a QR code) — no code to compare

Receive options:
  --dir PATH   where files are saved   (default: ~/Downloads/SUDOSEND)
  --yes        accept every request without asking (the code is still printed)
  --trust      remember accepted devices so they skip the code next time
  --once       exit after the first transfer
  --qr         print a pairing QR code: the device that scans it is trusted
               and accepted without a prompt (one use, valid 30 minutes)

Exit codes: 0 ok · 1 failed · 2 usage · 3 declined/not found · 130 interrupted
''';

/// Raised for a usage error so `main` can exit 2 with a clear message.
class _UsageError implements Exception {
  const _UsageError(this.message);
  final String message;
  @override
  String toString() => message;
}

class _Args {
  _Args(List<String> raw) {
    for (var i = 0; i < raw.length; i++) {
      final a = raw[i];
      if (a.startsWith('--')) {
        final eq = a.indexOf('=');
        final name = eq > 0 ? a.substring(2, eq) : a.substring(2);
        // Unknown options used to be accepted silently as flags, which turned
        // a typo into a dropped protection: `--pin` with its value forgotten
        // published an unprotected share while the CLI still printed "PIN
        // protected", `--onces` silently disabled a self-destructing link,
        // and `--ye` left `receive` waiting on stdin for ever in a cron job.
        if (!_valued.contains(name) && !_flags.contains(name)) {
          throw _UsageError('Unknown option --$name');
        }
        if (eq > 0) {
          if (!_valued.contains(name)) throw _UsageError('--$name does not take a value');
          options[name] = a.substring(eq + 1);
        } else if (_valued.contains(name)) {
          // A value option must actually get one, and not swallow the next
          // flag as its value.
          if (i + 1 >= raw.length || raw[i + 1].startsWith('--')) {
            throw _UsageError('--$name needs a value');
          }
          options[name] = raw[++i];
        } else {
          flags.add(name);
        }
      } else if (a == '-h') {
        flags.add('help');
      } else {
        positional.add(a);
      }
    }
    // Values that silently fell back to a default when unparseable, each of
    // which weakened something the user asked for.
    for (final k in const ['max', 'minutes', 'limit', 'seconds', 'wait']) {
      final v = options[k];
      if (v == null) continue;
      final n = int.tryParse(v);
      if (n == null || n < 0) throw _UsageError('--$k needs a whole number, got "$v"');
    }
    for (final k in const ['dir', 'pin', 'name', 'to', 'receipts', 'log']) {
      if (options.containsKey(k) && options[k]!.trim().isEmpty) {
        throw _UsageError('--$k cannot be empty');
      }
    }
    final pin = options['pin'];
    if (pin != null && !RegExp(r'^[0-9]{4,12}$').hasMatch(pin)) {
      throw const _UsageError('--pin must be 4 to 12 digits');
    }
  }

  static const _valued = {'to', 'dir', 'text', 'wait', 'name', 'receipts', 'pin', 'max', 'minutes', 'limit', 'seconds', 'log'};
  static const _flags = {'help', 'once', 'organize', 'qr', 'trust', 'upload', 'version', 'yes'};
  final List<String> positional = [];
  final Map<String, String> options = {};
  final Set<String> flags = {};
}

final bool _tty = stdout.hasTerminal;
String _c(String code, String s) => _tty ? '\x1B[${code}m$s\x1B[0m' : s;
String _cyan(String s) => _c('36', s);
String _green(String s) => _c('32', s);
String _red(String s) => _c('31', s);
String _yellow(String s) => _c('33;1', s);
String _dim(String s) => _c('2', s);

Directory _configDir() {
  final env = Platform.environment;
  if (Platform.isWindows) {
    return Directory(p.join(env['APPDATA'] ?? env['USERPROFILE'] ?? '.', 'sudosend'));
  }
  final base = env['XDG_CONFIG_HOME'] ?? p.join(env['HOME'] ?? '.', '.config');
  return Directory(p.join(base, 'sudosend'));
}

Directory _defaultInbox() {
  final env = Platform.environment;
  final home = Platform.isWindows ? env['USERPROFILE'] : env['HOME'];
  return Directory(p.join(home ?? '.', 'Downloads', 'SUDOSEND'));
}

Future<void> main(List<String> raw) async {
  final _Args args;
  try {
    args = _Args(raw);
  } on _UsageError catch (e) {
    stderr.writeln(_red('error: ${e.message}'));
    stderr.writeln('Run `sudosend --help` for usage.');
    await stdout.flush();
    exit(2);
  }
  int code;
  try {
    code = await _run(args);
  } on WraithException catch (e) {
    stderr.writeln(_red('error: ${e.message}'));
    code = 1;
  } catch (e) {
    stderr.writeln(_red('error: ${describeError(e)}'));
    code = 1;
  }
  await stdout.flush();
  exit(code);
}

Future<int> _run(_Args args) async {
  if (args.flags.contains('version')) {
    stdout.writeln('sudosend $_version');
    return 0;
  }
  if (args.positional.isEmpty && args.flags.isEmpty && args.options.isEmpty && await _launchApp()) {
    return 0;
  }
  if (args.positional.isEmpty || args.flags.contains('help')) {
    stdout.write(_usage);
    return args.positional.isEmpty && !args.flags.contains('help') ? 2 : 0;
  }
  final config = _configDir();
  final identity = await DeviceIdentity.loadOrCreate(config, vault: DpapiVault.supported ? DpapiVault() : null);
  final trust = await TrustStore.load(config);
  final command = args.positional.first;
  final rest = args.positional.sublist(1);

  switch (command) {
    case 'id':
      final newName = args.options['name'];
      if (newName != null) await identity.rename(newName);
      stdout.writeln('${_cyan(identity.name)}  ${platformName()}');
      stdout.writeln('fingerprint  ${groupFingerprint(identity.fingerprint)}');
      stdout.writeln(_dim('key storage  ${identity.protection}'));
      stdout.writeln(_dim('identity     ${config.path}'));
      return 0;
    case 'devices':
      return _devices(identity, int.tryParse(args.options['wait'] ?? '') ?? 4);
    case 'send':
      return _send(identity, trust, rest, args);
    case 'verify':
      return _verify(rest);
    case 'web':
      return _web(identity, rest, args);
    case 'ring':
      return _ring(identity, trust, args);
    case 'speedtest':
      return _speedtest(identity, trust, args);
    case 'update':
      return _update();
    case 'receive':
      return _receive(identity, trust, args);
    default:
      stderr.writeln(_red('unknown command "$command"\n'));
      stdout.write(_usage);
      return 2;
  }
}

/// `sudosend` with no arguments opens the desktop app when it is installed
/// next to the CLI (Windows installer puts the CLI in `<app>\\cli\\`).
Future<bool> _launchApp() async {
  final here = p.dirname(Platform.resolvedExecutable);
  final candidates = Platform.isWindows
      ? [p.join(here, '..', 'sudosend.exe')]
      : [p.join(here, 'sudosend'), '/opt/sudosend/sudosend'];
  for (final c in candidates) {
    final f = File(p.normalize(c));
    if (f.path == Platform.resolvedExecutable) continue;
    if (await f.exists()) {
      await Process.start(f.path, const [], mode: ProcessStartMode.detached);
      return true;
    }
  }
  return false;
}

// ─────────────────────────── devices ───────────────────────────

Future<List<Peer>> _discover(DeviceIdentity identity, Duration wait, {bool Function(List<Peer>)? until}) async {
  final discovery = Discovery(identity: identity, transferPort: kTransferPort, onChanged: () {}, passive: true);
  await discovery.start();
  final deadline = DateTime.now().add(wait);
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (until != null && until(discovery.peers)) break;
  }
  final peers = discovery.peers;
  await discovery.stop();
  return peers;
}

Future<int> _devices(DeviceIdentity identity, int seconds) async {
  stdout.writeln(_dim('scanning for ${seconds}s…'));
  final peers = await _discover(identity, Duration(seconds: seconds));
  if (peers.isEmpty) {
    stdout.writeln('no devices found — is SUDOSEND open on the same network?');
    return 3;
  }
  for (final peer in peers) {
    stdout.writeln('${_cyan(peer.name.padRight(24))} ${peer.platform.padRight(8)} '
        '${peer.address.address}:${peer.port}  ${_dim(groupFingerprint(peer.id, groups: 2))}');
  }
  return 0;
}

// ─────────────────────────── send ───────────────────────────

File? _stdinTemp;

Future<List<FileEntry>> _collect(List<String> paths, {String? stdinName}) async {
  final files = <FileEntry>[];
  for (final raw in paths) {
    if (raw == '-') {
      // Buffer stdin to a private temp file: the protocol announces sizes first.
      final dir = await Directory.systemTemp.createTemp('sudosend_stdin_');
      final tmp = File(p.join(dir.path, 'stdin'));
      await stdin.pipe(tmp.openWrite());
      _stdinTemp = tmp;
      files.add(FileEntry(name: stdinName ?? 'stdin.bin', size: await tmp.length(), path: tmp.path));
      continue;
    }
    final type = await FileSystemEntity.type(raw);
    if (type == FileSystemEntityType.file) {
      final f = File(raw);
      files.add(FileEntry(name: p.basename(f.path), size: await f.length(), path: f.absolute.path));
    } else if (type == FileSystemEntityType.directory) {
      final root = Directory(raw).absolute;
      final rootName = p.basename(p.normalize(root.path));
      await for (final e in root.list(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final rel = p.relative(e.path, from: root.path).split(p.separator).join('/');
        files.add(FileEntry(name: '$rootName/$rel', size: await e.length(), path: e.path));
      }
    } else {
      throw WraithException('not found: $raw');
    }
  }
  return files;
}

Future<Peer?> _resolve(DeviceIdentity identity, String target) async {
  final pairing = PairingInfo.tryParse(target);
  if (pairing != null) return pairing.toPeer();
  final hostPort = RegExp(r'^(\d{1,3}(?:\.\d{1,3}){3})(?::(\d{1,5}))?$').firstMatch(target);
  if (hostPort != null) {
    final address = InternetAddress.tryParse(hostPort.group(1)!);
    final port = int.tryParse(hostPort.group(2) ?? '') ?? kTransferPort;
    if (address == null || port < 1 || port > 65535) return null;
    return Peer.manual(address, port);
  }
  final needle = target.toLowerCase();
  bool matches(Peer peer) =>
      peer.name.toLowerCase().startsWith(needle) || peer.id.toLowerCase().startsWith(needle.replaceAll(' ', ''));
  stdout.writeln(_dim('looking for "$target"…'));
  final peers = await _discover(identity, const Duration(seconds: 6), until: (ps) => ps.any(matches));
  final hits = peers.where(matches).toList();
  if (hits.length > 1) {
    stderr.writeln(_yellow('"$target" matches several devices: ${hits.map((h) => h.name).join(', ')}'));
    return null;
  }
  return hits.isEmpty ? null : hits.first;
}

Future<int> _send(DeviceIdentity identity, TrustStore trust, List<String> paths, _Args args) async {
  final target = args.options['to'];
  final text = args.options['text'];
  if (target == null || (paths.isEmpty && text == null)) {
    stderr.writeln(_red('send needs files (or --text) and --to\n'));
    stdout.write(_usage);
    return 2;
  }
  final files = text == null ? await _collect(paths, stdinName: args.options['name']) : <FileEntry>[];
  TransferEngine.maxBytesPerSecond = _parseRate(args.options['limit']) ?? 0;
  if (text == null && files.isEmpty) throw const WraithException('nothing to send (empty folder?)');

  final peer = await _resolve(identity, target);
  if (peer == null) {
    stderr.writeln(_red('device "$target" not found'));
    return 3;
  }

  TransferJob? current;
  final engine = TransferEngine(
    identity: identity,
    trust: trust,
    saveDir: () async => _defaultInbox(),
    onIncoming: (r) => r.respond(false),
    onJob: (job) {
      current = job;
      final progress = _ProgressPrinter(job);
      var shownCode = false;
      job.changes.listen((_) {
        if (!shownCode && job.status == TransferStatus.awaitingApproval) {
          shownCode = true;
          if (job.peerTrusted) {
            stdout.writeln(_green('  trusted device') + _dim(' · waiting for ${job.peerName} to accept…'));
          } else {
            stdout.writeln('  verification code: ${_yellow(formatSas(job.sas ?? ''))}  '
                '${_dim('(must match ${job.peerName}\'s screen)')}');
            stdout.writeln(_dim('  waiting for ${job.peerName} to accept…'));
          }
        }
        progress.render();
        if (!job.isActive) progress.finish();
      });
    },
  );

  final total = files.fold<int>(0, (a, f) => a + f.size);
  stdout.writeln('→ ${_cyan(peer.name)}  '
      '${text != null ? 'text (${text.length} chars)' : '${files.length} file(s), ${formatBytes(total)}'}');

  final sigint = ProcessSignal.sigint.watch().listen((_) {
    current?.cancel();
    stderr.writeln(_yellow('\ncancelling…'));
  });
  final job = await engine.send(peer, files, text: text, pairToken: PairingInfo.tryParse(target)?.token);
  await sigint.cancel();
  try {
    await _stdinTemp?.parent.delete(recursive: true);
  } catch (_) {}
  await _saveReceipt(job, args.options['receipts']);
  return _reportSend(job);
}

Future<void> _saveReceipt(TransferJob job, String? dirPath) async {
  final receipt = job.receipt;
  if (dirPath == null || receipt == null) return;
  final dir = await Directory(dirPath).create(recursive: true);
  final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-').split('.').first;
  final file = File(p.join(dir.path, 'receipt-$stamp-${job.peerName.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')}.json'));
  await file.writeAsString(receipt.toPrettyJson());
  stdout.writeln(_dim('  receipt → ${file.path}'));
}

Future<int> _web(DeviceIdentity identity, List<String> paths, _Args args) async {
  final files = paths.isEmpty ? <FileEntry>[] : await _collect(paths, stdinName: args.options['name']);
  final upload = args.flags.contains('upload');
  final text = args.options['text'];
  if (files.isEmpty && text == null && !upload) {
    stderr.writeln(_red('web needs files, --text or --upload'));
    return 2;
  }
  final dir = Directory(args.options['dir'] ?? _defaultInbox().path).absolute;
  final done = Completer<int>();
  final share = WebShare(
    files: files,
    text: text,
    allowUpload: upload,
    deviceName: identity.name,
    saveDir: () async => dir,
    onEvent: (e) {
      final what = switch (e.kind) {
        'download' => '⇡ ${e.address} downloaded ${e.name}',
        'upload' => '⇣ ${e.address} uploaded ${e.name} (${formatBytes(e.size)}) → ${dir.path}',
        _ => '· ${e.address} opened the page',
      };
      stdout.writeln(e.kind == 'visit' ? _dim(what) : _green(what));
    },
    onStopped: () {
      if (!done.isCompleted) done.complete(0);
    },
    pin: args.options['pin'],
    maxDownloads: int.tryParse(args.options['max'] ?? ''),
    ttl: Duration(minutes: int.tryParse(args.options['minutes'] ?? '') ?? 30),
  );
  await share.start();
  final urls = share.urls(await _localAddresses());
  if (urls.isEmpty) {
    stderr.writeln(_red('no network address found'));
    await share.stop();
    return 1;
  }
  stdout.write(renderQr(urls.first));
  for (final u in urls) {
    stdout.writeln(_cyan(u));
  }
  stdout.writeln(_dim('plain HTTP on your network — not end-to-end encrypted · '
      'expires in ${share.ttl.inMinutes} min'
      '${share.pin != null ? ' · PIN protected' : ''}'
      '${share.maxDownloads != null ? ' · stops after ${share.maxDownloads} download(s)' : ''} · Ctrl+C to stop'));
  final sub = ProcessSignal.sigint.watch().listen((_) => share.stop());
  final code = await done.future;
  await sub.cancel();
  return code;
}

Future<int> _ring(DeviceIdentity identity, TrustStore trust, _Args args) async {
  final target = args.options['to'];
  if (target == null) {
    stderr.writeln(_red('usage: sudosend ring --to <device>'));
    return 2;
  }
  final peer = await _resolve(identity, target);
  if (peer == null) {
    stderr.writeln(_red('device "$target" not found'));
    return 3;
  }
  final engine = TransferEngine(
    identity: identity,
    trust: trust,
    saveDir: () async => _defaultInbox(),
    onIncoming: (r) => r.respond(false),
    onJob: (_) {},
  );
  stdout.writeln('🔔 ringing ${_cyan(peer.name)}…');
  final job = await engine.send(peer, const [], ring: true);
  if (job.status == TransferStatus.done) {
    stdout.writeln(_green('✔ ${job.peerName} is ringing'));
    return 0;
  }
  stderr.writeln(_red('✖ ${job.error ?? 'declined — ringing works between trusted devices only'}'));
  return 1;
}

Future<int> _speedtest(DeviceIdentity identity, TrustStore trust, _Args args) async {
  final target = args.options['to'];
  if (target == null) {
    stderr.writeln(_red('usage: sudosend speedtest --to <device> [--seconds 6]'));
    return 2;
  }
  final peer = await _resolve(identity, target);
  if (peer == null) {
    stderr.writeln(_red('device "$target" not found'));
    return 3;
  }
  final seconds = int.tryParse(args.options['seconds'] ?? '') ?? 6;
  final engine = TransferEngine(
    identity: identity,
    trust: trust,
    saveDir: () async => _defaultInbox(),
    onIncoming: (r) => r.respond(false),
    onJob: (_) {},
  );
  stdout.writeln('⚡ measuring ${_cyan(peer.name)} for ${seconds}s…');
  try {
    final rate = await engine.speedTest(peer, duration: Duration(seconds: seconds.clamp(1, 60)));
    stdout.writeln(_green('✔ ${formatBytes(rate.round())}/s  (${(rate * 8 / 1e6).toStringAsFixed(0)} Mbit/s)'));
    return 0;
  } on WraithException catch (e) {
    stderr.writeln(_red('✖ ${e.message}'));
    return 1;
  }
}

Future<int> _update() async {
  const repo = 'sudosoc/SUDOSEND';
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await client.getUrl(Uri.parse('https://api.github.com/repos/$repo/releases/latest'));
    req.headers.set(HttpHeaders.userAgentHeader, 'sudosend-cli/$_version');
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) throw HttpException('GitHub answered ${res.statusCode}');
    final latest = ((jsonDecode(body) as Map<String, dynamic>)['tag_name'] as String).replaceFirst('v', '');
    List<int> v(String s) => s.split('.').map((x) => int.tryParse(x) ?? 0).toList();
    final a = v(latest), b = v(_version);
    var newer = false;
    for (var i = 0; i < 3 && i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) {
        newer = a[i] > b[i];
        break;
      }
    }
    if (!newer) {
      stdout.writeln(_green('✔ sudosend $_version is the latest version'));
      return 0;
    }
    stdout.writeln(_cyan('⬆ sudosend $latest is available (you have $_version)'));
    stdout.writeln('  Linux:   curl -fsSL https://raw.githubusercontent.com/$repo/main/get.sh | bash');
    stdout.writeln('  Others:  https://github.com/$repo/releases/latest');
    return 0;
  } catch (e) {
    stderr.writeln(_red('✖ could not check for updates: $e'));
    return 1;
  } finally {
    client.close(force: true);
  }
}

int? _parseRate(String? v) {
  if (v == null) return null;
  final m = RegExp(r'^(\d+(?:\.\d+)?)\s*([kKmMgG]?)').firstMatch(v.trim());
  if (m == null) return null;
  final n = double.parse(m.group(1)!);
  final mult = switch (m.group(2)!.toLowerCase()) { 'k' => 1024, 'm' => 1024 * 1024, 'g' => 1024 * 1024 * 1024, _ => 1 };
  return (n * mult).round();
}

Future<int> _verify(List<String> paths) async {
  if (paths.isEmpty) {
    stderr.writeln(_red('usage: sudosend verify <receipt.json>'));
    return 2;
  }
  var allOk = true;
  for (final path in paths) {
    try {
      // A receipt is an untrusted document — that is the whole point of this
      // command — and it can legitimately verify while carrying hostile
      // strings. Everything taken out of it is run through `_plain` before
      // being printed: escape sequences in a device or file name could
      // otherwise erase and rewrite the lines above, including a neighbouring
      // file's "✖ INVALID" verdict in a `sudosend verify *.json` run.
      final raw = await File(path).readAsString();
      if (raw.length > 4 * 1024 * 1024) throw const WraithException('Receipt is unexpectedly large');
      final receipt = DeliveryReceipt.parse(raw);
      final ok = await receipt.verifySignature();
      final d = receipt.data;
      final files = (d['files'] as List?)?.whereType<Map<String, dynamic>>().toList() ?? const [];
      final sender = (d['sender'] as Map?) ?? const {};
      final receiver = (d['receiver'] as Map?) ?? const {};
      stdout.writeln('${ok ? _green('✔ VALID') : _red('✖ INVALID')}  ${_plain(path)}');
      stdout.writeln('  from     ${_plain('${sender['name']}')}  ${_dim(_plain('${sender['fingerprint']}'))}');
      stdout.writeln('  to       ${_plain('${receiver['name']}')}  ${_dim(groupFingerprint(receipt.signerFingerprint, groups: 4))} (signer)');
      stdout.writeln('  when     ${_plain('${d['completed']}')}');
      for (final f in files.take(20)) {
        stdout.writeln('  ${_plain('${f['sha256']}')}  '
            '${formatBytes((f['size'] as num?)?.toInt() ?? 0).padLeft(9)}  ${_plain('${f['name']}')}');
      }
      if (files.length > 20) stdout.writeln('  … ${files.length - 20} more');
      if (d['text_sha256'] != null) stdout.writeln('  text sha256 ${_plain('${d['text_sha256']}')}');
      allOk &= ok;
    } catch (e) {
      stderr.writeln(_red('✖ $path: ${describeError(e)}'));
      allOk = false;
    }
  }
  return allOk ? 0 : 1;
}

int _reportSend(TransferJob job) {
  switch (job.status) {
    case TransferStatus.done:
      stdout.writeln(_green('✔ delivered and SHA-256 verified by ${job.peerName}'
          '${job.receipt != null ? ' · signed receipt ✓' : ''}'));
      return 0;
    case TransferStatus.declined:
      stdout.writeln(_yellow('✖ ${job.peerName} declined'));
      return 3;
    case TransferStatus.cancelled:
      stdout.writeln(_yellow('✖ cancelled'));
      return 130;
    default:
      stderr.writeln(_red('✖ ${job.error ?? 'failed'}'));
      return 1;
  }
}

// ─────────────────────────── receive ───────────────────────────

Future<int> _receive(DeviceIdentity identity, TrustStore trust, _Args args) async {
  final dir = Directory(args.options['dir'] ?? _defaultInbox().path).absolute;
  await dir.create(recursive: true);
  final autoAccept = args.flags.contains('yes');
  final autoTrust = args.flags.contains('trust');
  final once = args.flags.contains('once');
  final organize = args.flags.contains('organize');
  final finished = Completer<int>();
  // The app keeps an audit log; the CLI had none, which is the side more
  // likely to be left running unattended on a server. One JSON object per
  // line, so it can be tailed straight into a SIEM.
  final logPath = args.options['log'];
  void log(String event, Map<String, Object?> fields) {
    if (logPath == null) return;
    try {
      File(logPath).writeAsStringSync(
        '${jsonEncode({'at': DateTime.now().toIso8601String(), 'event': event, ...fields})}\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }

  late final TransferEngine engine;
  engine = TransferEngine(
    identity: identity,
    trust: trust,
    saveDir: () async => dir,
    onIncoming: (request) {
      stdout.writeln();
      stdout.writeln('${_cyan('⇣ ${_plain(request.peerName, max: 60)}')} (${_plain(request.peerPlatform, max: 16)})  '
          '${_dim(groupFingerprint(request.fingerprint, groups: 4))}');
      if (request.syncInvite != null) {
        stdout.writeln('  folder sync invite: ${_plain(request.syncInvite!.name, max: 80)}');
        stdout.writeln(_dim('  (folder sync is set up in the SUDOSEND app)'));
      } else if (request.text != null) {
        stdout.writeln('  text, ${request.text!.length} chars');
      } else {
        for (final f in request.files.take(8)) {
          stdout.writeln('  ${f.name}  ${_dim(formatBytes(f.size))}');
        }
        if (request.files.length > 8) stdout.writeln('  + ${request.files.length - 8} more');
        stdout.writeln('  total ${formatBytes(request.totalBytes)}');
      }
      if (request.trusted) {
        stdout.writeln(_green('  trusted device'));
      } else {
        stdout.writeln('  verification code: ${_yellow(formatSas(request.sas))}  '
            '${_dim('(must match the sender)')}');
      }
      // The same risk assessment the app shows. The CLI used to print a name
      // and a size and nothing else, so `invoice.pdf.exe` looked ordinary.
      for (final f in request.files) {
        final risk = assessRisk(f.name);
        if (risk.level == RiskLevel.none) continue;
        final label = risk.level == RiskLevel.danger ? _red('  ! DANGER') : _yellow('  ! caution');
        stdout.writeln('$label  ${_plain(f.name, max: 80)}  ${_dim('(${risk.reason})')}');
        log('risky_file', {
          'device': request.peerName,
          'fingerprint': request.fingerprint,
          'file': f.name,
          'level': risk.level.name,
          'reason': risk.reason,
        });
      }
      log('request', {
        'device': request.peerName,
        'fingerprint': request.fingerprint,
        'address': request.peerAddress,
        'trusted': request.trusted,
        'files': request.files.length,
        'bytes': request.totalBytes,
      });
      if (autoAccept) {
        request.respond(true, trust: autoTrust);
        return;
      }
      // Prompts are answered one at a time. Up to three can be open at once
      // (PROTOCOL.md §8), and every one of them used to attach its own
      // listener to the same broadcast stdin stream — so a single typed `y`
      // completed *all* of them, accepting a device the user never looked at,
      // and a timed-out prompt's listener could swallow the answer meant for
      // the next request.
      unawaited(_ask('  accept? [y/N/t=trust/b=block] ', request).then((answer) {
        if (!request.isPending) return;
        final yes = answer == 'y' || answer == 'yes' || answer == 't';
        request.respond(yes, trust: answer == 't' || autoTrust, block: answer == 'b');
        if (!yes) {
          stdout.writeln(_dim(answer == 'b' ? '  blocked' : '  declined'));
          if (once && !finished.isCompleted) finished.complete(3);
        }
      }));
    },
    onRejected: (address, reason) {
      stderr.writeln(_dim('  refused $address ($reason)'));
      log('connection_rejected', {'address': address, 'reason': reason});
    },
    autoAccept: (request) => request.trusted,
    onJob: (job) {
      final progress = _ProgressPrinter(job);
      if (job.direction == TransferDirection.incoming) {
        stdout.writeln('${_cyan('⇣ receiving from ${job.peerName}')}'
            '${job.peerTrusted ? _green(' (trusted)') : ''}');
      }
      var reported = false;
      job.changes.listen((_) async {
        progress.render();
        if (job.isActive || reported) return;
        reported = true;
        progress.finish();
        if (job.status == TransferStatus.done) {
          if (job.text != null) {
            stdout.writeln(_green('✔ text received:'));
            stdout.writeln(job.text);
          } else {
            stdout.writeln(_green('✔ ${job.verifiedFiles} file(s) verified → ${dir.path}'));
          }
          await _saveReceipt(job, args.options['receipts']);
          log('transfer_done', {
            'device': job.peerName,
            'fingerprint': job.peerFingerprint,
            'files': job.verifiedFiles,
            'bytes': job.totalBytes,
            'saved': job.savedPaths,
          });
        } else {
          stdout.writeln(_red('✖ ${job.error ?? job.status.name}'));
          log('transfer_failed', {
            'device': job.peerName,
            'fingerprint': job.peerFingerprint,
            'status': job.status.name,
            'error': job.error,
          });
        }
        if (once && !finished.isCompleted) finished.complete(job.status == TransferStatus.done ? 0 : 1);
      });
    },
  );
  if (organize) {
    const rules = OrganizeRules();
    engine.placeFile = (name, fp, segs) => rules.place(name, segs, DateTime.now());
  }
  await engine.start();
  final discovery = Discovery(identity: identity, transferPort: engine.port, onChanged: () {});
  await discovery.start();

  stdout.writeln('${_cyan(identity.name)} is visible on port ${engine.port}');
  stdout.writeln('fingerprint ${groupFingerprint(identity.fingerprint)}');
  stdout.writeln(_dim('saving to ${dir.path} · Ctrl+C to stop'));
  if (args.flags.contains('qr')) {
    final addresses = await _localAddresses();
    if (addresses.isEmpty) {
      stderr.writeln(_yellow('no network address found — cannot build a pairing QR'));
    } else {
      final link = PairingInfo(
        name: identity.name,
        fingerprint: identity.fingerprint,
        addresses: addresses,
        port: engine.port,
        token: engine.createPairingToken(ttl: const Duration(minutes: 30)),
      ).toUri();
      stdout.writeln();
      stdout.write(renderQr(link));
      stdout.writeln(_dim('scan with SUDOSEND, or: sudosend send <file> --to \'$link\''));
    }
  }

  final sub = ProcessSignal.sigint.watch().listen((_) {
    if (!finished.isCompleted) finished.complete(130);
  });
  final code = await finished.future;
  await sub.cancel();
  await discovery.stop();
  await engine.stop();
  return code;
}

final Stream<String> _stdinLines = stdin.transform(utf8.decoder).transform(const LineSplitter()).asBroadcastStream();

/// Strips anything that can move the cursor, clear a line or flip text
/// direction, and caps the length, before an untrusted string is printed to
/// a terminal.
String _plain(String s, {int max = 300}) {
  final clean = s
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ')
      .replaceAll(RegExp(r'[\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]'), '');
  return clean.length > max ? '${clean.substring(0, max)}…' : clean;
}

Future<String> _nextLine() => _stdinLines.first.catchError((Object _) => '');

/// Serialises interactive prompts: one question is on screen at a time, and
/// the answer belongs to that question only. A request that stops being
/// pending while it waits (it timed out, or the peer gave up) is skipped
/// without consuming a line.
Future<void> _promptQueue = Future<void>.value();

Future<String> _ask(String prompt, IncomingRequest request) {
  final result = Completer<String>();
  _promptQueue = _promptQueue.then((_) async {
    if (!request.isPending) {
      result.complete('');
      return;
    }
    stdout.write(prompt);
    final line = await _nextLine();
    result.complete(line.trim().toLowerCase());
  });
  return result.future;
}

Future<List<InternetAddress>> _localAddresses() async {
  try {
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return [
      for (final i in interfaces)
        for (final a in i.addresses)
          if (!a.isLoopback && !a.isLinkLocal) a,
    ];
  } catch (_) {
    return const [];
  }
}

/// Renders [data] as a terminal QR code (black on white, two rows per line).
String renderQr(String data) {
  final image = QrImage(QrCode.fromData(data: data, errorCorrectLevel: QrErrorCorrectLevel.L));
  final n = image.moduleCount;
  const quiet = 2;
  bool dark(int row, int col) =>
      row >= 0 && col >= 0 && row < n && col < n && image.isDark(row, col);
  final out = StringBuffer();
  for (var row = -quiet; row < n + quiet; row += 2) {
    out.write('\x1B[30;47m');
    for (var col = -quiet; col < n + quiet; col++) {
      final top = dark(row, col);
      final bottom = dark(row + 1, col);
      out.write(top && bottom ? '█' : top ? '▀' : bottom ? '▄' : ' ');
    }
    out.write('\x1B[0m\n');
  }
  return out.toString();
}

class _ProgressPrinter {
  _ProgressPrinter(this.job);
  final TransferJob job;
  bool _drew = false;
  DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);

  void render() {
    if (job.isText || job.status != TransferStatus.transferring) return;
    final now = DateTime.now();
    if (!_tty && now.difference(_last) < const Duration(seconds: 2)) return;
    _last = now;
    const width = 28;
    final filled = (job.progress * width).round();
    final bar = '${'█' * filled}${'░' * (width - filled)}';
    final line = '  $bar ${(job.progress * 100).toStringAsFixed(0).padLeft(3)}%  '
        '${formatBytes(job.doneBytes)}/${formatBytes(job.totalBytes)}  ${formatSpeed(job.speed)}';
    if (_tty) {
      stdout.write('\r$line   ');
    } else {
      stdout.writeln(line);
    }
    _drew = true;
  }

  void finish() {
    if (_drew && _tty) stdout.writeln();
  }
}
