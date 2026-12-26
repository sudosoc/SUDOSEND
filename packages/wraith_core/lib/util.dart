import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'models.dart';

/// Inflates raw-deflate [data], refusing to produce more than [maxOut] bytes.
///
/// Every inflate in this project goes through here: a declared output size
/// comes from the sender and says nothing about what the stream really
/// produces, so an unbounded inflate is a remote out-of-memory primitive.
Uint8List inflateBounded(Uint8List data, int maxOut) => _inflate(ZLibDecoder(raw: true), data, maxOut);

/// The same, for a gzip stream.
Uint8List inflateGzipBounded(Uint8List data, int maxOut) => _inflate(gzip.decoder, data, maxOut);

Uint8List _inflate(Converter<List<int>, List<int>> decoder, Uint8List data, int maxOut) {
  final sink = _BoundedSink(maxOut);
  final conv = decoder.startChunkedConversion(sink);
  try {
    for (var o = 0; o < data.length; o += 8192) {
      conv.add(Uint8List.sublistView(data, o, min(o + 8192, data.length)));
    }
  } finally {
    // Always hand the native inflater back, including when the cap above
    // aborted the loop part-way through.
    try {
      conv.close();
    } catch (_) {}
  }
  return sink.takeBytes();
}

/// Collects inflated bytes but refuses to hold more than [max].
class _BoundedSink implements Sink<List<int>> {
  _BoundedSink(this.max);
  final int max;
  final BytesBuilder _b = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (_b.length + data.length > max) throw const WraithException('Compressed data expands too much');
    _b.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _b.takeBytes();
}

/// The values [platformName] can return, plus 'unknown'. Anything arriving
/// from the network that is not one of these is treated as 'unknown'.
const Set<String> kKnownPlatforms = {'android', 'ios', 'linux', 'macos', 'windows', 'unknown'};

String platformName() {
  if (Platform.isAndroid) return 'android';
  if (Platform.isWindows) return 'windows';
  if (Platform.isLinux) return 'linux';
  if (Platform.isMacOS) return 'macos';
  if (Platform.isIOS) return 'ios';
  return 'unknown';
}

/// Characters that change how following text is *rendered* without being
/// visible themselves: bidi overrides and embeddings, isolates, the bidi
/// marks, and the zero-width/BOM set. A name carrying one of these reads in
/// every file manager and dialog as something other than what it is —
/// "invoice\u202Egnp.exe" renders as "invoiceexe.png" — so they are stripped
/// from anything peer-supplied before it is stored or displayed.
final RegExp _invisible = RegExp(r'[\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]');

String sanitizeDeviceName(String input) {
  final cleaned =
      input.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '').replaceAll(_invisible, '').replaceAll(RegExp(r'[/\\]'), '_').trim();
  if (cleaned.isEmpty) return 'Unknown device';
  return cleaned.length > 40 ? cleaned.substring(0, 40) : cleaned;
}

const _windowsReserved = {
  'CON', 'PRN', 'AUX', 'NUL', //
  'CONIN\$', 'CONOUT\$',
  'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
  'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
};

/// Turns an untrusted, peer-supplied file name into a safe basename.
/// Blocks path traversal (../), absolute paths, control characters,
/// characters Windows rejects, and reserved device names.
String sanitizeFileName(String input) {
  var name = input.replaceAll('\\', '/').split('/').last;
  name = name.replaceAll(RegExp(r'[\x00-\x1F\x7F<>:"|?*]'), '_');
  name = name.replaceAll(_invisible, '');
  name = name.replaceAll(RegExp(r'^[. ]+'), '');
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty) name = 'file';
  name = _capBytes(name, 180);
  // Truncation can leave a trailing dot or uncover a reserved stem, so both
  // checks run again afterwards rather than only before.
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty) name = 'file';
  final stem = name.split('.').first.toUpperCase();
  if (_windowsReserved.contains(stem)) name = '_$name';
  return name;
}

/// Shortens [name] so its UTF-8 encoding fits in [maxBytes], keeping the
/// extension and never splitting a character.
///
/// The cap used to count UTF-16 code units, which is the wrong unit: ext4,
/// APFS and most Android volumes cap a name at 255 *bytes*, so 200 characters
/// of Arabic (~400 bytes) or emoji (~800) failed with ENAMETOOLONG at the
/// final write — after the whole file had crossed the network. The budget is
/// below 255 to leave room for the `.<fp8>-<size>.sudosend-part` decoration
/// the receiver adds while a transfer is in flight.
String _capBytes(String name, int maxBytes) {
  if (utf8.encode(name).length <= maxBytes) return name;
  final ext = p.extension(name);
  final keep = utf8.encode(ext).length < 20 ? ext : '';
  final budget = maxBytes - utf8.encode(keep).length;
  final stem = name.substring(0, name.length - ext.length);
  final out = StringBuffer();
  var used = 0;
  for (final rune in stem.runes) {
    final ch = String.fromCharCode(rune);
    final size = utf8.encode(ch).length;
    if (used + size > budget) break;
    out.write(ch);
    used += size;
  }
  final stemOut = out.isEmpty ? 'file' : out.toString();
  return '$stemOut$keep';
}

/// Splits an untrusted relative path ("Album/2026/a.jpg") into safe segments.
/// Every segment goes through [sanitizeFileName], so "..", absolute paths and
/// drive letters can never escape the receive folder. Depth is capped at 16.
List<String> sanitizeRelativePath(String input) {
  final raw = input.replaceAll('\\', '/').split('/').where((s) => s.isNotEmpty && s != '.' && s != '..');
  final segments = [for (final s in raw) sanitizeFileName(s)];
  if (segments.isEmpty) return const ['file'];
  if (segments.length > 16) {
    return [...segments.take(15), segments.last];
  }
  return segments;
}

/// Returns a file in [dir] named [name] that does not exist yet:
/// photo.jpg → photo (1).jpg → photo (2).jpg …
/// Destination paths handed out by [uniqueFile] and not yet written.
///
/// `exists()` followed by a `rename()` is a time-of-check/time-of-use gap: the
/// engine accepts up to 8 concurrent sessions, so two senders delivering
/// `report.pdf` into the same folder both resolved the same free name and the
/// second rename silently replaced the first — and the first file had already
/// been verified, recorded and indexed, so the Files tab showed an entry whose
/// bytes were now a different file with a different hash.
final Set<String> _reservedPaths = {};

/// Picks a free name in [dir] for [name], reserving it against concurrent
/// callers until [releaseReservation] is called for the returned path.
Future<File> uniqueFile(Directory dir, String name) async {
  final stem = p.basenameWithoutExtension(name);
  final ext = p.extension(name);
  var candidate = File(p.join(dir.path, name));
  var i = 1;
  while (await candidate.exists() || _reservedPaths.contains(candidate.path)) {
    candidate = File(p.join(dir.path, '$stem ($i)$ext'));
    i++;
    // A sender may offer up to 100 000 files; without a ceiling this is a
    // stat per collision and quadratic over a folder of same-named files.
    if (i > 10000) {
      candidate = File(p.join(dir.path, '$stem (${DateTime.now().microsecondsSinceEpoch})$ext'));
      break;
    }
  }
  _reservedPaths.add(candidate.path);
  return candidate;
}

/// Releases a reservation made by [uniqueFile], once the file is in place (or
/// the transfer that wanted it has failed).
void releaseReservation(String path) => _reservedPaths.remove(path);

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

String formatBytes(num bytes) {
  if (bytes < 1024) return '${bytes.toInt()} B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var i = 0;
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024;
    i++;
  }
  return '${value.toStringAsFixed(value >= 100 ? 0 : 1)} ${units[i]}';
}

String formatSpeed(double bytesPerSecond) => '${formatBytes(max(0, bytesPerSecond))}/s';

/// A1B2C3D4E5F6… → A1B2 C3D4 E5F6 …
String groupFingerprint(String fp, {int groups = 8}) {
  final parts = <String>[];
  for (var i = 0; i + 4 <= fp.length && parts.length < groups; i += 4) {
    parts.add(fp.substring(i, i + 4));
  }
  return parts.join(' ');
}

String formatSas(String sas) =>
    sas.length == 6 ? '${sas.substring(0, 3)} ${sas.substring(3)}' : sas;
