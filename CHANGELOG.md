# Changelog

## 0.0.3

- Patches now carry assets: a patch can change your app's images, animations and data files,
  not only its Dart code. Code and assets change together at the next start, and rolling a
  patch back removes both.
- One line to add in `main`:
  `runApp(DefaultAssetBundle(bundle: Realbird.assets, child: const MyApp()));`.
  `Image.asset` and `DefaultAssetBundle.of(context)` then read the patched files. For direct
  reads, use `Realbird.assets.loadString(...)` instead of `rootBundle`.
- Up to 500 files and 100 MB of assets per patch. Fonts, shaders, native code, the app icon
  and the splash screen still need a new store version, and so does a Material or Cupertino
  icon your release did not use yet.
- Assets reach the apps built with this version or later: make a new release with 0.0.3 to
  start patching them.
- Fixed: an app that uses Flutter's deferred components crashed at launch once a patch was
  installed. It now starts normally.

## 0.0.2

- Your dashboard now counts installs: the SDK reports each patch it installs. Reports are
  kept on the device and sent as soon as the network is back. Still no device or user
  identifier.
- The app also checks for a patch when it comes back to the foreground, not only at launch:
  at most once every 10 minutes by default. Set it with `check_interval_minutes` in
  `realbird.yaml`.
- More reliable: a patch already downloaded is not downloaded again if the app is closed
  while it installs, and several calls to `Realbird.initialize()` share a single start.
- Android, off by default: `restart_in_background: true`. When a patch is ready and the app
  has been in the background for `restart_after_minutes` (2 by default), the app restarts
  without showing anything, so your users come back to the new code without closing the app
  themselves. Never while the app is in use, playing audio or running a foreground service.

## 0.0.1

First release, available on Android; iOS is in progress. The API may still change before 1.0.

- `Realbird.initialize()` reads `realbird.yaml` from the app assets and checks for a patch in
  the background, without delaying startup.
- `checkForUpdate()`, `update()` and `currentPatchNumber()` to drive updates yourself
  (`auto_update: false`).
- A patch is accepted only if its Ed25519 signature matches this app, release, platform,
  architecture and patch number. The signature is checked before anything is downloaded.
- Downloads are checked for size and SHA-256, unpacked, and the unpacked
  code is checked against the hash the developer signed.
- Patches can be a binary difference against the release installed on the device: much
  smaller downloads, same guarantees (the result is checked against the code the developer
  signed before it ever runs).
- A patch that does not match the installed release is refused and reported.
- `AndroidPatchInstaller` takes two optional parameters: `arch` and `maxCodeBytes`.
- Android: a patch runs at the next start, with the stock Flutter engine. The package
  registers itself: no native code to write.
- Android: automatic rollback. After two starts that do not reach Dart, the patch is set aside
  for good and `rolled_back` is reported.
- Rolled back patches are removed; a patch is dropped when the app is updated or reinstalled.
- Android: the package declares the `INTERNET` permission itself.
- iOS: in progress. Does nothing on desktop, web and the iOS simulator.
