import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

bool get isDesktop => Platform.isLinux || Platform.isWindows || Platform.isMacOS;
bool get hasCamera => Platform.isAndroid || Platform.isIOS;

/// Opens a file with the system's default app (desktop).
Future<bool> openWithSystem(String path) async {
  try {
    if (Platform.isLinux) {
      await Process.start('xdg-open', [path], mode: ProcessStartMode.detached);
    } else if (Platform.isWindows) {
      await Process.start('explorer', [path], mode: ProcessStartMode.detached);
    } else if (Platform.isMacOS) {
      await Process.start('open', [path], mode: ProcessStartMode.detached);
    } else {
      return false;
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// Shows a file in its folder (desktop).
Future<bool> revealInFolder(String path) async {
  try {
    if (Platform.isWindows) {
      await Process.start('explorer', ['/select,${p.normalize(path)}'], mode: ProcessStartMode.detached);
    } else if (Platform.isMacOS) {
      await Process.start('open', ['-R', path], mode: ProcessStartMode.detached);
    } else if (Platform.isLinux) {
      final dir = FileSystemEntity.isDirectorySync(path) ? path : p.dirname(path);
      await Process.start('xdg-open', [dir], mode: ProcessStartMode.detached);
    } else {
      return false;
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// Best-effort desktop notification (Linux notify-send, macOS osascript).
Future<void> desktopNotify(String title, String body) async {
  try {
    // `title` and `body` carry peer-supplied text (a device name, a file
    // name), so neither is interpolated into anything that gets interpreted.
    if (Platform.isLinux) {
      // `--` so a name beginning with '-' is not read as an option.
      await Process.run('notify-send', ['-a', 'SUDOSEND', '-i', 'sudosend', '--', title, body]);
    } else if (Platform.isMacOS) {
      // The text is passed as arguments and read from `argv` inside the
      // script, instead of being escaped into the script source.
      await Process.run('osascript', [
        '-e',
        'on run argv\ndisplay notification (item 1 of argv) with title (item 2 of argv)\nend run',
        body,
        title,
      ]);
    }
  } catch (_) {}
}

/// Keeps one app instance per user on desktop. A second launch (e.g. from
/// "Send to → SUDOSEND" or "Open with") hands its file arguments to the
/// running instance over a loopback socket and exits.
class SingleInstance {
  static const int port = 47834;
  static const String _hello = 'SUDOSEND-INSTANCE/1';

  /// A shared secret written to an owner-only file next to the app's own
  /// data. Loopback TCP is reachable by *any* local process (and by every
  /// user on a shared Linux box), so without this anything on the machine
  /// could push file paths into the user's outbox — the app would show
  /// "3 files ready" for files the user never chose.
  static Future<File> _tokenFile() async {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    return File(p.join(dir.path, 'instance.token'));
  }

  static Future<String?> _readToken() async {
    try {
      final f = await _tokenFile();
      if (!await f.exists()) return null;
      final t = (await f.readAsString()).trim();
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _writeToken() async {
    try {
      final rng = Random.secure();
      final token = base64Url.encode(List<int>.generate(32, (_) => rng.nextInt(256)));
      final f = await _tokenFile();
      await f.writeAsString(token, flush: true);
      if (Platform.isLinux || Platform.isMacOS) {
        try {
          await Process.run('chmod', ['600', f.path]);
        } catch (_) {}
      }
      return token;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> handOff(List<String> args) async {
    final token = await _readToken();
    if (token == null) return false;
    Socket? socket;
    try {
      socket = await Socket.connect(InternetAddress.loopbackIPv4, port, timeout: const Duration(milliseconds: 400));
      final greeting = await utf8.decoder
          .bind(socket)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(milliseconds: 600));
      if (greeting != _hello) return false;
      final absolute = [for (final a in args) File(a).absolute.path];
      socket.writeln(jsonEncode({'token': token, 'args': absolute}));
      await socket.flush();
      return true;
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  static Future<void> listen(void Function(List<String> args) onArgs) async {
    final token = await _writeToken();
    try {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
      server.listen((client) {
        client.writeln(_hello);
        utf8.decoder.bind(client).transform(const LineSplitter()).first.timeout(const Duration(seconds: 3)).then(
          (line) {
            // Parsing runs inside its own guard: an exception thrown in a
            // `then` callback is not caught by that call's onError, so a
            // malformed line used to escape as an unhandled error.
            try {
              final m = jsonDecode(line);
              if (m is! Map<String, dynamic>) return;
              if (token == null || m['token'] != token) return;
              final raw = m['args'];
              if (raw is! List) return;
              final paths = <String>[];
              for (final a in raw) {
                if (a is! String) continue;
                // Only hand on paths that exist, so a hand-off cannot make
                // the UI list something that is not there.
                if (File(a).existsSync() || Directory(a).existsSync()) paths.add(a);
              }
              if (paths.isNotEmpty) onArgs(paths);
            } catch (_) {}
          },
          onError: (Object _) {},
        ).whenComplete(client.destroy);
      }, onError: (Object _) {});
    } catch (_) {
      // Port taken by something else: run without single-instance support.
    }
  }
}

/// "Find my device" on desktop: repeats a system alert sound until stopped.
class DesktopRinger {
  Timer? _timer;

  bool get ringing => _timer != null;

  void start({Duration duration = const Duration(seconds: 45)}) {
    stop();
    var elapsed = 0;
    _timer = Timer.periodic(const Duration(milliseconds: 1500), (t) {
      elapsed += 1500;
      if (elapsed > duration.inMilliseconds) {
        stop();
        return;
      }
      unawaited(_beep());
    });
    unawaited(_beep());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  static Future<void> _beep() async {
    try {
      if (Platform.isLinux) {
        const sounds = [
          '/usr/share/sounds/freedesktop/stereo/alarm-clock-elapsed.oga',
          '/usr/share/sounds/freedesktop/stereo/phone-incoming-call.oga',
          '/usr/share/sounds/freedesktop/stereo/bell.oga',
        ];
        for (final s in sounds) {
          if (File(s).existsSync()) {
            final r = await Process.run('paplay', [s]).catchError((Object _) => ProcessResult(0, 1, '', ''));
            if (r.exitCode == 0) return;
            final r2 = await Process.run('pw-play', [s]).catchError((Object _) => ProcessResult(0, 1, '', ''));
            if (r2.exitCode == 0) return;
          }
        }
        stdout.write('\x07');
      } else if (Platform.isWindows) {
        await Process.run('powershell', ['-NoProfile', '-Command', '[System.Media.SystemSounds]::Hand.Play()']);
      } else if (Platform.isMacOS) {
        await Process.run('afplay', ['/System/Library/Sounds/Glass.aiff']);
      }
    } catch (_) {}
  }
}

/// Home folder of the current user (desktop).
String homeDir() =>
    Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? Directory.current.path;
