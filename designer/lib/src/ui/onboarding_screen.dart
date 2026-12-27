// The guided setup walkthrough for a freshly connected mirror.
//
// A brand-new device reaches the phone over Bluetooth with no network and no
// location, so its panel can only ever show placeholders. This page walks the
// owner through fixing exactly that, one screen per decision:
//
//   1. Name     — the verb-and-animal identity the device generated for
//                 itself; the owner keeps it or types a name of their own,
//                 which is then pushed so the device advertises it.
//   2. WiFi     — the existing guided scan/pick flow (reused as a form).
//   3. Location — three explicit sources, one per way an owner can answer:
//                 a ZIP/postal code (or city, or raw "lat, lon"), this
//                 device's own GPS, or a pin on the map. The weather
//                 provider needs coordinates, nothing more.
//   4. Time & units — timezone (prefilled from whatever the location source
//                 could say about the zone), 12/24-hour clock,
//                 Fahrenheit/Celsius (prefilled from the country, when the
//                 source knew one).
//
// The later steps prefill from what came before them but never lock the
// owner in: every prefill is an ordinary editable control. Skip discards the
// location and its suggestions. The WiFi step advances by itself when the
// mirror confirms it joined, and a failure keeps the
// owner on the step with the network list still in front of them. WiFi is
// skipped when [includeWifi] is false (the device already has credentials and
// the owner reran setup to fix its name, location or display).
//
// The page talks to the device only through injected callbacks, so the whole
// walkthrough is widget-testable without a mirror on the other end of the
// radio. The return value is the device's config commit status, or null when
// cancelled; a cancelled walkthrough still leaves the WiFi push (step 2)
// applied, which is what the device needs most.

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../services/device_location.dart';
import '../services/mirror_ble.dart';
import '../services/mirror_config.dart';
import '../services/mirror_location.dart';
import '../services/mirror_wifi.dart';
import '../services/mirror_wifi_status.dart';
import 'location_picker.dart';
import 'place_pin_page.dart';
import 'wifi_setup_form.dart';

/// The wizard's steps, in order. [wifi] is only included for a device with
/// no saved network; every run includes the rest.
enum SetupStep { name, wifi, location, display }

class MirrorOnboardingPage extends StatefulWidget {
  const MirrorOnboardingPage({
    super.key,
    required this.configPush,
    this.currentName,
    this.nameApplied,
    this.includeWifi = true,
    this.wifiScan,
    this.wifiPush,
    this.wifiAwait,
    this.wifiStatus,
    this.geocode = geocodeSearch,
    this.timezoneLookup = timezoneIanaForCoordinates,
    this.deviceLocation = currentDeviceLocation,
    this.pickOnMap = _showPinPicker,
  });

  /// Whether the WiFi step is part of this run. When true, the three
  /// callbacks below are required.
  final bool includeWifi;

  /// Device seams, normally bound straight from a [BleSession]:
  final Future<List<BleWifiNetwork>> Function()? wifiScan;
  final Future<String> Function(WifiConfig wifi)? wifiPush;

  /// Await the async connect outcome after [wifiPush]; the caller must
  /// start this before pushing (see [BleSession.awaitWifiResult]).
  final Future<BleWifiResult?> Function()? wifiAwait;

  /// Ask the device what it currently thinks of its network (normally
  /// [BleSession.getWifi]). Consulted only when [wifiAwait] ran out of
  /// window with no outcome, which would otherwise be reported as a failure
  /// the owner has no way to check.
  final Future<BleWifiStatus?> Function()? wifiStatus;

  /// Push the collected config (a partial MirrorConfig JSON) and return the
  /// device's commit status.
  final Future<String> Function(Map<String, dynamic> json) configPush;

  /// The name the device goes by right now (what it advertised at connect),
  /// prefilled into the Name step so the owner edits a real starting point
  /// rather than a blank. Null leaves the field empty.
  final String? currentName;

  /// Called after a finished run that pushed a rename, with the new name,
  /// so the caller can update what it shows and remembers.
  final void Function(String name)? nameApplied;

  /// Location lookup seam: [geocodeSearch] on device runs, a fake in tests.
  final Future<List<GeocodeResult>> Function(String query) geocode;

  /// Reverse coordinate→zone seam, for the sources with no zone of their own.
  final Future<String?> Function(double latitude, double longitude)
      timezoneLookup;

  /// This device's position seam (the wizard's GPS source).
  final Future<LatLng> Function() deviceLocation;

  /// Map picker seam: pushes [PlacePinPage] for real, a stub in tests.
  final Future<LatLng?> Function(BuildContext context, {LatLng? initial})
      pickOnMap;

  static Future<LatLng?> _showPinPicker(BuildContext context,
          {LatLng? initial}) =>
      showPlacePinPicker(context, initial: initial);

  @override
  State<MirrorOnboardingPage> createState() => _MirrorOnboardingPageState();
}

class _MirrorOnboardingPageState extends State<MirrorOnboardingPage> {
  // ------------------------------------------------------------ scaffold

  int _stepIndex = 0;
  bool _busy = false;

  /// Inline status/error line above the bottom bar. The wizard never toasts;
  /// the owner is reading this screen, so the message goes next to the
  /// button they just pressed.
  String? _note;

  List<SetupStep> get _steps => widget.includeWifi
      ? const <SetupStep>[
          SetupStep.name,
          SetupStep.wifi,
          SetupStep.location,
          SetupStep.display,
        ]
      : const <SetupStep>[
          SetupStep.name,
          SetupStep.location,
          SetupStep.display,
        ];

  SetupStep get _step => _steps[_stepIndex];

  // -------------------------------------------------------------- name step

  late final TextEditingController _mirrorName;

  // ------------------------------------------------------------- wifi step

  WifiConfig? _wifiDraft;

  // --------------------------------------------------------- location step

  /// The picker's current choice; null until one of the three sources lands.
  LocationChoice? _choice;

  // ------------------------------------------------------------ display step

  String? _presetTz;
  late final TextEditingController _tzCustom;
  bool _tzTouched = false;
  bool? _clock12h;
  bool? _tempF;
  bool _tempTouched = false;

  @override
  void initState() {
    super.initState();
    _mirrorName = TextEditingController(text: widget.currentName ?? '');
    _tzCustom = TextEditingController();
  }

  @override
  void dispose() {
    _tzCustom.dispose();
    _mirrorName.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------ navigation

  void _next() {
    final was = _step;
    if (was == SetupStep.name) {
      final typed = _mirrorName.text.trim();
      if (typed.isNotEmpty) {
        final problem = MirrorConfig(name: typed).validate();
        if (problem != null) {
          setState(() => _note = problem);
          return;
        }
      }
    }
    if (_stepIndex >= _steps.length - 1) {
      _finish();
      return;
    }
    setState(() {
      _stepIndex++;
      _note = null;
      if (was == SetupStep.wifi) _wifiDraft = null;
      if (was == SetupStep.location) _deriveFromLocation();
    });
  }

  void _back() {
    if (_stepIndex == 0) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      if (_step == SetupStep.wifi) _wifiDraft = null;
      if (_step == SetupStep.location) {
        _choice = null;
        _deriveFromLocation();
      }
      _stepIndex--;
      _note = null;
    });
  }

  /// Run only when leaving the location step, never from a late lookup.
  /// Untouched fields without a suggestion leave the mirror's values alone.
  void _deriveFromLocation() {
    if (!_tempTouched) _tempF = tempFForCountry(_choice?.countryCode);
    if (_tzTouched) return;
    final tz = posixTzForIana(_choice?.timezoneIana);
    _presetTz = tz == null || kTimezonePresets.any((p) => p.tz == tz) ? tz : '';
    _tzCustom.text = _presetTz == '' ? tz! : '';
  }

  // ---------------------------------------------------------- wifi actions

  /// What the device says about its own network, for the case where the
  /// async outcome window closed with no answer from the mirror.
  Future<bool> _deviceJoined(String ssid) async {
    final ask = widget.wifiStatus;
    if (ask == null) return false;
    try {
      final status = await ask();
      return status != null && status.connected && status.ssid == ssid;
    } catch (_) {
      // An unanswerable device is an unconfirmed join: stay on the step.
      return false;
    }
  }

  Future<void> _submitWifi() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final draft = _wifiDraft;
    if (draft == null || widget.wifiPush == null || widget.wifiAwait == null) {
      return;
    }
    final problem = draft.validate();
    if (problem != null) {
      setState(() => _note = switch (problem) {
            'SSID is required' => 'Enter the network name.',
            'SSID too long' => 'The network name is too long.',
            'password too long' => 'The password is too long.',
            _ => problem,
          });
      return;
    }
    setState(() {
      _busy = true;
      _note = null;
    });
    String? note;
    var joined = false;
    try {
      // Subscribe before pushing so the async outcome can never be missed,
      // exactly like the Mirror screen's own flow.
      final resultFuture = widget.wifiAwait!();
      await widget.wifiPush!(draft);
      final result = await resultFuture;
      if (result != null && result.connected) {
        joined = true;
      } else if (result != null) {
        final hint = switch (result.detail) {
          'wrong password' => 'Check the password and try again.',
          'network not found' =>
            'Check the network name or pick another network.',
          'incompatible network security' =>
            'Choose a different Wi-Fi network.',
          _ => 'Check the password or try another network.',
        };
        note = 'The mirror couldn’t connect to ${draft.ssid}. $hint';
      } else {
        // No outcome within the window. A push that gets no answer is not a
        // success (the wizard used to walk on and leave the owner with a
        // mirror that never joined), and it is not a failure either until
        // the device itself says so.
        joined = await _deviceJoined(draft.ssid);
        if (!joined) {
          note = 'The mirror didn’t confirm that it joined ${draft.ssid}. '
              'Check the password or try another network.';
        }
      }
    } catch (e) {
      note = e is BlePushException ? e.message : '$e';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _note = joined ? null : note;
    });
    // A confirmed join continues by itself: the owner already said which
    // network to join, and there is nothing left to decide here.
    if (joined) _next();
  }

  // -------------------------------------------------------- display fields

  String? get _timezone {
    if (_presetTz != '') return _presetTz;
    final custom = _tzCustom.text.trim();
    return custom.isEmpty ? null : custom;
  }

  /// The rename to push, or null when the owner left the field at the
  /// device's current name (or cleared it): a null name means "unchanged"
  /// in the config JSON, so an untouched step pushes nothing.
  String? get _pushedName {
    final typed = _mirrorName.text.trim();
    if (typed.isEmpty) return null;
    if (typed == (widget.currentName?.trim() ?? '')) return null;
    return typed;
  }

  MirrorConfig _collect() {
    final choice = _choice;
    final place = choice?.place.trim() ?? '';
    return MirrorConfig(
      name: _pushedName,
      timezone: _timezone,
      latitude: choice?.latitude.toStringAsFixed(5),
      longitude: choice?.longitude.toStringAsFixed(5),
      place: place.isEmpty
          ? null
          : (place.length <= 23 ? place : place.substring(0, 23)),
      clock12h: _clock12h,
      tempF: _tempF,
    );
  }

  Future<void> _finish() async {
    final cfg = _collect();
    final problem = cfg.validate();
    if (problem != null) {
      setState(() => _note = problem);
      return;
    }
    final payload = cfg.toJson();
    if (payload.isEmpty) {
      Navigator.of(context).pop('No configuration changes');
      return;
    }
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final status = await widget.configPush(payload);
      if (!mounted) return;
      Navigator.of(context).pop(status);
      final pushed = cfg.name;
      if (pushed != null) widget.nameApplied?.call(pushed);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _note = e is BlePushException ? e.message : '$e';
      });
    }
  }

  // ------------------------------------------------------------------ view

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Set up your mirror'),
        leading: IconButton(
          icon: const Icon(Icons.close),
          tooltip: 'Cancel setup',
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
        ),
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            _stepHeader(),
            const Divider(height: 1),
            Expanded(child: _stepBody()),
            _bottomBar(),
          ],
        ),
      ),
    );
  }

  Widget _stepHeader() {
    final title = switch (_step) {
      SetupStep.name => 'Name your mirror',
      SetupStep.wifi => 'Connect to Wi-Fi',
      SetupStep.location => 'Set the weather location',
      SetupStep.display => 'Set time and units',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Semantics(
        header: true,
        liveRegion: true,
        child: Text(
          'Step ${_stepIndex + 1} of ${_steps.length} · $title',
          style: Theme.of(context).textTheme.titleMedium,
        ),
      ),
    );
  }

  Widget _stepBody() {
    final content = switch (_step) {
      SetupStep.name => _nameStep(),
      SetupStep.wifi => _wifiStep(),
      SetupStep.location => _locationStep(),
      SetupStep.display => _displayStep(),
    };
    return SingleChildScrollView(
      key: ValueKey(_step),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: content,
    );
  }

  Widget _noteLine() {
    final note = _note;
    if (note == null) return const SizedBox.shrink();
    // Every note is now a failure to show next to the button that produced
    // it: a confirmed WiFi join advances instead of leaving a message.
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Semantics(
        liveRegion: true,
        child: Text(
          note,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ),
    );
  }

  // ----------------------------------------------------------- name step

  Widget _nameStep() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const Text(
          'Keep the current name or choose one that helps you recognize '
          'this mirror in the app.',
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _mirrorName,
          maxLength: 24,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(
            labelText: 'Mirror name',
            helperText: 'Up to 24 characters',
            isDense: true,
            counterText: '',
          ),
        ),
        _noteLine(),
      ],
    );
  }

  // ----------------------------------------------------------- wifi step

  Widget _wifiStep() {
    if (widget.wifiScan == null) {
      return const Text('Wi-Fi setup is unavailable.');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const Text(
          'Choose the Wi-Fi your mirror should use for weather and time '
          'updates. Your layout stays on the mirror.',
        ),
        const SizedBox(height: 12),
        WifiSetupForm(
          scan: widget.wifiScan!,
          enabled: !_busy,
          onDraft: (c) => setState(() {
            _wifiDraft = c;
            _note = null;
          }),
        ),
        _noteLine(),
      ],
    );
  }

  // ----------------------------------------------------- location step

  Widget _locationStep() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const Text(
          'Pick a place for weather and air quality, or skip to keep the '
          'saved location. Finishing setup sends the coordinates and place '
          'name to your mirror over Bluetooth. The mirror shares the '
          'coordinates with Open-Meteo for updates.',
        ),
        const SizedBox(height: 12),
        // initial is the wizard's own record, so stepping Back and forward
        // keeps the choice; the picker owns it from then on.
        LocationPicker(
          enabled: !_busy,
          initial: _choice,
          geocode: widget.geocode,
          timezoneLookup: widget.timezoneLookup,
          deviceLocation: widget.deviceLocation,
          pickOnMap: widget.pickOnMap,
          onChanged: (c) {
            if (_step == SetupStep.location) setState(() => _choice = c);
          },
        ),
        _noteLine(),
      ],
    );
  }

  // --------------------------------------------------------- display step

  Widget _displayStep() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const Text(
          'Choose how the mirror shows time and temperature, or leave '
          'settings unselected to keep the current values.',
        ),
        if (_choice case final choice?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('Finish setup sends ${choice.coordinates} to your '
                'mirror over Bluetooth. The mirror uses this point with '
                'Open-Meteo for weather and air quality.'),
          ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String?>(
          key: ValueKey<String?>(_presetTz),
          initialValue: _presetTz,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Time zone'),
          hint: const Text('Keep current time zone'),
          items: <DropdownMenuItem<String?>>[
            // Just the friendly name at phone width; the full POSIX string
            // (what actually gets pushed) shows in the custom field.
            const DropdownMenuItem<String?>(
              value: null,
              child: Text('Keep current time zone'),
            ),
            for (final p in kTimezonePresets)
              DropdownMenuItem<String?>(
                value: p.tz,
                child: Text(p.label, overflow: TextOverflow.ellipsis),
              ),
            const DropdownMenuItem<String?>(
              value: '',
              child: Text('Custom (advanced)'),
            ),
          ],
          onChanged: (value) => setState(() {
            _tzTouched = true;
            _presetTz = value;
          }),
        ),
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
        const SizedBox(height: 16),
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
          onSelectionChanged: (s) => setState(() {
            _tempTouched = true;
            _tempF = s.firstOrNull;
          }),
        ),
        _noteLine(),
      ],
    );
  }

  // ---------------------------------------------------------- bottom bar

  Widget _bottomBar() {
    final step = _step;
    final isLast = _stepIndex == _steps.length - 1;

    final String primaryLabel = switch (step) {
      SetupStep.name => 'Continue',
      SetupStep.wifi => 'Connect',
      SetupStep.location => 'Use location',
      SetupStep.display => 'Finish setup',
    };
    final bool primaryEnabled = switch (step) {
      SetupStep.name => !_busy,
      SetupStep.wifi => !_busy && _wifiDraft != null,
      SetupStep.location => !_busy && _choice != null,
      SetupStep.display => !_busy,
    };
    final VoidCallback? onPrimary = primaryEnabled
        ? () {
            if (step == SetupStep.wifi) {
              _submitWifi();
            } else {
              _next();
            }
          }
        : null;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        child: OverflowBar(
          alignment: MainAxisAlignment.end,
          overflowAlignment: OverflowBarAlignment.end,
          spacing: 8,
          overflowSpacing: 4,
          children: <Widget>[
            if (_stepIndex > 0)
              TextButton(
                onPressed: _busy ? null : _back,
                child: const Text('Back'),
              )
            else
              TextButton(
                onPressed: _busy ? null : () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
            if (step == SetupStep.location)
              TextButton(
                onPressed: _busy ? null : _skipLocation,
                child: const Text('Skip'),
              ),
            FilledButton(
              onPressed: onPrimary,
              child: Text(_busy && isLast
                  ? 'Saving…'
                  : _busy && step == SetupStep.wifi
                      ? 'Connecting…'
                      : primaryLabel),
            ),
          ],
        ),
      ),
    );
  }

  void _skipLocation() {
    setState(() {
      _note = null;
      _stepIndex = _steps.indexOf(SetupStep.display);
      _choice = null;
      _deriveFromLocation();
    });
  }
}
