/// Realbird: code push for Flutter. Checks for, downloads and verifies Dart patches.
library;

import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'src/assets.dart';
import 'src/config.dart';
import 'src/foreground.dart';
import 'src/installer.dart';
import 'src/updater.dart';

export 'src/assets.dart' show PatchAssetBundle;
export 'src/config.dart' show RealbirdConfig, RealbirdTarget;
export 'src/installer.dart' show AndroidPatchInstaller, PatchInstallException, PatchInstaller;
export 'src/updater.dart' show RealbirdUpdater, StoredPatch, UpdateResult, UpdateStatus;

/// Entry point of the SDK.
///
/// ```dart
/// void main() async {
///   WidgetsFlutterBinding.ensureInitialized();
///   await Realbird.initialize();
///   // Images, animations and data files a patch brings (see [assets]).
///   runApp(DefaultAssetBundle(bundle: Realbird.assets, child: const MyApp()));
/// }
/// ```
///
/// The API and its behaviour are the same on Android and iOS.
class Realbird {
  Realbird._(this._updater, [this._assets]);

  static Realbird? _instance;

  /// The app's assets as of the patch it runs: the files the patch brought, the release's
  /// for the rest. [rootBundle] when no patch with assets is in place, or before
  /// [initialize].
  ///
  /// Put it above the app, so that `Image.asset` and `DefaultAssetBundle.of(context)`
  /// read the patched files: `runApp(DefaultAssetBundle(bundle: Realbird.assets, child: app))`.
  /// Read through it too what the app loads itself (`Realbird.assets.loadString(...)`):
  /// [rootBundle] only ever serves the release's files.
  static AssetBundle get assets => _instance?._assets ?? rootBundle;

  final AssetBundle? _assets;

  /// The instance created by [initialize].
  static Realbird get instance =>
      _instance ?? (throw StateError('Call Realbird.initialize() before using Realbird.instance.'));

  final RealbirdUpdater? _updater;

  /// Reads `realbird.yaml` from the app's assets and, unless `auto_update: false` is set
  /// there, starts looking for a patch in the background. Never delays startup on the
  /// network, and never throws because the server is unreachable.
  ///
  /// Calls made while it runs, or after, get the same instance: only one looks for patches.
  ///
  /// Throws a [FormatException] when realbird.yaml is missing from the assets or invalid:
  /// that is a build mistake, better seen at once than discovered in production.
  static Future<Realbird> initialize({String configAsset = 'realbird.yaml', AssetBundle? bundle}) async {
    final existing = _instance;
    if (existing != null) return existing;
    final running = _initializing ??= _initialize(configAsset, bundle);
    try {
      return await running;
    } catch (_) {
      // A failed start can be tried again.
      if (identical(_initializing, running)) _initializing = null;
      rethrow;
    }
  }

  static Future<Realbird>? _initializing;

  static Future<Realbird> _initialize(String configAsset, AssetBundle? bundle) async {
    final String source;
    try {
      source = await (bundle ?? rootBundle).loadString(configAsset);
    } on FlutterError {
      throw FormatException('$configAsset is not in the app assets. Add it under "flutter: assets:" in pubspec.yaml.');
    }
    final config = RealbirdConfig.fromYaml(source);

    final target = currentTarget();
    if (target == null) return _instance = Realbird._(null);

    final info = await PackageInfo.fromPlatform();
    final support = await getApplicationSupportDirectory();
    final directory = Directory(p.join(support.path, 'realbird'));
    // iOS keeps its patches on disk until the interpreter engine exists.
    final installer = target.platform == 'android' ? AndroidPatchInstaller(directory, arch: target.arch) : null;
    final updater = RealbirdUpdater(
      config: config,
      target: target,
      releaseVersion: '${info.version}+${info.buildNumber}',
      directory: directory,
      installer: installer,
    );
    await updater.confirmStart();
    await installer?.setBackgroundRestart(config.restartInBackground ? config.restartAfter : null);
    // The assets that came with the code the loader started: they stay the same until the
    // next start, whatever is installed meanwhile.
    final patched = await installer?.assets.activate();
    final realbird = Realbird._(updater, patched == null ? null : PatchAssetBundle(patched));
    _instance = realbird;
    if (config.autoUpdate) {
      ForegroundChecks(interval: config.checkInterval, check: () => realbird.update()).start();
    }
    return realbird;
  }

  /// The target patches are built for on this device, or null where Realbird does not
  /// apply (desktop, web, simulators): there the SDK does nothing.
  static RealbirdTarget? currentTarget() {
    final abi = Abi.current();
    if (abi == Abi.androidArm64) return const RealbirdTarget('android', 'arm64');
    if (abi == Abi.androidArm) return const RealbirdTarget('android', 'arm');
    if (abi == Abi.androidX64) return const RealbirdTarget('android', 'x64');
    if (abi == Abi.iosArm64) return const RealbirdTarget('ios', 'arm64');
    return null;
  }

  /// Whether patches exist for the platform the app runs on.
  bool get isSupported => _updater != null;

  /// Number of the verified patch on disk for this release, or null.
  Future<int?> currentPatchNumber() async => (await _updater?.currentPatch())?.number;

  /// Number of a newer patch waiting on the server, or null. Downloads nothing.
  Future<int?> checkForUpdate() async => _updater?.checkForUpdate();

  /// Downloads and verifies the newest patch, if any. It takes effect at the next start.
  Future<UpdateResult> update() async => await _updater?.update() ?? const UpdateResult(UpdateStatus.upToDate);
}
