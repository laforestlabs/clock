// The firmware prompt, on the device page that owns the device.
//
// A mirror running older firmware than this app ships is offered the update
// once, on its own page, and never from background polling: the prompt names
// the device it will reboot, and after the reboot only that device is
// reconnected.
//
// LAN status and the enrolled Bluetooth link are injected independently.
// OTA is sent over the authenticated Bluetooth session, not the LAN.
//
// The versions are read from the bundle rather than written down: the image's
// version changes with every firmware change, and a test that pinned it would
// fail on the next bump for a reason that has nothing to do with the prompt.
// The device version under test is derived from it, so "older" and "current"
// stay true across those bumps.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mirror_designer/src/services/bundled_firmware.dart';
import 'package:mirror_designer/src/services/mirror_ble.dart';
import 'package:mirror_designer/src/services/mirror_devices.dart';
import 'package:mirror_designer/src/services/mirror_display.dart';
import 'package:mirror_designer/src/services/mirror_ble_status.dart';
import 'package:mirror_designer/src/services/mirror_connection.dart';
import 'package:mirror_designer/src/services/mirror_lan.dart';
import 'package:mirror_designer/src/services/mirror_owner.dart';
import 'package:mirror_designer/src/ui/device_screen.dart';
import 'package:mirror_designer/src/ui/device_routes.dart';

import 'support/test_owners.dart';

const String _firmwareId = 'aaaa00000001';
const String _remoteId = 'REMOTE-1';
String _installedVersion = '';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late String bundledVersion;
  setUpAll(() async {
    final bundled = await loadBundledFirmware();
    expect(bundled, isNotNull, reason: 'the app must ship a firmware image');
    bundledVersion = bundled!.version;
    _installedVersion = bundled.version;
  });

  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  /// Pump until [finder] matches. The page lays itself out asynchronously and
  /// none of that schedules a frame, so settling is not the same as ready.
  Future<void> pumpUntil(WidgetTester tester, Finder finder) async {
    for (var i = 0; i < 400 && finder.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(finder, findsWidgets, reason: 'the page never showed it');
  }

  Future<void> boot(
    WidgetTester tester,
    MirrorDevices registry,
    MirrorDevice device,
  ) async {
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: <NavigatorObserver>[appRouteObserver],
      home: DeviceScreen(devices: registry, device: device),
    ));
    await pumpUntil(tester, find.byTooltip('Device settings'));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  testWidgets('an older mirror is offered the update on its own page',
      (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final device = await fixture.remember('127.0.0.1', '0.0.1');
    expect(device.status?.version, '0.0.1');

    await boot(tester, fixture.registry, device);
    await pumpUntil(tester, find.text('Firmware update available'));

    expect(find.textContaining('running v0.0.1'), findsOneWidget);
    final update = find.widgetWithText(FilledButton, 'Update to v$bundledVersion');
    expect(tester.widget<FilledButton>(update).onPressed, isNull,
        reason: 'an authenticated LAN report is not an authorized BLE session');

    await tester.tap(find.text('Not now'));
    await tester.pump();
    expect(find.text('Firmware update available'), findsNothing);
  });

  testWidgets('a mirror on the bundled version is left alone', (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    final device = await fixture.remember('127.0.0.2', bundledVersion);

    await boot(tester, fixture.registry, device);
    // The check is asynchronous (the bundle is read, then compared), so give
    // it the frames it would need to raise a dialog before asserting silence.
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('Firmware update available'), findsNothing);
  });

  testWidgets('a link that lands while the offer is open enables the update',
      (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    // The selected owner was enrolled earlier. Its verified LAN status can
    // raise the offer before the page finishes reconnecting its bound radio.
    final device = await fixture.remember('127.0.0.3', '0.0.1', reconnectable: true);
    final connection = device.connection as _Connection;

    // The page opens the link when it is pushed; this case holds that open,
    // so the offer is raised while no link is up yet.
    connection.hold = Completer<void>();

    await boot(tester, fixture.registry, device);
    await pumpUntil(tester, find.text('Firmware update available'));

    final action =
        find.widgetWithText(FilledButton, 'Update to v$bundledVersion');
    expect(tester.widget<FilledButton>(action).onPressed, isNull,
        reason: 'the link is still coming up');
    expect(find.textContaining(MirrorDevice.openingBluetooth), findsOneWidget);

    // The link lands while the owner is looking at the offer.
    connection.hold!.complete();
    connection.hold = null;
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    expect(find.textContaining(MirrorDevice.openingBluetooth), findsNothing);
    expect(tester.widget<FilledButton>(action).onPressed, isNotNull,
        reason: 'a live link must offer the update it can now send');
  });

  testWidgets('a refused begin fails at once, without chasing a reboot',
      (tester) async {
    final fixture = _Fixture();
    addTearDown(fixture.dispose);
    // Offers are suppressed per (record, version): give this case its own
    // record rather than depending on the order of other widget tests.
    final device = await fixture.remember('127.0.0.4', '0.0.2', reconnectable: true);
    final connection = device.connection as _Connection;

    // The page opens the link when it is pushed; the offer is raised while the
    // link comes up, so the case below walks the same path an owner does.
    connection.hold = Completer<void>();
    await boot(tester, fixture.registry, device);
    await pumpUntil(tester, find.text('Firmware update available'));
    connection.hold!.complete();
    connection.hold = null;
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    final session = connection.live;
    expect(session, isNotNull, reason: 'the page opens the link it updates');
    // The mirror's answer, as mirror_ble.dart writes it for `begin error
    // unavailable`: a decision, with the pool reading appended.
    session!.failWith = BleBeginRejectedException(
        'the mirror could not start the update; try again, and reboot the '
        'mirror if it happens again (largest free internal block 7 KB)');
    final connectsBefore = connection.connects;

    await tester.tap(
        find.widgetWithText(FilledButton, 'Update to v$bundledVersion'));
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    expect(find.textContaining('could not start the update'), findsOneWidget,
        reason: 'the mirror\'s own reason must reach the owner');
    expect(find.textContaining('largest free internal block 7 KB'),
        findsOneWidget);
    expect(connection.connects, connectsBefore,
        reason: 'a refusal is not a dropped link: there is nothing to resume, '
            'so the 90 s reboot wait and the reconnect must not happen');
  });
}

/// A live BLE session whose identity the test controls.
class _Session extends Fake implements BleSession {
  _Session(this.firmwareId, this.onPush);
  final String firmwareId;
  @override
  String get ownerId => firmwareId;
  final void Function() onPush;

  @override
  Future<MirrorDeviceInfo?> getDeviceInfo() async => MirrorDeviceInfo(
      id: firmwareId,
      displayApi: 1,
      mode: DisplayMode.clock,
      baseMode: DisplayMode.clock,
      pictureReady: false);
  @override
  Future<BleOtaStatus?> getOtaStatus() async => null;
  @override
  Future<void> pushFirmware(
    Uint8List bytes, {
    int offset = 0,
    void Function(int sent, int total)? onProgress,
  }) async {
    if (failWith != null) throw failWith!;
    onProgress?.call(bytes.length, bytes.length);
    onPush();
  }

  /// When set, [pushFirmware] throws it instead of completing: the mirror
  /// refusing the update, as opposed to a link that dropped.
  Object? failWith;

  @override
  Future<void> close() async {}
}

/// The Bluetooth link, with a pong that reports the version under test.
class _Connection extends MirrorConnection {
  _Connection({
    super.deviceId,
    required this.owners,
    super.deviceName,
    super.panelWidth,
    super.panelHeight,
  });
  final TestOwners owners;

  /// The version the link's pong reports before an update.
  String version = '0.0.1';

  /// The Wi-Fi address the link's pong reports. 0.0.0.0 is what the firmware
  /// sends until its station interface has an address, and what these cases
  /// use unless they are about an address being there.
  String pongIp = '0.0.0.0';

  _Session? live;
  int connects = 0;

  /// Holds the next connect open until the case completes it, so a test can
  /// look at the page while the link is still coming up — which is when the
  /// offer is raised on a version that arrived over Wi-Fi.
  Completer<void>? hold;

  @override
  BleSession? get session => live;

  @override
  MirrorConnectionStatus get status => hold != null
      ? MirrorConnectionStatus.connecting
      : live == null
          ? MirrorConnectionStatus.disconnected
          : MirrorConnectionStatus.connected;

  @override
  BlePong? get pong =>
      live == null ? null : BlePong(version, pongIp, 'mini', 64, 32);

  @override
  String? get deviceName => live == null ? null : 'Twirling Elephant';

  @override
  Future<void> connectDevice({
    required String id,
    required String name,
    Duration timeout = const Duration(seconds: 35),
    String? expectedOwnerId,
    OwnerCheckPrompt? verifyOwner,
  }) async {
    if (id != _remoteId || expectedOwnerId != _firmwareId) {
      throw OwnerAccessException.differentMirror;
    }
    if (await owners.read(_firmwareId) == null) throw OwnerAccessException.enroll;
    connects++;
    final held = hold;
    if (held != null) await held.future;
    live = _Session(_firmwareId, () {
      version = _installedVersion;
      live = null;
      notifyListeners();
    });
    notifyListeners();
  }

  @override
  Future<void> disconnect() async {
    live = null;
    notifyListeners();
  }
}

/// An enrolled mirror's scripted LAN status, independent of its BLE link.
class _Lan extends MirrorLan {
  _Lan(this.endpoint, this.owners) : super(endpoint, ownerId: _firmwareId);

  final String endpoint;
  final TestOwners owners;

  /// What the mirror reports; the page's firmware prompt reads this.
  String version = '0.0.1';

  @override
  Future<MirrorStatus> status() async {
    if (await owners.read(_firmwareId) == null) throw MirrorApiException('Unknown owner.');
    return MirrorStatus(
        version: version,
        core: 'core-1',
        ip: '0.0.0.0',
        online: true,
        rssi: -50,
        uptime_s: 1,
        layout: 'home',
        width: 64,
        height: 32,
        brightness: 128,
        id: _firmwareId,
        name: 'Twirling Elephant',
        mode: DisplayMode.clock,
        baseMode: DisplayMode.clock,
        pictureReady: false,
        flip180: false,
        displayApi: 1,
      );
  }

  /// Polls get a plain black frame.
  @override
  Future<MirrorFrame> frame() async => MirrorFrame(
        width: 64,
        height: 32,
        sequence: 1,
        brightness: 128,
        mode: DisplayMode.clock,
        flip180: false,
        rgb: Uint8List(64 * 32 * 3),
      );
}

/// A registry wired to fakes: a scripted LAN and a scripted radio.
class _Fixture {
  _Fixture() {
    dir = Directory.systemTemp.createTempSync('firmware-prompt');
    registry = MirrorDevices(
      connectionFactory: createConnection,
      readOwner: owners.read,
      forgetOwner: owners.forget,
      lanFactory: lan,
      browse: ({Duration timeout = const Duration(seconds: 5)}) async* {},
      scan: ({Duration timeout = const Duration(seconds: 6)}) async =>
          <BleScanEntry>[],
      ensureBleReady: () async {},
      previewDirectory: () async => dir,
    );
  }

  final owners = TestOwners()..enroll(_firmwareId);
  late final Directory dir;
  late final MirrorDevices registry;
  final Map<String, _Lan> lans = <String, _Lan>{};

  MirrorLan lan(String endpoint, String ownerId) {
    if (ownerId != _firmwareId) throw MirrorApiException('Wrong mirror.');
    return lans[endpoint]!;
  }

  Future<MirrorDevice> remember(String host, String version, {bool reconnectable = false}) async {
    final endpoint = '$host:$mirrorHttpsPort';
    lans[endpoint] = _Lan(endpoint, owners)..version = version;
    final device = await registry.addLan(host, mirrorHttpsPort, pairedId: _firmwareId);
    if (reconnectable) {
      await registry.attachBle(device,
          BleScanEntry(BluetoothDevice.fromId(_remoteId), 'Mirror $_firmwareId', -40));
      await device.connection.disconnect();
    }
    return device;
  }

  MirrorConnection createConnection({
    String? deviceId,
    String? deviceName,
    int panelWidth = 0,
    int panelHeight = 0,
  }) =>
      _Connection(
        owners: owners,
        deviceId: deviceId,
        deviceName: deviceName,
        panelWidth: panelWidth,
        panelHeight: panelHeight,
      );

  void dispose() {
    registry.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}
