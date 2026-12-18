import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'diff.dart' show BlockReader;
import 'installer.dart' show PatchInstallException;

/// Limits of SPEC § 4.5, for the assets of one patch.
const maxPatchAssetBytes = 100 * 1024 * 1024;
const maxPatchAssetFiles = 500;

/// The assets of the patches installed on Android, kept next to the patched code (SPEC § 4.5).
///
/// Each patch that has assets gets its own directory, `boot/assets-<n>`. The file
/// `boot/assets` says which code they go with: one line per patch, `<size> <modified> <dir>`,
/// the size and modification time (microseconds) of the `libapp.so` they were installed
/// with. At startup, the line matching the `libapp.so` the loader started gives the assets of
/// the run. So code and assets always change together, and when the code goes (rollback,
/// crash at startup, update of the app) its assets go with it.
class PatchAssetStore {
  PatchAssetStore(this.boot);

  final Directory boot;

  File get _index => File(p.join(boot.path, 'assets'));
  File get _library => File(p.join(boot.path, 'libapp.so'));

  static final _name = RegExp(r'^assets-\d+$');

  /// The assets of the code this run started with, or null. Removes every other. Call it
  /// once, when the app starts, before anything is installed.
  Future<Directory?> activate() async {
    String? active;
    final lines = await _lines();
    if (await _library.exists()) {
      final key = await _key(_library);
      for (final line in lines) {
        if (line.key == key && _name.hasMatch(line.dir)) active = line.dir;
      }
    }
    final dir = active == null ? null : Directory(p.join(boot.path, active));
    if (dir != null && !await dir.exists()) active = null;

    if (await boot.exists()) {
      await for (final entry in boot.list()) {
        final name = p.basename(entry.path);
        if (entry is Directory && name.startsWith('assets-') && name != active) {
          await _deleteDirectory(entry);
        }
      }
    }
    if (active == null) {
      await _deleteFile(_index);
      return null;
    }
    await _write(['${await _key(_library)} $active']);
    return dir;
  }

  /// A new, empty directory for the assets of a patch being installed.
  Future<Directory> create() async {
    final dir = Directory(p.join(boot.path, 'assets-${DateTime.now().microsecondsSinceEpoch}.tmp'));
    await dir.create(recursive: true);
    return dir;
  }

  /// Records that the code in [code], about to replace `libapp.so`, goes with [assets],
  /// a directory made by [create] and filled. Keeps the line of the code in place, so a
  /// crash before the code is renamed leaves the current pair intact.
  Future<Directory> link(File code, Directory assets) async {
    final done = Directory(assets.path.substring(0, assets.path.length - '.tmp'.length));
    await assets.rename(done.path);
    final keep = <String>[];
    if (await _library.exists()) {
      final current = await _key(_library);
      for (final line in await _lines()) {
        if (line.key == current) keep.add('${line.key} ${line.dir}');
      }
    }
    await _write([...keep, '${await _key(code)} ${p.basename(done.path)}']);
    return done;
  }

  static Future<String> _key(File file) async {
    final stat = await file.stat();
    return '${stat.size} ${stat.modified.microsecondsSinceEpoch}';
  }

  Future<List<({String key, String dir})>> _lines() async {
    try {
      final lines = await _index.readAsLines();
      return [
        for (final line in lines)
          if (line.split(' ') case [final size, final modified, final dir]) (key: '$size $modified', dir: dir),
      ];
    } on FileSystemException {
      return const [];
    }
  }

  Future<void> _write(List<String> lines) async {
    final tmp = File('${_index.path}.tmp');
    await tmp.writeAsString('${lines.join('\n')}\n', flush: true);
    await tmp.rename(_index.path);
  }

  static Future<void> _deleteFile(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Left for the next start.
    }
  }
}

/// Removes [dir] and what it holds, quietly: leftovers are removed at the next start.
Future<void> _deleteDirectory(Directory dir) async {
  try {
    if (await dir.exists()) await dir.delete(recursive: true);
  } on FileSystemException {
    // Left for the next start.
  }
}

/// Deletes the directory of a failed install.
Future<void> discardAssets(Directory dir) => _deleteDirectory(dir);

/// Reads the asset archive of a format 2 patch (SPEC § 4.1) from [archive] into [into], and
/// passes every byte of it to [hash]: the developer signed the code followed by this archive.
Future<void> unpackAssets(BlockReader archive, Directory into, Sink<List<int>> hash) async {
  final head = Uint8List(2);
  final size = Uint8List(8);
  String? previous;
  var files = 0;
  var total = 0;
  try {
    while (await archive.readExactly(head, 'asset')) {
      hash.add(head);
      final name = Uint8List(ByteData.sublistView(head).getUint16(0, Endian.little));
      if (!await archive.readExactly(name, 'asset')) {
        throw const PatchInstallException('The asset block of the patch is truncated.');
      }
      hash.add(name);
      final path = _safePath(name);
      if (previous != null && path.compareTo(previous) <= 0) {
        throw const PatchInstallException('The assets of the patch are not in order.');
      }
      previous = path;
      if (++files > maxPatchAssetFiles) throw const PatchInstallException('The patch has too many assets.');

      if (!await archive.readExactly(size, 'asset')) {
        throw const PatchInstallException('The asset block of the patch is truncated.');
      }
      hash.add(size);
      final length = ByteData.sublistView(size).getInt64(0, Endian.little);
      if (length < 0 || length > maxPatchAssetBytes - total) {
        throw const PatchInstallException('The assets of the patch are too large.');
      }
      total += length;

      final file = File(p.joinAll([into.path, ...path.split('/')]));
      await file.parent.create(recursive: true);
      final sink = file.openWrite();
      try {
        var left = length;
        while (left > 0) {
          final bytes = await archive.take(left, 'asset');
          hash.add(bytes);
          sink.add(bytes);
          left -= bytes.length;
        }
      } finally {
        await sink.close();
      }
    }
  } on FormatException {
    throw const PatchInstallException('The assets of the patch cannot be unpacked.');
  }
}

/// A path relative to `flutter_assets/`, with `/`, that cannot leave the directory.
String _safePath(List<int> bytes) {
  final String path;
  try {
    path = utf8.decode(bytes);
  } on FormatException {
    throw const PatchInstallException('The patch has an asset with an invalid path.');
  }
  if (!isSafeAssetPath(path)) throw const PatchInstallException('The patch has an asset with an invalid path.');
  return path;
}

bool isSafeAssetPath(String path) =>
    path.isNotEmpty &&
    !path.contains('\\') &&
    !path.contains('\u0000') &&
    path.split('/').every((part) => part.isNotEmpty && part != '.' && part != '..');

/// Serves the assets of the patch the app runs with, and the release's for the others.
///
/// What `Realbird.assets` returns once a patch with assets is in place. Put it above the
/// app so that `Image.asset`, `DefaultAssetBundle.of(context)` and the widgets that use it
/// read the patched files:
///
/// ```dart
/// runApp(DefaultAssetBundle(bundle: Realbird.assets, child: const MyApp()));
/// ```
class PatchAssetBundle extends CachingAssetBundle {
  PatchAssetBundle(this.directory, {AssetBundle? fallback}) : _fallback = fallback ?? rootBundle;

  /// Where the patch's assets are, by their path under `flutter_assets/`.
  final Directory directory;
  final AssetBundle _fallback;
  Future<Set<String>>? _names;

  Future<File?> _patched(String key) async {
    final names = await (_names ??= _list());
    return names.contains(key) ? File(p.joinAll([directory.path, ...key.split('/')])) : null;
  }

  Future<Set<String>> _list() async {
    final names = <String>{};
    try {
      await for (final entry in directory.list(recursive: true)) {
        if (entry is File) names.add(p.split(p.relative(entry.path, from: directory.path)).join('/'));
      }
    } on FileSystemException {
      // No patched asset: the release's are served.
    }
    return names;
  }

  @override
  Future<ByteData> load(String key) async {
    final file = await _patched(key);
    if (file == null) return _fallback.load(key);
    return ByteData.sublistView(await file.readAsBytes());
  }

  @override
  Future<ui.ImmutableBuffer> loadBuffer(String key) async {
    final file = await _patched(key);
    if (file == null) return _fallback.loadBuffer(key);
    return ui.ImmutableBuffer.fromUint8List(await file.readAsBytes());
  }

  @override
  String toString() => 'PatchAssetBundle(${directory.path})';
}
