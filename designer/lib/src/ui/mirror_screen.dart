// The device's own control surface: its Bluetooth link, its network status,
// and the settings, firmware and setup actions that belong to it.
//
// Everything here is scoped to one device record. The Bluetooth section is a
// view over that record's own [MirrorConnection], and the network section uses
// only that record's endpoint, so no control on this screen can reach a
// different mirror. Finding and adding devices happens on the dashboard (Add
// device); this screen never scans or lists other devices.
//
// Missing BLE on a desktop is tolerated: the Bluetooth section says so, and
// the network section still shows the mirror's status and preview.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:latlong2/latlong.dart';
import 'package:permission_handler/permission_handler.dart';

import '../controller.dart';
import '../services/bundled_firmware.dart';
import '../services/device_location.dart';
import '../services/mirror_ble.dart';
import '../services/mirror_config.dart';
import '../services/mirror_connection.dart';
import '../services/mirror_devices.dart';
import '../services/mirror_location.dart';
import '../services/mirror_wifi.dart';
import '../services/mirror_wifi_status.dart';
import 'ble_prompt.dart';
import 'firmware_prompt.dart';
import 'location_picker.dart';
import 'onboarding_screen.dart';
import 'owner_pairing.dart';
import 'place_pin_page.dart';
import 'wifi_setup_form.dart';

class MirrorScreen extends StatefulWidget {
  const MirrorScreen({
    super.key,
    this.controller,
    required this.device,
    this.simplified = false,
    this.standardSetup = false,
  });

  /// Device settings keeps brightness and maintenance in both editor modes.
  /// In standard mode the network diagnostics start collapsed.
  final bool standardSetup;

  /// Only an open workspace has an edited layout to send. Setup must never
  /// offer to push a freshly initialized controller's default layout.
  final DesignerController? controller;

  /// The device this screen controls. Its own connection is the Bluetooth
  /// link used, and its endpoint the only LAN address, so every action here
  /// is pinned to this record.
  final MirrorDevice device;

  /// Trimmed deployment surface: BLE only, no LAN, bundled firmware only.
  final bool simplified;

  @override
  State<MirrorScreen> createState() => _MirrorScreenState();
}

class _MirrorScreenState extends State<MirrorScreen> {
  MirrorDevice get _device => widget.device;
  MirrorDevices get _devices => widget.device.owner;
  MirrorConnection get _connection => widget.device.connection;

  // ------------------------------------------------------------- BLE

  bool _bleBusy = false;

  /// Why a connect could not even be started (permissions, adapter, no
  /// Bluetooth address). Cleared when one starts.
  String? _connectProblem;

  /// Bundled firmware version, loaded only in simplified mode for the
  /// "Update to latest" button.
  BundledFirmware? _bundled;

  // Live panel brightness (0..255) and whether the device follows the
  // layout. Null until the connected mirror answers "get brightness", which
  // hides the control on older firmware that does not know the command.
  int? _brightness;
  bool _brightnessAuto = true;
  // Live WiFi state, null until the mirror answers "get wifi" (an older
  // firmware that does not know the command hides the control).
  BleWifiStatus? _wifi;

  // A permission denial that can only be undone in the system settings.
  bool _blePermissionPermanent = false;

  // ------------------------------------------------------------- LAN

  /// True while a firmware upload runs, so the section's buttons disable
  /// rather than start a second transfer.
  bool _otaBusy = false;

  @override
  void initState() {
    super.initState();
    if (_connection.session != null) {
      // These reads share one untagged BLE reply stream. Finish one before
      // subscribing to the next, including on firmware that replies "unknown".
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await _loadWifi();
        if (mounted && !widget.simplified) await _loadBrightness();
      });
    }
    if (widget.simplified) _loadBundledVersion();
    if (_device.endpoint != null) {
      // One status pull on entry; the dashboard's own poll keeps it current
      // while the tile is visible.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_refreshDevice());
      });
    }
  }

  /// Loads the bundled firmware for the simplified "Update to latest" button.
  Future<void> _loadBundledVersion() async {
    final bundled = await loadBundledFirmware();
    if (!mounted) return;
    setState(() => _bundled = bundled);
  }

  @override
  void dispose() {
    // Deliberately no connection teardown here: the record owns the session
    // and it must survive this screen being popped.
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _handleError(Object e, String what) {
    _toast('$what: ${bleErrorMessage(e)}');
  }

  // ------------------------------------------------------- connection

  /// Bring up this device's Bluetooth link. The record's own connection is
  /// the only target, so this can never attach to another mirror.
  Future<void> _connectDevice() async {
    if (_device.bleId == null) {
      setState(() => _connectProblem =
          'This device has no Bluetooth address yet. Pair it from Add '
              'device.');
      return;
    }
    setState(() {
      _connectProblem = null;
      _blePermissionPermanent = false;
    });
    final gate = await ensureBlePermissions();
    if (!mounted) return;
    if (!gate.granted) {
      setState(() {
        _connectProblem = gate.permanentDenied
            ? 'Bluetooth permission denied; grant it in Settings'
            : 'Bluetooth permission denied';
        _blePermissionPermanent = gate.permanentDenied;
      });
      return;
    }
    if (!await FlutterBluePlus.isSupported) {
      if (!mounted) return;
      setState(() => _connectProblem = 'Bluetooth is not available here');
      return;
    }
    if (!mounted) return;
    if (!await ensureBluetoothOn(context)) {
      if (!mounted) return;
      setState(
          () => _connectProblem = 'Bluetooth is off; enable it to connect');
      return;
    }
    setState(() => _bleBusy = true);
    try {
      // Through the registry: it serializes the handover, verifies the
      // session's identity and records what the link reports.
      await _devices.connect(_device);
    } catch (e) {
      if (mounted) setState(() => _connectProblem = bleErrorMessage(e));
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
    if (!mounted) return;
    if (_connection.status != MirrorConnectionStatus.connected) return;
    setState(() {
      _brightness = null;
      _brightnessAuto = true;
      _wifi = null;
    });
    await _loadWifi();
    await _maybeRunSetup();
    if (mounted && !widget.simplified) await _loadBrightness();
  }

  /// Read the live brightness once so the slider starts at the truth. A
  /// mirror on old firmware answers "unknown command", the parse returns
  /// null, and the control stays hidden.
  Future<void> _loadBrightness() async {
    final session = _connection.session;
    if (session == null) return;
    try {
      final b = await session.getBrightness();
      if (!mounted || b == null) return;
      setState(() {
        _brightness = b.value;
        _brightnessAuto = b.auto;
      });
    } catch (e) {
      _handleError(e, 'brightness');
    }
  }

  /// Read the WiFi state once so the control starts at the truth. A mirror
  /// on old firmware answers "unknown command", the parse returns null, and
  /// the control stays hidden.
  Future<void> _loadWifi() async {
    final session = _connection.session;
    if (session == null) return;
    try {
      final w = await session.getWifi();
      if (!mounted || w == null) return;
      setState(() => _wifi = w);
    } catch (e) {
      _handleError(e, 'wifi');
    }
  }

  /// A freshly connected mirror with no saved network is guided through the
  /// setup walkthrough (WiFi, location, time & units); a mirror that already
  /// has credentials just shows the normal control. [_wifi] stays null until
  /// the mirror answers "get wifi", and old firmware never does, so this
  /// stays quiet on firmware without the command.
  Future<void> _maybeRunSetup() async {
    final w = _wifi;
    if (w == null || w.saved) return;
    await _runSetup(includeWifi: true);
  }

  /// Guided WiFi setup: scan, pick a network, push credentials, and await
  /// the connect outcome. Used for both a fresh mirror and an edit.
  Future<void> _wifiSetup() async {
    final session = _connection.session;
    if (session == null) return;

    final saved = await showDialog<WifiConfig>(
      context: context,
      builder: (_) => _WifiSetupDialog(session: session),
    );
    if (saved == null || !mounted) return;

    final problem = saved.validate();
    if (problem != null) {
      _toast('Not pushed: $problem');
      return;
    }

    setState(() => _bleBusy = true);
    try {
      // Subscribe to the async outcome before pushing so it cannot be missed.
      final resultFuture = session.awaitWifiResult();
      await session.pushWifi(saved);
      final result = await resultFuture;
      if (!mounted) return;
      if (result != null && result.connected) {
        _toast('Connected to ${saved.ssid}');
      } else if (result != null) {
        _toast('WiFi failed: ${result.detail}');
      } else {
        _toast('Saved; waiting for the mirror to connect');
      }
      await _loadWifi();
    } catch (e) {
      _handleError(e, 'wifi');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  /// Full guided setup as a page: WiFi (when [includeWifi]), location, and
  /// time & units. The page owns its pushes; this only wires the BLE seams
  /// and refreshes the controls afterwards. The name it collects is recorded
  /// on this device's own record.
  Future<void> _runSetup({required bool includeWifi}) async {
    final session = _connection.session;
    if (session == null) return;
    final status = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => MirrorOnboardingPage(
          includeWifi: includeWifi,
          currentName: _device.name,
          nameApplied: (n) => _devices.rename(_device, n),
          wifiScan: session.scanWifi,
          wifiPush: session.pushWifi,
          wifiAwait: session.awaitWifiResult,
          wifiStatus: session.getWifi,
          configPush: session.pushConfig,
        ),
      ),
    );
    if (!mounted) return;
    if (status != null) _toast('Setup complete: $status');
    await _loadWifi();
  }

  /// Forget the saved network; a paired owner can set it up again over BLE.
  Future<void> _wifiForget() async {
    final session = _connection.session;
    if (session == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Forget this network?'),
        content: const Text(
            'The mirror forgets its Wi-Fi network. Use this phone’s '
            'verified Bluetooth connection to choose a new network.'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Forget'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _bleBusy = true);
    try {
      await session.forgetWifi();
      if (mounted) setState(() => _wifi = null);
      await _loadWifi();
      if (mounted) _toast('WiFi forgotten');
    } catch (e) {
      _handleError(e, 'wifi');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  /// Apply a manual override; [value] is the slider position at release.
  Future<void> _sendBrightness(int value) async {
    final session = _connection.session;
    if (session == null) return;
    setState(() => _bleBusy = true);
    try {
      await session.setBrightness(value);
      if (mounted) setState(() => _brightness = value);
    } catch (e) {
      _handleError(e, 'brightness');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  /// Toggle between a manual override and "follow the layout". Turning the
  /// override off sends "set brightness auto"; turning it on pins the current
  /// live value so the slider has a real starting point.
  Future<void> _setBrightnessAuto(bool auto) async {
    final session = _connection.session;
    if (session == null) return;
    setState(() => _bleBusy = true);
    try {
      await session.setBrightness(auto ? null : _brightness);
      if (mounted) setState(() => _brightnessAuto = auto);
    } catch (e) {
      _handleError(e, 'brightness');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  Future<void> _disconnectBle() async {
    await _connection.disconnect();
    if (mounted) {
      setState(() {
        _brightness = null;
        _brightnessAuto = true;
        _wifi = null;
      });
    }
  }

  Future<void> _pushLayout(DesignerController controller) async {
    final width = _connection.panelWidth;
    final height = _connection.panelHeight;
    final doc = controller.doc;
    if (width > 0 &&
        height > 0 &&
        (doc.width != width || doc.height != height)) {
      _toast('Not pushed: this layout is ${doc.width}x${doc.height}, '
          'but your mirror is ${width}x$height. Open a ${width}x$height '
          'layout or resize the canvas.');
      return;
    }
    setState(() => _bleBusy = true);
    try {
      await _devices.sendLayout(_device, controller.exportJson());
      if (mounted) _toast('Layout sent to ${_device.displayName}');
    } catch (e) {
      _handleError(e, 'push layout');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  /// Pull this device's status (and reachability) through its own endpoint.
  Future<void> _refreshDevice() async {
    try {
      await _devices.refresh(_device);
    } catch (_) {
      // The record's own error and reachability flags are what the section
      // renders; a failure here has nowhere better to go.
    }
  }

  Future<void> _configure() async {
    final session = _connection.session;
    if (session == null) return;

    // Best-effort prefill from the device.
    MirrorConfig? current;
    try {
      final raw = await session.getConfigRaw();
      if (raw != null && raw.startsWith('config ')) {
        final decoded =
            jsonDecode(raw.substring('config '.length)) as Map<String, dynamic>;
        current = MirrorConfig.fromJson(decoded);
      }
    } catch (_) {
      // Prefill is optional; the dialog opens with empty fields.
    }
    if (!mounted) return;

    final saved = await showDialog<MirrorConfig>(
      context: context,
      builder: (_) => MirrorConfigDialog(initial: current),
    );
    if (saved == null || !mounted) return;

    final problem = saved.validate();
    if (problem != null) {
      _toast('Not pushed: $problem');
      return;
    }

    final payload = saved.toJson();
    if (payload.isEmpty) return;
    setState(() => _bleBusy = true);
    try {
      final status = await session.pushConfig(payload);
      _toast('Configured: $status');
    } catch (e) {
      _handleError(e, 'configure');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  // ------------------------------------------------------- firmware

  /// Bundled-only firmware update for the trimmed surface: no file or URL
  /// source, no source dialog.
  Future<void> _updateFirmwareLatest() async {
    final bundled = _bundled ?? await loadBundledFirmware();
    if (!mounted || bundled == null) return;
    if (!_device.canUpdateFirmware) {
      _toast(MirrorDevice.needsBluetooth);
      return;
    }
    await _uploadAndWait(bundled.bytes, 'bundled v${bundled.version}');
  }

  Future<void> _uploadAndWait(Uint8List bytes, String fileName) async {
    setState(() {
      _otaBusy = true;
      _bleBusy = true;
    });
    try {
      final version = await pushFirmwareOverBleWithProgress(context,
          devices: _devices, device: _device, bytes: bytes, label: fileName);
      if (!mounted) return;
      _toast(version == null
          ? 'Update uploaded; the mirror is rebooting'
          : 'Updated to $version');
      if (mounted) await _refreshDevice();
    } catch (e) {
      if (mounted) _handleError(e, 'update');
    } finally {
      if (mounted) {
        setState(() {
          _otaBusy = false;
          _bleBusy = false;
        });
      }
    }
  }

  /// Confirm, ask the mirror to restart, and drop the session: the device is
  /// going down and the BLE connection dies with it.
  Future<void> _rebootBle() async {
    final session = _connection.session;
    if (session == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reboot the mirror?'),
        content: const Text('The panel restarts; reconnect in a few seconds.'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Reboot'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _bleBusy = true);
    try {
      await session.reboot();
      _toast('Rebooting the mirror');
      await _disconnectBle();
    } catch (e) {
      _handleError(e, 'reboot');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  /// Confirm twice (consequences dialog, then an explicit per-item
  /// acknowledgement), wipe the mirror, and drop the session: the device
  /// reboots unprovisioned and the BLE link dies with it, same as a reboot.
  Future<void> _factoryResetBle() async {
    final session = _connection.session;
    if (session == null) return;
    final confirmed = await _confirmFactoryReset(_device.displayName);
    if (!confirmed) return;
    if (!mounted) return;
    setState(() => _bleBusy = true);
    try {
      await session.factoryReset();
      _toast('Factory reset: the mirror is rebooting and must be set up '
          'again');
      await _disconnectBle();
    } catch (e) {
      _handleError(e, 'factory reset');
    } finally {
      if (mounted) setState(() => _bleBusy = false);
    }
  }

  /// The two confirmation layers for a factory reset. The first spells out
  /// what is about to happen and what it costs; the second makes the user
  /// acknowledge the two irreversible consequences item by item before the
  /// destructive button unlocks. Returns true only when both are cleared.
  Future<bool> _confirmFactoryReset(String deviceName) async {
    final theme = Theme.of(context);
    const consequences = <String>[
      'Forget its WiFi network and password.',
      'Lose its location, timezone, clock format, temperature unit, and '
          'brightness override.',
      'Lose the layout pushed to it; the panel falls back to the factory '
          'layout shipped inside the firmware.',
      'Revoke all owner phones. Pair again after the mirror restarts.',
    ];
    final proceed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(Icons.warning_amber_rounded,
            color: theme.colorScheme.error, size: 36),
        title: const Text('Factory reset this mirror?'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('You are about to erase everything you have set on '
                  '"$deviceName". Afterwards the mirror will:'),
              const SizedBox(height: 10),
              for (final c in consequences)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text('\u2022'),
                      const SizedBox(width: 8),
                      Expanded(child: Text(c)),
                    ],
                  ),
                ),
              const SizedBox(height: 6),
              Text(
                'This cannot be undone. Nothing survives except the '
                'firmware itself.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (proceed != true || !mounted) return false;

    // Layer two: ticking both acknowledgements is the only thing that
    // unlocks the final button, so a reflex tap cannot fire the command.
    final acknowledged = await showDialog<bool>(
      context: context,
      builder: (_) => _FactoryResetAckDialog(deviceName: deviceName),
    );
    return acknowledged == true;
  }

  // ------------------------------------------------------------ view

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_device.displayName)),
      // The Bluetooth section is a view over this device's own connection and
      // the record's status, so a state change (connect, disconnect, dropped
      // link, a fresh poll) rebuilds it even when it happened while this
      // screen was not on stage.
      body: ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[_connection, _device]),
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(16),
          children: <Widget>[
            _buildBleSection(),
            if (!widget.simplified) ...[
              const SizedBox(height: 20),
              if (widget.standardSetup)
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Connection details'),
                  children: [_buildLanSection()],
                )
              else ...[
                _sectionTitle('On this network'),
                _buildLanSection(),
              ],
              if (_connection.session != null) ...[
                const SizedBox(height: 12),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Maintenance'),
                  subtitle: const Text('Reboot or reset this mirror'),
                  children: [
                    ListTile(
                      leading: const Icon(Icons.restart_alt),
                      title: const Text('Reboot'),
                      enabled: !_bleBusy,
                      onTap: _rebootBle,
                    ),
                    ListTile(
                      leading: const Icon(Icons.delete_forever_outlined),
                      title: const Text('Factory reset'),
                      textColor: Theme.of(context).colorScheme.error,
                      iconColor: Theme.of(context).colorScheme.error,
                      enabled: !_bleBusy,
                      onTap: _factoryResetBle,
                    ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _sectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    );
  }

  Widget _buildBleSection() {
    final connection = _connection;
    final session = connection.session;
    if (session != null) return _buildConnected();
    if (connection.status == MirrorConnectionStatus.connecting) {
      return Row(
        children: <Widget>[
          const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 12),
          Expanded(child: Text('Connecting to ${_device.displayName}…')),
        ],
      );
    }

    // Not connected: say why, and offer the one action that can change it.
    // Everything here is still this device's own link, so a retry can only
    // bring back the mirror this screen is about.
    final String message;
    if (_connectProblem != null) {
      message = _connectProblem!;
    } else if (connection.status == MirrorConnectionStatus.failed) {
      message = 'Could not connect to ${_device.displayName}: '
          '${connection.error ?? 'unknown error'}';
    } else if (_device.bleId == null) {
      message = 'This device has no Bluetooth address yet. Pair it from Add '
          'device to reach its setup, WiFi and game controls.';
    } else {
      message = 'Not connected.';
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _sectionTitle('Bluetooth'),
        Text(message, style: Theme.of(context).textTheme.bodyMedium),
        TextButton.icon(onPressed: () => showOwnerPairingHelp(context),
            icon: const Icon(Icons.help_outline), label: const Text('Pairing help')),
        if (_device.bleId != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              spacing: 8,
              children: <Widget>[
                OutlinedButton.icon(
                  onPressed: _bleBusy ? null : _connectDevice,
                  icon: const Icon(Icons.bluetooth, size: 18),
                  label: Text(connection.status == MirrorConnectionStatus.failed
                      ? 'Retry'
                      : 'Connect'),
                ),
                if (_blePermissionPermanent)
                  const TextButton(
                    onPressed: openAppSettings,
                    child: Text('Open settings'),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  /// The controls that need a live Bluetooth session. Every one of them
  /// talks over this device's own link.
  Widget _buildConnected() {
    final theme = Theme.of(context);
    final pong = _connection.pong;
    final wifi = _wifi;
    final controller = widget.controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.bluetooth_connected, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text('Connected to ${_device.displayName}',
                  style: theme.textTheme.titleSmall),
            ),
            TextButton(
              onPressed: _bleBusy ? null : _disconnectBle,
              child: const Text('Disconnect'),
            ),
          ],
        ),
        if (!widget.simplified && !widget.standardSetup && pong != null)
          Text(
            'v${pong.version}  ·  ${pong.ip}  ·  ${pong.layout} '
            '(${pong.width}×${pong.height})',
            style: theme.textTheme.bodySmall,
          ),
        if (controller != null || widget.simplified)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (controller != null)
                  FilledButton.icon(
                    onPressed: _bleBusy ? null : () => _pushLayout(controller),
                    icon: const Icon(Icons.send, size: 18),
                    label: const Text('Push layout'),
                  ),
                if (widget.simplified)
                  OutlinedButton.icon(
                    onPressed: _bleBusy || _otaBusy || _bundled == null
                        ? null
                        : _updateFirmwareLatest,
                    icon: const Icon(Icons.system_update, size: 18),
                    label: Text(_bundled == null
                        ? 'Update unavailable'
                        : 'Update to latest (v${_bundled!.version})'),
                  ),
              ],
            ),
          ),
        if (!widget.simplified && _brightness != null) ...[
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text('Brightness', style: theme.textTheme.titleMedium),
                      ),
                      const Text('Auto'),
                      const SizedBox(width: 8),
                      Switch(
                        value: _brightnessAuto,
                        onChanged: _bleBusy ? null : _setBrightnessAuto,
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: Slider(
                          value: _brightness!.clamp(0, 255).toDouble(),
                          min: 0,
                          max: 255,
                          divisions: 255,
                          label: widget.standardSetup
                              ? '${(_brightness! * 100 / 255).round()}%'
                              : '$_brightness',
                          semanticFormatterCallback: widget.standardSetup
                              ? (value) => '${(value * 100 / 255).round()}%'
                              : null,
                          onChanged: _bleBusy || _brightnessAuto
                              ? null
                              : (v) => setState(() => _brightness = v.round()),
                          onChangeEnd: _bleBusy || _brightnessAuto
                              ? null
                              : (v) => _sendBrightness(v.round()),
                        ),
                      ),
                      Text(widget.standardSetup
                          ? '${(_brightness! * 100 / 255).round()}%'
                          : '$_brightness/255'),
                    ],
                  ),
                  if (_brightnessAuto)
                    Text(widget.standardSetup
                        ? 'Turn off Auto to set brightness yourself.'
                        : 'Brightness follows the clock layout.',
                        style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 16),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.settings_remote),
                title: Text(wifi?.saved == false ? 'Set up Wi-Fi' : 'Set up mirror'),
                subtitle: const Text('Name, location, time and units'),
                trailing: const Icon(Icons.chevron_right),
                enabled: !_bleBusy,
                onTap: () => _runSetup(includeWifi: wifi?.saved == false),
              ),
              if (!widget.simplified)
                ListTile(
                  leading: const Icon(Icons.tune),
                  title: Text(widget.standardSetup ? 'Clock and weather' : 'Configure'),
                  subtitle: Text(widget.standardSetup
                      ? 'Location, time zone and units'
                      : 'Edit clock and weather settings'),
                  trailing: const Icon(Icons.chevron_right),
                  enabled: !_bleBusy,
                  onTap: _configure,
                ),
              if (wifi != null && wifi.saved) ...[
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.wifi),
                  title: Text(wifi.ssid),
                  subtitle: Text(!wifi.connected ? 'Not connected'
                      : widget.standardSetup || widget.simplified ? 'Connected' : wifi.ip),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Wrap(
                    spacing: 12,
                    children: [
                      TextButton(
                        onPressed: _bleBusy ? null : _wifiSetup,
                        child: const Text('Change Wi-Fi'),
                      ),
                      TextButton(
                        onPressed: _bleBusy ? null : _wifiForget,
                        child: const Text('Forget network'),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// This device's own network address and the one action that needs it. The
  /// endpoint is the record's, port included, so a mirror on a non-default
  /// mDNS or manual port keeps working; nothing here can address another
  /// device.
  Widget _buildLanSection() {
    final endpoint = _device.endpoint;
    if (endpoint == null) {
      return const Text(
        'No Wi-Fi address is known for this device yet. Let discovery find it '
        'again, or add its address from Add device.',
        style: TextStyle(color: Colors.grey),
      );
    }
    final status = _device.status;
    final reachable = _device.lanReachable;
    final String statusText;
    if (!reachable) {
      statusText = 'Not reached yet';
    } else if (status == null) {
      statusText = 'Connected';
    } else {
      statusText =
          'v${status.version}${status.core.isNotEmpty ? '  core ${status.core}' : ''}'
          '  ${status.layout} ${status.width}x${status.height}  '
          '${status.brightness}/255';
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(endpoint),
        const SizedBox(height: 4),
        Text(statusText, style: Theme.of(context).textTheme.bodySmall),
        TextButton.icon(
          onPressed: _otaBusy ? null : _refreshDevice,
          icon: const Icon(Icons.refresh, size: 18),
          label: const Text('Refresh'),
        ),
      ],
    );
  }
}

class _WifiSetupDialog extends StatefulWidget {
  const _WifiSetupDialog({required this.session});

  final BleSession session;

  @override
  State<_WifiSetupDialog> createState() => _WifiSetupDialogState();
}

class _WifiSetupDialogState extends State<_WifiSetupDialog> {
  WifiConfig? _draft;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Set up Wi-Fi'),
      content: SizedBox(
        width: 360,
        child: SingleChildScrollView(
          child: WifiSetupForm(
            scan: widget.session.scanWifi,
            onDraft: (c) => setState(() => _draft = c),
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed:
              _draft == null ? null : () => Navigator.of(context).pop(_draft),
          child: const Text('Connect'),
        ),
      ],
    );
  }
}

/// Configure dialog: timezone preset (or custom), location, clock format and
/// temperature unit. Only reachable over BLE, per the owner's decision.
///
/// The location controls are the setup wizard's own [LocationPicker], so the
/// sources and their disclosures behave identically on both surfaces. A
/// stored point is a prefill, not consent to send it again. Only changes are
/// included in the partial configuration.
class MirrorConfigDialog extends StatefulWidget {
  const MirrorConfigDialog({
    super.key,
    this.initial,
    this.geocode = geocodeSearch,
    this.timezoneLookup = timezoneIanaForCoordinates,
    this.deviceLocation = currentDeviceLocation,
    this.pickOnMap = _showPinPicker,
  });

  final MirrorConfig? initial;

  /// Location seams, forwarded to the picker: production defaults, fakes in
  /// tests.
  final Future<List<GeocodeResult>> Function(String query) geocode;
  final Future<String?> Function(double latitude, double longitude)
      timezoneLookup;
  final Future<LatLng> Function() deviceLocation;
  final Future<LatLng?> Function(BuildContext context, {LatLng? initial})
      pickOnMap;

  static Future<LatLng?> _showPinPicker(BuildContext context,
          {LatLng? initial}) =>
      showPlacePinPicker(context, initial: initial);

  @override
  State<MirrorConfigDialog> createState() => _MirrorConfigDialogState();
}

class _MirrorConfigDialogState extends State<MirrorConfigDialog> {
  late final TextEditingController _tzCustom;
  String? _presetTz;

  /// Set once the owner picks a zone themselves; a derived one never
  /// overwrites it.
  bool _tzTouched = false;

  late final LocationChoice? _storedChoice;
  late final LocationChoice? _storedFrom;
  late final LocationChoice? _storedTo;

  /// Pending edits, distinct from the read-only prefills.
  LocationChoice? _choice;

  LocationChoice? _routeFrom;
  LocationChoice? _routeTo;

  late final TextEditingController _routeLabel;
  final TextEditingController _trafficKey = TextEditingController();

  /// Whether the API key field shows what is typed. Obscured by default, and
  /// the toggle is there because the owner usually pastes the key.
  bool _revealKey = false;

  bool? _clock12h;
  bool? _tempF;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _clock12h = initial?.clock12h;
    _tempF = initial?.tempF;
    _tzCustom = TextEditingController();
    _showTimezone(initial?.timezone);
    _storedChoice = _initialChoice(initial);
    _routeLabel = TextEditingController(text: initial?.routeLabel ?? '');
    _storedFrom = _routeChoice(initial?.routeFrom);
    _storedTo = _routeChoice(initial?.routeTo);
  }

  @override
  void dispose() {
    _tzCustom.dispose();
    _routeLabel.dispose();
    _trafficKey.dispose();
    super.dispose();
  }

  /// Prefill one end of the commute from the device's stored "lat,lon", or
  /// null when it is absent or not a point. No timezone: the route pickers
  /// have no zone to offer and the weather's zone is a separate control.
  LocationChoice? _routeChoice(String? stored) {
    if (stored == null) return null;
    final comma = stored.indexOf(',');
    if (comma < 0) return null;
    final lat = double.tryParse(stored.substring(0, comma));
    final lon = double.tryParse(stored.substring(comma + 1));
    if (lat == null || lon == null) return null;
    if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
    return LocationChoice(latitude: lat, longitude: lon);
  }

  /// One end of the route as the firmware stores it: five decimal places,
  /// which is the convention the coordinates use too.
  String? _routePoint(LocationChoice? choice) => choice == null
      ? null
      : '${choice.latitude.toStringAsFixed(5)},'
          '${choice.longitude.toStringAsFixed(5)}';

  /// The picker can display the saved point without resolving or resending it.
  LocationChoice? _initialChoice(MirrorConfig? initial) {
    final lat = double.tryParse(initial?.latitude ?? '');
    final lon = double.tryParse(initial?.longitude ?? '');
    if (lat == null || lon == null) return null;
    if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
    return LocationChoice(
      latitude: lat,
      longitude: lon,
      place: initial?.place ?? '',
    );
  }

  void _showTimezone(String? tz) {
    _presetTz = tz == null || kTimezonePresets.any((p) => p.tz == tz) ? tz : '';
    _tzCustom.text = _presetTz == '' ? tz! : '';
  }

  void _onLocationChanged(LocationChoice? choice) {
    setState(() {
      _choice = choice;
      if (!_tzTouched) {
        _showTimezone(
            posixTzForIana(choice?.timezoneIana) ?? widget.initial?.timezone);
      }
    });
  }

  String? get _timezone {
    if (_presetTz != '') return _presetTz;
    final custom = _tzCustom.text.trim();
    return custom.isEmpty ? null : custom;
  }

  MirrorConfig _collect() {
    final place = _choice?.place.trim() ?? '';
    // Editing just the label or timezone must not round and resend a stored
    // point, which can be more precise than the dialog's coordinate label.
    final point = _choice?.latitude == _storedChoice?.latitude &&
            _choice?.longitude == _storedChoice?.longitude
        ? null
        : _choice;
    final initial = widget.initial;
    final label = _routeLabel.text.trim();
    final key = _trafficKey.text.trim();
    final tz = _timezone;
    return MirrorConfig(
      timezone: tz == initial?.timezone ? null : tz,
      latitude: point?.latitude.toStringAsFixed(5),
      longitude: point?.longitude.toStringAsFixed(5),
      place: place.isEmpty || place == initial?.place
          ? null
          : (place.length <= 23 ? place : place.substring(0, 23)),
      clock12h: _clock12h == initial?.clock12h ? null : _clock12h,
      tempF: _tempF == initial?.tempF ? null : _tempF,
      routeFrom: _routePoint(_routeFrom),
      routeTo: _routePoint(_routeTo),
      routeLabel: label.isEmpty || label == initial?.routeLabel
          ? null
          : (label.length <= 15 ? label : label.substring(0, 15)),
      // Blank keeps the stored key rather than clearing it: the device never
      // sends the key back, so an untouched field cannot be told from a
      // deliberate wipe, and losing a credential to a stray Save is the worse
      // mistake. A typed key replaces the stored one.
      trafficKey: key.isEmpty ? null : key,
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Configure mirror'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            DropdownButtonFormField<String?>(
              // FormField keeps the value it was created with, so a zone
              // derived after the dialog opened only appears if the field is
              // rebuilt with it.
              key: ValueKey<String?>(_presetTz),
              initialValue: _presetTz,
              // "Los Angeles (PST8PDT,M3.2.0,M11.1.0)" is wider than the
              // dialog's field: let the button take the row and ellipsize
              // rather than overflow.
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Timezone'),
              items: <DropdownMenuItem<String?>>[
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('Keep mirror timezone'),
                ),
                for (final p in kTimezonePresets)
                  DropdownMenuItem<String?>(
                    value: p.tz,
                    child: Text('${p.label} (${p.tz})'),
                  ),
                const DropdownMenuItem<String?>(
                  value: '',
                  child: Text('Custom...'),
                ),
              ],
              onChanged: (value) => setState(() {
                _tzTouched = true;
                if (value == null) {
                  _showTimezone(widget.initial?.timezone);
                } else {
                  _presetTz = value;
                }
              }),
            ),
            const SizedBox(height: 12),
            if (_presetTz == '')
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: TextField(
                  controller: _tzCustom,
                  onChanged: (_) => _tzTouched = true,
                  decoration: const InputDecoration(
                    labelText: 'POSIX timezone string',
                    hintText: 'e.g. UTC0',
                  ),
                ),
              ),
            const Text('Mirror location',
                style: TextStyle(fontWeight: FontWeight.w600)),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text('Save sends a new location and place name to your '
                  'mirror over Bluetooth. The mirror sends the coordinates '
                  'to Open-Meteo for weather and air quality.'),
            ),
            LocationPicker(
              initial: _storedChoice,
              keepLabel: 'Keep mirror location',
              geocode: widget.geocode,
              timezoneLookup: widget.timezoneLookup,
              deviceLocation: widget.deviceLocation,
              pickOnMap: widget.pickOnMap,
              onChanged: _onLocationChanged,
            ),
            const SizedBox(height: 8),
            SegmentedButton<bool>(
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              segments: const <ButtonSegment<bool>>[
                ButtonSegment<bool>(value: true, label: Text('12-hour clock')),
                ButtonSegment<bool>(value: false, label: Text('24-hour clock')),
              ],
              emptySelectionAllowed: true,
              selected: {if (_clock12h case final value?) value},
              onSelectionChanged: (s) => setState(() => _clock12h = s.firstOrNull),
            ),
            const SizedBox(height: 8),
            SegmentedButton<bool>(
              showSelectedIcon: false,
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              segments: const <ButtonSegment<bool>>[
                ButtonSegment<bool>(value: true, label: Text('Fahrenheit')),
                ButtonSegment<bool>(value: false, label: Text('Celsius')),
              ],
              emptySelectionAllowed: true,
              selected: {if (_tempF case final value?) value},
              onSelectionChanged: (s) => setState(() => _tempF = s.firstOrNull),
            ),
            const Divider(height: 24),
            const Text('Commute',
                style: TextStyle(fontWeight: FontWeight.w600)),
            const Padding(
              padding: EdgeInsets.only(top: 4, bottom: 8),
              child: Text(
                'Save sends new endpoints and any new routing key to your '
                'mirror over Bluetooth. For a configured commute, the mirror '
                'sends both endpoints and its key to TomTom for travel times.',
              ),
            ),
            const Text('From', style: TextStyle(fontSize: 13)),
            LocationPicker(
              initial: _storedFrom,
              keepLabel: 'Keep saved origin',
              geocode: widget.geocode,
              deviceLocation: widget.deviceLocation,
              pickOnMap: widget.pickOnMap,
              onChanged: (choice) => setState(() => _routeFrom = choice),
            ),
            const SizedBox(height: 12),
            const Text('To', style: TextStyle(fontSize: 13)),
            LocationPicker(
              initial: _storedTo,
              keepLabel: 'Keep saved destination',
              geocode: widget.geocode,
              deviceLocation: widget.deviceLocation,
              pickOnMap: widget.pickOnMap,
              onChanged: (choice) => setState(() => _routeTo = choice),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _routeLabel,
              maxLength: 15,
              decoration: const InputDecoration(
                labelText: 'Commute label',
                helperText: 'Printed under the travel time',
                helperMaxLines: 1,
                isDense: true,
                counterText: '',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _trafficKey,
              obscureText: !_revealKey,
              decoration: InputDecoration(
                labelText: 'Routing API key',
                helperText: 'TomTom Routing API key - leave blank to keep '
                    'the stored key',
                helperMaxLines: 2,
                isDense: true,
                suffixIcon: IconButton(
                  icon: Icon(
                      _revealKey ? Icons.visibility_off : Icons.visibility),
                  tooltip: _revealKey ? 'Hide the key' : 'Show the key',
                  onPressed: () => setState(() => _revealKey = !_revealKey),
                ),
              ),
            ),
            if (widget.initial?.routeKeySet ?? false)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'A key is already stored on the mirror.',
                  style: TextStyle(color: Colors.grey, fontSize: 12),
                ),
              ),
            // The dialog is BLE-only; the LAN API deliberately has no config
            // endpoint.
            const Text(
              'Sent over Bluetooth to the mirror',
              style: TextStyle(color: Colors.grey, fontSize: 12),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_collect()),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

/// Second confirmation layer for the factory reset: the destructive button
/// stays disabled until the user has ticked each of the two irreversible
/// consequences separately, so agreeing is deliberate, not reflexive.
class _FactoryResetAckDialog extends StatefulWidget {
  const _FactoryResetAckDialog({required this.deviceName});

  final String deviceName;

  @override
  State<_FactoryResetAckDialog> createState() => _FactoryResetAckDialogState();
}

class _FactoryResetAckDialogState extends State<_FactoryResetAckDialog> {
  bool _eraseAck = false;
  bool _setupAck = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final confirmed = _eraseAck && _setupAck;
    return AlertDialog(
      icon: Icon(Icons.dangerous_outlined,
          color: theme.colorScheme.error, size: 36),
      title: const Text('Final confirmation'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('Read each line and tick it to confirm the reset of '
              '"${widget.deviceName}".'),
          CheckboxListTile(
            value: _eraseAck,
            onChanged: (v) => setState(() => _eraseAck = v ?? false),
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            title: const Text('All settings, the WiFi password, and the '
                'pushed layout will be permanently erased; nothing can be '
                'recovered.'),
          ),
          CheckboxListTile(
            value: _setupAck,
            onChanged: (v) => setState(() => _setupAck = v ?? false),
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            title: const Text('The mirror restarts as if it were brand new '
                'and must be set up again from scratch.'),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: confirmed ? () => Navigator.of(context).pop(true) : null,
          style: FilledButton.styleFrom(
            backgroundColor: theme.colorScheme.error,
            foregroundColor: theme.colorScheme.onError,
          ),
          child: const Text('Erase and factory reset'),
        ),
      ],
    );
  }
}
