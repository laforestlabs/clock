// BLE session with the mirror: scan, connect, push layout/config.
//
// The wire protocol is defined in mirror_ble_protocol.dart and implemented
// by firmware/main/net/ble.c. This file only moves bytes over the air:
// command writes (with response) on the cmd characteristic, payload chunks on
// the data characteristic, and status lines that arrive as notifications.
//
// Chunk size is dynamic: the negotiated MTU decides how big a single ATT
// write can be, capped at 500. iOS reports no negotiated MTU, so it falls
// back to the 185-byte ATT default minus overhead (182).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'mirror_ble_protocol.dart';
import 'mirror_ble_game.dart';
import 'mirror_ble_status.dart';
import 'mirror_display.dart';
import 'mirror_owner.dart';
import 'mirror_wifi.dart';
import 'mirror_wifi_status.dart';

/// The BLE stack or adapter is not available (e.g. a desktop without
/// Bluetooth). The UI shows this as "unavailable" rather than crashing.
class BleUnavailableException implements Exception {
  BleUnavailableException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A push was rejected by the mirror; [message] is the device's reason.
class BlePushException implements Exception {
  BlePushException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The mirror refused to start an update: it answered `begin error <reason>`.
///
/// Distinct from a transport failure because it is an answer, not an
/// interruption: the mirror looked at the request and said no, and the same
/// request gets the same answer. The update flow fails with this rather than
/// retrying, and the sentence is already written for the owner.
class BleBeginRejectedException extends BlePushException {
  BleBeginRejectedException(super.message);
}

/// The user-facing text for a BLE failure.
///
/// An exception this file raises already carries a sentence written for the
/// user, so it is passed through as-is. Anything else came from the plugin or
/// the platform, where Dart's `Exception: ` prefix is noise on a toast.
String bleErrorMessage(Object e) {
  if (e is BleUnavailableException || e is BlePushException) {
    return e.toString();
  }
  return e.toString().replaceFirst('Exception: ', '');
}

/// Whether a failed firmware upload is worth another attempt.
///
/// A refused begin is a decision, not a dropped link: the mirror read the
/// request and answered it, and the same request gets the same answer. The
/// upload flow retries everything else, because a dropped link can resume the
/// session the mirror keeps (see pushFirmwareOverBleWithProgress).
bool updateFailureIsRetryable(Object error) =>
    error is! BleBeginRejectedException && error is! OwnerAccessException;

/// One mirror found by [scanForMirrors].
class BleScanEntry {
  BleScanEntry(this.device, this.name, this.rssi);

  final BluetoothDevice device;
  final String name;
  final int rssi;
}

/// Scan for mirrors: devices advertising the mirror GATT service.
///
/// The service UUID identifies candidates, not trusted devices. Secure
/// firmware advertises a public label; its owner-chosen name is private
/// configuration and is available only after verification.
///
/// Throws [BleUnavailableException] when the platform cannot scan.
Future<List<BleScanEntry>> scanForMirrors({
  Duration timeout = const Duration(seconds: 6),
}) async {
  try {
    if (!await FlutterBluePlus.isSupported) {
      throw BleUnavailableException('Bluetooth is not available here');
    }
    // The registry obtains Android scan permissions before reaching here.
    // Only a user-initiated scan may ask the OS to enable Bluetooth.
    if (Platform.isAndroid && await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
      await FlutterBluePlus.turnOn();
    }
  } on BleUnavailableException {
    rethrow;
  } catch (e) {
    throw BleUnavailableException('Bluetooth unavailable: $e');
  }

  final found = <BleScanEntry>[];
  final sub = FlutterBluePlus.scanResults.listen((results) {
    if (results.isEmpty) {
      // fbp pushes an empty list when a scan starts, and replays the last
      // scan's list to new subscribers; either way start from a clean slate.
      found.clear();
      return;
    }
    for (final r in results) {
      final name = r.device.advName;
      if (!r.advertisementData.serviceUuids
          .any((u) => u.str128 == BleSession.serviceUuid)) {
        continue;
      }
      final already = found.any((e) => e.device.remoteId == r.device.remoteId);
      if (!already) found.add(BleScanEntry(r.device, name, r.rssi));
    }
  });

  try {
    await FlutterBluePlus.startScan(timeout: timeout);
    // startScan returns once the platform scan is running, not when it
    // finishes: results arrive asynchronously until the timeout timer stops
    // the scan. Block until the scan has actually stopped so every
    // advertisement is collected.
    await FlutterBluePlus.isScanning
        .firstWhere((scanning) => !scanning)
        .timeout(timeout + const Duration(seconds: 1));
  } on Exception catch (e) {
    throw BleUnavailableException('Bluetooth scan failed: $e');
  } finally {
    await sub.cancel();
    await FlutterBluePlus.stopScan();
  }
  return found;
}

/// Whether [line] can answer a `ping`: the pong payload every firmware
/// build sends. Anything else (a `game over <id>` push, say) must not be
/// mistaken for the reply.
bool _isPongReply(String line) => line.startsWith('pong ');

/// Whether [line] can answer a `get latency` diagnostic.
bool _isLatencyReply(String line) => line.startsWith('latency ');

/// Whether [line] can answer a `get memory` pool query: the reply itself, or
/// the "unknown command" firmware predating it answers. Nothing else may
/// satisfy the request while a transfer's own status lines are in flight.
bool _isMemoryReply(String line) =>
    line.startsWith('memory ') || line == unknownCommandReply;

/// Whether [line] can answer a `get device` identity query: the reply itself,
/// or the "unknown command" firmware predating it answers. Nothing else may
/// satisfy the request — a `game ok` push arriving mid-flight would otherwise
/// be parsed as an identity line.
bool _isDeviceReply(String line) =>
    line.startsWith('device ') || line == unknownCommandReply;

/// A connected mirror. All writes are with-response and serialized through a
/// queue, so chunk order is preserved and the device's ATT backpressure is
/// respected.
class BleSession {
  BleSession._(this._device, this._cmd, this._data, this._gameIn, this._owner,
      this._isCurrent);

  // Base 5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a01, suffixes ...02 cmd, ...03
  // data, ...04 status, ...05 game_in, ...06 protected owner identity. See
  // firmware/main/net/ble.c.
  static const String serviceUuid = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a01';
  static const String cmdUuid = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a02';
  static const String dataUuid = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a03';
  static const String statusUuid = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a04';
  static const String gameInUuid = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a05';
  static const String ownerUuid = '5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a06';

  /// Only one handshake/session may use the platform's GATT handles for a
  /// remote ID, including while an abandoned pairing dialog is unwinding.
  static final _openDevices = <DeviceIdentifier>{};
  final VerifiedOwner _owner;
  String get ownerId => _owner.id;
  final bool Function() _isCurrent;
  bool _closed = false;

  bool get _linkUp => !_closed && _isCurrent() && _device.isConnected;
  bool get isLive => _owner.isCurrent && _linkUp;

  void _requireLive() {
    if (!_owner.isCurrent) throw OwnerAccessException.stale;
    // A transport drop can resume an OTA on the same verified owner.
    if (!_linkUp) throw BlePushException('The Bluetooth link has closed.');
  }

  final BluetoothDevice _device;
  final BluetoothCharacteristic _cmd;
  final BluetoothCharacteristic _data;

  /// The gamepad input characteristic, or null on firmware that predates
  /// game support. Without it the app shows the "update the firmware"
  /// message instead of a gamepad.
  final BluetoothCharacteristic? _gameIn;

  /// Whether the connected firmware exposes the gamepad input channel.
  bool get supportsGameInput => _gameIn != null;

  final StreamController<String> _statusController =
      StreamController<String>.broadcast();
  StreamSubscription<List<int>>? _notifySub;

  /// Live status lines the mirror pushes (e.g. "game over <id>"). A
  /// broadcast stream: command replies are consumed by the command methods,
  /// and any number of listeners can watch for unsolicited lines.
  Stream<String> get statusLines => _statusController.stream;

  // Serialization tail for with-response writes.
  Future<void> _writeTail = Future<void>.value();

  // Serialization tail for game commands. Separate from [_writeTail]: a
  // transaction owns this slot for the whole subscribe/write/wait cycle,
  // while [_writeCmd] only queues the write itself. A transaction that fails
  // must not hold up the next one, hence the error-swallowing tail.
  Future<void> _gameTail = Future<void>.value();

  // A new link starts with no advertised games. Only a successful catalogue
  // read on this link can authorize a start or join.
  Set<String> _availableGameIds = const <String>{};

  // Serialization tail for whole pushes, which is coarser than [_writeTail]:
  // a push is a begin/data/commit handshake whose status lines are matched to
  // it by arrival order, so two transfers in the air at once would race for
  // both the wire and the reply. The device answers "commit error busy" to
  // whichever loses, and the user would be told a push failed for a reason
  // that was not its own. A push that failed must not hold up the next one,
  // hence the error-swallowing tail.
  Future<void> _pushTail = Future<void>.value();

  /// Public GATT metadata only. Never assemble a mirror out of characteristics
  /// from different services, or treat a writable/subscribable owner value as
  /// the protected read-only characteristic. ATT security levels themselves
  /// are enforced by the peripheral; Android does not discover permissions.
  @visibleForTesting
  static ({
    BluetoothCharacteristic cmd, BluetoothCharacteristic data,
    BluetoothCharacteristic status, BluetoothCharacteristic? game,
    BluetoothCharacteristic owner,
  }) preflight(Iterable<BluetoothService> services) {
    final service = services.where((s) => s.isPrimary && s.uuid.str128 == serviceUuid).singleOrNull;
    BluetoothCharacteristic? find(String uuid) =>
        service?.characteristics.where((c) => c.uuid.str128 == uuid).singleOrNull;
    final cmd = find(cmdUuid), data = find(dataUuid), status = find(statusUuid);
    final game = find(gameInUuid), owner = find(ownerUuid);
    if (cmd == null || data == null || status == null || owner == null ||
        !cmd.properties.write || !data.properties.write ||
        !data.properties.writeWithoutResponse ||
        !status.properties.read || !status.properties.notify ||
        (game != null && !game.properties.writeWithoutResponse)) {
      throw OwnerAccessException.legacy;
    }
    final p = owner.properties;
    if (!p.read || p.write || p.writeWithoutResponse ||
        p.authenticatedSignedWrites || p.indicate || p.notify || p.broadcast) {
      throw OwnerAccessException.legacy;
    }
    return (cmd: cmd, data: data, status: status, game: game, owner: owner);
  }

  static Future<BleSession> connect(BluetoothDevice device, {
    required String? expectedOwnerId,
    required OwnerCheckPrompt? verifyOwner,
    required bool Function() isCurrent,
    Duration timeout = const Duration(seconds: 35),
  }) async {
    if (!Platform.isAndroid) {
      throw const OwnerAccessException('Secure mirror pairing requires Android.');
    }
    final remote = device.remoteId;
    if (!_openDevices.add(remote)) {
      throw const OwnerAccessException('A Bluetooth connection to this mirror '
          'is already in progress. Finish it before trying again.');
    }
    Future<bool> bonded() async =>
        (await FlutterBluePlus.bondedDevices).any((d) => d.remoteId == remote);
    void guard() {
      if (!isCurrent() || device.isDisconnected) throw OwnerAccessException.stale;
    }
    var connecting = false;
    try {
      // Verbose plugin diagnostics can include raw GATT payloads. Disable on
      // both sides of the channel before the first sensitive operation.
      await FlutterBluePlus.setLogLevel(LogLevel.none);
      if (verifyOwner == null) await OwnerStore.requireRemembered(expectedOwnerId);
      // Snapshot before connecting. Even if Android forms a bond during
      // discovery, it is new to this attempt and needs explicit proof.
      final wasBonded = await bonded();
      if (!wasBonded && verifyOwner == null) throw OwnerAccessException.lostBond;
      if (!isCurrent()) throw OwnerAccessException.stale;
      connecting = true;
      // Personal home use: the nonprofit license covers it.
      try {
        await device.connect(mtu: 512, license: License.nonprofit, timeout: timeout);
      } on PlatformException {
        // A spent physical window closes the link before Android's automatic
        // MTU request. There is no MTU setting for the owner to change.
        if (verifyOwner != null && device.isDisconnected) {
          throw OwnerAccessException.pairingInterrupted;
        }
        rethrow;
      }
      guard();
      final chars = preflight(await device.discoverServices(subscribeToServicesChanged: false));
      guard();
      final nowBonded = await bonded();
      final fresh = !wasBonded || !nowBonded;
      guard();
      if (fresh) {
        if (verifyOwner == null) throw OwnerAccessException.lostBond;
        try {
          // Android owns the BT PIN dialog. Never supply a PIN to the plugin
          // or auto-remove a bond: the mirror requires authenticated LE SC.
          if (!nowBonded) await device.createBond();
        } on Exception {
          throw OwnerAccessException.pairingInterrupted;
        }
        if (!await bonded()) throw OwnerAccessException.lostBond;
        guard();
      }
      final MirrorOwner candidate;
      try {
        // Android may deliver an immutable engine-owned view. Decode it
        // here; do not mutate a plugin buffer or retain it across CHECK.
        candidate = MirrorOwner.fromCharacteristic(await chars.owner.read());
      } on OwnerAccessException {
        rethrow;
      } on Exception {
        throw OwnerAccessException.lostBond;
      }
      final grant = await OwnerStore.verify(candidate: candidate, expectedId: expectedOwnerId,
          freshBond: fresh, prompt: verifyOwner,
          isCurrent: () => isCurrent() && device.isConnected);
      guard();
      // Nothing above subscribed to status, sent a command, or exposed a
      // session. Even a changed token on a valid bond goes through CHECK.
      try {
        await device.requestConnectionPriority(connectionPriorityRequest: ConnectionPriority.high);
      } on Exception {
        // Optional latency optimization for game input.
      }
      guard();
      if (!grant.isCurrent) throw OwnerAccessException.stale;
      await chars.status.setNotifyValue(true);
      guard();
      if (!grant.isCurrent) throw OwnerAccessException.stale;
      final session = BleSession._(device, chars.cmd, chars.data, chars.game, grant, isCurrent);
      session._notifySub = chars.status.onValueReceived.listen((bytes) {
        if (!session.isLive) return;
        final line = utf8.decode(bytes, allowMalformed: true).trim();
        if (line.isNotEmpty) session._statusController.add(line);
      });
      return session;
    } catch (_) {
      try {
        if (connecting && device.isConnected) await device.disconnect();
      } finally {
        _openDevices.remove(remote);
      }
      rethrow;
    }
  }

  /// Bytes per data chunk: min(500, negotiatedMtu - 3), with 182 as the
  /// fallback when the platform reports no MTU (iOS).
  int get _chunkSize {
    final mtu = _device.mtuNow;
    return math.min(500, mtu > 0 ? mtu - 3 : 182);
  }

  /// Queue a write so with-response operations never overlap.
  Future<void> _serialized(Future<void> Function() op) {
    final result = _writeTail.then((_) {
      _requireLive();
      return op();
    });
    _writeTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _writeCmd(String line) {
    return _serialized(() => _cmd.write(ascii.encode(line)));
  }

  /// Write a command and wait for its one status line, subscribing first so
  /// the response can never be missed.
  ///
  /// Wait for the first line [accepts] approves. A non-game request with no
  /// narrower predicate must still ignore game traffic: an older mirror can
  /// broadcast an unfamiliar notification while answering another command.
  Future<String> _sendAndWait(String line,
      {Duration timeout = const Duration(seconds: 10),
      bool Function(String) accepts = isNonGameStatus}) {
    return waitForGameReply(
      statuses: _statusController.stream,
      write: () => _writeCmd(line),
      accepts: accepts,
      timeout: timeout,
    );
  }

  /// One game command transaction: subscribe for the reply, write, and await
  /// it inside a single slot, so a reply can never be matched to a different
  /// game command and the write keeps its place in the low-level queue.
  Future<String> _gameCommand(String line,
      {required bool Function(String) accepts,
      Duration timeout = const Duration(seconds: 10)}) {
    final result = _gameTail
        .then((_) => _sendAndWait(line, accepts: accepts, timeout: timeout));
    _gameTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Raw pong payload, e.g. "pong 0.2.0 192.168.1.5 mini 64 32".
  Future<String> ping() => _sendAndWait('ping', accepts: _isPongReply);

  /// The raw "config {...}" line, or null when the mirror has none.
  Future<String?> getConfigRaw() => _sendAndWait('get config');

  /// The mirror's firmware identity and display capabilities, or null when
  /// the firmware predates `get device`.
  ///
  /// Queued on [_pushTail] for the whole request/reply lifetime, not just the
  /// write: the reply is an unsolicited status line like a push's begin and
  /// commit, so an identity query running alongside a transfer would let one
  /// exchange's reply be read as the other's. Holding the slot for the whole
  /// wait keeps each exchange whole; the predicate below keeps an unsolicited
  /// game line from ending this one.
  Future<MirrorDeviceInfo?> getDeviceInfo() {
    final result = _pushTail.then((_) async => parseDeviceInfoLine(
        await _sendAndWait('get device', accepts: _isDeviceReply)));
    _pushTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Push a layout and return the device's commit status text.
  /// Throws [BlePushException] with the device's reason on rejection.
  Future<String> pushLayout(String json) {
    return _push('layout', utf8.encode(json));
  }

  /// Persist the base display; games remain a temporary controller override.
  Future<String> setDisplayMode(DisplayMode mode) {
    if (mode == DisplayMode.games) {
      throw ArgumentError.value(mode, 'mode', 'Games are not a base display');
    }
    return _push('display', utf8.encode(jsonEncode({'mode': mode.name})));
  }

  /// Push a config object and return the device's commit status text.
  Future<String> pushConfig(Map<String, dynamic> json) {
    return _push('config', utf8.encode(jsonEncode(json)));
  }

  /// The live panel brightness and whether a manual override is set, or null
  /// when the mirror does not answer a brightness line (an older firmware
  /// that does not know the command).
  Future<BleBrightness?> getBrightness() async {
    return parseBrightnessStatus(await _sendAndWait('get brightness'));
  }

  /// The mirror's measured input-to-render latency and negotiated
  /// connection interval, or null when the firmware does not answer the
  /// command (an older build). See [BleLatency].
  Future<BleLatency?> getLatency() async {
    return parseLatencyStatus(
        await _sendAndWait('get latency', accepts: _isLatencyReply));
  }

  /// The mirror's open OTA session, or null on older firmware.
  Future<BleOtaStatus?> getOtaStatus() async =>
      BleOtaStatus.parse(await _sendAndWait('get ota',
          accepts: (line) =>
              line.startsWith('ota ') || line == unknownCommandReply));

  /// The mirror's scarce-pool figures, or null on older firmware (or an
  /// unparseable line). See [BleMemory].
  Future<BleMemory?> getMemory() async =>
      BleMemory.parse(await _sendAndWait('get memory', accepts: _isMemoryReply));

  /// Stream a firmware image, resuming at [offset].
  Future<void> pushFirmware(
    Uint8List bytes, {
    int offset = 0,
    void Function(int sent, int total)? onProgress,
  }) {
    final result = _pushTail.then((_) =>
        _pushFirmwareTransfer(bytes, offset: offset, onProgress: onProgress));
    _pushTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Round-trip time of a command write plus its status notification. A
  /// proxy for the phone-to-mirror link latency, dominated by the
  /// connection interval; no clock sync is needed since both timestamps
  /// live on the phone.
  Future<Duration> measureRoundTrip() async {
    final sw = Stopwatch()..start();
    await _sendAndWait('ping');
    sw.stop();
    return sw.elapsed;
  }

  /// Set a manual brightness override, or clear it (back to following the
  /// layout) when [value] is null. Returns the device's status line; throws
  /// [BlePushException] with the device's reason on rejection.
  Future<String> setBrightness(int? value) async {
    final status = await _sendAndWait(
        value == null ? 'set brightness auto' : 'set brightness $value');
    if (status.startsWith('brightness error')) {
      throw BlePushException(
          status.substring('brightness error'.length).trim());
    }
    return status;
  }

  /// The mirror's WiFi state, or null when the firmware does not answer the
  /// command (an older build).
  Future<BleWifiStatus?> getWifi() async {
    return parseWifiStatus(await _sendAndWait('get wifi'));
  }

  /// Scan for nearby networks and return them strongest-first. Sends
  /// "wifi scan" and collects wifi-net lines until the wifi-scan done/error
  /// terminator. An empty list with no error means the mirror is still
  /// scanning or found nothing.
  Future<List<BleWifiNetwork>> scanWifi({
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final nets = <BleWifiNetwork>[];
    final done = _statusController.stream
        .firstWhere((l) =>
            l.startsWith('wifi-scan done') || l.startsWith('wifi-scan error'))
        .timeout(timeout);
    final sub = _statusController.stream.listen((line) {
      final n = parseWifiNet(line);
      if (n != null) nets.add(n);
    });
    try {
      await _writeCmd('wifi scan');
      await done;
    } finally {
      await sub.cancel();
    }
    return nets;
  }

  /// Push WiFi credentials and return the device's commit status text.
  /// Throws [BlePushException] with the device's reason on rejection.
  Future<String> pushWifi(WifiConfig wifi) {
    return _push('wifi', utf8.encode(jsonEncode(wifi.toJson())));
  }

  /// Forget the saved network; an owner can set another over Bluetooth.
  Future<String> forgetWifi() => _sendAndWait('wifi forget');

  /// Await the asynchronous connect outcome after a [pushWifi]. Subscribe
  /// before pushing, then call this. Returns null when no outcome arrives
  /// within [timeout].
  Future<BleWifiResult?> awaitWifiResult({
    Duration timeout = const Duration(seconds: 40),
  }) async {
    try {
      final line = await _statusController.stream
          .firstWhere((l) =>
              l.startsWith('wifi connect ok') ||
              l.startsWith('wifi connect error'))
          .timeout(timeout);
      return parseWifiResult(line);
    } on TimeoutException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Ask the mirror to restart. The device answers "reboot ok" first, then
  /// drops the connection; the caller should not expect more traffic.
  Future<String> reboot() => _sendAndWait('reboot');

  /// Wipe everything the owner has set on the mirror: the device config
  /// (location, timezone, display settings, brightness override), the saved
  /// WiFi credentials, and the stored layout. The device erases its stores,
  /// answers "factory reset ok", and reboots unprovisioned, dropping the
  /// link; the caller should not expect more traffic. The generous timeout
  /// covers the flash erases before the answer. Throws
  /// [BlePushException] with the device's reason when the reset fails or
  /// the firmware is too old to know the command.
  Future<String> factoryReset() async {
    final line = await _sendAndWait('factory reset',
        timeout: const Duration(seconds: 15));
    if (line != 'factory reset ok') {
      if (line == 'unknown command') {
        throw BlePushException('this firmware does not support factory reset');
      }
      final reason = line.startsWith('factory reset error')
          ? line.substring('factory reset error'.length).trim()
          : 'unexpected reply: $line';
      throw BlePushException(reason);
    }
    return line;
  }

  /// The mirror's advertised game IDs, or null when its firmware does not
  /// support games. An empty list means none installed; a nonempty list may
  /// still have no [playableGameIds]. A malformed reply is an error.
  Future<List<String>?> listGames() async {
    _availableGameIds = const <String>{};
    final line = await _gameCommand('game list', accepts: isGameListReply);
    final ids = parseGameList(line);
    if (ids != null) {
      _availableGameIds = playableGameIds(ids).toSet();
      return ids;
    }
    if (line == unknownCommandReply) return null;
    if (line.startsWith('$gameErrorPrefix ')) {
      throw BlePushException(gameErrorReason(line));
    }
    throw FormatException('unexpected game list reply: $line');
  }

  /// Start a game on the mirror and return its control labels for the
  /// gamepad. [players] above 1 asks for a round that waits for that many
  /// seats before it runs, so the starter is seated as player 1 and the round
  /// stays waiting until the other phone joins.
  ///
  /// Throws [BlePushException] if this link hasn't advertised a playable
  /// game with that ID, or if the mirror rejects the start. A successful
  /// reply for the wrong game leaves the remote state unknown.
  Future<MirrorGame> startGame(String id, {int players = 1}) async {
    if (!_availableGameIds.contains(id)) {
      throw BlePushException('this game is not available on this mirror');
    }
    final line = await _gameCommand(encodeGameStart(id, players),
        accepts: isGameStartReply);
    final g = parseGameOk(line);
    if (g != null) {
      if (g.id != id) {
        throw FormatException(
            'mirror answered "game ok ${g.id}" for "game start $id"');
      }
      return g;
    }
    if (line == unknownCommandReply) {
      throw BlePushException(unknownCommandReply);
    }
    if (line.startsWith('$gameErrorPrefix ')) {
      throw BlePushException(gameErrorReason(line));
    }
    throw const FormatException('unexpected game start reply');
  }

  /// Take a seat in the round already running on the mirror and return its
  /// control labels for the gamepad. Idempotent on the device: a link that
  /// already holds a seat is answered with its own seat again, so joining
  /// after a reconnect is harmless.
  ///
  /// The join command has no ID on the wire. Check what is running before
  /// taking a seat and validate the acknowledgement against that same ID:
  /// if another phone replaces the round, never return controls for it.
  Future<MirrorGame> joinGame() async {
    final id = (await gameSession())?.id;
    if (id == null) throw BlePushException('no game');
    if (!_availableGameIds.contains(id)) {
      throw BlePushException('this game is not available on this mirror');
    }
    final line = await _gameCommand('game join', accepts: isGameJoinReply);
    final joined = parseGameJoined(line);
    if (joined != null && joined.game.id == id) return joined.game;
    if (line == unknownCommandReply) {
      throw BlePushException(unknownCommandReply);
    }
    if (line.startsWith('$gameErrorPrefix ')) {
      throw BlePushException(gameErrorReason(line));
    }
    throw const FormatException('unexpected game join reply');
  }

  /// The round the mirror is running, or null when there is none — including
  /// when the firmware predates the command, which the caller reads as "this
  /// device cannot tell me" and behaves like a mirror without sessions.
  /// Throws [BlePushException] with the device's reason on a refusal and
  /// [FormatException] on an unparseable reply.
  Future<MirrorSessionInfo?> gameSession() async {
    final line =
        await _gameCommand('game session', accepts: isGameSessionReply);
    final session = parseGameSession(line);
    if (session != null) return session.id == null ? null : session;
    if (line == unknownCommandReply) return null;
    if (line.startsWith('$gameErrorPrefix ')) {
      throw BlePushException(gameErrorReason(line));
    }
    throw FormatException('unexpected game session reply: $line');
  }

  /// Stop the running game. "game stopped" and "game error no game" both mean
  /// no game is running now, so stopping an idle mirror is harmless. Any other
  /// device error, and the `unknown command` of firmware without games, throws
  /// [BlePushException] with the device's reason.
  Future<void> stopGame() async {
    final line = await _gameCommand('game stop', accepts: isGameStopReply);
    if (line == 'game stopped' || line == 'game error no game') return;
    if (line == unknownCommandReply) {
      throw BlePushException(unknownCommandReply);
    }
    throw BlePushException(gameErrorReason(line));
  }

  /// Freeze the remote simulation without discarding its board.
  Future<void> pauseGame() => _changeGamePause('pause', 'game paused');

  /// Continue a paused remote simulation, with all controls released.
  Future<void> resumeGame() => _changeGamePause('resume', 'game resumed');

  Future<void> _changeGamePause(String command, String acknowledgment) async {
    final line = await _gameCommand('game $command',
        accepts: (line) =>
            line == acknowledgment ||
            line.startsWith('$gameErrorPrefix ') ||
            line == unknownCommandReply);
    if (line == acknowledgment) return;
    if (line == unknownCommandReply) {
      throw BlePushException('Update the mirror firmware to use Pause.');
    }
    throw BlePushException(gameErrorReason(line));
  }

  /// Stream the full input state to the mirror, one packet per frame.
  ///
  /// [values] carries one i16 per control in code order: 0/1 for buttons,
  /// -32768..32767 for axes. Deliberately bypasses the with-response write
  /// queue so gamepad input never queues behind a layout push. A dead link
  /// is surfaced by MirrorConnection's connection-state listener, so write
  /// failures are swallowed here.
  Future<void> sendGameInput(List<int> values) async {
    final w = _gameIn;
    if (w == null || !isLive) return;
    try {
      await w.write(encodeGameInput(values), withoutResponse: true);
    } catch (_) {
      // Link died; MirrorConnection's listener surfaces it.
    }
  }

  /// One transfer, queued behind any other in flight.
  ///
  /// The queue is what makes a push that was accepted the only thing that
  /// happened on the link: see [_pushTail].
  Future<String> _push(String kind, List<int> payload) {
    final result = _pushTail.then((_) => _pushTransfer(kind, payload));
    _pushTail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<String> _pushTransfer(String kind, List<int> payload) async {
    final writer = BlePayloadWriter(chunkSize: _chunkSize);
    final begin = await _sendAndWait(beginCommand(kind, payload.length),
        accepts: (line) => line.startsWith('begin '));
    if (begin != 'begin ok') {
      throw BlePushException(begin.startsWith('begin error')
          ? begin.substring('begin error'.length).trim()
          : begin);
    }
    for (final frame in writer.frames(kind, payload)) {
      if (frame.kind == BleFrameKind.data) {
        await _serialized(() => _data.write(frame.bytes));
      }
    }
    final commit = await _sendAndWait('commit',
        accepts: (line) => line.startsWith('commit '));
    if (commit != 'commit ok' && !commit.startsWith('commit ok ')) {
      throw BlePushException(commit.startsWith('commit error')
          ? commit.substring('commit error'.length).trim()
          : commit);
    }
    return commit;
  }

  /// Bytes that may be in flight ahead of what the mirror has committed.
  ///
  /// Half the mirror's 8 KiB receive ring: the writes below are
  /// unacknowledged, so nothing else bounds how far the phone can run ahead,
  /// and overrunning the ring would drop chunks and corrupt the image.
  static const int _firmwareWindow = 4096;

  /// Consecutive [getOtaStatus]-style polls with no newly committed byte
  /// before the stream is treated as stalled rather than merely behind.
  static const int _firmwareStallPolls = 60;

  Future<void> _pushFirmwareTransfer(
    Uint8List bytes, {
    required int offset,
    void Function(int sent, int total)? onProgress,
  }) async {
    final begin = await _sendAndWait(
        beginCommand('firmware', bytes.length, offset: offset),
        timeout: const Duration(seconds: 30),
        accepts: (line) => line.startsWith('begin '));
    if (begin != 'begin ok') {
      throw BleBeginRejectedException(await _beginFailureReason(begin));
    }

    // Unacknowledged writes with read-back pacing. A with-response write waits
    // for the mirror to answer, and the mirror's flash writes freeze its cache
    // while they run, so that answer costs several connection intervals: ~3
    // minutes for a 1.3 MB image. Without a response the stream is limited only
    // by the link, and asking the mirror how much it has committed keeps the
    // phone from outrunning the ring.
    final total = bytes.length;
    var sent = offset;
    var committed = offset;
    var stalled = 0;
    while (sent < total) {
      if (sent >= committed + _firmwareWindow) {
        final status = await _sendAndWait('get ota',
            accepts: (line) => line.startsWith('ota '));
        final written = BleOtaStatus.parse(status)?.written;
        if (written == null) {
          throw BlePushException('the mirror stopped reporting its update');
        }
        if (written > committed) {
          committed = written;
          stalled = 0;
        } else if (++stalled > _firmwareStallPolls) {
          throw BlePushException('the mirror stopped accepting the image');
        }
        continue;
      }
      final limit = sent + _chunkSize < total ? sent + _chunkSize : total;
      await _serialized(() => _data.write(
          Uint8List.sublistView(bytes, sent, limit),
          withoutResponse: true));
      sent = limit;
      onProgress?.call(sent, total);
    }

    final commit = await _sendAndWait('commit',
        timeout: const Duration(seconds: 60),
        accepts: (line) => line == 'ota ok' || line.startsWith('ota error '));
    if (commit != 'ota ok') throw BlePushException(_commitReason(commit));
  }

  /// The owner-facing sentence for a refused begin.
  ///
  /// `unavailable` is the one refusal the mirror can explain: it could not
  /// reserve what the update needs at begin time (docs/ota_sram_fragmentation.md).
  /// The pool figures are appended when the mirror is new enough to report
  /// them, because "unavailable" alone gives the owner nothing to act on. The
  /// query is best-effort: the link is the only thing that can answer it, and
  /// a link that dies asking must not replace the refusal's own reason.
  Future<String> _beginFailureReason(String line) async {
    final reason = _beginReason(line);
    if (line != 'begin error unavailable') return reason;
    try {
      final memory =
          BleMemory.parse(await _sendAndWait('get memory', accepts: _isMemoryReply));
      if (memory == null) return reason;
      return '$reason (largest free internal block '
          '${(memory.internalLargest / 1024).round()} KB)';
    } catch (_) {
      return reason;
    }
  }

  String _beginReason(String line) {
    switch (line) {
      case 'begin error bad offset':
        return 'the mirror refused to resume this update; connect again to start it over';
      case 'begin error busy':
        return 'the mirror is already receiving an image';
      case 'begin error too large':
        return 'the image is larger than the mirror\'s update partition';
      case 'begin error unavailable':
        return 'the mirror could not start the update; try again, and reboot '
            'the mirror if it happens again';
      case 'unknown command':
        return 'this mirror\'s firmware is too old for an update over Bluetooth';
      default:
        return line;
    }
  }

  String _commitReason(String line) {
    switch (line) {
      case 'ota error incomplete':
        return 'the mirror received fewer bytes than the image contains';
      case 'ota error rejected':
        return 'the mirror rejected the image';
      case 'ota error write':
        return 'the mirror could not write the image to flash';
      default:
        return line;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _notifySub?.cancel();
    _notifySub = null;
    // A paused consumer must not postpone the physical disconnect.
    unawaited(_statusController.close());
    try {
      if (_device.isConnected) await _device.disconnect();
    } on Exception {
      // The device may already be gone; nothing to do.
    } finally {
      _openDevices.remove(_device.remoteId);
    }
  }
}
