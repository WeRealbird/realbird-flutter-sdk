# realbird-flutter-sdk

Flutter package for Realbird, open source and self-hostable code push for Flutter.
The package is named `realbird`.

> **Status: public test on Android.** A patch is downloaded, verified and **runs at the next
> start**, with the stock Flutter: no modified engine to install. Verified so far on an x64
> emulator; a real phone (arm64) is still to be tested. **iOS: in progress.**

## What it does

- Asks your `realbird-server` for a patch in the background, at startup.
- Refuses any patch that is not signed with your key, for this app, release, platform,
  architecture and patch number. The signature is checked before anything is downloaded.
- Downloads the patch, checks its size and hash, unpacks it into the app's private storage and
  checks that the unpacked code is exactly the one you signed.
- On Android, runs the patch at the next start. A small loader in the package
  (`RealbirdInitProvider`) points the Flutter engine at the patched code before it starts.
- Falls back on its own: if the app opens twice with a patch without reaching Dart, the patch
  is set aside for good, the app runs the release again and the server is told.
- Drops a patch you rolled back, and never goes back to an older one on its own.
- Forgets the patch when the app is updated or reinstalled.
- Sends nothing that identifies the device or the user.

## Limits today

- Checked on an x64 Android emulator only. An arm64 phone has not been tried yet.
- iOS: in progress.
- The signature and the code hash are checked when the patch is installed, not at every start.
  The file lives in the app's private storage, which only the app can write.
- A patch carries the whole compiled Dart code (about 1.5 MB for a demo app). Binary diffs are
  not written yet.

## Use

1. Run `realbird init` in your app (see `realbird-cli`). It writes `realbird.yaml`.
<!-- To enable when the repository is public: in pubspec.yaml,
   realbird:
     git: https://github.com/WeRealbird/realbird-flutter-sdk
-->
2. Add the package. It is not on pub.dev yet, so point at a checkout of this repository:

   ```bash
   flutter pub add realbird --path ../realbird-flutter-sdk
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
     runApp(const MyApp());
   }
   ```

That is all: the check runs in the background and never delays startup. No change to the
Android project is needed.

Then, with `realbird-cli`: `realbird release android`, **install the APK it built before
changing any code**, change some Dart code, `realbird patch android`. Open the app (it
downloads the patch), close it completely (swipe it out of the recent apps) and open it
again: the patch runs. `realbird patch rollback <number>` withdraws it, with two launches too.

### When nothing seems to happen

- **Two launches.** The first downloads the patch, the second applies it. Sending the app to
  the background is not closing it.
- **Install order.** `flutter install` installs the latest build. Run after `realbird patch`,
  it installs the modified code directly and you are no longer testing the patch.
- **Settings frozen in the release.** A missing `Realbird.initialize()` in `main()`, a
  `base_url` the device cannot reach, or plain HTTP without `usesCleartextTraffic` cannot be
  fixed by a patch. Fix them, raise `version` in `pubspec.yaml`, and release again.
- **Dart only.** A patch changes Dart code. A new asset, a plugin, or Android or iOS code need
  a new release.

### Trying it on the Android emulator with a local server

- The emulator reaches your computer at `10.0.2.2`: set `base_url: http://10.0.2.2:8000` in
  `realbird.yaml`.
- Android refuses plain HTTP. In `android/app/src/main/AndroidManifest.xml`, add
  `android:usesCleartextTraffic="true"` on `<application>`. **Never ship
  `usesCleartextTraffic`**: a real server is on HTTPS. The `INTERNET` permission needs no
  action: the package declares it itself.
- Build for the emulator's architecture: `realbird release android --arch x64`.
- If the build stops because the NDK version Flutter asks for is not installed, set
  `ndkVersion` in `android/app/build.gradle.kts` to the one you have.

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

## Configuration

`realbird.yaml`, written by `realbird init`:

| Key | Default | Role |
|---|---|---|
| `app_id` | required | The app on your server |
| `base_url` | required | Address of your `realbird-server` |
| `public_key` | required | Ed25519 public key patches must be signed with |
| `auto_update` | `true` | `false`: the app decides when to check |
| `report_events` | `true` | `false`: failed installs and rollbacks are not reported |

## Platforms

Android (arm64, arm, x64) and iOS devices (arm64). On desktop, web and the iOS simulator the
package does nothing (`Realbird.instance.isSupported` is false). Requires Flutter 3.50 or later.

The package is a Flutter plugin: the update logic is Dart, the same on both platforms, and the
Android side adds the loader that picks the code at startup. It registers itself; you write no
native code. iOS: in progress.

Patches and state live in the app's private storage (Application Support), under `realbird/`.

## Develop

```
flutter test
```

`test/server_e2e_test.dart` runs against a real server and is skipped unless
`REALBIRD_E2E_URL` is set; the variables it needs are listed at the top of the file.

## License

MIT, see [LICENSE](LICENSE).
