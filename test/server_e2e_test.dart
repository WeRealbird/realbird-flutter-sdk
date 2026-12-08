// Runs the updater against a real Realbird server. Skipped unless REALBIRD_E2E_URL is
// set; the server, release and patch are prepared from outside with the CLI.
//
//   REALBIRD_E2E_URL, REALBIRD_E2E_APP_ID, REALBIRD_E2E_PUBLIC_KEY, REALBIRD_E2E_RELEASE
//   REALBIRD_E2E_DIR    storage kept between the two phases
//   REALBIRD_E2E_PHASE  "install" (a patch is active) or "rollback" (it was withdrawn)
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:realbird/realbird.dart';

void main() {
  final env = Platform.environment;
  final url = env['REALBIRD_E2E_URL'];

  test('updater against a real server', skip: url == null ? 'REALBIRD_E2E_URL is not set' : null, () async {
    for (final target in const [RealbirdTarget('android', 'arm64'), RealbirdTarget('ios', 'arm64')]) {
      final updater = RealbirdUpdater(
        config: RealbirdConfig(
          appId: env['REALBIRD_E2E_APP_ID']!,
          baseUrl: url!,
          publicKey: env['REALBIRD_E2E_PUBLIC_KEY']!,
        ),
        target: target,
        releaseVersion: env['REALBIRD_E2E_RELEASE']!,
        directory: Directory('${env['REALBIRD_E2E_DIR']}/${target.platform}'),
      );

      final result = await updater.update();
      if (env['REALBIRD_E2E_PHASE'] == 'rollback') {
        expect(result.status, UpdateStatus.upToDate, reason: '$target: $result');
        expect(await updater.currentPatch(), isNull);
      } else {
        expect(result.status, UpdateStatus.downloaded, reason: '$target: $result');
        final patch = (await updater.currentPatch())!;
        // ignore: avoid_print
        print('$target: patch ${patch.number} stored, content "${await File(patch.path).readAsString()}"');
      }
      // Lets the fire-and-forget event reach the server before the process ends.
      await Future<void>.delayed(const Duration(seconds: 2));
      updater.close();
    }
  });
}
