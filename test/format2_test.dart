import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:realbird/realbird.dart';

import 'support/patches.dart';

/// Stands for the release's assets, as `rootBundle` serves them.
class ReleaseBundle extends CachingAssetBundle {
  ReleaseBundle(this.files);

  final Map<String, String> files;

  @override
  Future<ByteData> load(String key) async {
    final text = files[key];
    if (text == null) throw FlutterError('Unable to load asset: "$key".');
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(text)));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late AndroidPatchInstaller installer;
  final release = ReleaseBundle({'assets/logo.txt': 'release logo', 'assets/data.json': '{"v":0}'});

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('realbird_format2_test');
    installer = AndroidPatchInstaller(dir);
  });

  tearDown(() => dir.delete(recursive: true));

  File library() => File('${dir.path}/boot/libapp.so');
  List<String> assetDirs() => [
    for (final e in Directory('${dir.path}/boot').listSync())
      if (e is Directory) e.path.split(Platform.pathSeparator).last,
  ];

  /// The artifact the developer signs for format 2: the code followed by the archive.
  String signed(List<int> code, List<int> archive) => sha256.convert([...code, ...archive]).toString();

  Future<void> install(List<int> code, List<(String, List<int>)> assets) async {
    final archive = assetArchive(assets);
    final file = File('${dir.path}/download')..writeAsBytesSync(format2(format0(code), archive));
    await installer.install(file, signed(code, archive));
  }

  /// What the app sees after starting again: the bundle of `Realbird.assets`.
  Future<AssetBundle> restart() async {
    final active = await installer.assets.activate();
    return active == null ? release : PatchAssetBundle(active, fallback: release);
  }

  test('installs the code and serves the assets it brought, the release for the rest', () async {
    final code = utf8.encode('patched code 1');
    await install(code, [
      ('assets/logo.txt', utf8.encode('new logo')),
      ('assets/new/picture.txt', utf8.encode('new picture')),
    ]);
    expect(library().readAsBytesSync(), code);

    final bundle = await restart();
    expect(await bundle.loadString('assets/logo.txt'), 'new logo');
    expect(await bundle.loadString('assets/new/picture.txt'), 'new picture');
    expect(await bundle.loadString('assets/data.json'), '{"v":0}');
    final buffer = await bundle.loadBuffer('assets/logo.txt');
    expect(buffer.length, 'new logo'.length);
  });

  test('applies a difference as the code block', () async {
    final base = utf8.encode('abcdefghij');
    Directory('${dir.path}/app').createSync();
    File('${dir.path}/app/libapp.so').writeAsBytesSync(base);
    File('${dir.path}/boot/locations')
      ..createSync(recursive: true)
      ..writeAsStringSync('native=${dir.path}/app\n');
    final diff = format1(
      codeSize: 15,
      base: base,
      control: const [(8, 3, -1), (4, 0, 0)],
      diff: [0, 0, 0, (0x58 - 0x64) & 0xff, 0, 0, 0, 0, 0, 0, 0, 0x21],
      extra: utf8.encode('NEW'),
    );
    final archive = assetArchive([('assets/logo.txt', utf8.encode('new logo'))]);
    final file = File('${dir.path}/download')..writeAsBytesSync(format2(diff, archive));
    await installer.install(file, signed(utf8.encode('abcXefghNEWhij!'), archive));
    expect(library().readAsStringSync(), 'abcXefghNEWhij!');
    expect(await (await restart()).loadString('assets/logo.txt'), 'new logo');
  });

  test('code and assets change together, at the next start', () async {
    await install(utf8.encode('code 1'), [('assets/logo.txt', utf8.encode('logo 1'))]);
    final running = await restart();

    // Patch 2 arrives while the app runs patch 1: the run keeps the assets of its code.
    await install(utf8.encode('code 2'), [('assets/logo.txt', utf8.encode('logo 2'))]);
    expect(await running.loadString('assets/logo.txt'), 'logo 1');

    final next = await restart();
    expect(await next.loadString('assets/logo.txt'), 'logo 2');
    expect(assetDirs().where((d) => d.startsWith('assets-')), hasLength(1));
  });

  test('a patch without assets after one with assets brings the release assets back', () async {
    await install(utf8.encode('code 1'), [('assets/logo.txt', utf8.encode('logo 1'))]);
    await restart();
    final file = File('${dir.path}/download')..writeAsBytesSync(format0(utf8.encode('code 2')));
    await installer.install(file, sha256.convert(utf8.encode('code 2')).toString());

    expect(await (await restart()).loadString('assets/logo.txt'), 'release logo');
    expect(assetDirs().where((d) => d.startsWith('assets-')), isEmpty);
  });

  test('withdrawn, or dropped by the loader, the code takes its assets with it', () async {
    await install(utf8.encode('code 1'), [('assets/logo.txt', utf8.encode('logo 1'))]);
    await installer.uninstall();
    expect(await (await restart()).loadString('assets/logo.txt'), 'release logo');

    await install(utf8.encode('code 2'), [('assets/logo.txt', utf8.encode('logo 2'))]);
    // What the loader does after a crash at startup, or an update of the app.
    library().deleteSync();
    expect(await (await restart()).loadString('assets/logo.txt'), 'release logo');
    expect(assetDirs().where((d) => d.startsWith('assets-')), isEmpty);
  });

  test('a crash between recording the assets and placing the code keeps the current pair', () async {
    await install(utf8.encode('code 1'), [('assets/logo.txt', utf8.encode('logo 1'))]);
    await restart();
    // Patch 2 recorded its assets, then the app died before its code replaced libapp.so.
    final tmp = File('${dir.path}/boot/libapp.so.tmp')..writeAsStringSync('code 2');
    final assets = await installer.assets.create();
    File('${assets.path}/logo').writeAsStringSync('logo 2');
    await installer.assets.link(tmp, assets);
    tmp.deleteSync();

    expect(library().readAsStringSync(), 'code 1');
    expect(await (await restart()).loadString('assets/logo.txt'), 'logo 1');
  });

  group('is refused, and leaves nothing behind,', () {
    final code = utf8.encode('patched code 1');

    Future<void> refused(List<int> bytes, {String? artifact, List<int>? archive}) async {
      await install(utf8.encode('code 0'), [('assets/logo.txt', utf8.encode('logo 0'))]);
      final before = assetDirs()..sort();
      final file = File('${dir.path}/download')..writeAsBytesSync(bytes);
      await expectLater(
        installer.install(file, artifact ?? signed(code, archive ?? const [])),
        throwsA(isA<PatchInstallException>()),
      );
      expect(library().readAsStringSync(), 'code 0');
      expect(assetDirs()..sort(), before);
      expect(await (await restart()).loadString('assets/logo.txt'), 'logo 0');
    }

    test('when the assets are not the ones the developer signed', () async {
      final archive = assetArchive([('assets/logo.txt', utf8.encode('new logo'))]);
      await refused(format2(format0(code), archive), artifact: sha256.convert(code).toString());
      await refused(
        format2(format0(code), archive),
        artifact: signed(
          code,
          assetArchive([
            ('assets/logo.txt', [1]),
          ]),
        ),
      );
    });

    final cases = <String, List<(String, List<int>)>>{
      'with assets out of order': [
        ('b', [1]),
        ('a', [2]),
      ],
      'with the same asset twice': [
        ('a', [1]),
        ('a', [2]),
      ],
      'with a path that leaves the directory': [
        ('../a', [1]),
      ],
      'with an absolute path': [
        ('/a', [1]),
      ],
      'with a backslash in a path': [
        (r'a\b', [1]),
      ],
      'with an empty path': [
        ('', [1]),
      ],
      'with an empty part in a path': [
        ('a//b', [1]),
      ],
    };
    for (final MapEntry(key: name, value: entries) in cases.entries) {
      test(name, () async {
        final archive = assetArchive(entries);
        await refused(format2(format0(code), archive), archive: archive);
      });
    }

    test('with too many assets', () async {
      final entries = [
        for (var i = 0; i < 501; i++) ('a/${i.toString().padLeft(4, '0')}', <int>[1]),
      ];
      final archive = assetArchive(entries);
      await refused(format2(format0(code), archive), archive: archive);
    });

    test('with assets too large', () async {
      final archive = [...u16(1), ...utf8.encode('a'), ...int64(100 * 1024 * 1024 + 1)];
      await refused(format2(format0(code), archive), archive: archive);
    });

    test('with a truncated archive', () async {
      final whole = assetArchive([('assets/logo.txt', utf8.encode('new logo'))]);
      for (final cut in [1, 3, 10, whole.length - 1]) {
        final archive = whole.sublist(0, cut);
        await refused(format2(format0(code), archive), archive: archive);
      }
    });

    test('with an archive that is not zlib', () async {
      await refused([...format2(format0(code), const []).take(13 + format0(code).length), 1, 2, 3, 4]);
    });

    test('with a code block that does not fit', () async {
      final archive = assetArchive([
        ('a', [1]),
      ]);
      for (final size in [-1, 0, 5, 1 << 40]) {
        await refused(format2(format0(code), archive, codeSize: size), archive: archive);
      }
    });

    test('with a code block that is itself of format 2, or not a patch', () async {
      final archive = assetArchive([
        ('a', [1]),
      ]);
      await refused(format2(format2(format0(code), archive), archive), archive: archive);
      await refused(format2(utf8.encode('not a patch at all'), archive), archive: archive);
    });

    test('when the code block is not the code the developer signed', () async {
      final archive = assetArchive([
        ('a', [1]),
      ]);
      await refused(format2(format0(utf8.encode('other code')), archive), archive: archive);
    });
  });

  test('Realbird.assets is the release bundle before any patch', () {
    expect(Realbird.assets, same(rootBundle));
  });
}
