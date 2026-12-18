# Realbird

Code push for Flutter. Ship a fix to the apps already installed on your users' devices, in
minutes, without publishing a new version to the stores: Dart code, images, animations and
data files. This package is the part that
lives in your app; the [Realbird CLI](https://github.com/WeRealbird/realbird-cli) sends the
patches.

> **Available on Android.** A patch is downloaded, verified and **runs at the next start**,
> with the Flutter you already use: no modified engine to install. **iOS: in progress.**

Full guide: [realbird.dev/en/docs/quickstart](https://realbird.dev/en/docs/quickstart/).

## What it does

- Patches your Dart code and your assets (images, animations, data files) together.
- Asks the Realbird server for a patch in the background, at startup and each time the app
  comes back to the foreground (at most once every 10 minutes by default).
- Refuses any patch that is not signed with your key, for this app, release, platform,
  architecture and patch number. The signature is checked before anything is downloaded.
- Downloads only what changed since your release (a few kilobytes for a small fix), checks
  its size and hash, unpacks it into the app's private storage and
  checks that the unpacked code is exactly the one you signed.
- On Android, runs the patch at the next start, with the stock Flutter engine.
- Falls back on its own: if the app opens twice with a patch without reaching Dart, the patch
  is set aside for good, the app runs the release again and the server is told.
- Drops a patch you rolled back, and never goes back to an older one on its own.
- Forgets the patch when the app is updated or reinstalled.
- Tells your dashboard how many installs each patch reached. Reports wait on the device
  until the network is back.
- Sends nothing that identifies the device or the user.

## Good to know

- iOS: in progress.
- Patches are kept in the app's private storage, which only the app can write.
- A patch changes Dart code and assets. A plugin, native code, fonts, shaders, the app icon
  and the splash screen need a new release, and so does a Material or Cupertino
  icon your release did not use yet.
- A patch carries up to 500 files and 100 MB of assets.
- Apps that use Flutter's deferred components do not receive patches: they stay on their
  release.

## Use

1. Install the CLI and create your account, then register your app from its root folder:

   ```bash
   dart pub global activate --source git https://github.com/WeRealbird/realbird-cli
   realbird signup
   realbird init
   ```

   `realbird init` writes `realbird.yaml` and creates your signing key. Back that key up.

2. Add the package:

   ```bash
   flutter pub add realbird
   ```

3. Ship `realbird.yaml` with the app, in `pubspec.yaml`:

   ```yaml
   flutter:
     assets:
       - realbird.yaml
   ```

4. Start it, after `WidgetsFlutterBinding.ensureInitialized()`:

   ```dart
   import 'package:flutter/widgets.dart';
   import 'package:realbird/realbird.dart';

   Future<void> main() async {
     WidgetsFlutterBinding.ensureInitialized();
     await Realbird.initialize();
     runApp(DefaultAssetBundle(bundle: Realbird.assets, child: const MyApp()));
   }
   ```

   `DefaultAssetBundle` is what lets patches update your assets: `Image.asset` and
   `DefaultAssetBundle.of(context)` then read the patched files.

That is all: the check runs in the background and never delays startup. No change to the
Android project is needed.

Then, with the CLI: `realbird release android`, **install the APK it built before
changing any code**, change some Dart code or an image, `realbird patch android`. Open the app (it
downloads the patch), close it completely (swipe it out of the recent apps) and open it
again: the patch runs. `realbird patch rollback <number>` withdraws it, with two launches too.

### When nothing seems to happen

- **Two launches.** The first downloads the patch, the second applies it. Sending the app to
  the background is not closing it.
- **Install order.** `flutter install` installs the latest build. Run after `realbird patch`,
  it installs the modified code directly and you are no longer testing the patch.
- **Settings frozen in the release.** A missing `Realbird.initialize()` in `main()`, or
  `realbird.yaml` missing from the assets, cannot be fixed by a patch. Fix them, raise `version` in `pubspec.yaml`, and release again.
- **What a patch cannot change.** A plugin, Android or iOS code, fonts, shaders, the app icon
  and the splash screen need a new release, and so does a Material or Cupertino
  icon your release did not use yet.
- **An image did not change.** Check that `main` wraps your app in
  `DefaultAssetBundle(bundle: Realbird.assets, …)`, and that the release was built with this
  version of the package or later.

The `INTERNET` permission needs no action: the package declares it itself.

To drive it yourself, set `auto_update: false` in `realbird.yaml`, then:

```dart
final number = await Realbird.instance.checkForUpdate(); // null when up to date
final result = await Realbird.instance.update();
if (result.status == UpdateStatus.downloaded) {
  // Patch result.patchNumber takes effect at the next start.
}
```

`update()` never throws for network or verification problems. Its `status` is one of:

| `UpdateStatus` | Meaning |
|---|---|
| `upToDate` | No newer patch for this release. |
| `downloaded` | A patch was downloaded, verified and installed; it takes effect at the next start (Android). |
| `unreachable` | The server could not be reached. Nothing changed; trying again is safe. |
| `rejected` | A patch was offered but refused: invalid signature, wrong size, wrong hash, or unpacked code that is not the one you signed. |

## Assets in patches

A patch can change the images, animations and data files of your app, along with its Dart
code. Both change together at the next start, and rolling a patch back removes both.

- Wrap your app once: `runApp(DefaultAssetBundle(bundle: Realbird.assets, child: const MyApp()));`.
- `Image.asset(...)` and `DefaultAssetBundle.of(context)` need nothing else.
- For direct reads, use `Realbird.assets` instead of `rootBundle`, which only serves the files
  of the release:

  ```dart
  final plans = await Realbird.assets.loadString('assets/data/plans.json');
  ```

Limits: 500 files and 100 MB of assets per patch. The release must have been built with
version 0.0.3 or later of this package; for an older release, send the code alone with
`realbird patch android --skip-assets`.

## Configuration

`realbird.yaml`, written by `realbird init`:

| Key | Default | Role |
|---|---|---|
| `app_id` | required | Your app |
| `base_url` | required | Address of the server, written by `realbird init` |
| `public_key` | required | Ed25519 public key patches must be signed with |
| `auto_update` | `true` | `false`: the app decides when to check |
| `check_interval_minutes` | `10` | Minimum time between two checks when the app comes back to the foreground |
| `restart_in_background` | `false` | Android. `true`: apply a ready patch by restarting the app while it is in the background |
| `restart_after_minutes` | `2` | Time in the background before that restart |
| `report_events` | `true` | `false`: installs, failed installs and rollbacks are not reported |

### Applying a patch without waiting for the next launch

By default a patch takes effect the next time the app starts. On Android you can go further:

```yaml
restart_in_background: true
restart_after_minutes: 2
```

When a patch is ready and the app has been in the background for two minutes, it restarts
without showing anything. Your users come back to the new code without having closed the app.
It never happens while the app is in use, playing audio or running a foreground service.

## Platforms

Android (arm64, arm, x64). iOS: in progress. On desktop, web and the iOS simulator the package
does nothing (`Realbird.instance.isSupported` is false). Requires Flutter 3.50 or later.

The package is a Flutter plugin that registers itself: you write no native code.

Patches and state live in the app's private storage (Application Support), under `realbird/`.

## License

MIT, see [LICENSE](LICENSE).
