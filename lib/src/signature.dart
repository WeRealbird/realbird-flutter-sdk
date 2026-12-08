import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Checks the Ed25519 signature of a patch (SPEC § 4.3).
///
/// The signed message binds the patch to this app, release, platform, architecture and
/// patch number, so a patch signed for anything else is refused.
Future<bool> verifyPatchSignature({
  required String publicKey,
  required String signature,
  required String appId,
  required String releaseVersion,
  required String platform,
  required String arch,
  required int patchNumber,
  required String artifactSha256,
}) async {
  const spkiHeaderLength = 12; // DER header of an Ed25519 SubjectPublicKeyInfo.
  try {
    final spki = base64.decode(publicKey);
    final signatureBytes = base64.decode(signature);
    if (spki.length != spkiHeaderLength + 32 || signatureBytes.length != 64) return false;

    final message = [
      'realbird-patch-v1',
      appId,
      releaseVersion,
      platform,
      arch,
      '$patchNumber',
      artifactSha256,
    ].join('\n');

    return await Ed25519().verify(
      utf8.encode(message),
      signature: Signature(
        signatureBytes,
        publicKey: SimplePublicKey(spki.sublist(spkiHeaderLength), type: KeyPairType.ed25519),
      ),
    );
  } on FormatException {
    return false;
  }
}
