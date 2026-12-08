# realbird-flutter-sdk

Flutter package for Realbird, open source and self-hostable code push for Flutter.
The package is named `realbird`.

> **Status: pre-alpha.** The package checks for, downloads, verifies and stores patches, on
> Android and iOS alike. **A stored patch does not run yet**: that needs the Realbird engine,
> which does not exist so far. Until then the package is only useful to test a server.

## What it does

- Asks your `realbird-server` for a patch in the background, at startup.
- Refuses any patch that is not signed with your key, for this app, release, platform,
  architecture and patch number. The signature is checked before anything is downloaded.
- Downloads the patch, checks its size and hash, and keeps it in the app's private storage.
- Drops a patch you rolled back, and never goes back to an older one on its own.
- Forgets the patches of a release when the app is updated from the store.
- Sends nothing that identifies the device or the user.

Applying the patch at the next start, and falling back to the release if a patch crashes,
are the engine's job.

## Use

1. Run `realbird init` in your app (see `realbird-cli`). It writes `realbird.yaml`.
2. Add the package and ship that file with the app, in `pubspec.yaml`. The package is not on
   pub.dev yet, so depend on a checkout of this repository:

   ```yaml
   dependencies:
     realbird:
       path: ../realbird-flutter-sdk

   flutter:
     assets:
       - realbird.yaml
   ```

3. Start it:

   ```dart
   import 'package:flutter/widgets.dart';
   import 'package:realbird/realbird.dart';

   Future<void> main() async {
     WidgetsFlutterBinding.ensureInitialized();
     await Realbird.initialize();
     runApp(const MyApp());
   }
   ```

That is all: the check runs in the background and never delays startup.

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
| `downloaded` | A patch was downloaded and verified; it takes effect at the next start. |
| `unreachable` | The server could not be reached. Nothing changed; trying again is safe. |
| `rejected` | A patch was offered but refused: invalid signature, wrong size or wrong hash. |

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
package does nothing (`Realbird.instance.isSupported` is false). It is plain Dart: no native
setup is needed. Requires Flutter 3.50 or later.

Patches and state live in the app's private storage (Application Support), under `realbird/`.

## Develop

```
flutter test
```

`test/server_e2e_test.dart` runs against a real server and is skipped unless
`REALBIRD_E2E_URL` is set; the variables it needs are listed at the top of the file.

## License

MIT, see [LICENSE](LICENSE).
