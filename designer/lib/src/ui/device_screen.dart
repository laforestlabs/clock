// One mirror's own page: what it is showing, and the three things it can be
// asked to show.
//
// Opening this page is read-only. Nothing here changes the panel until the
// owner taps a control that says what it does, because a device page that
// quietly rewrote the saved display on entry would be the most annoying bug
// this app could ship.
//
// Everything on it is pinned to this record: the preview and status come from
// the device's own transports, the clock editor is opened for this device, the
// games route uses this device's Bluetooth link, and the firmware prompt
// belongs to this page rather than to background polling.

import 'dart:async';

import 'package:flutter/material.dart';

import '../controller.dart';
import '../engine/bindings.dart';
import '../engine/engine.dart';
import '../services/bundled_firmware.dart';
import '../services/firmware_update.dart';
import '../services/mirror_devices.dart';
import '../services/mirror_display.dart';
import '../services/user_view.dart';
import 'add_device_screen.dart';
import 'device_preview.dart';
import 'device_routes.dart';
import 'firmware_prompt.dart';
import 'game_screen.dart';
import 'mirror_screen.dart';
import 'owner_pairing.dart';
import 'picture_screen.dart';
import 'provider_credits.dart';
import 'settings_screen.dart';

/// Firmware versions this run has already offered an update for, keyed by the
/// record and the version. A page that is reopened, or a link that drops and
/// comes back, must not ask about the same build twice.
final Set<String> _offeredFirmware = <String>{};

class DeviceScreen extends StatefulWidget {
  const DeviceScreen({super.key, required this.devices, required this.device});

  final MirrorDevices devices;
  final MirrorDevice device;

  @override
  State<DeviceScreen> createState() => _DeviceScreenState();
}

class _DeviceScreenState extends State<DeviceScreen>
    with WidgetsBindingObserver, RouteAware {
  /// The detail poll. Slower than the eye can see and fast enough that a mode
  /// change or a game frame shows up while the owner is looking at it.
  static const Duration pollInterval = Duration(seconds: 2);

  /// The width at which the page stops stacking and starts spending it: the
  /// preview sits beside the status it belongs to, and the three display cards
  /// share one row instead of adding three heights.
  static const double wideBreakpoint = 600;

  /// Nothing here is worth reading across a desk-wide window, so the page
  /// keeps a content width and centres itself rather than stretching.
  static const double contentWidth = 1040;

  /// The preview box in the header: the panel keeps its shape and fits inside
  /// one band of the page instead of dominating it.
  static const double previewHeight = 96;

  Timer? _timer;
  bool _foreground = true;
  bool _onTop = true;
  bool _subscribed = false;

  /// True while a mode change is in flight: a second tap would race the first.
  bool _busy = false;

  UserView _view = UserView.defaultView;

  BundledFirmware? _bundled;
  bool _offeringFirmware = false;

  MirrorDevice get _device => widget.device;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _device.addListener(_onDeviceChanged);
    // The device route holds the Bluetooth link for as long as it is open —
    // including while a nested route (games, the clock workspace) is on top.
    unawaited(widget.devices.activate(_device));
    unawaited(widget.devices.refresh(_device, includeFrame: true));
    unawaited(_loadView());
    _startTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_maybeOfferFirmware());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_subscribed) return;
    final route = ModalRoute.of(context);
    if (route is PageRoute<dynamic>) {
      appRouteObserver.subscribe(this, route);
      _subscribed = true;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    if (_subscribed) appRouteObserver.unsubscribe(this);
    WidgetsBinding.instance.removeObserver(this);
    _device.removeListener(_onDeviceChanged);
    // Releases the link this route held; a route that already exited never
    // drops the link a newer one opened.
    unawaited(widget.devices.deactivate(_device));
    super.dispose();
  }

  Future<void> _loadView() async {
    final view = await loadUserView();
    if (!mounted) return;
    setState(() => _view = view);
  }

  Future<void> _setView(UserView view) async {
    await saveUserView(view);
    if (mounted) setState(() => _view = view);
  }

  /// Follows a record that turned out to name the same hardware as another
  /// one: this page must not keep driving a record that was folded away.
  /// Returns false when the caller should stop.
  Future<bool> _followMerge() async {
    final survivor = _device.mergedInto;
    if (survivor == null) return true;
    if (!mounted) return false;
    await Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => DeviceScreen(devices: widget.devices, device: survivor),
      ),
    );
    return false;
  }

  // ------------------------------------------------------------- polling

  void _startTimer() {
    if (!_foreground || !_onTop) return;
    _timer ??= Timer.periodic(pollInterval, (_) => _poll());
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _poll() {
    if (!mounted || _device.removed) {
      _stopTimer();
      return;
    }
    // One transfer at a time on the device: an upload owns it while it runs.
    if (_device.uploading) return;
    unawaited(widget.devices.refresh(_device, includeFrame: true));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (foreground == _foreground) return;
    _foreground = foreground;
    if (foreground) {
      _startTimer();
      unawaited(widget.devices.refresh(_device, includeFrame: true));
    } else {
      _stopTimer();
      // The cached preview is written on the way out: the next launch shows
      // the last thing the mirror actually displayed.
      unawaited(widget.devices.saveMetadata(_device));
    }
  }

  @override
  void didPush() {
    _onTop = true;
    _startTimer();
  }

  @override
  void didPushNext() {
    // A nested route covers this one: polling it would be work nobody sees.
    _onTop = false;
    _stopTimer();
  }

  @override
  void didPopNext() {
    _onTop = true;
    _startTimer();
    unawaited(widget.devices.refresh(_device, includeFrame: true));
  }

  // ------------------------------------------------------------- warnings

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _onDeviceChanged() {
    if (!mounted) return;
    final version = _deviceVersion;
    final key = '${_device.key}|$version';
    if (version == null || version.isEmpty) return;
    if (_offeredFirmware.contains(key)) return;
    unawaited(_maybeOfferFirmware());
  }

  /// The firmware version this device is running, from whichever transport
  /// answered: the LAN status body, or the Bluetooth pong.
  String? get _deviceVersion {
    final status = _device.status?.version;
    if (status != null && status.isNotEmpty) return status;
    final pong = _device.connection.pong?.version;
    if (pong != null && pong.isNotEmpty) return pong;
    return null;
  }

  /// Offers this app's firmware to a device running something older, once per
  /// (record, version). Nothing happens for a device on the same version, a
  /// newer one, or a build whose version this app cannot read.
  Future<void> _maybeOfferFirmware() async {
    if (_offeringFirmware || !mounted) return;
    final version = _deviceVersion;
    if (version == null || version.isEmpty) return;
    final key = '${_device.key}|$version';
    if (_offeredFirmware.contains(key)) return;

    _offeringFirmware = true;
    try {
      final bundled = _bundled ?? await loadBundledFirmware();
      if (!mounted || bundled == null) return;
      _bundled = bundled;
      if (!firmwareUpdateAvailable(
          deviceVersion: version, bundledVersion: bundled.version)) {
        return;
      }
      // Recorded before the ask: "not now" is an answer, and the next status
      // poll must not raise the same build again.
      _offeredFirmware.add(key);
      final accepted = await confirmFirmwareUpdate(
        context,
        deviceVersion: version,
        bundledVersion: bundled.version,
        device: _device,
      );
      if (!accepted || !mounted) return;
      await _installBundledFirmware(bundled);
    } finally {
      _offeringFirmware = false;
    }
  }

  /// Pushes the bundled image over the selected mirror's verified Bluetooth
  /// link and reconnects only to that saved owner after reboot.
  Future<void> _installBundledFirmware(BundledFirmware bundled) async {
    final device = _device;
    if (device.removed) return;
    if (device.connection.session == null) {
      _toast(MirrorDevice.needsBluetooth);
      return;
    }
    try {
      final version = await pushFirmwareOverBleWithProgress(context,
          devices: widget.devices,
          device: device,
          bytes: bundled.bytes,
          label: 'bundled v${bundled.version}');
      if (!mounted) return;
      _toast(version == null
          ? 'Update uploaded; the mirror is rebooting'
          : 'Updated to $version');
      if (version != null) {
        unawaited(widget.devices.refresh(device, includeFrame: true));
      }
    } catch (e) {
      if (mounted) _toast('Update: ${describeRegistryError(e)}');
    }
  }

  // ------------------------------------------------------------ mutations

  /// Whether a display change has somewhere to go right now: a live Bluetooth
  /// session, or a Wi-Fi endpoint that has answered.
  bool get _canMutate => deviceIsOnline(_device);

  /// Whether a picture upload has somewhere to go: image bytes travel over
  /// Wi-Fi only.
  bool get _canUpload => _device.supportsDisplay && _device.lanReachable;

  Future<void> _setMode(DisplayMode mode) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.devices.setMode(_device, mode);
      if (!mounted) return;
      if (_device.gamesRunning) {
        _toast(mode == DisplayMode.picture
            ? 'Picture saved; it will appear when the game ends.'
            : 'Smart clock saved; it will appear when the game ends.');
      } else {
        _toast(mode == DisplayMode.picture
            ? 'Showing the saved picture'
            : 'Showing the smart clock');
      }
    } catch (e) {
      if (mounted) _toast(describeRegistryError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reconnect() async {
    try {
      if (_device.bleId != null && !_device.bleConnected) {
        await widget.devices.connect(_device);
      }
      await widget.devices.refresh(_device, includeFrame: true);
      if (!mounted) return;
      if (_device.connection.session == null && !_device.lanReachable) {
        _toast(_device.connection.error ?? 'Still no answer from ${_device.displayName}.');
      }
    } catch (e) {
      if (mounted) _toast(describeRegistryError(e));
    }
  }

  Future<void> _pair() async {
    final paired = await Navigator.of(context).push<MirrorDevice>(
      MaterialPageRoute<MirrorDevice>(
        builder: (_) =>
            AddDeviceScreen(devices: widget.devices, pairWith: _device),
      ),
    );
    if (!mounted || paired == null) return;
    if (!await _followMerge()) return;
    _toast('${_device.displayName} paired over Bluetooth');
  }

  void _openClockEditor() {
    unawaited(openWorkspace(context, device: _device));
  }

  Future<void> _openGames() async {
    if (_device.bleId == null) {
      final paired = await Navigator.of(context).push<MirrorDevice>(
        MaterialPageRoute<MirrorDevice>(
          builder: (_) =>
              AddDeviceScreen(devices: widget.devices, pairWith: _device),
        ),
      );
      if (!mounted || paired == null) return;
      if (!await _followMerge()) return;
    } else if (_device.connection.session == null) {
      try {
        await widget.devices.connect(_device);
      } catch (e) {
        if (mounted) _toast(describeRegistryError(e));
        return;
      }
    }
    if (!mounted) return;
    if (_device.connection.session == null) {
      _toast(_device.connection.error ?? 'Games need a live Bluetooth link to the mirror.');
      return;
    }

    final controller = _createController();
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => GameScreen(
            controller: controller,
            connection: _device.connection,
            simplified: _view == UserView.defaultView,
            // A device-bound round never falls back to the local simulator:
            // the panel is what the player is steering.
            requireDevice: true,
          ),
        ),
      );
    } finally {
      controller?.dispose();
    }
  }

  Future<void> _openPicture() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PictureScreen(devices: widget.devices, device: _device),
      ),
    );
  }

  /// Device routes use native preview/settings controls when available. The
  /// hardware runs its own games and does not depend on the phone renderer.
  DesignerController? _createController() {
    try {
      return DesignerController(
        MirrorEngine.open(),
        persistFlip180: (flipped) =>
            widget.devices.setFlip180(_device, flipped),
      );
    } on MirrorLibraryException {
      return null;
    }
  }

  Future<void> _openSettings() async {
    final controller = _createController();
    try {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => DeviceSettingsScreen(
            device: _device,
            controller: controller,
            view: _view,
            onViewChanged: (view) => unawaited(_setView(view)),
            onUpdateFirmware: _updateFirmwareFromSettings,
          ),
        ),
      );
      if (mounted && _device.removed && _device.mergedInto == null) {
        Navigator.of(context).pop();
      }
    } finally {
      controller?.dispose();
    }
  }

  Future<void> _updateFirmwareFromSettings() async {
    final bundled = _bundled ?? await loadBundledFirmware();
    if (!mounted) return;
    if (bundled == null) {
      _toast('This build has no bundled firmware to install.');
      return;
    }
    _bundled = bundled;
    final version = _deviceVersion ?? '';
    if (!firmwareUpdateAvailable(
        deviceVersion: version, bundledVersion: bundled.version)) {
      _toast(version.isEmpty
          ? 'This mirror has not reported a version yet.'
          : 'This mirror is already on v$version.');
      return;
    }
    final accepted = await confirmFirmwareUpdate(
      context,
      deviceVersion: version,
      bundledVersion: bundled.version,
      device: _device,
    );
    if (!accepted || !mounted) return;
    _offeredFirmware.add('${_device.key}|$version');
    await _installBundledFirmware(bundled);
  }

  // ---------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          tooltip: 'Back to Devices',
          icon: const Icon(Icons.arrow_back),
          onPressed: () => unawaited(Navigator.maybePop(context)),
        ),
        title: ListenableBuilder(
          listenable: _device,
          builder: (_, __) =>
              Text(_device.displayName, overflow: TextOverflow.ellipsis),
        ),
        actions: <Widget>[
          IconButton(
            tooltip: 'Pairing help',
            icon: const Icon(Icons.help_outline),
            onPressed: () => showOwnerPairingHelp(context),
          ),
          IconButton(
            tooltip: 'Device settings',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => unawaited(_openSettings()),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: _device,
        builder: (context, _) => _body(context),
      ),
    );
  }

  Widget _body(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: contentWidth),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= wideBreakpoint;
            return ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
              children: <Widget>[
                _header(context, sideBySide: wide ||
                    (constraints.maxWidth >= 320 &&
                        MediaQuery.textScalerOf(context).scale(14) <= 18)),
                const SizedBox(height: 12),
                if (wide)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(child: _clockCard()),
                      const SizedBox(width: 12),
                      Expanded(child: _gamesCard()),
                      const SizedBox(width: 12),
                      Expanded(child: _pictureCard()),
                    ],
                  )
                else ...<Widget>[
                  _clockCard(),
                  const SizedBox(height: 12),
                  _gamesCard(),
                  const SizedBox(height: 12),
                  _pictureCard(),
                ],
                if (_device.frame?.mode == DisplayMode.clock)
                  const Padding(
                    padding: EdgeInsets.only(top: 16),
                    child: ClockDataCredits(),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _clockCard() => _SmartClockCard(
        device: _device,
        busy: _busy,
        canMutate: _canMutate,
        onUseClock: () => unawaited(_setMode(DisplayMode.clock)),
        onEditClock: _openClockEditor,
      );

  Widget _gamesCard() => _GamesCard(
        device: _device,
        onOpen: () => unawaited(_openGames()),
      );

  Widget _pictureCard() => _PictureCard(
        device: _device,
        busy: _busy,
        canUpload: _canUpload,
        canMutate: _canMutate,
        onChoose: () => unawaited(_openPicture()),
        onShow: () => unawaited(_setMode(DisplayMode.picture)),
      );

  Widget _header(BuildContext context, {required bool sideBySide}) {
    final theme = Theme.of(context);
    final device = _device;
    final online = deviceIsOnline(device);
    final needsPairing = device.id == null;
    final preview = DevicePreview(
      device: device,
      height: previewHeight,
      semanticLabel: '${device.displayName} display',
    );
    final detailAlign =
        sideBySide ? CrossAxisAlignment.start : CrossAxisAlignment.center;
    final actionAlign = sideBySide ? WrapAlignment.start : WrapAlignment.center;
    final details = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: detailAlign,
      children: <Widget>[
        if (online)
          Text('Connected',
              style: theme.textTheme.titleMedium
                  ?.copyWith(color: theme.colorScheme.primary)),
        Text(
          needsPairing ? 'Pair to control this mirror' : deviceStatusText(device),
          textAlign: sideBySide ? TextAlign.start : TextAlign.center,
          style: online ? theme.textTheme.bodySmall : theme.textTheme.titleMedium,
        ),
        if (devicePreviewIsStale(device) && device.frameAt != null)
          Text(
            'Last seen ${relativeTime(device.frameAt!)}',
            textAlign: sideBySide ? TextAlign.start : TextAlign.center,
            style: theme.textTheme.bodySmall,
          ),
        if (device.error != null)
          Text(
            device.error!,
            textAlign: sideBySide ? TextAlign.start : TextAlign.center,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.error),
          ),
        if (!device.bleConnecting)
          Wrap(
            alignment: actionAlign,
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (!needsPairing)
                TextButton.icon(
                  onPressed: () => unawaited(_reconnect()),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(device.bleConnected && device.lanReachable
                      ? 'Refresh'
                      : 'Reconnect'),
                ),
              if (needsPairing)
                FilledButton(
                  onPressed: () => unawaited(_pair()),
                  child: const Text('Connect Bluetooth'),
                )
              else if (!device.bleConnected)
                IconButton(
                  tooltip: device.bleId == null
                      ? 'Connect Bluetooth'
                      : 'Pair this phone again',
                  icon: const Icon(Icons.bluetooth_searching),
                  onPressed: () => unawaited(_pair()),
                ),
            ],
          ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (sideBySide)
          Row(
            children: [
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 360),
                  child: preview,
                ),
              ),
              const SizedBox(width: 16),
              Expanded(child: details),
            ],
          )
        else ...[
          Center(child: preview),
          const SizedBox(height: 8),
          details,
        ],
      ],
    );
  }
}

/// A saved choice survives a game and a disconnect. Neither proves that
/// the mirror is displaying it now.
String _savedModeState(MirrorDevice device, DisplayMode mode) {
  if (!deviceIsOnline(device)) return 'Last saved display';
  if (device.gamesRunning) return 'Returns after the game';
  return device.mode == mode ? 'Showing now' : 'Saved display';
}

/// The saved smart-clock display: choose it, or edit it.
class _SmartClockCard extends StatelessWidget {
  const _SmartClockCard({
    required this.device,
    required this.busy,
    required this.canMutate,
    required this.onUseClock,
    required this.onEditClock,
  });

  final MirrorDevice device;
  final bool busy;
  final bool canMutate;
  final VoidCallback onUseClock;
  final VoidCallback onEditClock;

  @override
  Widget build(BuildContext context) {
    final known = deviceCapabilityKnown(device);
    final offered = known && device.supportsDisplay;
    final saved = device.baseMode == DisplayMode.clock;
    final String state;
    final String explanation;
    if (!known) {
      state = 'Waiting for mirror';
      explanation = 'You can open the editor while the mirror is offline.';
    } else if (!offered) {
      state = 'Layout editor only';
      explanation = 'This firmware accepts clock layouts but cannot switch '
          'between saved displays.';
    } else {
      state = saved
          ? _savedModeState(device, DisplayMode.clock)
          : 'Time, weather and widgets';
      explanation = 'Edit your clock layout or switch to it without losing '
          'your saved picture.';
    }
    return _ModeCard(
      icon: Icons.schedule,
      title: 'Smart clock',
      state: state,
      active: deviceIsOnline(device) && device.mode == DisplayMode.clock,
      explanation: explanation,
      actions: <Widget>[
        if (offered && !saved) ...[
          FilledButton.tonal(
            onPressed: busy || !canMutate ? null : onUseClock,
            child: const Text('Use smart clock'),
          ),
          OutlinedButton(
            onPressed: onEditClock,
            child: const Text('Edit clock'),
          ),
        ] else
          FilledButton(
            onPressed: onEditClock,
            child: const Text('Edit clock'),
          ),
      ],
      hint: offered && !saved ? _mutationHint(device, canMutate) : null,
    );
  }
}

/// Games: a temporary override of whatever the saved display is.
class _GamesCard extends StatelessWidget {
  const _GamesCard({required this.device, required this.onOpen});

  final MirrorDevice device;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final running = deviceIsOnline(device) && device.gamesRunning;
    final state = running
        ? 'Playing now'
        : device.bleConnected
            ? 'Ready to play'
            : device.bleId == null
                ? 'Pair over Bluetooth to play'
                : 'Connect over Bluetooth to play';
    return _ModeCard(
      icon: Icons.sports_esports,
      title: 'Games',
      state: state,
      active: running,
      explanation: 'A game takes over the panel until it is stopped, then the '
          'saved display comes back. Games run over Bluetooth.',
      actions: <Widget>[
        if (running)
          FilledButton(onPressed: onOpen, child: const Text('Open games'))
        else
          FilledButton.tonal(
            onPressed: onOpen,
            child: Text(device.bleId == null ? 'Pair to play' : 'Start a game'),
          ),
      ],
    );
  }
}

/// Picture display: one saved still image as the base display.
class _PictureCard extends StatelessWidget {
  const _PictureCard({
    required this.device,
    required this.busy,
    required this.canUpload,
    required this.canMutate,
    required this.onChoose,
    required this.onShow,
  });

  final MirrorDevice device;
  final bool busy;
  final bool canUpload;
  final bool canMutate;
  final VoidCallback onChoose;
  final VoidCallback onShow;

  @override
  Widget build(BuildContext context) {
    final known = deviceCapabilityKnown(device);
    final offered = known && device.supportsDisplay;
    final String state;
    final String explanation;
    if (!known) {
      state = 'Waiting for mirror';
      explanation = 'Reconnect to check for a saved picture.';
    } else if (!offered) {
      state = 'Firmware update required';
      explanation = 'Update this mirror\'s firmware to show pictures on it.';
    } else {
      state = !device.pictureReady
          ? 'No picture saved'
          : device.baseMode == DisplayMode.picture
              ? _savedModeState(device, DisplayMode.picture)
              : 'Picture saved';
      explanation = 'One still image, stored on the mirror. Pictures are sent '
          'over Wi-Fi.';
    }

    final active = deviceIsOnline(device) && device.mode == DisplayMode.picture;
    return _ModeCard(
      icon: Icons.image_outlined,
      title: 'Picture display',
      state: state,
      active: active,
      explanation: explanation,
      actions: <Widget>[
        if (active)
          FilledButton(
            onPressed: canUpload && !busy ? onChoose : null,
            child: const Text('Choose picture'),
          )
        else
          FilledButton.tonal(
            onPressed: canUpload && !busy ? onChoose : null,
            child: const Text('Choose picture'),
          ),
        if (offered && device.pictureReady && device.baseMode != DisplayMode.picture)
          OutlinedButton(
            onPressed: !busy && canMutate ? onShow : null,
            child: const Text('Show saved picture'),
          ),
      ],
      hint: _mutationHint(device, canMutate) ??
          (offered && !canUpload ? 'Connect to Wi-Fi to upload a picture.' : null),
    );
  }
}

/// Why a display change cannot be sent right now, or null when it can.
String? _mutationHint(MirrorDevice device, bool canMutate) {
  if (canMutate) return null;
  if (device.id == null) return 'Pair over Bluetooth to change the display.';
  return 'Offline. Reconnect to change the display.';
}

/// One of the three display cards: what the card is, what state it is in, and
/// the actions that change it.
///
/// The state and the actions are what the page exists for, so they are always
/// on screen; the explanation is prose read once, so it opens from the info
/// control and costs no height until asked for. Anything the owner has to know
/// *before* tapping — an offline device, an unpaired one — stays visible
/// rather than hidden: a disabled button with no reason is worse than a card
/// with a line of text.
class _ModeCard extends StatefulWidget {
  const _ModeCard({
    required this.icon,
    required this.title,
    required this.state,
    required this.active,
    required this.explanation,
    required this.actions,
    this.hint,
  });

  final IconData icon;
  final String title;
  final String state;
  final bool active;
  final String explanation;
  final List<Widget> actions;
  final String? hint;

  @override
  State<_ModeCard> createState() => _ModeCardState();
}

class _ModeCardState extends State<_ModeCard> {
  bool _explained = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hint = widget.hint;
    final scheme = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      color: widget.active
          ? Color.alphaBlend(
              scheme.primary.withValues(alpha: 0.08), scheme.surfaceContainerLow)
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                CircleAvatar(
                  radius: 20,
                  backgroundColor: widget.active
                      ? scheme.primary
                      : scheme.surfaceContainerHighest,
                  foregroundColor:
                      widget.active ? scheme.onPrimary : scheme.onSurfaceVariant,
                  child: Icon(widget.icon, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(widget.title, style: theme.textTheme.titleMedium),
                      Text(
                        widget.state,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: widget.active ? scheme.primary : scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: _explained
                      ? 'Hide ${widget.title} information'
                      : 'About ${widget.title}',
                  color: scheme.onSurfaceVariant,
                  iconSize: 20,
                  icon: Icon(
                    _explained ? Icons.expand_less : Icons.info_outline,
                  ),
                  onPressed: () => setState(() => _explained = !_explained),
                ),
              ],
            ),
            if (_explained) ...<Widget>[
              const SizedBox(height: 4),
              Text(widget.explanation, style: theme.textTheme.bodySmall),
            ],
            if (hint != null) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                hint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: widget.actions,
            ),
          ],
        ),
      ),
    );
  }
}

/// Device settings: everything that configures the mirror itself.
///
/// It links to the screens that already do this work rather than growing a
/// second provisioning implementation, and every control in them is bound to
/// the one device this route was opened for.
class DeviceSettingsScreen extends StatelessWidget {
  const DeviceSettingsScreen({
    super.key,
    required this.device,
    required this.controller,
    required this.view,
    required this.onViewChanged,
    required this.onUpdateFirmware,
  });

  final MirrorDevice device;

  /// Only workspace settings require the native engine.
  final DesignerController? controller;

  final UserView view;
  final ValueChanged<UserView> onViewChanged;
  final Future<void> Function() onUpdateFirmware;

  Future<void> _forget(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Forget this mirror?'),
        content: const Text(
          'Remove the saved owner credentials and preview from this app. '
          'This does not change the mirror, remove other phones, or erase its settings. '
          'To remove the Bluetooth bond too, unpair the mirror in Android Bluetooth settings.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Forget')),
        ],
      ),
    );
    if (!context.mounted || confirmed != true) return;
    try {
      await device.owner.remove(device);
    } on MirrorRegistryException catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      }
      return;
    }
    if (context.mounted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final engineMissing = controller == null;
    final standard = view == UserView.defaultView;
    return Scaffold(
      appBar: AppBar(title: const Text('Device settings')),
      body: ListView(
        children: <Widget>[
          ListTile(
            leading: const Icon(Icons.settings_remote),
            title: const Text('Mirror setup'),
            subtitle: const Text('Name, brightness, Wi-Fi and clock settings'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => unawaited(Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => MirrorScreen(device: device, standardSetup: standard),
                  ),
                )),
          ),
          ListTile(
            leading: const Icon(Icons.screen_rotation),
            title: Text(standard ? 'Display orientation' : 'Workspace and panel orientation'),
            subtitle: Text(standard
                ? engineMissing
                    ? 'Preview unavailable. Try reopening the app.'
                    : 'Turn the display upside down or change editor mode'
                : engineMissing
                    ? 'Needs the render engine (see the workspace fix)'
                    : 'Rotate the panel, and choose the artist tools'),
            trailing: const Icon(Icons.chevron_right),
            enabled: !engineMissing,
            onTap: engineMissing
                ? null
                : () => unawaited(Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => SettingsScreen(
                          controller: controller!,
                          view: view,
                          onViewChanged: onViewChanged,
                          device: device,
                          connection: device.connection,
                        ),
                      ),
                    )),
          ),
          ListTile(
            leading: const Icon(Icons.system_update_alt),
            title: Text(standard ? 'Mirror software update' : 'Update firmware'),
            subtitle: Text(
              device.status == null
                  ? 'The mirror\'s version is not known yet'
                  : 'Running v${device.status!.version}',
            ),
            onTap: () => unawaited(onUpdateFirmware()),
          ),
          const Divider(),
          ListTile(
            leading: Icon(Icons.link_off, color: Theme.of(context).colorScheme.error),
            title: const Text('Forget this mirror'),
            subtitle: Text(standard
                ? 'Remove from this phone only'
                : 'Remove this app’s credentials and cached preview'),
            onTap: () => unawaited(_forget(context)),
          ),
        ],
      ),
    );
  }
}
