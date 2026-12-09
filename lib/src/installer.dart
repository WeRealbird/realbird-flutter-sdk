import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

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

/// Android: the patched `libapp.so` is written where the Realbird loader
/// (`RealbirdInitProvider`, in this package's Android code) picks it up before the
/// Flutter engine starts.
class AndroidPatchInstaller implements PatchInstaller {
  AndroidPatchInstaller(Directory directory) : _boot = Directory(p.join(directory.path, 'boot'));

  final Directory _boot;

  File get _library => File(p.join(_boot.path, 'libapp.so'));
  File get _pending => File(p.join(_boot.path, 'pending'));
  File get _failed => File(p.join(_boot.path, 'failed'));

  @override
  Future<void> install(File download, String artifactSha256) async {
    final header = await download.openRead(0, 5).fold<List<int>>([], (all, chunk) => all..addAll(chunk));
    if (header.length != 5 || !_startsWithMagic(header)) {
      throw const PatchInstallException('Not a Realbird patch file.');
    }
    if (header[4] != patchKindFull) {
      throw PatchInstallException('Patch format ${header[4]} needs a newer Realbird SDK.');
    }

    await _boot.create(recursive: true);
    final tmp = File('${_library.path}.tmp');
    final digest = _DigestSink();
    final hasher = sha256.startChunkedConversion(digest);
    final sink = tmp.openWrite();
    try {
      await for (final chunk in download.openRead(5).transform(zlib.decoder)) {
        hasher.add(chunk);
        sink.add(chunk);
      }
    } on FormatException {
      await sink.close();
      await _delete(tmp);
      throw const PatchInstallException('The patch cannot be unpacked.');
    }
    await sink.flush();
    await sink.close();
    hasher.close();

    if (digest.value.toString() != artifactSha256.toLowerCase()) {
      await _delete(tmp);
      throw const PatchInstallException('The unpacked code is not the one the developer signed.');
    }

    // Renamed, never written in place: the running app may still execute the old file.
    await tmp.rename(_library.path);
    await _delete(_pending);
    await _delete(_failed);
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
