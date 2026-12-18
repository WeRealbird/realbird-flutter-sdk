import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:realbird/realbird.dart';
import 'package:realbird/src/installer.dart'
    show patchFormatsMarker, patchKindAssets, patchKindDiff, patchKindFull, supportedPatchFormats;

import 'support/patches.dart';

/// Format 1 patches (SPEC § 4.1): a difference against the code of the installed release.
void main() {
  late Directory dir;
  late Directory app;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('realbird_format1_test');
    app = await Directory('${dir.path}/app').create();
    await Directory('${dir.path}/boot').create();
  });

  tearDown(() => dir.delete(recursive: true));

  File library() => File('${dir.path}/boot/libapp.so');

  /// Installs the app the way Android does, and has the loader record where it is.
  void installApp({
    Map<String, List<int>> apkEntries = const {},
    Map<String, List<int>> splits = const {},
    List<int>? extracted,
    Set<String> deflated = const {},
  }) {
    final lines = <String>[];
    if (extracted != null) {
      final native = Directory('${app.path}/lib/arm64')..createSync(recursive: true);
      File('${native.path}/libapp.so').writeAsBytesSync(extracted);
      lines.add('native=${native.path}');
    } else {
      lines.add('native=${app.path}/lib/arm64'); // Present on a real device, but empty.
    }
    File('${app.path}/base.apk').writeAsBytesSync(
      apk(
        {'AndroidManifest.xml': utf8.encode('<manifest/>'), ...apkEntries, 'classes.dex': List.filled(500, 7)},
        deflated: {'AndroidManifest.xml', ...deflated},
      ),
    );
    lines.add('apk=${app.path}/base.apk');
    for (final MapEntry(key: name, value: library) in splits.entries) {
      File('${app.path}/$name').writeAsBytesSync(apk({'lib/arm64-v8a/libapp.so': library}));
      lines.add('split=${app.path}/$name');
    }
    File('${dir.path}/boot/locations').writeAsStringSync('${lines.join('\n')}\n');
  }

  Future<File> download(List<int> bytes) async => File('${dir.path}/download')..writeAsBytesSync(bytes);

  String hash(List<int> bytes) => sha256.convert(bytes).toString();

  // Worked by hand: "abcdefgh" with its fourth letter changed, "NEW", then going one byte
  // back in the base for "hij" and one byte past its end, which reads as 0, for "!".
  final release = utf8.encode('abcdefghij');
  final code = utf8.encode('abcXefghNEWhij!');
  List<int> handMade({int? codeSize, List<Step>? control, List<int>? diff, List<int>? extra}) => format1(
    codeSize: codeSize ?? 15,
    base: release,
    control: control ?? const [(8, 3, -1), (4, 0, 0)],
    diff: diff ?? [0, 0, 0, (0x58 - 0x64) & 0xff, 0, 0, 0, 0, 0, 0, 0, 0x21],
    extra: extra ?? utf8.encode('NEW'),
  );

  test('the marker the CLI looks for lists exactly the formats the SDK applies', () {
    // The CLI sends a difference only to releases whose compiled code holds this text.
    expect(patchFormatsMarker, 'realbird-patch-formats:0,1,2');
    expect(supportedPatchFormats, {patchKindFull, patchKindDiff, patchKindAssets});
  });

  test('applies a hand-made difference to the release code stored in the APK', () async {
    installApp(apkEntries: {'lib/arm64-v8a/libapp.so': release});
    await AndroidPatchInstaller(dir, arch: 'arm64').install(await download(handMade()), hash(code));
    expect(library().readAsStringSync(), 'abcXefghNEWhij!');
  });

  test('finds the release code extracted to the native library directory', () async {
    installApp(extracted: release);
    await AndroidPatchInstaller(dir, arch: 'arm64').install(await download(handMade()), hash(code));
    expect(library().readAsBytesSync(), code);
  });

  test('finds the release code in the split APK of the architecture', () async {
    installApp(
      apkEntries: {'lib/x86_64/libapp.so': utf8.encode('other architecture')},
      splits: {'split_config.arm64_v8a.apk': release},
    );
    await AndroidPatchInstaller(dir, arch: 'arm64').install(await download(handMade()), hash(code));
    expect(library().readAsBytesSync(), code);
  });

  test('without the architecture, takes the copy that has the announced hash', () async {
    installApp(
      apkEntries: {'lib/x86_64/libapp.so': utf8.encode('other architecture'), 'lib/arm64-v8a/libapp.so': release},
    );
    await AndroidPatchInstaller(dir).install(await download(handMade()), hash(code));
    expect(library().readAsBytesSync(), code);
  });

  test('a large difference, with jumps both ways and reads past the base, gives the code back', () async {
    final random = Random(42);
    final base = List.generate(1 << 20, (_) => random.nextInt(256));
    installApp(apkEntries: {'lib/arm64-v8a/libapp.so': base});
    final (:code, :patch) = randomDiff(base, 1 << 20, random);
    expect(patch.length, lessThan(code.length ~/ 2), reason: 'a difference is smaller than the code');

    await AndroidPatchInstaller(dir, arch: 'arm64').install(await download(patch), hash(code));
    expect(hash(library().readAsBytesSync()), hash(code));
  });

  group('is refused, and leaves nothing behind,', () {
    Future<void> expectRefused(List<int> patch, {List<int>? expected, AndroidPatchInstaller? installer}) async {
      await expectLater(
        (installer ?? AndroidPatchInstaller(dir, arch: 'arm64')).install(await download(patch), hash(expected ?? code)),
        throwsA(isA<PatchInstallException>()),
      );
      expect(library().existsSync(), isFalse);
      expect(File('${library().path}.tmp').existsSync(), isFalse);
    }

    setUp(() => installApp(apkEntries: {'lib/arm64-v8a/libapp.so': release}));

    test('when the installed release is not the one the patch was made for', () async {
      installApp(apkEntries: {'lib/arm64-v8a/libapp.so': utf8.encode('abcdefghiX')});
      await expectRefused(handMade());
    });

    test('when the loader has not said where the app is', () async {
      File('${dir.path}/boot/locations').deleteSync();
      await expectRefused(handMade());
    });

    test('when the only copy of the release code is compressed in the APK', () async {
      installApp(apkEntries: {'lib/arm64-v8a/libapp.so': release}, deflated: {'lib/arm64-v8a/libapp.so'});
      await expectRefused(handMade());
    });

    test('when the result is not the code the developer signed', () async {
      await expectRefused(handMade(), expected: utf8.encode('abcXefghNEWhij?'));
    });

    final outOfBounds = <String, List<int> Function()>{
      'negative differences': () => handMade(control: [(-1, 3, 0), (13, 0, 0)]),
      'negative additions': () => handMade(control: [(8, -3, -1), (4, 0, 0)]),
      'differences past the code size': () => handMade(codeSize: 5),
      'additions past the code size': () => handMade(codeSize: 10),
      'a differences block too short': () => handMade(diff: [0, 0, 0, 244]),
      'an additions block too short': () => handMade(extra: utf8.encode('N')),
      'less code than announced': () => handMade(codeSize: 16),
      'a truncated control block': () => format1(
        codeSize: 15,
        base: release,
        control: const [],
        rawControl: [...int64(8), ...int64(3), ...int64(-1), ...int64(4)],
        diff: [0, 0, 0, 244, 0, 0, 0, 0, 0, 0, 0, 0x21],
        extra: utf8.encode('NEW'),
      ),
      'a huge jump in the base': () => handMade(control: [(8, 3, 1 << 62), (4, 0, 0)]),
      'the smallest jump an integer holds': () => handMade(control: [(8, 3, -0x7fffffffffffffff - 1), (4, 0, 0)]),
      'blocks larger than the file': () => format1(
        codeSize: 15,
        base: release,
        control: const [(8, 3, -1), (4, 0, 0)],
        diff: const [],
        extra: const [],
        controlSize: 1 << 40,
      ),
      'a negative block size': () => format1(
        codeSize: 15,
        base: release,
        control: const [(8, 3, -1), (4, 0, 0)],
        diff: const [],
        extra: const [],
        diffSize: -1,
      ),
      'no code at all': () => handMade(codeSize: 0, control: const [], diff: const [], extra: const []),
      'a negative code size': () => handMade(codeSize: -15),
      'a truncated header': () => handMade().sublist(0, 30),
      'a damaged block': () {
        final patch = handMade();
        for (var i = 61; i < 71; i++) {
          patch[i] ^= 0x5a;
        }
        return patch;
      },
    };
    for (final MapEntry(key: name, value: patch) in outOfBounds.entries) {
      test('with $name', () => expectRefused(patch()));
    }

    test('when the code would be larger than allowed', () async {
      await expectRefused(handMade(), installer: AndroidPatchInstaller(dir, arch: 'arm64', maxCodeBytes: 14));
    });

    test('when a full patch unpacks to more code than allowed', () async {
      await expectRefused([
        ...'RBP1'.codeUnits,
        0,
        ...zlib.encode(code),
      ], installer: AndroidPatchInstaller(dir, arch: 'arm64', maxCodeBytes: 14));
    });

    test('when the format is unknown', () async {
      await expectRefused([...'RBP1'.codeUnits, 2, ...handMade().sublist(5)]);
    });
  });
}
