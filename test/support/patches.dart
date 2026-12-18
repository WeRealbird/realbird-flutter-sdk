import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Test helpers that build patch files and APKs byte by byte, independently of the SDK code
/// that reads them.

/// A control triple of a format 1 patch: differences, additions, jump in the base.
typedef Step = (int diff, int extra, int seek);

/// A format 1 patch (SPEC § 4.1) from its parts, as they are written in the file.
List<int> format1({
  required int codeSize,
  required List<int> base,
  required List<Step> control,
  required List<int> diff,
  required List<int> extra,
  List<int>? baseSha256,
  List<int>? rawControl,
  int? controlSize,
  int? diffSize,
}) {
  final controlBytes = BytesBuilder();
  for (final (d, e, s) in control) {
    controlBytes.add(int64(d));
    controlBytes.add(int64(e));
    controlBytes.add(int64(s));
  }
  final zControl = zlib.encode(rawControl ?? controlBytes.takeBytes());
  final zDiff = zlib.encode(diff);
  final zExtra = zlib.encode(extra);
  return [
    ...'RBP1'.codeUnits,
    1,
    ...int64(codeSize),
    ...(baseSha256 ?? sha256.convert(base).bytes),
    ...int64(controlSize ?? zControl.length),
    ...int64(diffSize ?? zDiff.length),
    ...zControl,
    ...zDiff,
    ...zExtra,
  ];
}

List<int> int64(int value) => (ByteData(8)..setInt64(0, value, Endian.little)).buffer.asUint8List();

/// A random patch from [base] to a code of about [size] bytes, made the way bsdiff makes
/// them: stretches that differ a little from some place of the base (sometimes partly
/// outside it, sometimes behind the previous one), then new bytes. Returns the code the
/// patch must produce and the patch.
({List<int> code, List<int> patch}) randomDiff(List<int> base, int size, Random random) {
  final code = <int>[], diff = <int>[], extra = <int>[];
  final control = <Step>[];
  var basePos = 0;
  while (code.length < size) {
    final diffLength = random.nextInt(150 * 1000);
    for (var i = 0; i < diffLength; i++) {
      final at = basePos + i;
      final old = at >= 0 && at < base.length ? base[at] : 0;
      final changed = random.nextInt(50) == 0 ? random.nextInt(256) : old;
      code.add(changed);
      diff.add((changed - old) & 0xff);
    }
    final extraLength = random.nextInt(3000);
    for (var i = 0; i < extraLength; i++) {
      final byte = random.nextInt(256);
      code.add(byte);
      extra.add(byte);
    }
    // Anywhere from a little before the base to a little after it.
    final next = random.nextInt(base.length + 2000) - 1000;
    final seek = next - (basePos + diffLength);
    control.add((diffLength, extraLength, seek));
    basePos = next;
  }
  final patch = format1(codeSize: code.length, base: base, control: control, diff: diff, extra: extra);
  return (code: code, patch: patch);
}

/// An APK-like ZIP archive. Entries in [deflated] are compressed, the others stored.
/// Like a real APK, local headers carry alignment padding the central directory does not
/// have, and a block (the APK signature) sits between the entries and the directory.
List<int> apk(Map<String, List<int>> entries, {Set<String> deflated = const {}}) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  for (final MapEntry(key: name, value: content) in entries.entries) {
    final compressed = deflated.contains(name);
    final data = compressed ? ZLibEncoder(raw: true).convert(content) : content;
    final offset = out.length;
    const padding = [0, 0, 0];
    out
      ..add(u32(0x04034b50))
      ..add(u16(20))
      ..add(u16(0))
      ..add(u16(compressed ? 8 : 0))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u32(0)) // CRC-32: not read by the SDK.
      ..add(u32(data.length))
      ..add(u32(content.length))
      ..add(u16(name.length))
      ..add(u16(padding.length))
      ..add(name.codeUnits)
      ..add(padding)
      ..add(data);
    central
      ..add(u32(0x02014b50))
      ..add(u16(20))
      ..add(u16(20))
      ..add(u16(0))
      ..add(u16(compressed ? 8 : 0))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u32(0))
      ..add(u32(data.length))
      ..add(u32(content.length))
      ..add(u16(name.length))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u16(0))
      ..add(u32(0))
      ..add(u32(offset))
      ..add(name.codeUnits);
  }
  out.add(List.filled(100, 0x42)); // Stands for the APK signing block.
  final directoryOffset = out.length;
  final directory = central.takeBytes();
  out
    ..add(directory)
    ..add(u32(0x06054b50))
    ..add(u16(0))
    ..add(u16(0))
    ..add(u16(entries.length))
    ..add(u16(entries.length))
    ..add(u32(directory.length))
    ..add(u32(directoryOffset))
    ..add(u16(0));
  return out.takeBytes();
}

List<int> u16(int value) => [value & 0xff, value >> 8 & 0xff];

List<int> u32(int value) => [value & 0xff, value >> 8 & 0xff, value >> 16 & 0xff, value >> 24 & 0xff];

/// A format 0 patch: the whole code, zlib-compressed.
List<int> format0(List<int> code) => [...'RBP1'.codeUnits, 0, ...zlib.encode(code)];

/// The asset archive of format 2, uncompressed: entries in the order given.
List<int> assetArchive(List<(String, List<int>)> entries) => [
  for (final (path, bytes) in entries) ...[
    ...u16(utf8.encode(path).length),
    ...utf8.encode(path),
    ...int64(bytes.length),
    ...bytes,
  ],
];

/// A format 2 patch (SPEC § 4.1): a format 0 or 1 patch, then the compressed archive.
List<int> format2(List<int> codePatch, List<int> archive, {int? codeSize}) => [
  ...'RBP1'.codeUnits,
  2,
  ...int64(codeSize ?? codePatch.length),
  ...codePatch,
  ...zlib.encode(archive),
];
