import 'dart:math';

import 'package:mirror_designer/src/services/mirror_owner.dart';

/// In-memory owner records for registry/widget tests with injected transports.
/// The real transport tests enroll against their own ephemeral TLS certificate.
class TestOwners {
  final _records = <String, MirrorOwner>{};
  final _random = Random.secure();

  String _hex() => List.generate(32,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

  void enroll(String id) => _records.putIfAbsent(
      id, () => MirrorOwner(id: id, pin: _hex(), token: _hex()));

  Future<MirrorOwner?> read(String id) async => _records[id];

  Future<void> forget(String id) async {
    _records.remove(id);
  }
}
