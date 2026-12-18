// Code push for a Flutter app with Realbird.
//
// 1. `realbird init` writes realbird.yaml: list it under `flutter: assets:` in pubspec.yaml.
// 2. `realbird release android` publishes the release, `realbird patch android` the fixes.
import 'package:flutter/widgets.dart';
import 'package:realbird/realbird.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Checks for a patch in the background: startup never waits on the network. A patch
  // downloaded now runs the next time the app starts.
  final realbird = await Realbird.initialize();
  final patch = await realbird.currentPatchNumber();

  runApp(
    // Lets patches update the app's images, animations and data files: Image.asset and
    // DefaultAssetBundle.of(context) read the files a patch brought.
    DefaultAssetBundle(
      bundle: Realbird.assets,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: Text(patch == null ? 'Running the release' : 'Running patch $patch')),
      ),
    ),
  );
}
