# Changelog

## 0.0.1 (unreleased)

First working version. Pre-alpha: not published on pub.dev, and the API may still change.

- `Realbird.initialize()` reads `realbird.yaml` from the app assets and checks for a patch in
  the background, without delaying startup.
- `checkForUpdate()`, `update()` and `currentPatchNumber()` to drive updates yourself
  (`auto_update: false`).
- A patch is accepted only if its Ed25519 signature matches this app, release, platform,
  architecture and patch number. The signature is checked before anything is downloaded.
- Downloads are checked for size and SHA-256, then kept in the app's private storage.
- Rolled back patches are removed; patches of a previous release are deleted after a store
  update.
- Same API and behaviour on Android and iOS. Does nothing on desktop, web and the iOS simulator.
- A stored patch does not run yet: applying it is the job of the Realbird engine.
