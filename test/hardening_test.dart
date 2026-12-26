import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:wraith_core/disk.dart';
import 'package:wraith_core/inspect.dart';
import 'package:wraith_core/metadata.dart';
import 'package:wraith_core/util.dart';

void main() {
  group('disk space', () {
    test('a mount point containing a space still reports free space', () async {
      // Counting df's columns from the end broke on "/media/seif/My Drive",
      // and diskSpace returning null reads as "unknown", which the storage
      // guard treats as "fits" — the whole protection switched itself off.
      final dir = await Directory.systemTemp.createTemp('sudosend has spaces');
      try {
        final space = await diskSpace(dir.path);
        expect(space, isNotNull, reason: 'df output must still parse');
        expect(space!.$1, greaterThan(0), reason: 'free bytes');
        expect(space.$2, greaterThan(0), reason: 'total bytes');
        expect(space.$1, lessThanOrEqualTo(space.$2));
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('a path starting with a dash is not read as an option', () async {
      final parent = await Directory.systemTemp.createTemp('sudosend');
      final dir = await Directory('${parent.path}/-weird').create();
      try {
        expect(await diskSpace(dir.path), isNotNull);
      } finally {
        await parent.delete(recursive: true);
      }
    });
  });

  group('uniqueFile', () {
    test('two concurrent callers never get the same path', () async {
      final dir = await Directory.systemTemp.createTemp('sudosend');
      try {
        final a = await uniqueFile(dir, 'report.pdf');
        final b = await uniqueFile(dir, 'report.pdf');
        expect(a.path, isNot(b.path),
            reason: 'the second caller must not be handed a name already reserved');
        releaseReservation(a.path);
        releaseReservation(b.path);
        // Released names become available again.
        final c = await uniqueFile(dir, 'report.pdf');
        expect(c.path, a.path);
        releaseReservation(c.path);
      } finally {
        await dir.delete(recursive: true);
      }
    });
  });

  group('metadata parsers do not throw on hostile input', () {
    test('a short APP1 that spells Exif does not abort the scrub', () {
      // len = 2..7 followed by the Exif magic used to produce a slice with
      // end < start; the RangeError was caught by the caller as "send the
      // original", so the photo went out with its GPS.
      for (var len = 2; len < 8; len++) {
        final b = Uint8List.fromList([
          0xFF, 0xD8,
          0xFF, 0xE1, 0x00, len,
          ...'Exif\u0000\u0000'.codeUnits,
          0xFF, 0xD9,
        ]);
        expect(() => scrubMetadata(b, MetadataMode.all), returnsNormally, reason: 'len=$len');
        expect(() => inspectBytes(b), returnsNormally, reason: 'len=$len');
      }
    });

    test('a PDF marker past the first 512 KB is still found', () async {
      // The scan used to cover the first 512 KB and the last 128 KB only, so
      // padding a file past that and putting /OpenAction in the gap produced
      // no flags at all — and "no flags" reads as "this file is inert".
      final dir = await Directory.systemTemp.createTemp('sudosend_pdf_');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/padded.pdf');
      final pad = List<int>.filled(700 * 1024, 0x20); // 700 KB of spaces
      await f.writeAsBytes([
        ...'%PDF-1.7\n'.codeUnits,
        ...pad,
        ...'/OpenAction << /S /JavaScript /JS (app.alert(1)) >>\n'.codeUnits,
        ...pad,
        ...'trailer\n'.codeUnits,
      ]);
      final m = await inspectFile(f.path);
      expect(m['javascript'], 'yes', reason: 'marker in the middle of the file must be found');
      expect(m['autoAction'], 'yes');
      expect(m['scanned'], 'whole file');
    });

    test('a field flood is capped instead of producing thousands of rows', () {
      // ~5000 one-byte COM segments.
      final b = <int>[0xFF, 0xD8];
      for (var i = 0; i < 5000; i++) {
        b.addAll([0xFF, 0xFE, 0x00, 0x03, 0x41]);
      }
      b.addAll([0xFF, 0xD9]);
      final meta = inspectBytes(Uint8List.fromList(b));
      expect(meta.fields.length, lessThanOrEqualTo(FileMetadata.maxFields));
    });
  });
}
