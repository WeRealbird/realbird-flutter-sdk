import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:realbird/realbird.dart';
import 'package:realbird/src/foreground.dart';

void main() {
  late Duration now;
  late int checks;

  ForegroundChecks checker(Duration interval) =>
      ForegroundChecks(interval: interval, clock: () => now, check: () async => checks++);

  void leave(WidgetTester tester) {
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  void comeBack(WidgetTester tester) {
    for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  setUp(() {
    now = Duration.zero;
    checks = 0;
  });

  testWidgets('looks at start, then on coming back, at most once per interval', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final checks0 = checker(const Duration(minutes: 10))..start();
    addTearDown(checks0.stop);
    expect(checks, 1);

    // Back after five minutes: too soon, the server is left alone.
    leave(tester);
    now = const Duration(minutes: 5);
    comeBack(tester);
    expect(checks, 1);

    // Back after ten minutes.
    leave(tester);
    now = const Duration(minutes: 10);
    comeBack(tester);
    expect(checks, 2);

    // Going in and out right away does not ask again.
    leave(tester);
    now = const Duration(minutes: 11);
    comeBack(tester);
    expect(checks, 2);
  });

  testWidgets('with no interval, looks each time the app comes back', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final checks0 = checker(Duration.zero)..start();
    addTearDown(checks0.stop);
    for (var i = 0; i < 3; i++) {
      leave(tester);
      comeBack(tester);
    }
    expect(checks, 4);
  });

  testWidgets('stops listening when asked', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final checks0 = checker(Duration.zero)..start();
    checks0.stop();
    leave(tester);
    comeBack(tester);
    expect(checks, 1);
  });

  group('realbird.yaml', () {
    const base = 'app_id: a\nbase_url: https://patches.example.com\npublic_key: abc\n';

    test('by default, looks again after 10 minutes and never restarts the app', () {
      final config = RealbirdConfig.fromYaml(base);
      expect(config.checkInterval, const Duration(minutes: 10));
      expect(config.restartInBackground, isFalse);
      expect(config.restartAfter, const Duration(minutes: 2));
    });

    test('reads the intervals in minutes', () {
      final config = RealbirdConfig.fromYaml(
        '${base}check_interval_minutes: 30\nrestart_in_background: true\nrestart_after_minutes: 0.5\n',
      );
      expect(config.checkInterval, const Duration(minutes: 30));
      expect(config.restartInBackground, isTrue);
      expect(config.restartAfter, const Duration(seconds: 30));
    });

    test('refuses an interval that is not a number of minutes', () {
      for (final value in ['-1', 'soon', '20000']) {
        expect(() => RealbirdConfig.fromYaml('${base}check_interval_minutes: $value\n'), throwsFormatException);
        expect(() => RealbirdConfig.fromYaml('${base}restart_after_minutes: $value\n'), throwsFormatException);
      }
    });
  });

  test('the Android code finds the restart delay where it looks for it, or nothing when it is off', () async {
    final dir = await Directory.systemTemp.createTemp('realbird_restart_test');
    addTearDown(() => dir.delete(recursive: true));
    final installer = AndroidPatchInstaller(dir);
    final file = File('${dir.path}/boot/restart');

    await installer.setBackgroundRestart(const Duration(minutes: 2));
    expect(file.readAsStringSync(), '120000');
    await installer.setBackgroundRestart(const Duration(seconds: 30));
    expect(file.readAsStringSync(), '30000');
    await installer.setBackgroundRestart(null);
    expect(file.existsSync(), isFalse);
    await installer.setBackgroundRestart(null);
    expect(File('${dir.path}/boot/restart.tmp').existsSync(), isFalse);
  });
}
