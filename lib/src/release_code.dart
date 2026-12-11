import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'diff.dart' show CodeRegion;

/// Android ABI directory of each Realbird architecture.
const androidAbis = {'arm64': 'arm64-v8a', 'arm': 'armeabi-v7a', 'x64': 'x86_64'};

/// Finds, on an Android device, the compiled Dart code of the installed release: the base
/// a format 1 patch applies to (SPEC § 4.1).
///
/// The Realbird loader (`RealbirdInitProvider`) writes where the app is installed to
/// `boot/locations` at every start, one `key=path` per line:
///
/// - `native`: the native library directory, where `libapp.so` is when it was extracted;
/// - `apk`: the base APK;
/// - `split`: each split APK (one per line), among them the one of the architecture.
///
/// Every place is tried in that order, and the first one whose SHA-256 is [sha256Hex]
/// wins. Returns null when none matches.
Future<CodeRegion?> findReleaseCode(Directory boot, String sha256Hex, {String? arch}) async {
  final locations = File(p.join(boot.path, 'locations'));
  if (!await locations.exists()) return null;

  final native = <String>[], apks = <String>[];
  for (final line in await locations.readAsLines()) {
    final split = line.indexOf('=');
    if (split <= 0) continue;
    final key = line.substring(0, split), value = line.substring(split + 1);
    if (value.isEmpty) continue;
    if (key == 'native') native.add(value);
    if (key == 'apk' || key == 'split') apks.add(value);
  }

  final abi = androidAbis[arch];
  final wanted = sha256Hex.toLowerCase();
  Future<bool> matches(CodeRegion region) async {
    try {
      return await region.sha256Hex() == wanted;
    } on FileSystemException {
      return false;
    }
  }

  for (final directory in native) {
    final file = File(p.join(directory, 'libapp.so'));
    try {
      if (!await file.exists()) continue;
      final region = CodeRegion(file, 0, await file.length());
      if (await matches(region)) return region;
    } on FileSystemException {
      continue;
    }
  }
  for (final apk in apks) {
    for (final region in await storedLibapp(File(apk), abi: abi)) {
      if (await matches(region)) return region;
    }
  }
  return null;
}

/// The `lib/<abi>/libapp.so` entries of the APK [apk] that are stored without compression,
/// as regions of the APK itself: Android maps them in place, and so does the patch.
/// When [abi] is null, every architecture is listed. A file that cannot be read as a ZIP
/// archive has none.
Future<List<CodeRegion>> storedLibapp(File apk, {String? abi}) async {
  final RandomAccessFile file;
  try {
    file = await apk.open();
  } on FileSystemException {
    return const [];
  }
  try {
    return await _storedLibapp(apk, file, abi);
  } on FileSystemException {
    return const [];
  } on RangeError {
    return const [];
  } finally {
    await file.close();
  }
}

Future<List<CodeRegion>> _storedLibapp(File apk, RandomAccessFile file, String? abi) async {
  final length = await file.length();

  // End of central directory: 22 bytes, then a comment of at most 65535 bytes.
  final tailLength = length < 22 + 0xffff ? length : 22 + 0xffff;
  final tail = await _readAt(file, length - tailLength, tailLength);
  var eocd = -1;
  for (var i = tail.lengthInBytes - 22; i >= 0; i--) {
    if (tail.getUint32(i, Endian.little) == 0x06054b50) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) return const [];
  final directorySize = tail.getUint32(eocd + 12, Endian.little);
  final directoryOffset = tail.getUint32(eocd + 16, Endian.little);
  // ZIP64 (over 4 GB or 65535 entries) is not something an APK needs: not read.
  if (directoryOffset == 0xffffffff || directoryOffset + directorySize > length) return const [];

  final central = await _readAt(file, directoryOffset, directorySize);
  final found = <CodeRegion>[];
  var at = 0;
  while (at + 46 <= central.lengthInBytes && central.getUint32(at, Endian.little) == 0x02014b50) {
    final method = central.getUint16(at + 10, Endian.little);
    final compressedSize = central.getUint32(at + 20, Endian.little);
    final size = central.getUint32(at + 24, Endian.little);
    final nameLength = central.getUint16(at + 28, Endian.little);
    final extraLength = central.getUint16(at + 30, Endian.little);
    final commentLength = central.getUint16(at + 32, Endian.little);
    final localOffset = central.getUint32(at + 42, Endian.little);
    if (at + 46 + nameLength > central.lengthInBytes) break;
    final name = String.fromCharCodes(Uint8List.sublistView(central, at + 46, at + 46 + nameLength));
    at += 46 + nameLength + extraLength + commentLength;

    final parts = name.split('/');
    final isLibapp = parts.length == 3 && parts[0] == 'lib' && parts[2] == 'libapp.so';
    if (!isLibapp || (abi != null && parts[1] != abi)) continue;
    // Compressed entries are extracted to the native library directory by Android.
    if (method != 0 || compressedSize != size || size == 0) continue;

    if (localOffset + 30 > length) continue;
    final local = await _readAt(file, localOffset, 30);
    if (local.getUint32(0, Endian.little) != 0x04034b50) continue;
    final dataOffset = localOffset + 30 + local.getUint16(26, Endian.little) + local.getUint16(28, Endian.little);
    if (dataOffset + size > length) continue;
    found.add(CodeRegion(apk, dataOffset, size));
  }
  return found;
}

Future<ByteData> _readAt(RandomAccessFile file, int offset, int length) async {
  await file.setPosition(offset);
  final bytes = await file.read(length);
  if (bytes.length != length) throw RangeError('Unexpected end of file.');
  return ByteData.sublistView(bytes);
}
