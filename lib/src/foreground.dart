import 'dart:async';

import 'package:flutter/widgets.dart';

/// Looks for a patch when the app starts, then again each time it comes back to the
/// foreground, at most once per [interval]: returning to the app does not call the server
/// every time.
class ForegroundChecks {
  ForegroundChecks({required this.interval, required this.check, Duration Function()? clock})
    : _clock = clock ?? _monotonic;

  final Duration interval;
  final Future<void> Function() check;
  final Duration Function() _clock;
  Duration? _last;
  AppLifecycleListener? _listener;

  /// Looks now, then listens for the app coming back to the foreground.
  void start() {
    _listener ??= AppLifecycleListener(onResume: _onResume);
    _run();
  }

  void stop() {
    _listener?.dispose();
    _listener = null;
  }

  void _onResume() {
    final last = _last;
    if (last != null && _clock() - last < interval) return;
    _run();
  }

  void _run() {
    _last = _clock();
    unawaited(check());
  }

  static final Stopwatch _since = Stopwatch()..start();

  /// Not the wall clock, which the user can change.
  static Duration _monotonic() => _since.elapsed;
}
