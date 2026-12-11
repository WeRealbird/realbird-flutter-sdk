# Changelog

## 0.0.1 (unreleased)

First working version, in public test on Android. Not published on pub.dev, and the API may
still change.

- CI on GitHub Actions: analysis and tests at every push.
- `Realbird.initialize()` reads `realbird.yaml` from the app assets and checks for a patch in
  the background, without delaying startup.
- `checkForUpdate()`, `update()` and `currentPatchNumber()` to drive updates yourself
  (`auto_update: false`).
- A patch is accepted only if its Ed25519 signature matches this app, release, platform,
  architecture and patch number. The signature is checked before anything is downloaded.
- Downloads are checked for size and SHA-256, unpacked (`RBP1` patch file, format 0), and the
  unpacked code is checked against the hash the developer signed.
- Patches can now be a binary difference against the release installed on the device: much
  smaller downloads, same guarantees (the result is checked against the code the developer
  signed before it ever runs).
- Every value in a difference is bounds-checked; a patch that does not match the installed
  release is refused and reported.
- `AndroidPatchInstaller` takes two optional parameters: `arch` and `maxCodeBytes`.
- Android: the package is now a plugin. Its loader (`RealbirdInitProvider`) runs before the
  Flutter engine and points it at the patched `libapp.so`, so a patch runs at the next start
  with the stock Flutter.
- Android: automatic rollback. After two starts that do not reach Dart, the patch is set aside
  for good and `rolled_back` is reported.
- Rolled back patches are removed; a patch is dropped when the app is updated or reinstalled.
- Android: the package declares the `INTERNET` permission itself.
- Fixed: a blank screen on first launch, when two reads of the stored state crossed.
- iOS: in progress. Does nothing on desktop, web and the iOS simulator.
