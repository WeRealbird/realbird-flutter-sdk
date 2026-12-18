import 'package:yaml/yaml.dart';

/// The contents of realbird.yaml, bundled in the app as an asset (SPEC § 5).
class RealbirdConfig {
  const RealbirdConfig({
    required this.appId,
    required this.baseUrl,
    required this.publicKey,
    this.autoUpdate = true,
    this.reportEvents = true,
    this.checkInterval = defaultCheckInterval,
    this.restartInBackground = false,
    this.restartAfter = defaultRestartAfter,
  });

  static const defaultCheckInterval = Duration(minutes: 10);
  static const defaultRestartAfter = Duration(minutes: 2);

  /// Parses realbird.yaml as written by `realbird init`.
  factory RealbirdConfig.fromYaml(String source) {
    final yaml = loadYaml(source);
    if (yaml is! YamlMap) throw const FormatException('realbird.yaml is not valid.');
    String field(String name) {
      final value = yaml[name];
      if (value is! String || value.isEmpty) throw FormatException('realbird.yaml: "$name" is missing.');
      return value;
    }

    Duration minutes(String name, Duration fallback) {
      final value = yaml[name];
      if (value == null) return fallback;
      if (value is! num || value < 0 || value > 7 * 24 * 60) {
        throw FormatException('realbird.yaml: "$name" must be a number of minutes.');
      }
      return Duration(milliseconds: (value * Duration.millisecondsPerMinute).round());
    }

    return RealbirdConfig(
      appId: field('app_id'),
      baseUrl: field('base_url').replaceAll(RegExp(r'/+$'), ''),
      publicKey: field('public_key'),
      autoUpdate: yaml['auto_update'] != false,
      reportEvents: yaml['report_events'] != false,
      checkInterval: minutes('check_interval_minutes', defaultCheckInterval),
      restartInBackground: yaml['restart_in_background'] == true,
      restartAfter: minutes('restart_after_minutes', defaultRestartAfter),
    );
  }

  final String appId;
  final String baseUrl;

  /// Base64 DER SubjectPublicKeyInfo of the Ed25519 key patches must be signed with.
  final String publicKey;

  /// Whether to look for a patch on its own: when the app starts, and when it comes back to
  /// the foreground once [checkInterval] has passed since the last look.
  final bool autoUpdate;

  /// The least time between two looks for a patch when the app comes back to the foreground.
  final Duration checkInterval;

  /// Android: whether to restart the app, without a word to the user, so that a patch
  /// downloaded (or withdrawn) takes effect without waiting for the user to close it. Only
  /// once the app has been in the background for [restartAfter], and never while it plays
  /// audio, runs a foreground service or is otherwise in use: it then reopens on the new
  /// code, as after Android reclaimed its memory.
  final bool restartInBackground;
  final Duration restartAfter;

  /// Whether install failures and rollbacks are reported to the server. The reports
  /// carry no device or user identifier (SPEC § 6.3).
  final bool reportEvents;
}

/// The platform and CPU architecture this app runs on, as named by the protocol.
class RealbirdTarget {
  const RealbirdTarget(this.platform, this.arch);

  final String platform;
  final String arch;

  @override
  String toString() => '$platform/$arch';
}
