import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:realbird/realbird.dart';

import 'support/patches.dart';

const appId = '0190a1b2-0000-7000-8000-000000000001';
const release = '1.4.0+12';
const target = RealbirdTarget('android', 'arm64');
const base = 'https://patches.example.com';

/// A stand-in for the Realbird server, driven by each test.
class FakeServer {
  Map<String, dynamic> checkAnswer = {'patch_available': false, 'rolled_back_patch_numbers': <int>[]};
  int checkStatus = 200;

  /// What the server answers to an event. Only events answered 2xx are recorded as received.
  int eventsStatus = 202;
  int eventAttempts = 0;
  List<int> download = const [];
  bool offline = false;

  final checks = <Map<String, dynamic>>[];
  final events = <Map<String, dynamic>>[];
  final requests = <http.Request>[];
  int downloads = 0;

  http.Client get client => MockClient((request) async {
    if (offline) throw const SocketException('offline');
    requests.add(request);
    switch (request.url.path) {
      case '/api/v1/patches/check':
        checks.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response(jsonEncode(checkAnswer), checkStatus);
      case '/api/v1/patches/events':
        eventAttempts++;
        if (eventsStatus ~/ 100 == 2) events.add(jsonDecode(request.body) as Map<String, dynamic>);
        return http.Response('{"ok":true}', eventsStatus);
      case '/download':
        downloads++;
        return http.Response.bytes(download, 200);
    }
    return http.Response('not found', 404);
  });
}

void main() {
  late SimpleKeyPair keyPair;
  late String publicKey;
  late Directory dir;
  late FakeServer server;

  Future<String> sign({
    int number = 1,
    required String artifactSha256,
    String forRelease = release,
    String platform = 'android',
    SimpleKeyPair? withKey,
  }) async {
    final message = ['realbird-patch-v1', appId, forRelease, platform, 'arm64', '$number', artifactSha256].join('\n');
    final signature = await Ed25519().sign(utf8.encode(message), keyPair: withKey ?? keyPair);
    return base64.encode(signature.bytes);
  }

  /// Makes the server offer patch [number] whose download is [bytes], and whose code once
  /// unpacked is [code] ("patched code <number>" by default).
  Future<void> offer(
    int number,
    List<int> bytes, {
    String? signature,
    String? downloadSha256,
    int? size,
    List<int>? code,
  }) async {
    final artifactSha256 = sha256.convert(code ?? utf8.encode('patched code $number')).toString();
    server.download = bytes;
    server.checkAnswer = {
      'patch_available': true,
      'patch': {
        'number': number,
        'download_url': '$base/download',
        'download_size': size ?? bytes.length,
        'download_sha256': downloadSha256 ?? sha256.convert(bytes).toString(),
        'artifact_sha256': artifactSha256,
        'signature': signature ?? await sign(number: number, artifactSha256: artifactSha256),
      },
      'rolled_back_patch_numbers': <int>[],
    };
  }

  // Every updater a test makes, so the test waits for their reports before cleaning up.
  final updaters = <RealbirdUpdater>[];

  RealbirdUpdater updater({String releaseVersion = release, bool reportEvents = true, PatchInstaller? installer}) {
    final updater = RealbirdUpdater(
      config: RealbirdConfig(appId: appId, baseUrl: base, publicKey: publicKey, reportEvents: reportEvents),
      target: target,
      releaseVersion: releaseVersion,
      directory: dir,
      installer: installer,
      httpClient: server.client,
    );
    updaters.add(updater);
    return updater;
  }

  setUp(() async {
    keyPair = await Ed25519().newKeyPair();
    final public = await keyPair.extractPublicKey();
    // DER SubjectPublicKeyInfo: fixed 12-byte Ed25519 header, then the key.
    publicKey = base64.encode(
      Uint8List.fromList([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00, ...public.bytes]),
    );
    dir = await Directory.systemTemp.createTemp('realbird_sdk_test');
    server = FakeServer();
  });

  tearDown(() async {
    // Reports are written and sent in the background: Windows cannot delete a file in use.
    for (final u in updaters) {
      await u.sendPendingEvents();
    }
    updaters.clear();
    await dir.delete(recursive: true);
  });

  test('reads realbird.yaml', () {
    final config = RealbirdConfig.fromYaml('app_id: $appId\nbase_url: $base/\npublic_key: abc\nauto_update: false\n');
    expect(config.appId, appId);
    expect(config.baseUrl, base);
    expect(config.autoUpdate, isFalse);
    expect(config.reportEvents, isTrue);
    expect(() => RealbirdConfig.fromYaml('app_id: $appId\n'), throwsFormatException);
  });

  test('nothing new: up to date, nothing stored', () async {
    final u = updater();
    final result = await u.update();
    expect(result.status, UpdateStatus.upToDate);
    expect(await u.currentPatch(), isNull);
    expect(server.checks.single, {
      'app_id': appId,
      'release_version': release,
      'platform': 'android',
      'arch': 'arm64',
      'channel': 'stable',
    });
  });

  test('a valid patch is downloaded, verified and stored', () async {
    await offer(1, utf8.encode('the diff'));
    final u = updater();

    expect(await u.checkForUpdate(), 1);
    expect(server.downloads, 0);

    final result = await u.update();
    expect(result.status, UpdateStatus.downloaded);
    expect(result.patchNumber, 1);

    final stored = (await u.currentPatch())!;
    expect(stored.number, 1);
    expect(await File(stored.path).readAsString(), 'the diff');
    expect(server.events, isEmpty);

    // A new updater (next app start) finds the patch again and announces it.
    final next = updater();
    expect((await next.currentPatch())!.number, 1);
    server.checkAnswer = {'patch_available': false, 'rolled_back_patch_numbers': <int>[]};
    await next.update();
    expect(server.checks.last['patch_number'], 1);
  });

  test('a corrupted download is refused and reported', () async {
    await offer(1, utf8.encode('the diff'), downloadSha256: 'a' * 64);
    final u = updater();
    final result = await u.update();
    expect(result.status, UpdateStatus.rejected);
    expect(await u.currentPatch(), isNull);
    expect(Directory('${dir.path}/patches').listSync(), isEmpty);
    await u.sendPendingEvents();
    expect(server.events.single['type'], 'install_failed');
    expect(server.events.single['patch_number'], 1);
  });

  test('a download of the wrong size is refused', () async {
    await offer(1, utf8.encode('the diff, and more than announced'), size: 4);
    final result = await updater().update();
    expect(result.status, UpdateStatus.rejected);
    expect(Directory('${dir.path}/patches').listSync(), isEmpty);
  });

  test('a patch signed by another key is refused before any download', () async {
    final stranger = await Ed25519().newKeyPair();
    final artifactSha256 = sha256.convert(utf8.encode('patched code 1')).toString();
    await offer(
      1,
      utf8.encode('evil'),
      signature: await sign(artifactSha256: artifactSha256, withKey: stranger),
    );
    final result = await updater().update();
    expect(result.status, UpdateStatus.rejected);
    expect(server.downloads, 0);
  });

  test('a signature for another release, platform or patch number is refused', () async {
    final artifactSha256 = sha256.convert(utf8.encode('patched code 1')).toString();
    for (final signature in [
      await sign(artifactSha256: artifactSha256, forRelease: '1.3.0+11'),
      await sign(artifactSha256: artifactSha256, platform: 'ios'),
      await sign(artifactSha256: artifactSha256, number: 2),
      'not base64!',
    ]) {
      await offer(1, utf8.encode('the diff'), signature: signature);
      expect((await updater().update()).status, UpdateStatus.rejected);
    }
    expect(server.downloads, 0);
  });

  test('a rolled back patch is dropped and reported', () async {
    await offer(2, utf8.encode('diff two'));
    final u = updater();
    await u.update();
    final path = (await u.currentPatch())!.path;

    server.checkAnswer = {
      'patch_available': false,
      'rolled_back_patch_numbers': [2],
    };
    final result = await u.update();
    expect(result.status, UpdateStatus.upToDate);
    expect(await u.currentPatch(), isNull);
    expect(File(path).existsSync(), isFalse);
    await u.sendPendingEvents();
    expect(server.events.single['type'], 'rolled_back');
    expect(server.events.single['patch_number'], 2);
  });

  test('after a rollback, the older patch still active is installed', () async {
    await offer(2, utf8.encode('diff two'));
    final u = updater();
    await u.update();

    await offer(1, utf8.encode('diff one'));
    server.checkAnswer['rolled_back_patch_numbers'] = [2];
    final result = await u.update();
    expect(result.status, UpdateStatus.downloaded);
    expect((await u.currentPatch())!.number, 1);
  });

  test('never goes back to an older patch on its own', () async {
    await offer(2, utf8.encode('diff two'));
    final u = updater();
    await u.update();

    await offer(1, utf8.encode('diff one'));
    final result = await u.update();
    expect(result.status, UpdateStatus.upToDate);
    expect((await u.currentPatch())!.number, 2);
    expect(server.downloads, 1);
  });

  test('a new release from the store wipes the patches of the previous one', () async {
    await offer(1, utf8.encode('the diff'));
    final old = updater();
    await old.update();
    final path = (await old.currentPatch())!.path;

    final fresh = updater(releaseVersion: '1.5.0+13');
    expect(await fresh.currentPatch(), isNull);
    expect(File(path).existsSync(), isFalse);
  });

  test('an unreachable or foreign server changes nothing', () async {
    await offer(1, utf8.encode('the diff'));
    final u = updater();
    await u.update();

    server.offline = true;
    expect((await u.update()).status, UpdateStatus.unreachable);
    expect(await u.checkForUpdate(), isNull);

    server.offline = false;
    server.checkStatus = 500;
    expect((await u.update()).status, UpdateStatus.unreachable);

    // A captive portal answering 200 with a login page.
    server.checkStatus = 200;
    server.checkAnswer = {'login': 'please'};
    expect((await u.update()).status, UpdateStatus.unreachable);

    expect((await u.currentPatch())!.number, 1);
  });

  test('a corrupted state file is treated as a fresh start', () async {
    await File('${dir.path}/state.json').writeAsString('{not json');
    final u = updater();
    expect(await u.currentPatch(), isNull);
    expect((await u.update()).status, UpdateStatus.upToDate);
  });

  test('no event is sent when reporting is off', () async {
    await offer(1, utf8.encode('the diff'), downloadSha256: 'a' * 64);
    final sdk = updater(reportEvents: false);
    expect((await sdk.update()).status, UpdateStatus.rejected);
    await sdk.sendPendingEvents();
    expect(server.events, isEmpty);
    expect(server.eventAttempts, 0);
    expect(File('${dir.path}/events.json').existsSync(), isFalse);
  });

  test('nothing sent to the server identifies the device or the user', () async {
    await offer(1, utf8.encode('the diff'), downloadSha256: 'a' * 64);
    final sdk = updater();
    await sdk.update();
    await sdk.sendPendingEvents();
    expect(server.events, isNotEmpty);

    const allowed = {'app_id', 'release_version', 'platform', 'arch', 'channel', 'patch_number', 'type'};
    for (final body in [...server.checks, ...server.events]) {
      expect(body.keys.toSet().difference(allowed), isEmpty);
    }
    for (final request in server.requests) {
      expect(request.headers.keys.map((k) => k.toLowerCase()).toSet().difference({'content-type', 'accept'}), isEmpty);
    }
  });

  test('concurrent updates share one run', () async {
    await offer(1, utf8.encode('the diff'));
    final u = updater();
    final results = await Future.wait([u.update(), u.update()]);
    expect(results.map((r) => r.status), everyElement(UpdateStatus.downloaded));
    expect(server.downloads, 1);
  });

  test('the first start survives the app asking for its patch while the update runs', () async {
    await offer(1, utf8.encode('patch'));
    final sdk = updater();
    final running = sdk.update();
    expect(await Future.wait([sdk.currentPatch(), sdk.currentPatch(), sdk.checkForUpdate()]), hasLength(3));
    expect((await running).status, UpdateStatus.downloaded);
  });

  group('Android installer', () {
    List<int> pack(String code) => [...'RBP1'.codeUnits, 0, ...zlib.encode(utf8.encode(code))];
    File library() => File('${dir.path}/boot/libapp.so');

    test('unpacks the patch where the loader reads it', () async {
      await offer(1, pack('patched code 1'));
      final result = await updater(installer: AndroidPatchInstaller(dir)).update();

      expect(result.status, UpdateStatus.downloaded);
      expect(library().readAsStringSync(), 'patched code 1');
    });

    test('refuses code that is not the one the developer signed', () async {
      await offer(1, pack('something else'));
      final sdk = updater(installer: AndroidPatchInstaller(dir));

      expect((await sdk.update()).status, UpdateStatus.rejected);
      expect(library().existsSync(), isFalse);
      expect(await sdk.currentPatch(), isNull);
      await sdk.sendPendingEvents();
      expect(server.events.single['type'], 'install_failed');
    });

    test('refuses a file that is not a Realbird patch', () async {
      await offer(1, utf8.encode('patched code 1'));
      expect((await updater(installer: AndroidPatchInstaller(dir)).update()).status, UpdateStatus.rejected);
      expect(library().existsSync(), isFalse);
    });

    test('a patch that crashed at startup is reported and never installed again', () async {
      await offer(1, pack('patched code 1'));
      final installer = AndroidPatchInstaller(dir);
      final first = updater(installer: installer);
      await first.update();
      await first.sendPendingEvents();

      // What the Android loader does after two starts that never reached Dart.
      library().deleteSync();
      File('${dir.path}/boot/failed').createSync();

      final sdk = updater(installer: installer);
      await sdk.confirmStart();
      expect(await sdk.currentPatch(), isNull);
      await sdk.sendPendingEvents();
      expect(server.events.map((e) => e['type']), ['installed', 'rolled_back']);

      expect((await sdk.update()).status, UpdateStatus.upToDate);
      expect(library().existsSync(), isFalse);
    });

    test('a patch dropped with a reinstall of the app is downloaded again', () async {
      await offer(1, pack('patched code 1'));
      final installer = AndroidPatchInstaller(dir);
      await updater(installer: installer).update();
      library().deleteSync();

      expect((await updater(installer: installer).update()).status, UpdateStatus.downloaded);
      expect(library().existsSync(), isTrue);
    });

    group('with a difference against the release', () {
      final release = utf8.encode('release code of 1.4.0+12');
      final code = utf8.encode('release code of 1.4.1+12, with a fix');

      /// The release code stored in the APK, as the Android loader describes it.
      void installApp(List<int> library) {
        File('${dir.path}/base.apk').writeAsBytesSync(apk({'lib/arm64-v8a/libapp.so': library}));
        Directory('${dir.path}/boot').createSync();
        File('${dir.path}/boot/locations').writeAsStringSync('apk=${dir.path}/base.apk\n');
      }

      // Same first 20 bytes, then all new.
      List<int> patch() => format1(
        codeSize: code.length,
        base: release,
        control: [(20, code.length - 20, 0)],
        diff: List.filled(20, 0),
        extra: code.sublist(20),
      );

      test('it is applied, and the code is the one the developer signed', () async {
        installApp(release);
        await offer(1, patch(), code: code);

        final result = await updater(installer: AndroidPatchInstaller(dir, arch: 'arm64')).update();
        expect(result.status, UpdateStatus.downloaded);
        expect(library().readAsBytesSync(), code);
      });

      test('made for another release, it is refused and reported', () async {
        installApp(utf8.encode('release code of 1.3.9+11'));
        await offer(1, patch(), code: code);

        final sdk = updater(installer: AndroidPatchInstaller(dir, arch: 'arm64'));
        expect((await sdk.update()).status, UpdateStatus.rejected);
        expect(library().existsSync(), isFalse);
        expect(await sdk.currentPatch(), isNull);
        await sdk.sendPendingEvents();
        expect(server.events.single['type'], 'install_failed');
      });
    });

    test('an installed patch is reported once, with nothing that identifies the device', () async {
      await offer(1, pack('patched code 1'));
      final sdk = updater(installer: AndroidPatchInstaller(dir));
      expect((await sdk.update()).status, UpdateStatus.downloaded);
      await sdk.sendPendingEvents();
      expect(server.events.single, {
        'app_id': appId,
        'release_version': release,
        'platform': 'android',
        'arch': 'arm64',
        'patch_number': 1,
        'type': 'installed',
      });

      // Later checks, and the next start, do not report it again.
      server.checkAnswer = {'patch_available': false, 'rolled_back_patch_numbers': <int>[]};
      await sdk.update();
      final next = updater(installer: AndroidPatchInstaller(dir));
      await next.update();
      await next.sendPendingEvents();
      expect(server.events, hasLength(1));
    });

    test('an event the server did not get is sent after a later check', () async {
      await offer(1, pack('patched code 1'));
      server.eventsStatus = 503;
      final sdk = updater(installer: AndroidPatchInstaller(dir));
      await sdk.update();
      await sdk.sendPendingEvents();
      expect(server.events, isEmpty);

      // Next start: the server is back.
      server.eventsStatus = 202;
      server.checkAnswer = {'patch_available': false, 'rolled_back_patch_numbers': <int>[]};
      final next = updater(installer: AndroidPatchInstaller(dir));
      await next.update();
      await next.sendPendingEvents();
      expect(server.events.single, containsPair('type', 'installed'));

      await next.sendPendingEvents();
      expect(server.events, hasLength(1));
    });

    test('an event refused for good is not sent again', () async {
      await offer(1, pack('patched code 1'));
      server.eventsStatus = 422;
      final sdk = updater(installer: AndroidPatchInstaller(dir));
      await sdk.update();
      await sdk.sendPendingEvents();
      final attempts = server.eventAttempts;
      expect(attempts, 1);

      server.checkAnswer = {'patch_available': false, 'rolled_back_patch_numbers': <int>[]};
      await sdk.update();
      await sdk.sendPendingEvents();
      expect(server.eventAttempts, attempts);
    });

    test('a patch downloaded by a start that ended before installing it is not downloaded again', () async {
      final bytes = pack('patched code 1');
      await offer(1, bytes);
      // The state of the previous start: no patch yet. It wrote the whole download, then
      // the app was closed before the patch was installed.
      await updater(installer: AndroidPatchInstaller(dir)).currentPatch();
      File('${dir.path}/patches/1.partial')
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes);

      final sdk = updater(installer: AndroidPatchInstaller(dir));
      expect((await sdk.update()).status, UpdateStatus.downloaded);
      expect(server.downloads, 0);
      expect(library().readAsStringSync(), 'patched code 1');
    });

    test('a partial download left by a previous start is downloaded again', () async {
      final bytes = pack('patched code 1');
      await offer(1, bytes);
      await updater(installer: AndroidPatchInstaller(dir)).currentPatch();
      File('${dir.path}/patches/1.partial')
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes.sublist(0, bytes.length - 3));

      expect((await updater(installer: AndroidPatchInstaller(dir)).update()).status, UpdateStatus.downloaded);
      expect(server.downloads, 1);
      expect(library().readAsStringSync(), 'patched code 1');
    });

    test('a withdrawn patch stops being loaded', () async {
      await offer(1, pack('patched code 1'));
      final sdk = updater(installer: AndroidPatchInstaller(dir));
      await sdk.update();

      server.checkAnswer = {
        'patch_available': false,
        'rolled_back_patch_numbers': [1],
      };
      await sdk.update();
      expect(library().existsSync(), isFalse);
    });
  });
}
