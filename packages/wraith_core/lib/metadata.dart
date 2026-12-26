// Photo metadata scrubbing before sending.
//
// JPEG
//   location: empties the EXIF GPS directory in place (entries and values are
//             zeroed, the directory count set to 0) and drops XMP / IPTC,
//             which can carry location too. Date, camera and orientation stay.
//   all:      drops every APP1 (EXIF, XMP), APP13 (IPTC), comments and other
//             application segments, then writes a tiny new EXIF block that
//             holds only the orientation, so photos are not shown sideways.
//             JFIF (APP0), the ICC colour profile (APP2) and Adobe (APP14)
//             are kept: they describe how to show the image, not who took it.
// PNG
//   drops eXIf and iTXt (XMP) chunks; "all" also drops tEXt, zTXt and tIME.
//
// The image data itself is never touched: only header segments change.
// Anything that does not parse cleanly is left exactly as it was.

import 'dart:typed_data';

enum MetadataMode { off, location, all }

MetadataMode metadataModeFrom(String? s) => switch (s) {
      'off' => MetadataMode.off,
      'all' => MetadataMode.all,
      _ => MetadataMode.location,
    };

/// Extensions handled by the ISO base media container path below: iPhone and
/// modern Android photos, and video.
const Set<String> _isoExtensions = {
  'heic', 'heif', 'hif', 'avif', 'mp4', 'm4v', 'mov', 'qt', '3gp', '3g2',
};

bool canScrub(String name) {
  final n = name.toLowerCase();
  if (n.endsWith('.jpg') || n.endsWith('.jpeg') || n.endsWith('.jfif') || n.endsWith('.png')) return true;
  final dot = n.lastIndexOf('.');
  return dot >= 0 && _isoExtensions.contains(n.substring(dot + 1));
}

/// Returns cleaned bytes, or null when nothing needed to change (or the file
/// is not a container this code understands).
Uint8List? scrubMetadata(Uint8List bytes, MetadataMode mode) {
  if (mode == MetadataMode.off) return null;
  if (bytes.length > 3 && bytes[0] == 0xFF && bytes[1] == 0xD8) return _jpeg(bytes, mode == MetadataMode.all);
  if (bytes.length > 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
    return _png(bytes, mode == MetadataMode.all);
  }
  if (_isIso(bytes)) return _iso(bytes, mode == MetadataMode.all);
  return null;
}

// ──────────────── ISO base media format (HEIC/AVIF/MP4/MOV) ────────────────
//
// Every photo an iPhone takes is HEIC and every video is MP4/MOV, and both
// carry the shooting location — the Metadata Explorer in this same package
// reads it out of them. Scrubbing used to cover JPEG and PNG only, so the
// formats most people actually send went out untouched.
//
// Everything here is **length-preserving**: a box is neutralised by renaming
// it to `free` (a skip box every reader ignores) and zeroing its payload,
// and GPS values inside an Exif item are overwritten in place. MP4 sample
// tables hold absolute byte offsets into the file, so removing bytes would
// corrupt playback; keeping the length means nothing else has to move.

bool _isIso(Uint8List d) =>
    d.length > 12 && d[4] == 0x66 && d[5] == 0x74 && d[6] == 0x79 && d[7] == 0x70; // 'ftyp'

/// Box types that hold a location and nothing else.
const Set<String> _locationBoxes = {'\u00A9xyz', 'loci', 'gps ', 'gpsd', '\u00A9gps'};

/// Boxes worth descending into when looking for metadata.
const Set<String> _isoContainers = {'moov', 'udta', 'meta', 'ilst', 'trak', 'mdia', 'minf'};

Uint8List? _iso(Uint8List bytes, bool all) {
  final out = Uint8List.fromList(bytes);
  var changed = false;

  void neutralise(int boxAt, int boxEnd) {
    // 'free'
    out[boxAt + 4] = 0x66;
    out[boxAt + 5] = 0x72;
    out[boxAt + 6] = 0x65;
    out[boxAt + 7] = 0x65;
    for (var k = boxAt + 8; k < boxEnd && k < out.length; k++) {
      out[k] = 0;
    }
    changed = true;
  }

  void walk(int from, int to, int depth) {
    if (depth > 6) return;
    var at = from;
    var guard = 0;
    while (at + 8 <= to && guard++ < 4096) {
      var size = (out[at] << 24) | (out[at + 1] << 16) | (out[at + 2] << 8) | out[at + 3];
      var header = 8;
      if (size == 1) {
        // 64-bit size; only the low 32 bits can matter for a real file.
        if (at + 16 > to) return;
        final hi = (out[at + 8] << 24) | (out[at + 9] << 16) | (out[at + 10] << 8) | out[at + 11];
        if (hi != 0) return;
        size = (out[at + 12] << 24) | (out[at + 13] << 16) | (out[at + 14] << 8) | out[at + 15];
        header = 16;
      } else if (size == 0) {
        size = to - at; // to end of container
      }
      if (size < header || at + size > to) return;
      final type = String.fromCharCodes(out.sublist(at + 4, at + 8));
      final end = at + size;

      if (_locationBoxes.contains(type)) {
        neutralise(at, end);
      } else if (all && (type == 'udta' || type == 'meta') && depth > 0) {
        // "All metadata" also drops titles, keywords, maker notes and the
        // rest of the user-data block.
        neutralise(at, end);
      } else if (type == 'meta') {
        // A FullBox: four bytes of version/flags before its children.
        _exifInMeta(out, at + header + 4, end, all, () => changed = true);
        walk(at + header + 4, end, depth + 1);
      } else if (_isoContainers.contains(type)) {
        walk(at + header, end, depth + 1);
      }
      at = end;
    }
  }

  walk(0, out.length, 0);
  return changed ? out : null;
}

/// Finds the Exif item inside a `meta` box and empties its GPS directory.
///
/// HEIC and AVIF keep Exif as an *item*: `iinf` names it, `iloc` says where
/// its bytes live (usually in `mdat`). The payload starts with a four-byte
/// offset to the TIFF header, after which it is an ordinary TIFF — so the
/// same GPS zeroing used for JPEG works on it, in place.
void _exifInMeta(Uint8List d, int from, int to, bool all, void Function() onChanged) {
  int? exifItemId;
  final extents = <int, (int, int)>{}; // itemId → (offset, length)

  var at = from;
  var guard = 0;
  while (at + 8 <= to && guard++ < 512) {
    final size = (d[at] << 24) | (d[at + 1] << 16) | (d[at + 2] << 8) | d[at + 3];
    if (size < 8 || at + size > to) return;
    final type = String.fromCharCodes(d.sublist(at + 4, at + 8));
    if (type == 'iinf') exifItemId = _exifItemId(d, at + 8, at + size);
    if (type == 'iloc') _parseIloc(d, at + 8, at + size, extents);
    at += size;
  }

  final id = exifItemId;
  if (id == null) return;
  final where = extents[id];
  if (where == null) return;
  final (offset, length) = where;
  if (offset < 4 || length < 12 || offset + length > d.length) return;

  // Skip the 4-byte "offset to TIFF header" prefix, plus whatever it says.
  final skip = (d[offset] << 24) | (d[offset + 1] << 16) | (d[offset + 2] << 8) | d[offset + 3];
  final tiffAt = offset + 4 + skip;
  if (skip < 0 || tiffAt + 8 > offset + length) return;
  final tiff = Uint8List.sublistView(d, tiffAt, offset + length);
  final t = _Tiff.parse(tiff);
  if (t == null) return;
  if (t.scrubGps()) onChanged();
  if (all) {
    // Everything except the TIFF header and IFD0's orientation entry is of no
    // use to the receiver; the directory itself is left structurally valid.
    if (t.dropAllButOrientation()) onChanged();
  }
}

/// The item id whose type is `Exif`, from an `iinf` box.
int? _exifItemId(Uint8List d, int from, int to) {
  // iinf is a FullBox: version/flags, then a count, then `infe` entries.
  if (from + 4 > to) return null;
  final version = d[from];
  var at = from + 4 + (version == 0 ? 2 : 4);
  var guard = 0;
  while (at + 8 <= to && guard++ < 512) {
    final size = (d[at] << 24) | (d[at + 1] << 16) | (d[at + 2] << 8) | d[at + 3];
    if (size < 8 || at + size > to) return null;
    final type = String.fromCharCodes(d.sublist(at + 4, at + 8));
    if (type == 'infe' && at + 16 <= to) {
      final v = d[at + 8];
      if (v >= 2) {
        final idAt = at + 12;
        final itemId = v == 2
            ? (d[idAt] << 8) | d[idAt + 1]
            : (d[idAt] << 24) | (d[idAt + 1] << 16) | (d[idAt + 2] << 8) | d[idAt + 3];
        final typeAt = idAt + (v == 2 ? 4 : 6);
        if (typeAt + 4 <= at + size) {
          final itemType = String.fromCharCodes(d.sublist(typeAt, typeAt + 4));
          if (itemType == 'Exif') return itemId;
        }
      }
    }
    at += size;
  }
  return null;
}

/// Reads item offsets and lengths out of an `iloc` box (versions 0 and 1).
void _parseIloc(Uint8List d, int from, int to, Map<int, (int, int)> out) {
  if (from + 8 > to) return;
  final version = d[from];
  if (version > 1) return; // version 2 uses 32-bit ids; rare in practice
  var at = from + 4;
  final sizes = d[at];
  final baseAndIndex = d[at + 1];
  final offsetSize = sizes >> 4;
  final lengthSize = sizes & 0x0F;
  final baseOffsetSize = baseAndIndex >> 4;
  at += 2;
  if (at + 2 > to) return;
  final count = (d[at] << 8) | d[at + 1];
  at += 2;

  int read(int n) {
    var v = 0;
    for (var i = 0; i < n; i++) {
      v = (v << 8) | d[at + i];
    }
    at += n;
    return v;
  }

  for (var i = 0; i < count && at + 2 <= to; i++) {
    final itemId = (d[at] << 8) | d[at + 1];
    at += 2;
    if (version == 1) at += 2; // construction_method
    at += 2; // data_reference_index
    if (at + baseOffsetSize + 2 > to) return;
    final baseOffset = baseOffsetSize == 0 ? 0 : read(baseOffsetSize);
    final extentCount = (d[at] << 8) | d[at + 1];
    at += 2;
    for (var e = 0; e < extentCount; e++) {
      if (at + offsetSize + lengthSize > to) return;
      final offset = offsetSize == 0 ? 0 : read(offsetSize);
      final length = lengthSize == 0 ? 0 : read(lengthSize);
      if (e == 0) out[itemId] = (baseOffset + offset, length);
    }
  }
}

// ─────────────────────────── JPEG ───────────────────────────

const _exifHeader = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00]; // "Exif\0\0"

bool _startsWith(Uint8List d, int at, List<int> prefix) {
  if (at + prefix.length > d.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (d[at + i] != prefix[i]) return false;
  }
  return true;
}

Uint8List? _jpeg(Uint8List b, bool all) {
  final segments = <Uint8List>[];
  var changed = false;
  int? orientation;
  var insertAt = 0; // index in [segments] for a new EXIF block (after APP0)
  var i = 2;
  Uint8List? tail;
  while (i < b.length) {
    if (b[i] != 0xFF) return null; // not where a marker should be: leave the file alone
    if (i + 1 >= b.length) return null;
    final marker = b[i + 1];
    if (marker == 0xFF) {
      i++; // fill byte
      continue;
    }
    if (marker == 0xDA || marker == 0xD9) {
      tail = Uint8List.sublistView(b, i); // scan data and the rest: copied verbatim
      break;
    }
    if ((marker >= 0xD0 && marker <= 0xD7) || marker == 0x01) {
      segments.add(Uint8List.sublistView(b, i, i + 2));
      i += 2;
      continue;
    }
    if (i + 4 > b.length) return null;
    final len = (b[i + 2] << 8) | b[i + 3];
    if (len < 2 || i + 2 + len > b.length) return null;
    final seg = Uint8List.sublistView(b, i, i + 2 + len);
    final payloadAt = i + 4;
    var keep = true;
    if (marker == 0xE1) {
      // `len >= 8` before the slice: a segment declaring a length of 2 to 7
      // whose following bytes happen to spell "Exif\0\0" gave a sublistView
      // with end < start, a RangeError, and — because the caller treats any
      // failure as "send the original" — a photo going out with its GPS
      // intact while the UI said metadata removal was on.
      if (len >= 8 && _startsWith(b, payloadAt, _exifHeader)) {
        final tiff = Uint8List.fromList(Uint8List.sublistView(b, payloadAt + 6, i + 2 + len));
        if (all) {
          orientation ??= _Tiff.parse(tiff)?.orientation();
          keep = false;
        } else {
          final t = _Tiff.parse(tiff);
          if (t != null && t.scrubGps()) {
            final copy = Uint8List.fromList(seg);
            copy.setRange(10, 10 + tiff.length, tiff);
            segments.add(copy);
            changed = true;
            i += 2 + len;
            continue;
          }
        }
      } else {
        keep = false; // XMP and other APP1 payloads
      }
    } else if (marker == 0xED) {
      keep = false; // IPTC / Photoshop
    } else if (all && (marker == 0xFE || (marker >= 0xE3 && marker <= 0xEF && marker != 0xEE))) {
      keep = false; // comments, maker/vendor blocks
    }
    if (keep) {
      segments.add(seg);
      if (marker == 0xE0 && segments.length == 1) insertAt = 1;
    } else {
      changed = true;
    }
    i += 2 + len;
  }
  if (tail == null) return null; // no image data found
  if (all && orientation != null && orientation >= 2 && orientation <= 8) {
    segments.insert(insertAt, _orientationExif(orientation));
  }
  if (!changed) return null;
  final out = BytesBuilder(copy: false)..add(const [0xFF, 0xD8]);
  for (final s in segments) {
    out.add(s);
  }
  out.add(tail);
  return out.takeBytes();
}

/// APP1 segment with a minimal big-endian EXIF holding only Orientation.
Uint8List _orientationExif(int orientation) {
  final d = BytesBuilder();
  const payloadLen = 6 + 8 + 2 + 12 + 4;
  d.add([0xFF, 0xE1, ((payloadLen + 2) >> 8) & 0xFF, (payloadLen + 2) & 0xFF]);
  d.add(_exifHeader);
  d.add([0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08]); // "MM", 42, IFD0 at 8
  d.add([0x00, 0x01]); // one entry
  d.add([0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, orientation, 0x00, 0x00]);
  d.add([0x00, 0x00, 0x00, 0x00]); // no next IFD
  return d.takeBytes();
}

class _Tiff {
  _Tiff(this.d, this.le, this.ifd0);
  final Uint8List d;
  final bool le;
  final int ifd0;

  static _Tiff? parse(Uint8List d) {
    if (d.length < 8) return null;
    final bool le;
    if (d[0] == 0x49 && d[1] == 0x49) {
      le = true;
    } else if (d[0] == 0x4D && d[1] == 0x4D) {
      le = false;
    } else {
      return null;
    }
    final t = _Tiff(d, le, 0);
    if (t.u16(2) != 42) return null;
    final ifd0 = t.u32(4);
    if (ifd0 < 8 || ifd0 + 2 > d.length) return null;
    return _Tiff(d, le, ifd0);
  }

  int u16(int o) => le ? d[o] | (d[o + 1] << 8) : (d[o] << 8) | d[o + 1];
  int u32(int o) => le
      ? d[o] | (d[o + 1] << 8) | (d[o + 2] << 16) | (d[o + 3] << 24)
      : (d[o] << 24) | (d[o + 1] << 16) | (d[o + 2] << 8) | d[o + 3];

  void zero(int from, int to) {
    for (var k = from; k < to && k < d.length; k++) {
      d[k] = 0;
    }
  }

  /// Offsets of the 12-byte entries of the directory at [ifd], bounds-checked.
  Iterable<int> entries(int ifd) sync* {
    if (ifd + 2 > d.length) return;
    final n = u16(ifd);
    for (var k = 0; k < n; k++) {
      final e = ifd + 2 + 12 * k;
      if (e + 12 > d.length) return;
      yield e;
    }
  }

  int? orientation() {
    for (final e in entries(ifd0)) {
      if (u16(e) == 0x0112) return u16(e + 8);
    }
    return null;
  }

  static int _typeSize(int type) => switch (type) {
        3 || 8 => 2,
        4 || 9 || 11 => 4,
        5 || 10 || 12 => 8,
        _ => 1,
      };

  /// Empties the GPS directory. Returns true if there was one.
  bool scrubGps() {
    for (final e in entries(ifd0)) {
      if (u16(e) != 0x8825) continue;
      final gps = u32(e + 8);
      if (gps < 8 || gps + 2 > d.length) return false;
      for (final g in entries(gps).toList()) {
        final size = _typeSize(u16(g + 2)) * u32(g + 4);
        if (size > 4) {
          final at = u32(g + 8);
          if (at >= 8 && at < d.length) zero(at, at + size);
        }
        zero(g, g + 12);
      }
      zero(gps, gps + 2); // directory count = 0, and the next-IFD link right after reads 0
      return true;
    }
    return false;
  }

  /// Empties every IFD0 entry except the orientation, and the whole Exif
  /// sub-directory, in place. Used for "remove all metadata" on an Exif item
  /// inside a HEIC/AVIF file, where the block cannot be dropped outright the
  /// way a JPEG APP1 segment can — the item's length is recorded elsewhere.
  void _setU16(int o, int v) {
    if (o + 2 > d.length) return;
    if (le) {
      d[o] = v & 0xFF;
      d[o + 1] = (v >> 8) & 0xFF;
    } else {
      d[o] = (v >> 8) & 0xFF;
      d[o + 1] = v & 0xFF;
    }
  }

  bool dropAllButOrientation() {
    var touched = false;
    // Kept entries are moved to the front and the directory count reduced, so
    // what is left is a valid (tiny) IFD rather than a list padded with
    // all-zero entries.
    final keep = <int>[];
    for (final e in entries(ifd0)) {
      if (u16(e) == 0x0112) keep.add(e);
    }
    for (final e in entries(ifd0).toList()) {
      final tag = u16(e);
      if (tag == 0x0112) continue; // orientation stays, so photos show upright
      // A sub-directory (Exif, GPS, Interoperability) is emptied through its
      // own pointer before the pointing entry goes.
      if (tag == 0x8769 || tag == 0x8825 || tag == 0xA005) {
        final sub = u32(e + 8);
        if (sub >= 8 && sub + 2 <= d.length) {
          for (final s in entries(sub).toList()) {
            final size = _typeSize(u16(s + 2)) * u32(s + 4);
            if (size > 4) {
              final at = u32(s + 8);
              if (at >= 8 && at < d.length) zero(at, at + size);
            }
            zero(s, s + 12);
          }
          zero(sub, sub + 2);
        }
      } else {
        final size = _typeSize(u16(e + 2)) * u32(e + 4);
        if (size > 4) {
          final at = u32(e + 8);
          if (at >= 8 && at < d.length) zero(at, at + size);
        }
      }
      zero(e, e + 12);
      touched = true;
    }
    if (touched) {
      // Re-lay the kept entries at the top of the directory and shorten it.
      final saved = [for (final k in keep) Uint8List.fromList(d.sublist(k, k + 12))];
      for (var i = 0; i < saved.length; i++) {
        final dest = ifd0 + 2 + 12 * i;
        if (dest + 12 > d.length) break;
        d.setRange(dest, dest + 12, saved[i]);
      }
      for (var i = saved.length; i < (u16(ifd0)); i++) {
        final dest = ifd0 + 2 + 12 * i;
        if (dest + 12 > d.length) break;
        zero(dest, dest + 12);
      }
      _setU16(ifd0, saved.length);
    }
    return touched;
  }
}

// ─────────────────────────── PNG ───────────────────────────

Uint8List? _png(Uint8List b, bool all) {
  final out = BytesBuilder(copy: false)..add(Uint8List.sublistView(b, 0, 8));
  var changed = false;
  var i = 8;
  while (i + 12 <= b.length) {
    final len = (b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3];
    final end = i + 12 + len;
    if (len < 0 || end > b.length) return null;
    final type = String.fromCharCodes(b, i + 4, i + 8);
    final drop = type == 'eXIf' || type == 'iTXt' || (all && (type == 'tEXt' || type == 'zTXt' || type == 'tIME'));
    if (drop) {
      changed = true;
    } else {
      out.add(Uint8List.sublistView(b, i, end));
    }
    i = end;
    if (type == 'IEND') break;
  }
  if (i < b.length) out.add(Uint8List.sublistView(b, i));
  return changed ? out.takeBytes() : null;
}
