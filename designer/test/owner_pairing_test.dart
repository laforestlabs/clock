import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mirror_designer/src/services/mirror_ble.dart';
import 'package:mirror_designer/src/services/mirror_devices.dart';
import 'package:mirror_designer/src/services/mirror_owner.dart';
import 'package:mirror_designer/src/ui/add_device_screen.dart';
import 'package:mirror_designer/src/ui/owner_pairing.dart';

/// A scanned radio that requests a replacement proof and refuses the link
/// after an incorrect entry, as the protected BLE service would.
class _Scan extends MirrorDevices {
  _Scan({this.androidBond});
  final Completer<void>? androidBond;
  int attempts = 0;
  int submissions = 0;
  @override
  Future<List<BleScanEntry>> scanBle({Duration timeout = const Duration(seconds: 6)}) async =>
      [BleScanEntry(BluetoothDevice.fromId('02:00:00:00:00:01'), 'Panel nearby', -60)];
  @override
  Future<MirrorDevice> addBle(BleScanEntry entry, {OwnerCheckPrompt? verifyOwner}) async {
    attempts++;
    await androidBond?.future;
    final entered = await verifyOwner!(replacing: true);
    if (entered != null) submissions++;
    throw MirrorRegistryException(entered == null ? 'Cancelled' : 'Incorrect CHECK');
  }
}

void main() {
  testWidgets('a scan is not enrollment; replacing requires six panel digits and an explicit submit', (tester) async {
    final registry = _Scan();
    addTearDown(registry.dispose);
    await tester.pumpWidget(MaterialApp(home: AddDeviceScreen(devices: registry)));
    await tester.tap(find.text('Find nearby mirrors'));
    await tester.pumpAndSettle();
    expect(registry.attempts, 0);
    await tester.tap(find.text('Panel nearby'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(registry.attempts, 0);
    await tester.tap(find.text('Panel nearby'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Replace owner credentials?'), findsOneWidget);
    final submit = find.widgetWithText(FilledButton, 'Verify and replace');
    for (final digit in ['0', '1', '2', '3', '4', '5']) {
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      await tester.tap(find.widgetWithText(TextButton, digit));
      await tester.pump();
    }
    expect(registry.submissions, 0);
    expect(tester.widgetList<Text>(find.byType(Text)).any((t) => t.data == '012345'), isFalse);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(registry.submissions, 1);
    expect(find.text('Incorrect CHECK'), findsOneWidget);
    expect(find.byType(AddDeviceScreen), findsOneWidget);
  });

  testWidgets('Android notification guidance stays visible while the OS is bonding', (tester) async {
    final bond = Completer<void>();
    final registry = _Scan(androidBond: bond);
    addTearDown(registry.dispose);
    await tester.pumpWidget(MaterialApp(home: AddDeviceScreen(devices: registry)));
    await tester.tap(find.text('Find nearby mirrors'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Panel nearby'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Watch the mirror.'), findsOneWidget);
    final scan = find.ancestor(of: find.text('Search again'),
        matching: find.byWidgetPredicate((w) => w is FilledButton));
    expect(tester.widget<FilledButton>(scan).onPressed, isNull);
    expect(find.text('Replace owner credentials?'), findsNothing);
    bond.completeError(OwnerAccessException.pairingInterrupted);
    await tester.pumpAndSettle();
    expect(find.textContaining('Hold BOOT for 3 seconds and release for a new'), findsOneWidget);
    expect(find.textContaining('Watch the mirror.'), findsNothing);
    expect(registry.submissions, 0);
  });

  testWidgets('an expired physical window discards a partially entered CHECK', (tester) async {
    bool? accepted;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (context) =>
      TextButton(child: const Text('Pair'), onPressed: () async {
        accepted = await askOwnerCheck(context, replacing: false,
            remaining: const Duration(seconds: 2)) != null;
      })))));
    await tester.tap(find.text('Pair'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('Pair'), findsOneWidget);
    expect(find.text('Verify the panel CHECK'), findsNothing);
    expect(accepted, isFalse);
  });

  testWidgets('leaving the app dismisses CHECK without restoring a partial entry', (tester) async {
    bool? submitted;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) => Scaffold(body:
      TextButton(child: const Text('Pair'), onPressed: () async {
        submitted = await askOwnerCheck(context, replacing: false) != null;
      })))));
    await tester.tap(find.text('Pair'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '1'));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(submitted, isFalse);
    await tester.tap(find.text('Pair'));
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.backspace_outlined)).onPressed, isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  test('manual address cannot select cleartext, a private URL path or another port', () {
    for (final value in ['http://mirror.local', 'user@mirror.local', 'mirror.local:80',
      'mirror.local:8080', 'mirror.local?a=b', 'mirror.local/api/status']) {
      expect(parseMirrorAddress(value), isNull);
    }
    expect(parseMirrorAddress(' mirror.local:443 '), (host: 'mirror.local', port: 443));
  });
}
