// Folder sync — two-way, newest-wins, with an archive instead of data loss.
//
// Each side periodically asks the other for a manifest of its sync folder
// (relative path, size, modification time) and *pushes* the files it has
// that the other side lacks or holds an older copy of. Both sides doing this
// gives two-way sync. Received files keep the sender's modification time, so
// the next comparison sees them as equal and nothing ping-pongs.
//
// Before a file is overwritten, the previous version is moved to
// `.sudosend-archive/<timestamp>/` inside the sync folder. Deletions are not
// propagated (a mistaken delete must never wipe the other device).

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'models.dart';
import 'util.dart';

const String kSyncArchive = '.sudosend-archive';

class ManifestEntry {
  const ManifestEntry(this.path, this.size, this.mtime);
  final String path; // relative, '/' separators
  final int size;
  final int mtime; // ms since epoch

  Map<String, Object> toJson() => {'p': path, 's': size, 'm': mtime};
  static ManifestEntry fromJson(Map<String, dynamic> m) {
    final path = m['p'];
    final size = m['s'];
    final mtime = m['m'];
    // The manifest comes from the other device, so a wrong type here is a
    // protocol violation to report, not a raw TypeError to leak upwards.
    if (path is! String || size is! int || mtime is! int || size < 0) {
      throw const WraithException('Invalid manifest entry');
    }
    return ManifestEntry(path, size, mtime);
  }
}

bool _hidden(String segment) => segment.startsWith('.');

/// Lists every regular file under [root] (skipping hidden entries, partial
/// downloads and the archive). Capped at [limit] files.
Future<List<ManifestEntry>> buildManifest(Directory root, {int limit = 50000}) async {
  final out = <ManifestEntry>[];
  if (!await root.exists()) return out;
  await for (final e in root.list(recursive: true, followLinks: false)) {
    if (e is! File) continue;
    final rel = p.relative(e.path, from: root.path);
    final parts = p.split(rel);
    if (parts.any(_hidden)) continue;
    final stat = await e.stat();
    out.add(ManifestEntry(parts.join('/'), stat.size, stat.modified.millisecondsSinceEpoch));
    if (out.length >= limit) break;
  }
  return out;
}

/// Files this side should push: missing on the other side, or newer here.
/// Modification times within 2 s are treated as equal (FAT/exFAT precision).
List<ManifestEntry> planPush(List<ManifestEntry> local, List<ManifestEntry> remote) {
  final theirs = {for (final r in remote) r.path: r};
  return [
    for (final l in local)
      if (theirs[l.path] == null || l.mtime - theirs[l.path]!.mtime > 2000) l,
  ];
}

String encodeManifest(List<ManifestEntry> m) =>
    base64Encode(gzip.encode(utf8.encode(jsonEncode([for (final e in m) e.toJson()]))));

/// Largest manifest we will inflate. 50 000 entries of a long path are far
/// below this; the cap exists so a compressed bomb cannot be expanded.
const int _kMaxManifestBytes = 16 * 1024 * 1024;
const int _kMaxManifestEntries = 50000;

List<ManifestEntry> decodeManifest(String b64) {
  // Inflate through a bounded sink and stop the moment the output passes the
  // cap. Checking the size *after* a full `gzip.decode` was too late: a frame
  // of a few hundred kilobytes can expand to a gigabyte and take the app out
  // with it on every sync round.
  if (b64.length > 4 * 1024 * 1024) throw const WraithException('Manifest too large');
  final decoded = jsonDecode(utf8.decode(inflateGzipBounded(base64Decode(b64), _kMaxManifestBytes)));
  if (decoded is! List) throw const WraithException('Invalid manifest');
  if (decoded.length > _kMaxManifestEntries) throw const WraithException('Manifest too large');
  return [
    for (final e in decoded)
      if (e is Map<String, dynamic>) ManifestEntry.fromJson(e) else throw const WraithException('Invalid manifest'),
  ];
}

/// Moves an existing file into the archive before it is overwritten.
/// Where [existing] goes in the archive if it is replaced now.
String archivePathFor(Directory root, File existing) {
  final stamp = DateTime.now().toIso8601String().replaceAll(':', '-').split('.').first;
  final rel = p.relative(existing.path, from: root.path);
  return p.join(root.path, kSyncArchive, stamp, rel);
}

/// Moves an existing file into the archive before it is overwritten.
/// Returns where it went (null if there was nothing to archive).
Future<String?> archiveExisting(Directory root, File existing, {String? to}) async {
  if (!await existing.exists()) return null;
  final dest = File(to ?? archivePathFor(root, existing));
  await dest.parent.create(recursive: true);
  await existing.rename(dest.path);
  return dest.path;
}
