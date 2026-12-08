import 'package:yaml/yaml.dart';

/// The contents of realbird.yaml, bundled in the app as an asset (SPEC § 5).
class RealbirdConfig {
  const RealbirdConfig({
    required this.appId,
    required this.baseUrl,
    required this.publicKey,
    this.autoUpdate = true,
    this.reportEvents = true,
  });

  /// Parses realbird.yaml as written by `realbird init`.
  factory RealbirdConfig.fromYaml(String source) {
    final yaml = loadYaml(source);
    if (yaml is! YamlMap) throw const FormatException('realbird.yaml is not valid.');
    String field(String name) {
      final value = yaml[name];
      if (value is! String || value.isEmpty) throw FormatException('realbird.yaml: "$name" is missing.');
      return value;
    }

    return RealbirdConfig(
      appId: field('app_id'),
      baseUrl: field('base_url').replaceAll(RegExp(r'/+$'), ''),
      publicKey: field('public_key'),
      autoUpdate: yaml['auto_update'] != false,
      reportEvents: yaml['report_events'] != false,
    );
  }

  final String appId;
  final String baseUrl;

  /// Base64 DER SubjectPublicKeyInfo of the Ed25519 key patches must be signed with.
  final String publicKey;

  /// Whether to look for a patch on its own when the app starts.
  final bool autoUpdate;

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
