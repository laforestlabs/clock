import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:mirror_designer/src/services/mirror_owner.dart';

/// Test-only counterpart of the physical panel, using an unsigned hex word
/// rather than the phone verifier's byte arithmetic. Synthetic inputs only.
String fixturePanelCheck(MirrorOwner owner) {
  final hex = sha256.convert(ascii.encode(
      'mirror-owner-v1:${owner.id}:${owner.pin}:${owner.token}')).toString();
  final word = BigInt.parse(hex.substring(0, 8), radix: 16);
  return (word % BigInt.from(1000000)).toString().padLeft(6, '0');
}
