// Free / total space of the volume holding a path (desktop platforms).
// Android asks the OS through the app's native bridge instead.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _GetFreeNative = Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>);
typedef _GetFreeDart = int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>);

/// (free bytes available to this user, total bytes), or null if unknown.
Future<(int, int)?> diskSpace(String path) async {
  try {
    if (Platform.isWindows) return _windows(path);
    if (Platform.isLinux || Platform.isMacOS) return await _df(path);
  } catch (_) {}
  return null;
}

(int, int)? _windows(String path) {
  final k32 = DynamicLibrary.open('kernel32.dll');
  final fn = k32.lookupFunction<_GetFreeNative, _GetFreeDart>('GetDiskFreeSpaceExW');
  final p = path.toNativeUtf16();
  final avail = calloc<Uint64>();
  final total = calloc<Uint64>();
  final free = calloc<Uint64>();
  try {
    if (fn(p, avail, total, free) == 0) return null;
    return (avail.value, total.value);
  } finally {
    calloc.free(p);
    calloc.free(avail);
    calloc.free(total);
    calloc.free(free);
  }
}

Future<(int, int)?> _df(String path) async {
  // `--` so a receive directory whose name begins with '-' is not read as an
  // option, and `-P` for the single-line POSIX format.
  var r = await Process.run('df', ['-Pk', '--', path]);
  if (r.exitCode != 0) {
    // BSD/macOS df has no `--`; fall back without it.
    r = await Process.run('df', ['-Pk', path]);
    if (r.exitCode != 0) return null;
  }
  final lines = (r.stdout as String).trim().split('\n');
  if (lines.length < 2) return null;

  // POSIX output is:
  //   Filesystem 1024-blocks Used Available Capacity Mounted-on
  // Only the *first* field (the device) and the *last* (the mount point) can
  // contain spaces. Counting columns from the end therefore breaks on a mount
  // point like "/media/seif/My Drive": the fields shift, int.tryParse returns
  // null, diskSpace returns null — and a null reads as "unknown", which the
  // storage guard treats as "fits". A whole protection used to switch itself
  // off because of a space in a folder name.
  //
  // So the numbers are taken from the front instead: skip the device name,
  // which is everything up to the first all-digit field.
  final cols = lines.last.trim().split(RegExp(r'\s+'));
  if (cols.length < 6) return null;
  var i = 0;
  while (i < cols.length && int.tryParse(cols[i]) == null) {
    i++;
  }
  if (i + 2 >= cols.length) return null;
  final total = int.tryParse(cols[i]);
  final avail = int.tryParse(cols[i + 2]);
  if (total == null || avail == null) return null;
  return (avail * 1024, total * 1024);
}

/// Marks [path] as having come from the network, so the operating system's
/// own warnings still fire when the user opens it: Windows Mark-of-the-Web
/// (`:Zone.Identifier`, zone 3 = Internet) and the macOS quarantine
/// attribute, which is what makes Gatekeeper ask.
///
/// Lives here rather than in the app layer so the CLI applies it too — a file
/// received by `sudosend receive` used to land with no mark at all, so a
/// received `.exe` or `.dmg` ran with no SmartScreen or Gatekeeper prompt.
Future<void> markFromNetwork(String path) async {
  try {
    if (Platform.isWindows) {
      await File('$path:Zone.Identifier').writeAsString('[ZoneTransfer]\r\nZoneId=3\r\n');
    } else if (Platform.isMacOS) {
      final stamp = (DateTime.now().millisecondsSinceEpoch ~/ 1000).toRadixString(16);
      await Process.run('xattr', ['-w', 'com.apple.quarantine', '0081;$stamp;SUDOSEND;', path]);
    }
  } catch (_) {}
}
