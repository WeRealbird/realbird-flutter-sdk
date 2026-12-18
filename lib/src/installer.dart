import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'assets.dart';
import 'diff.dart';
import 'release_code.dart';

/// Thrown when a downloaded patch cannot be turned into the code the developer signed.
class PatchInstallException implements Exception {
  const PatchInstallException(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// Turns a verified download into code the app runs at its next start.
///
/// The updater is the same on every platform; this is the part that differs.
abstract class PatchInstaller {
  /// Unpacks [download] and checks the result against [artifactSha256], the hash the
  /// developer signed. Throws a [PatchInstallException] when they do not match.
  Future<void> install(File download, String artifactSha256);

  /// Makes the app start on the release again.
  Future<void> uninstall();

  /// Whether a patch is in place for the next start.
  Future<bool> isInstalled();

  /// True, once, when the previous starts crashed with the patch and it was set aside.
  Future<bool> takeBootFailure();

  /// Tells the loader the app started fine with whatever code it runs.
  Future<void> confirmBoot();
}

/// First bytes of a patch download (SPEC § 4.1).
const patchMagic = [0x52, 0x42, 0x50, 0x31]; // "RBP1"

/// The download holds the whole compiled Dart code, zlib-compressed.
const patchKindFull = 0;

/// The download is a binary difference against the release's code (bsdiff).
const patchKindDiff = 1;

/// The download is a patch of format 0 or 1 followed by the assets that changed.
const patchKindAssets = 2;

/// The patch formats this SDK applies, in the form the CLI looks for in the compiled code
/// of a release to choose what to send it (SPEC § 4.1, "Qui reçoit quel format").
///
/// It is the only list of formats: [supportedPatchFormats] is read from it when the app
/// runs, so the text stays in the compiled code. A new format changes it ("0,1,2,3").
const patchFormatsMarker = 'realbird-patch-formats:0,1,2';

/// The formats [AndroidPatchInstaller] accepts, read from [patchFormatsMarker].
final Set<int> supportedPatchFormats = Set.unmodifiable(
  patchFormatsMarker.substring(patchFormatsMarker.indexOf(':') + 1).split(',').map(int.parse),
);

/// Android: the patched `libapp.so` is written where the Realbird loader
/// (`RealbirdInitProvider`, in this package's Android code) picks it up before the
/// Flutter engine starts.
///
/// [arch] (`arm64`, `arm` or `x64`) narrows the search for the release's code that a
/// difference applies to; without it, every architecture of the APK is tried.
/// [maxCodeBytes] bounds the size of the code a patch may produce.
class AndroidPatchInstaller implements PatchInstaller {
  AndroidPatchInstaller(Directory directory, {this.arch, this.maxCodeBytes = 512 * 1024 * 1024})
    : _boot = Directory(p.join(directory.path, 'boot'));

  final String? arch;
  final int maxCodeBytes;
  final Directory _boot;

  File get _library => File(p.join(_boot.path, 'libapp.so'));
  File get _pending => File(p.join(_boot.path, 'pending'));
  File get _failed => File(p.join(_boot.path, 'failed'));
  File get _restart => File(p.join(_boot.path, 'restart'));

  /// The assets of the installed patches, next to their code.
  PatchAssetStore get assets => PatchAssetStore(_boot);

  /// Tells the loader whether to restart the app once it has been in the background for
  /// [after], when a patch is waiting (`realbird.yaml`: `restart_in_background`). Null
  /// turns it off. Read by the Android code each time the app goes to the background.
  Future<void> setBackgroundRestart(Duration? after) async {
    if (after == null) return _delete(_restart);
    final text = '${after.inMilliseconds}';
    try {
      if (await _restart.exists() && await _restart.readAsString() == text) return;
      await _boot.create(recursive: true);
      final tmp = File('${_restart.path}.tmp');
      await tmp.writeAsString(text, flush: true);
      await tmp.rename(_restart.path);
    } on FileSystemException {
      // Without it the patch still applies, at the next start.
    }
  }

  @override
  Future<void> install(File download, String artifactSha256) async {
    final header = await download.openRead(0, DiffHeader.length).fold<List<int>>([], (all, c) => all..addAll(c));
    if (header.length < 5 || !_startsWithMagic(header)) {
      throw const PatchInstallException('Not a Realbird patch file.');
    }
    if (!supportedPatchFormats.contains(header[4])) {
      throw PatchInstallException('Patch format ${header[4]} needs a newer Realbird SDK.');
    }

    await _boot.create(recursive: true);
    final tmp = File('${_library.path}.tmp');
    try {
      if (header[4] == patchKindAssets) {
        await _installWithAssets(download, artifactSha256, tmp);
      } else {
        final digest = await _code(download, header, tmp);
        if (digest != artifactSha256.toLowerCase()) {
          throw const PatchInstallException('The unpacked code is not the one the developer signed.');
        }
      }
    } catch (_) {
      await _delete(tmp);
      rethrow;
    }

    // Renamed, never written in place: the running app may still execute the old file.
    await tmp.rename(_library.path);
    await _delete(_pending);
    await _delete(_failed);
  }

  /// Format 0 or 1: the code into [output]. Returns its SHA-256.
  Future<String> _code(File download, List<int> header, File output) =>
      header[4] == patchKindFull ? _unpack(download, output) : _applyDiff(download, header, output);

  /// Format 2: the code, then the assets, into a directory of their own, linked to the
  /// code (SPEC § 4.1 and § 4.5). The developer signed the code followed by the archive.
  Future<void> _installWithAssets(File download, String artifactSha256, File output) async {
    final length = await download.length();
    final sizeBytes = await download.openRead(5, 13).fold<List<int>>([], (all, c) => all..addAll(c));
    if (sizeBytes.length < 8) throw const PatchInstallException('The patch file is truncated.');
    final codeSize = ByteData.sublistView(Uint8List.fromList(sizeBytes)).getInt64(0, Endian.little);
    if (codeSize <= 5 || codeSize > length - 13) {
      throw const PatchInstallException('The code block of the patch does not fit in the file.');
    }

    // The code block is a whole patch of format 0 or 1, read from a file of its own.
    final code = File('${output.path}.code');
    try {
      await download.openRead(13, 13 + codeSize).pipe(code.openWrite());
      final header = await code.openRead(0, DiffHeader.length).fold<List<int>>([], (all, c) => all..addAll(c));
      if (header.length < 5 ||
          !_startsWithMagic(header) ||
          (header[4] != patchKindFull && header[4] != patchKindDiff)) {
        throw const PatchInstallException('The code block of the patch is not valid.');
      }
      await _code(code, header, output);
    } finally {
      await _delete(code);
    }

    final digest = _DigestSink();
    final hash = sha256.startChunkedConversion(digest);
    await for (final chunk in output.openRead()) {
      hash.add(chunk);
    }
    final dir = await assets.create();
    try {
      final archive = BlockReader(download, 13 + codeSize, length);
      try {
        await unpackAssets(archive, dir, hash);
      } finally {
        await archive.cancel();
      }
      hash.close();
      if (digest.value.toString() != artifactSha256.toLowerCase()) {
        throw const PatchInstallException('The unpacked code and assets are not the ones the developer signed.');
      }
      await assets.link(output, dir);
    } catch (_) {
      await discardAssets(dir);
      rethrow;
    }
  }

  /// Format 0: the code, inflated. Returns its SHA-256.
  Future<String> _unpack(File download, File output) async {
    final digest = _DigestSink();
    final hasher = sha256.startChunkedConversion(digest);
    final sink = output.openWrite();
    var size = 0;
    try {
      await for (final chunk in download.openRead(5).transform(zlib.decoder)) {
        size += chunk.length;
        if (size > maxCodeBytes) throw const PatchInstallException('The patch unpacks to too much code.');
        hasher.add(chunk);
        sink.add(chunk);
      }
    } on FormatException {
      throw const PatchInstallException('The patch cannot be unpacked.');
    } finally {
      await sink.close();
    }
    hasher.close();
    return digest.value.toString();
  }

  /// Format 1: the difference, applied to the code of the installed release. Returns the
  /// SHA-256 of the result.
  Future<String> _applyDiff(File download, List<int> header, File output) async {
    final diff = DiffHeader.parse(header, await download.length(), maxCodeBytes: maxCodeBytes);
    final base = await findReleaseCode(_boot, diff.baseSha256, arch: arch);
    if (base == null) {
      throw const PatchInstallException('The code of the installed release is not the one this patch was made for.');
    }
    return applyDiff(patch: download, header: diff, base: base, output: output);
  }

  @override
  Future<void> uninstall() async {
    await _delete(_library);
    await _delete(_pending);
  }

  @override
  Future<bool> isInstalled() => _library.exists();

  @override
  Future<bool> takeBootFailure() async {
    if (!await _failed.exists()) return false;
    await _delete(_failed);
    return true;
  }

  @override
  Future<void> confirmBoot() => _delete(_pending);

  static bool _startsWithMagic(List<int> bytes) {
    for (var i = 0; i < patchMagic.length; i++) {
      if (bytes[i] != patchMagic[i]) return false;
    }
    return true;
  }

  static Future<void> _delete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Nothing to do: the loader ignores leftovers.
    }
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
