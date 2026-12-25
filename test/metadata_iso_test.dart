import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:wraith_core/metadata.dart';
import 'package:wraith_core/inspect.dart';

/// Big-endian box: [size][type][payload]
Uint8List box(String type, List<int> payload) {
  final size = 8 + payload.length;
  return Uint8List.fromList([
    (size >> 24) & 0xFF, (size >> 16) & 0xFF, (size >> 8) & 0xFF, size & 0xFF,
    ...type.codeUnits.map((c) => c & 0xFF),
    ...payload,
  ]);
}

void main() {
  test('canScrub now covers HEIC/AVIF and video', () {
    expect(canScrub('IMG_0001.HEIC'), isTrue);
    expect(canScrub('clip.mp4'), isTrue);
    expect(canScrub('clip.MOV'), isTrue);
    expect(canScrub('photo.avif'), isTrue);
    expect(canScrub('photo.jpg'), isTrue);
    expect(canScrub('notes.txt'), isFalse);
  });

  test('video location boxes are neutralised, length preserved, offsets intact', () {
    final xyz = box('\u00A9xyz', '+30.0444+031.2357/'.codeUnits);
    final loci = box('loci', [0, 0, 0, 0, 1, 2, 3, 4]);
    final name = box('\u00A9nam', 'My clip'.codeUnits);
    final udta = box('udta', [...xyz, ...loci, ...name]);
    final moov = box('moov', udta);
    final ftyp = box('ftyp', 'isom'.codeUnits);
    final mdat = box('mdat', List<int>.filled(32, 7));
    final file = Uint8List.fromList([...ftyp, ...moov, ...mdat]);

    final out = scrubMetadata(file, MetadataMode.location)!;
    expect(out.length, file.length, reason: 'must be length-preserving');

    final text = String.fromCharCodes(out);
    expect(text.contains('+30.0444'), isFalse, reason: 'coordinates must be gone');
    expect(text.contains('My clip'), isTrue, reason: 'title is not a location');
    expect(text.contains('free'), isTrue, reason: 'box renamed to a skip box');
    // mdat payload untouched
    expect(out.sublist(out.length - 32), List<int>.filled(32, 7));
  });

  test('all mode drops the whole user-data block', () {
    final xyz = box('\u00A9xyz', '+30.0+031.2/'.codeUnits);
    final name = box('\u00A9nam', 'Title here'.codeUnits);
    final udta = box('udta', [...xyz, ...name]);
    final file = Uint8List.fromList([...box('ftyp', 'isom'.codeUnits), ...box('moov', udta)]);
    final out = scrubMetadata(file, MetadataMode.all)!;
    expect(out.length, file.length);
    final text = String.fromCharCodes(out);
    expect(text.contains('Title here'), isFalse);
    expect(text.contains('+30.0'), isFalse);
  });

  test('a file with no location is left alone (returns null)', () {
    final file = Uint8List.fromList([
      ...box('ftyp', 'isom'.codeUnits),
      ...box('moov', box('udta', box('\u00A9nam', 'x'.codeUnits))),
    ]);
    expect(scrubMetadata(file, MetadataMode.location), isNull);
  });

  test('malformed boxes never throw', () {
    for (final bad in [
      Uint8List.fromList([...box('ftyp', 'isom'.codeUnits), 0, 0, 0, 200, 0x6D, 0x6F, 0x6F, 0x76]),
      Uint8List.fromList([...box('ftyp', 'isom'.codeUnits), 0, 0, 0, 0, 0x6D, 0x6F, 0x6F, 0x76]),
      Uint8List.fromList([...box('ftyp', 'isom'.codeUnits), ...box('moov', [0, 0, 0, 3, 1, 2, 3])]),
    ]) {
      expect(() => scrubMetadata(bad, MetadataMode.all), returnsNormally);
      expect(() => inspectBytes(bad), returnsNormally);
    }
  });

  heicTests();
}

/// A full box: version/flags then payload.
Uint8List fullBox(String type, int version, List<int> payload) =>
    box(type, [version, 0, 0, 0, ...payload]);

/// Minimal big-endian TIFF with an IFD0 holding orientation + a GPS pointer,
/// and a GPS IFD with one latitude entry whose value sits out-of-line.
Uint8List tiffWithGps() {
  final b = BytesBuilder();
  b.add([0x4D, 0x4D, 0x00, 0x2A, 0, 0, 0, 8]); // 'MM', 42, IFD0 at 8
  // IFD0: 2 entries
  b.add([0, 2]);
  b.add([0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0]);       // orientation = 6
  b.add([0x88, 0x25, 0, 4, 0, 0, 0, 1, 0, 0, 0, 38]);      // GPS IFD at 38
  b.add([0, 0, 0, 0]);                                      // next IFD = 0
  // GPS IFD at 38: 1 entry, latitude (3 rationals = 24 bytes) at 56
  b.add([0, 1]);
  b.add([0x00, 0x02, 0, 5, 0, 0, 0, 3, 0, 0, 0, 56]);
  b.add([0, 0, 0, 0]);
  // latitude payload at 56: 30/1, 2/1, 15/1
  b.add([0,0,0,30, 0,0,0,1, 0,0,0,2, 0,0,0,1, 0,0,0,15, 0,0,0,1]);
  return b.toBytes();
}

void heicTests() {
  test('HEIC Exif GPS is emptied in place, orientation kept', () {
    final tiff = tiffWithGps();
    final exifPayload = Uint8List.fromList([0, 0, 0, 0, ...tiff]);

    final infe = box('infe', [2, 0, 0, 0, 0, 1, 0, 0, ...'Exif'.codeUnits]);
    final iinf = fullBox('iinf', 0, [0, 1, ...infe]);

    final ftyp = box('ftyp', 'heic'.codeUnits);
    // Unique placeholder so the offset field can be found and patched.
    const ph = [0xDE, 0xAD, 0xBE, 0xEF];
    final ilocBody = <int>[
      0x44, 0x00,
      0, 1,
      0, 1,
      0, 0,
      0, 1,
      ...ph,
      (exifPayload.length >> 24) & 0xFF, (exifPayload.length >> 16) & 0xFF,
      (exifPayload.length >> 8) & 0xFF, exifPayload.length & 0xFF,
    ];
    final iloc = fullBox('iloc', 0, ilocBody);
    final meta = fullBox('meta', 0, [...iinf, ...iloc]);
    final file = Uint8List.fromList([...ftyp, ...meta, ...box('mdat', exifPayload)]);

    // Locate things by searching rather than by hand-counted offsets.
    int find(List<int> needle, {int from = 0}) {
      outer:
      for (var i = from; i + needle.length <= file.length; i++) {
        for (var j = 0; j < needle.length; j++) {
          if (file[i + j] != needle[j]) continue outer;
        }
        return i;
      }
      return -1;
    }

    final tiffAt = find([0x4D, 0x4D, 0x00, 0x2A]);
    expect(tiffAt, greaterThan(0));
    final payloadOffset = tiffAt - 4; // the 4-byte "offset to TIFF" prefix
    final phAt = find(ph);
    expect(phAt, greaterThan(0));
    file[phAt] = (payloadOffset >> 24) & 0xFF;
    file[phAt + 1] = (payloadOffset >> 16) & 0xFF;
    file[phAt + 2] = (payloadOffset >> 8) & 0xFF;
    file[phAt + 3] = payloadOffset & 0xFF;

    // The latitude really is there before scrubbing: 30/1 at TIFF offset 56.
    expect(file.sublist(tiffAt + 56, tiffAt + 60), [0, 0, 0, 30]);

    final out = scrubMetadata(file, MetadataMode.location);
    expect(out, isNotNull, reason: 'GPS was present, so something must change');
    expect(out!.length, file.length);
    expect(out.sublist(tiffAt + 56, tiffAt + 80), List<int>.filled(24, 0),
        reason: 'latitude value must be zeroed');
    expect(out.sublist(tiffAt + 10, tiffAt + 14), [0x01, 0x12, 0, 3],
        reason: 'orientation entry stays');
  });
}
