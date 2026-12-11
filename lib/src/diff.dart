import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'installer.dart' show PatchInstallException;

/// Where the release's compiled code lies: a whole file, or a stored entry inside an APK.
class CodeRegion {
  const CodeRegion(this.file, this.offset, this.length);

  final File file;
  final int offset;
  final int length;

  Stream<List<int>> read() => file.openRead(offset, offset + length);

  /// SHA-256 of the region, in lowercase hexadecimal.
  Future<String> sha256Hex() async => (await sha256.bind(read()).first).toString();

  @override
  String toString() => offset == 0 ? file.path : '${file.path} @$offset';
}

/// The fixed part of a format 1 patch (SPEC § 4.1, "Format 1, en détail").
class DiffHeader {
  const DiffHeader({
    required this.codeSize,
    required this.baseSha256,
    required this.controlStart,
    required this.diffStart,
    required this.extraStart,
    required this.end,
  });

  /// Bytes the header takes, magic and format included.
  static const length = 61;

  /// Size of the code the patch produces.
  final int codeSize;

  /// SHA-256 of the code the patch applies to, in lowercase hexadecimal.
  final String baseSha256;

  /// Positions of the three compressed blocks in the file; the extra block runs to [end].
  final int controlStart, diffStart, extraStart, end;

  /// Reads the header of a [fileLength]-byte patch. Throws a [PatchInstallException] when a
  /// value is out of bounds, or when the code would be larger than [maxCodeBytes].
  static DiffHeader parse(List<int> bytes, int fileLength, {required int maxCodeBytes}) {
    if (bytes.length < length || fileLength < length) throw const PatchInstallException('The patch is truncated.');
    final data = ByteData.sublistView(Uint8List.fromList(bytes.sublist(0, length)));
    final codeSize = data.getInt64(5, Endian.little);
    final controlSize = data.getInt64(45, Endian.little);
    final diffSize = data.getInt64(53, Endian.little);
    if (codeSize <= 0 || codeSize > maxCodeBytes) {
      throw PatchInstallException('Unacceptable code size in the patch ($codeSize bytes).');
    }
    if (controlSize < 0 || diffSize < 0 || controlSize > fileLength - length - diffSize) {
      throw const PatchInstallException('The patch blocks do not fit in the file.');
    }
    final hex = StringBuffer();
    for (final byte in bytes.sublist(13, 45)) {
      hex.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return DiffHeader(
      codeSize: codeSize,
      baseSha256: hex.toString(),
      controlStart: length,
      diffStart: length + controlSize,
      extraStart: length + controlSize + diffSize,
      end: fileLength,
    );
  }
}

/// Applies the format 1 patch [patch], whose header is [header], to [base] and writes the
/// result to [output]. Returns the SHA-256 of what was written, in lowercase hexadecimal.
///
/// This is bspatch with 8-byte little-endian integers and zlib blocks. The patch file is
/// not signed, only its result is: every value is checked before it is used, and the
/// result is never larger than [DiffHeader.codeSize]. Throws a [PatchInstallException]
/// on anything out of bounds; [output] is then left for the caller to delete.
///
/// Memory stays small whatever the code size: the blocks are inflated as they are read,
/// and the base is read where the control block points.
Future<String> applyDiff({
  required File patch,
  required DiffHeader header,
  required CodeRegion base,
  required File output,
}) async {
  final control = _BlockReader(patch, header.controlStart, header.diffStart);
  final diff = _BlockReader(patch, header.diffStart, header.extraStart);
  final extra = _BlockReader(patch, header.extraStart, header.end);
  final baseFile = await base.file.open();
  final sink = await output.open(mode: FileMode.write);
  final digest = _DigestSink();
  final hasher = sha256.startChunkedConversion(digest);
  final codeSize = header.codeSize;
  final buffer = Uint8List(_chunk);
  final triple = ByteData(24);
  var written = 0;
  var basePos = 0;

  Future<void> emit(List<int> bytes) async {
    hasher.add(bytes);
    await sink.writeFrom(bytes);
    written += bytes.length;
  }

  try {
    while (await control.readExactly(triple.buffer.asUint8List(), 'control')) {
      final diffLength = triple.getInt64(0, Endian.little);
      final extraLength = triple.getInt64(8, Endian.little);
      final seek = triple.getInt64(16, Endian.little);
      if (diffLength < 0 || extraLength < 0 || diffLength > codeSize - written) _outOfBounds();
      if (extraLength > codeSize - written - diffLength) _outOfBounds();

      // 1. Base bytes plus differences, byte by byte, modulo 256.
      var remaining = diffLength;
      while (remaining > 0) {
        final bytes = await diff.take(remaining < _chunk ? remaining : _chunk, 'differences');
        final n = bytes.length;
        await _readBase(baseFile, base, basePos, buffer, n);
        for (var i = 0; i < n; i++) {
          buffer[i] = (buffer[i] + bytes[i]) & 0xff;
        }
        await emit(Uint8List.sublistView(buffer, 0, n));
        basePos += n;
        remaining -= n;
      }

      // 2. New bytes, copied as they are.
      remaining = extraLength;
      while (remaining > 0) {
        final bytes = await extra.take(remaining < _chunk ? remaining : _chunk, 'additions');
        await emit(bytes);
        remaining -= bytes.length;
      }

      // 3. Move in the base. Far outside it every byte reads as 0, so a jump that large
      // is never needed; refusing it also keeps the arithmetic far from overflow.
      if (seek > _maxBaseJump || seek < -_maxBaseJump) _outOfBounds();
      basePos += seek;
      if (basePos > _maxBaseJump || basePos < -_maxBaseJump) _outOfBounds();
    }
    if (written != codeSize) {
      throw PatchInstallException('The patch produced $written bytes instead of $codeSize.');
    }
    hasher.close();
    return digest.value.toString();
  } on FormatException {
    throw const PatchInstallException('The patch cannot be unpacked.');
  } finally {
    await Future.wait([control.cancel(), diff.cancel(), extra.cancel()]);
    await baseFile.close();
    await sink.close();
  }
}

const _chunk = 64 * 1024;
const _maxBaseJump = 1 << 40;

Never _outOfBounds() => throw const PatchInstallException('A value of the patch is out of bounds.');

/// Fills `buffer[0, n)` with the base bytes at [position]; bytes outside the base read as 0.
Future<void> _readBase(RandomAccessFile file, CodeRegion base, int position, Uint8List buffer, int n) async {
  buffer.fillRange(0, n, 0);
  final from = position < 0 ? 0 : position;
  final to = position + n > base.length ? base.length : position + n;
  if (from >= to) return;
  await file.setPosition(base.offset + from);
  final start = from - position, end = to - position;
  var read = start;
  while (read < end) {
    final count = await file.readInto(buffer, read, end);
    if (count == 0) throw const PatchInstallException('The release code ends early.');
    read += count;
  }
}

/// One zlib block of the patch, inflated as it is read.
class _BlockReader {
  _BlockReader(File file, int start, int end)
    : _empty = start == end,
      _chunks = StreamIterator(file.openRead(start, end).transform(zlib.decoder));

  /// A block of no bytes at all is read as empty rather than as broken zlib.
  final bool _empty;
  final StreamIterator<List<int>> _chunks;
  List<int> _current = const [];
  int _offset = 0;

  /// Up to [max] bytes, at least one. Throws when the block has nothing left.
  Future<List<int>> take(int max, String block) async {
    while (_offset == _current.length) {
      if (_empty || !await _chunks.moveNext()) {
        throw PatchInstallException('The $block block of the patch is too short.');
      }
      _current = _chunks.current;
      _offset = 0;
    }
    final chunk = _current;
    final end = chunk.length - _offset > max ? _offset + max : chunk.length;
    final bytes = chunk is Uint8List ? Uint8List.sublistView(chunk, _offset, end) : chunk.sublist(_offset, end);
    _offset = end;
    return bytes;
  }

  /// Fills [into] entirely. Returns false at the end of the block, throws when it ends
  /// partway.
  Future<bool> readExactly(Uint8List into, String block) async {
    var filled = 0;
    while (filled < into.length) {
      if (_offset == _current.length) {
        if (_empty || !await _chunks.moveNext()) {
          if (filled == 0) return false;
          throw PatchInstallException('The $block block of the patch is truncated.');
        }
        _current = _chunks.current;
        _offset = 0;
        continue;
      }
      into[filled++] = _current[_offset++];
    }
    return true;
  }

  Future<void> cancel() async {
    await _chunks.cancel();
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
