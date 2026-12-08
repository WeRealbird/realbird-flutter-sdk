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
2. Ship that file with the app, in `pubspec.yaml`:

   ```yaml
   dependencies:
     realbird: ^0.0.1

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

`report_events: false` stops the reports of failed installs and rollbacks.

On desktop, web and simulators the package does nothing (`Realbird.instance.isSupported`
is false).

## Develop

```
flutter test
```

`test/server_e2e_test.dart` runs against a real server and is skipped unless
`REALBIRD_E2E_URL` is set; the variables it needs are listed at the top of the file.

## License

MIT, see [LICENSE](LICENSE).
