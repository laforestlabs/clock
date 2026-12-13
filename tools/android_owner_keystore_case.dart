import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mirror_designer/src/services/mirror_owner.dart';
import 'package:path_provider/path_provider.dart';

import '../test/support/panel_check.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android vault authenticates its record and erases its key on Forget', (_) async {
    // Reserved group addresses cannot identify a physical ESP32 mirror. Do
    // not modify even these records if they were already present.
    final a = MirrorOwner(id: 'fffffffffff1', pin: 'a' * 64, token: 'b' * 64);
    final b = MirrorOwner(id: 'fffffffffff2', pin: 'a' * 64, token: 'b' * 64);
    for (final owner in [a, b]) {
      expect(await OwnerStore.read(owner.id), isNull);
    }
    addTearDown(() async {
      await OwnerStore.forget(a.id);
      await OwnerStore.forget(b.id);
    });
    for (final owner in [a, b]) {
      await OwnerStore.verify(candidate: owner, expectedId: null, freshBond: true,
          prompt: ({required bool replacing}) async => fixturePanelCheck(owner), isCurrent: () => true);
      expect((await OwnerStore.read(owner.id))?.verifiesCheck(fixturePanelCheck(owner)), isTrue);
    }

    final data = (await getApplicationSupportDirectory()).parent;
    File file(String id) => File('${data.path}/no_backup/mirror-owner-v1-$id.aead');
    final original = await file(a.id).readAsBytes();
    final diskText = latin1.decode(original);
    expect(diskText.contains(a.pin) || diskText.contains(a.token), isFalse);
    await file(a.id).writeAsBytes(await file(b.id).readAsBytes(), flush: true);
    final locked = throwsA(isA<OwnerAccessException>());
    await expectLater(OwnerStore.read(a.id), locked);
    final modified = original.toList();
    modified[modified.length - 1] ^= 1;
    await file(a.id).writeAsBytes(modified, flush: true);
    await expectLater(OwnerStore.read(a.id), locked);

    await OwnerStore.forget(a.id);
    expect(await file(a.id).exists(), isFalse);
    expect(await OwnerStore.read(a.id), isNull);
    // Even recovering the old ciphertext cannot undo Forget (key erasure).
    await file(a.id).writeAsBytes(original, flush: true);
    await expectLater(OwnerStore.read(a.id), locked);
    expect((await OwnerStore.read(b.id))!.verifiesCheck(fixturePanelCheck(b)), isTrue);
  }, skip: !Platform.isAndroid);
}
