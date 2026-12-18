import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'config.dart';
import 'installer.dart';
import 'signature.dart';

/// What [RealbirdUpdater.update] ended with.
enum UpdateStatus {
  /// No newer patch exists for this release.
  upToDate,

  /// A patch was downloaded and verified. It takes effect the next time the app starts.
  downloaded,

  /// The server could not be reached, or did not answer like a Realbird server.
  /// Nothing changed; trying again later is safe.
  unreachable,

  /// A patch was offered but refused: wrong size, wrong hash or invalid signature.
  rejected,
}

class UpdateResult {
  const UpdateResult(this.status, {this.patchNumber, this.reason});

  final UpdateStatus status;

  /// The patch concerned, when there is one.
  final int? patchNumber;

  /// Why, for [UpdateStatus.unreachable] and [UpdateStatus.rejected].
  final String? reason;

  @override
  String toString() => 'UpdateResult(${status.name}, patch: $patchNumber${reason == null ? '' : ', $reason'})';
}

/// A verified patch waiting on disk.
class StoredPatch {
  const StoredPatch({required this.number, required this.path, required this.artifactSha256, required this.signature});

  final int number;

  /// The downloaded diff. The engine applies it to the release's code at startup.
  final String path;

  /// SHA-256 the code must have once the diff is applied. Checked by the engine.
  final String artifactSha256;
  final String signature;

  Map<String, dynamic> _toJson() => {
    'number': number,
    'path': path,
    'artifact_sha256': artifactSha256,
    'signature': signature,
  };

  static StoredPatch? _fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final number = json['number'], path = json['path'], hash = json['artifact_sha256'], signature = json['signature'];
    if (number is! int || path is! String || hash is! String || signature is! String) return null;
    return StoredPatch(number: number, path: path, artifactSha256: hash, signature: signature);
  }
}

/// Checks for, downloads, verifies and stores patches (SPEC § 8, steps 2 to 5).
///
/// It is plain Dart and behaves identically on Android and iOS. It does not make a patch
/// run: applying the stored patch at startup is the Realbird engine's job.
class RealbirdUpdater {
  RealbirdUpdater({
    required this.config,
    required this.target,
    required this.releaseVersion,
    required this.directory,
    this.installer,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 30),
    this.maxPatchBytes = 256 * 1024 * 1024,
  }) : _http = httpClient ?? http.Client();

  final RealbirdConfig config;
  final RealbirdTarget target;

  /// The app's version and build number, e.g. "1.4.0+12". A patch only fits this release.
  final String releaseVersion;

  /// Private app storage where patches and state are kept.
  final Directory directory;

  /// Makes a downloaded patch the code of the next start. Without one (iOS, until its
  /// engine exists) patches are downloaded and verified, and stay without effect.
  final PatchInstaller? installer;
  final Duration timeout;
  final int maxPatchBytes;
  final http.Client _http;

  Future<UpdateResult>? _running;

  File get _stateFile => File(p.join(directory.path, 'state.json'));

  /// The verified patch on disk for this release, if any.
  Future<StoredPatch?> currentPatch() async => (await _loadState()).patch;

  /// Asks the server whether a newer patch exists, without downloading it.
  /// Returns its number, or null when up to date or when the server cannot be reached.
  Future<int?> checkForUpdate() async {
    final state = await _loadState();
    try {
      final answer = await _check(state.patch?.number);
      final patch = answer['patch'];
      if (answer['patch_available'] != true || patch is! Map<String, dynamic>) return null;
      final number = patch['number'];
      return number is int && _isAcceptable(number, state, _rolledBack(answer)) ? number : null;
    } on _Unreachable {
      return null;
    }
  }

  /// Call once at startup, before [update]. If the previous starts crashed with the
  /// installed patch, it is marked bad for good and the developer is told; otherwise
  /// the loader learns that this start went fine.
  Future<void> confirmStart() async {
    final installer = this.installer;
    if (installer == null) return;
    if (await installer.takeBootFailure()) {
      final state = await _loadState(trustInstaller: true);
      final failed = state.patch;
      if (failed != null) {
        await _delete(File(failed.path));
        await _saveState(_State(releaseVersion: releaseVersion, patch: null, bad: [...state.bad, failed.number]));
        await _report(failed.number, 'rolled_back');
      }
    }
    await installer.confirmBoot();
  }

  /// Checks for a patch and, if there is one, downloads, verifies and stores it.
  /// Never throws for network or verification problems; see [UpdateStatus].
  /// Concurrent calls share one run.
  Future<UpdateResult> update() => _running ??= _update().whenComplete(() => _running = null);

  Future<UpdateResult> _update() async {
    var state = await _loadState();

    final Map<String, dynamic> answer;
    try {
      answer = await _check(state.patch?.number);
    } on _Unreachable catch (e) {
      return UpdateResult(UpdateStatus.unreachable, reason: e.reason);
    }
    // The server answers: events a previous start could not send go out now.
    unawaited(sendPendingEvents());

    // A patch the developer withdrew is dropped before anything else.
    final rolledBack = _rolledBack(answer);
    final installed = state.patch;
    if (installed != null && rolledBack.contains(installed.number)) {
      await _delete(File(installed.path));
      await installer?.uninstall();
      state = _State(releaseVersion: releaseVersion, patch: null, bad: state.bad);
      await _saveState(state);
      await _report(installed.number, 'rolled_back');
    }

    final offered = answer['patch'];
    if (answer['patch_available'] != true || offered is! Map<String, dynamic>) {
      return UpdateResult(UpdateStatus.upToDate, patchNumber: state.patch?.number);
    }

    final number = offered['number'];
    final url = offered['download_url'];
    final size = offered['download_size'];
    final downloadSha256 = offered['download_sha256'];
    final artifactSha256 = offered['artifact_sha256'];
    final signature = offered['signature'];
    if (number is! int ||
        url is! String ||
        size is! int ||
        downloadSha256 is! String ||
        artifactSha256 is! String ||
        signature is! String) {
      return const UpdateResult(UpdateStatus.unreachable, reason: 'The server sent an incomplete patch description.');
    }

    // Never go back to an older patch, a withdrawn one, or one that already failed here.
    if (!_isAcceptable(number, state, rolledBack)) {
      return UpdateResult(UpdateStatus.upToDate, patchNumber: state.patch?.number);
    }

    Future<UpdateResult> reject(String reason) async {
      await _report(number, 'install_failed');
      return UpdateResult(UpdateStatus.rejected, patchNumber: number, reason: reason);
    }

    // The signature is checked before downloading anything: a patch that is not signed
    // by the developer's key is not worth a single byte.
    final signed = await verifyPatchSignature(
      publicKey: config.publicKey,
      signature: signature,
      appId: config.appId,
      releaseVersion: releaseVersion,
      platform: target.platform,
      arch: target.arch,
      patchNumber: number,
      artifactSha256: artifactSha256,
    );
    if (!signed) return reject('Invalid signature.');

    if (size <= 0 || size > maxPatchBytes) return reject('Unacceptable patch size ($size bytes).');

    final patchesDir = Directory(p.join(directory.path, 'patches'));
    await patchesDir.create(recursive: true);
    final partial = File(p.join(patchesDir.path, '$number.partial'));
    String? digest;
    // The app may have been closed after downloading, while installing (slow on small
    // phones): a complete file with the announced hash is not downloaded again.
    if (await _isDownloaded(partial, size, downloadSha256)) {
      digest = downloadSha256.toLowerCase();
    } else {
      try {
        digest = await _download(Uri.parse(url), partial, size);
      } on _Unreachable catch (e) {
        await _delete(partial);
        return UpdateResult(UpdateStatus.unreachable, patchNumber: number, reason: e.reason);
      }
    }
    if (digest != downloadSha256.toLowerCase()) {
      await _delete(partial);
      return reject(
        digest == null
            ? 'The download does not have the announced size.'
            : 'The download is corrupted (hash mismatch).',
      );
    }

    try {
      await installer?.install(partial, artifactSha256);
    } on PatchInstallException catch (e) {
      await _delete(partial);
      return reject(e.reason);
    } on FileSystemException catch (e) {
      await _delete(partial);
      return reject('The patch cannot be written (${e.message}).');
    }

    final finalFile = await partial.rename(p.join(patchesDir.path, '$number.patch'));
    final previous = state.patch;
    await _saveState(
      _State(
        releaseVersion: releaseVersion,
        patch: StoredPatch(
          number: number,
          path: finalFile.path,
          artifactSha256: artifactSha256.toLowerCase(),
          signature: signature,
        ),
        bad: state.bad,
      ),
    );
    if (previous != null && previous.path != finalFile.path) await _delete(File(previous.path));

    // Only where the patch runs at the next start: on iOS, until its engine exists, a
    // downloaded patch stays without effect and is not an installation.
    if (installer != null) await _report(number, 'installed');

    return UpdateResult(UpdateStatus.downloaded, patchNumber: number);
  }

  bool _isAcceptable(int number, _State state, List<int> rolledBack) =>
      number > (state.patch?.number ?? 0) && !rolledBack.contains(number) && !state.bad.contains(number);

  List<int> _rolledBack(Map<String, dynamic> answer) {
    final list = answer['rolled_back_patch_numbers'];
    return list is List ? list.whereType<int>().toList() : const [];
  }

  Future<Map<String, dynamic>> _check(int? installed) async {
    final http.Response response;
    try {
      response = await _http
          .post(
            Uri.parse('${config.baseUrl}/api/v1/patches/check'),
            headers: const {'Content-Type': 'application/json', 'Accept': 'application/json'},
            body: jsonEncode({
              'app_id': config.appId,
              'release_version': releaseVersion,
              'platform': target.platform,
              'arch': target.arch,
              'channel': 'stable',
              'patch_number': ?installed,
            }),
          )
          .timeout(timeout);
    } on Exception catch (e) {
      throw _Unreachable('Cannot reach the server ($e).');
    }
    if (response.statusCode != 200) throw _Unreachable('The server answered ${response.statusCode}.');
    try {
      final json = jsonDecode(response.body);
      if (json is Map<String, dynamic> && json['patch_available'] is bool) return json;
    } on FormatException {
      // Falls through: a captive portal or proxy answered, not our server.
    }
    throw const _Unreachable('The answer did not come from a Realbird server.');
  }

  /// Streams [url] into [file]. Returns the SHA-256 of what was written, or null when
  /// the size is not [expectedSize].
  Future<String?> _download(Uri url, File file, int expectedSize) async {
    final sink = file.openWrite();
    final output = _DigestSink();
    final hasher = sha256.startChunkedConversion(output);
    var received = 0;
    try {
      final response = await _http.send(http.Request('GET', url)).timeout(timeout);
      if (response.statusCode != 200) throw _Unreachable('Download failed (${response.statusCode}).');
      await for (final chunk in response.stream.timeout(timeout)) {
        received += chunk.length;
        if (received > expectedSize) return null; // Stop early: never fill the disk.
        hasher.add(chunk);
        sink.add(chunk);
      }
    } on _Unreachable {
      rethrow;
    } on Exception catch (e) {
      throw _Unreachable('Download interrupted ($e).');
    } finally {
      await sink.close();
    }
    if (received != expectedSize) return null;
    hasher.close();
    return output.value.toString();
  }

  /// Whether [file] is already the whole download: [size] bytes with [sha256Hex].
  Future<bool> _isDownloaded(File file, int size, String sha256Hex) async {
    try {
      if (!await file.exists() || await file.length() != size) return false;
      return (await sha256.bind(file.openRead()).first).toString() == sha256Hex.toLowerCase();
    } on FileSystemException {
      return false;
    }
  }

  File get _eventsFile => File(p.join(directory.path, 'events.json'));

  /// Events waiting to be sent are kept at most this many, the oldest dropped first.
  static const maxPendingEvents = 50;

  Future<void> _eventsLock = Future.value();
  Future<void>? _sending;
  bool _sendAgain = false;
  int _eventCounter = 0;

  /// Runs [action] alone on the events file, whatever else is reading or writing it.
  Future<T> _withEvents<T>(Future<T> Function() action) {
    final result = _eventsLock.then((_) => action());
    _eventsLock = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Records [type] for [patchNumber] on disk, then tries to send it. An event that cannot
  /// be sent now (offline, server down, app closed right away) goes out after a later check.
  /// Reporting never delays an update on the network, and never breaks it.
  Future<void> _report(int patchNumber, String type) async {
    if (!config.reportEvents) return;
    final event = {
      // Local only, to remove the event once sent: never sent to the server.
      'id': '${DateTime.now().microsecondsSinceEpoch}-${_eventCounter++}',
      'app_id': config.appId,
      'release_version': releaseVersion,
      'platform': target.platform,
      'arch': target.arch,
      'patch_number': patchNumber,
      'type': type,
    };
    try {
      await _withEvents(() async {
        final pending = [...await _readEvents(), event];
        final excess = pending.length - maxPendingEvents;
        await _writeEvents(excess > 0 ? pending.skip(excess) : pending);
      });
    } on FileSystemException {
      // Without the file, the event is still sent below if the server is reachable.
      unawaited(_send(event));
      return;
    }
    unawaited(sendPendingEvents());
  }

  /// Sends the events recorded on this device and not yet received by the server. Completes
  /// when they are sent, or when the server cannot be reached (they stay for next time).
  /// Never throws. Calls made while a send runs share it, and it goes round once more for
  /// whatever they recorded.
  Future<void> sendPendingEvents() {
    if (!config.reportEvents) return Future.value();
    _sendAgain = true;
    return _sending ??= _sendPendingEvents();
  }

  Future<void> _sendPendingEvents() async {
    try {
      while (_sendAgain) {
        _sendAgain = false;
        if (!await _sendRecordedEvents()) return; // The server is out of reach: next time.
      }
    } on FileSystemException {
      // Next time.
    } finally {
      // Cleared here and not after completion, so a call made from now on starts a new run.
      _sending = null;
    }
  }

  /// Sends the recorded events in order and forgets those sent. False when one could not be.
  Future<bool> _sendRecordedEvents() async {
    final pending = await _withEvents(_readEvents);
    final done = <Object?>{};
    var reachable = true;
    for (final event in pending) {
      if (!await _send(event)) {
        reachable = false;
        break;
      }
      done.add(event['id']);
    }
    if (done.isNotEmpty) {
      await _withEvents(() async {
        await _writeEvents((await _readEvents()).where((e) => !done.contains(e['id'])));
      });
    }
    return reachable;
  }

  /// True when the server received [event], or refused it for good (an app or a patch it
  /// does not know): keeping it would only repeat the refusal.
  Future<bool> _send(Map<String, dynamic> event) async {
    try {
      final response = await _http
          .post(
            Uri.parse('${config.baseUrl}/api/v1/patches/events'),
            headers: const {'Content-Type': 'application/json', 'Accept': 'application/json'},
            body: jsonEncode({...event}..remove('id')),
          )
          .timeout(timeout);
      final status = response.statusCode;
      return status < 500 && status != 408 && status != 429;
    } on Exception {
      return false;
    }
  }

  Future<List<Map<String, dynamic>>> _readEvents() async {
    try {
      if (!await _eventsFile.exists()) return [];
      final json = jsonDecode(await _eventsFile.readAsString());
      return json is List ? json.whereType<Map<String, dynamic>>().toList() : [];
    } on FormatException {
      return []; // A damaged file is replaced at the next write.
    }
  }

  Future<void> _writeEvents(Iterable<Map<String, dynamic>> events) async {
    await directory.create(recursive: true);
    final tmp = File('${_eventsFile.path}.tmp');
    await tmp.writeAsString(jsonEncode(events.toList()), flush: true);
    await tmp.rename(_eventsFile.path);
  }

  Future<void>? _prepared;

  /// [trustInstaller]: keep a patch whose installed code was just set aside by the loader.
  Future<_State> _loadState({bool trustInstaller = false}) async {
    // Done once, and awaited by everyone: at the very first start, the background update
    // and the app's own calls would otherwise both reset the storage at the same time.
    await (_prepared ??= _prepare());
    return await _readState(trustInstaller: trustInstaller) ??
        _State(releaseVersion: releaseVersion, patch: null, bad: const []);
  }

  /// First run, corrupted state, or the app was updated from the store: patches of
  /// another release must never be reused.
  Future<void> _prepare() async {
    if (await _readState(trustInstaller: true) != null) return;
    final patches = Directory(p.join(directory.path, 'patches'));
    if (await patches.exists()) await patches.delete(recursive: true);
    await installer?.uninstall();
    await _saveState(_State(releaseVersion: releaseVersion, patch: null, bad: const []));
  }

  /// The state on disk, or null when there is none for this release.
  Future<_State?> _readState({required bool trustInstaller}) async {
    try {
      if (await _stateFile.exists()) {
        final json = jsonDecode(await _stateFile.readAsString());
        if (json is Map<String, dynamic> && json['release_version'] == releaseVersion) {
          final patch = StoredPatch._fromJson(json['patch']);
          final bad = json['bad'];
          return _State(
            releaseVersion: releaseVersion,
            // A state pointing at a file that is gone is treated as "no patch". So is a
            // patch the loader dropped because the app itself was reinstalled.
            patch:
                patch != null &&
                    await File(patch.path).exists() &&
                    (trustInstaller || installer == null || await installer!.isInstalled())
                ? patch
                : null,
            bad: bad is List ? bad.whereType<int>().toList() : const [],
          );
        }
      }
    } on FormatException {
      // A corrupted state file is discarded by the caller.
    } on FileSystemException {
      // Same.
    }
    return null;
  }

  /// Written to a temporary file then renamed, so a crash never leaves half a state.
  Future<void> _saveState(_State state) async {
    await directory.create(recursive: true);
    final tmp = File('${_stateFile.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({'release_version': state.releaseVersion, 'patch': state.patch?._toJson(), 'bad': state.bad}),
      flush: true,
    );
    await tmp.rename(_stateFile.path);
  }

  Future<void> _delete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Leftovers are cleaned on the next release change.
    }
  }

  void close() => _http.close();
}

class _State {
  const _State({required this.releaseVersion, required this.patch, required this.bad});

  final String releaseVersion;
  final StoredPatch? patch;

  /// Patches that crashed the app on this device. Never retried.
  final List<int> bad;
}

class _Unreachable implements Exception {
  const _Unreachable(this.reason);

  final String reason;
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
