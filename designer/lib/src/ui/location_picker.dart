// Choosing where a mirror hangs: the one location UI the setup wizard and the
// Mirror screen's Configure dialog both render.
//
// Three explicit sources, one at a time, because they fail differently and an
// owner should be able to see which one they are using.
//
// A coordinate pair and an approximate phone position are local choices.
// City searches, map tiles and optional timezone lookups each have their own
// recipient and confirmation. Only the host can apply a choice to a mirror.

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../services/device_location.dart';
import '../services/mirror_location.dart';
import 'place_pin_page.dart';
import 'provider_credits.dart';

/// How the owner is choosing a location, one source at a time.
enum LocationSource {
  /// Postal code, city name, or raw "lat, lon".
  zip,

  /// This device's own position.
  gps,

  /// A pin dropped on the map.
  map,
}

enum _Lookup { search, gps, timezone }

/// A chosen location: decimal degrees, an optional label, and whatever the
/// source could say about the country (F/C prefill) and the zone.
class LocationChoice {
  const LocationChoice({
    required this.latitude,
    required this.longitude,
    this.place = '',
    this.countryCode,
    this.timezoneIana,
  });

  final double latitude;
  final double longitude;

  /// The label the weather widget shows. Empty means "let the device keep
  /// whatever it has".
  final String place;

  /// ISO 3166-1 alpha-2, when the source knew one (a ZIP lookup does; a GPS
  /// fix and a pin do not).
  final String? countryCode;

  /// IANA zone name, when the source knew one. Run it through
  /// [posixTzForIana] before pushing.
  final String? timezoneIana;

  /// The coordinate label both hosts show and the config push uses.
  String get coordinates =>
      '${latitude.toStringAsFixed(5)}, ${longitude.toStringAsFixed(5)}';

  LocationChoice copyWith({String? place, String? timezoneIana}) =>
      LocationChoice(
        latitude: latitude,
        longitude: longitude,
        place: place ?? this.place,
        countryCode: countryCode,
        timezoneIana: timezoneIana ?? this.timezoneIana,
      );
}

class LocationPicker extends StatefulWidget {
  const LocationPicker({
    super.key,
    this.initial,
    required this.onChanged,
    this.keepLabel,
    this.enabled = true,
    this.geocode = geocodeSearch,
    this.timezoneLookup,
    this.deviceLocation = currentDeviceLocation,
    this.pickOnMap = _showPinPicker,
  });

  /// Prefill (the Configure dialog); null leaves the picker empty. Read once,
  /// when the picker is created: after that the picker owns its choice.
  final LocationChoice? initial;

  /// Null withdraws the last draft; it does not clear a location on the mirror.
  final ValueChanged<LocationChoice?> onChanged;

  /// In Configure, restore the stored value without sending it back.
  final String? keepLabel;

  final bool enabled;

  /// Geocoder seam: [geocodeSearch] on device runs, a fake in tests.
  final Future<List<GeocodeResult>> Function(String query) geocode;

  /// Weather locations have a place label and an optional timezone lookup.
  /// Commute endpoints are just points and need neither.
  final Future<String?> Function(double latitude, double longitude)?
      timezoneLookup;

  /// This device's position seam.
  final Future<LatLng> Function() deviceLocation;

  /// Map picker seam: pushes [PlacePinPage] for real, a stub in tests.
  final Future<LatLng?> Function(BuildContext context, {LatLng? initial})
      pickOnMap;

  static Future<LatLng?> _showPinPicker(BuildContext context,
          {LatLng? initial}) =>
      showPlacePinPicker(context, initial: initial);

  @override
  State<LocationPicker> createState() => _LocationPickerState();
}

class _LocationPickerState extends State<LocationPicker> {
  LocationSource _source = LocationSource.zip;

  LocationChoice? _choice;

  final TextEditingController _query = TextEditingController();
  final TextEditingController _place = TextEditingController();

  // One revision covers *all* sources: a slow fix must not win over a new
  // search, nor may a timezone answer revive a discarded selection.
  int _revision = 0;
  _Lookup? _pending;
  String? _error;
  String? _tzNote;

  List<GeocodeResult> _results = const <GeocodeResult>[];

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _choice = initial;
    _place.text = initial?.place ?? '';
  }

  @override
  void dispose() {
    _query.dispose();
    _place.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------- choosing

  // A popped route can still be mounted during its exit animation.
  bool _accepts(int token) =>
      mounted &&
      token == _revision &&
      (ModalRoute.of(context)?.isActive ?? true);

  /// Discard the old point and its outstanding work before trying a new one.
  /// A restored prefill is for display, not a new change for the host to push.
  int _discard({
    LocationSource? source,
    bool clearQuery = false,
    bool restore = false,
  }) {
    final notify = _choice != null || restore;
    final token = ++_revision;
    setState(() {
      if (source != null) _source = source;
      if (clearQuery) _query.clear();
      _choice = restore ? widget.initial : null;
      _place.text = _choice?.place ?? '';
      _pending = null;
      _error = null;
      _tzNote = null;
      _results = const [];
    });
    if (notify) widget.onChanged(null);
    return token;
  }

  Future<bool> _confirm(
      int token, String title, String message, String action) async {
    final route = ModalRoute.of(context);
    final agreed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return agreed == true &&
        mounted &&
        token == _revision &&
        (route?.isCurrent ?? true);
  }

  void _choose(
    double latitude,
    double longitude, {
    required String place,
    String? countryCode,
    String? timezoneIana,
  }) {
    ++_revision;
    setState(() {
      _choice = LocationChoice(
        latitude: latitude,
        longitude: longitude,
        place: place,
        countryCode: countryCode,
        timezoneIana: timezoneIana,
      );
      _place.text = place;
      _results = const [];
      _pending = null;
      _error = null;
      _tzNote = null;
    });
    widget.onChanged(_choice!);
  }

  /// Optional: declining leaves the selected point available to the host.
  Future<void> _resolveTimezone() async {
    final choice = _choice;
    final lookup = widget.timezoneLookup;
    if (choice == null || lookup == null || _pending != null) return;
    final token = ++_revision;
    final lat = approximateDegrees(choice.latitude);
    final lon = approximateDegrees(choice.longitude);
    if (!await _confirm(
      token,
      'Look up the timezone?',
      'Send the approximate coordinates ($lat, $lon) to Open-Meteo to find '
          'the local timezone? You can use this location without looking it up.',
      'Send coordinates',
    )) return;
    setState(() {
      _pending = _Lookup.timezone;
      _tzNote = null;
    });
    final tz = await lookup(lat, lon);
    if (!_accepts(token)) return;
    if (tz == null || tz.isEmpty) {
      setState(() {
        _pending = null;
        _tzNote = 'No timezone found. You can still use this location.';
      });
      return;
    }
    final folded = _choice!.copyWith(timezoneIana: tz);
    setState(() {
      _pending = null;
      _choice = folded;
    });
    widget.onChanged(folded);
  }

  // ----------------------------------------------------------- zip source

  Future<void> _search() async {
    final q = _query.text.trim();
    if (q.isEmpty || _pending == _Lookup.search) return;
    // A coordinate pair needs no lookup; short-circuit it here rather than
    // through the injected seam so a stubbed geocoder cannot change it.
    FocusScope.of(context).unfocus();
    final direct = parseCoordinateQuery(q);
    if (direct != null) {
      // No consent dialog or network operation for an offline point.
      _applySelection(direct);
      return;
    }
    final token = _discard();
    if (!await _confirm(
      token,
      'Search for this place?',
      'Send “$q” to Open-Meteo to find matching places and their timezones? '
          'You can enter latitude and longitude instead to avoid a search.',
      'Search Open-Meteo',
    )) return;
    setState(() {
      _pending = _Lookup.search;
    });
    try {
      final res = await widget.geocode(q);
      if (!_accepts(token)) return;
      if (res.length == 1) {
        _applySelection(res.single);
        return;
      }
      setState(() {
        _pending = null;
        if (res.isEmpty) {
          _error =
              'Nothing found for "$q". A city on its own is usually enough.';
        } else {
          _results = res;
        }
      });
    } on Exception {
      if (!_accepts(token)) return;
      setState(() {
        _pending = null;
        _error = 'Place search failed. Try again or enter coordinates.';
      });
    }
  }

  void _applySelection(GeocodeResult r) {
    _choose(
      r.latitude,
      r.longitude,
      place: r.placeDraft,
      countryCode: r.countryCode,
      timezoneIana: r.timezone,
    );
  }

  // ----------------------------------------------------------- gps source

  Future<void> _useDeviceLocation() async {
    final token = _discard();
    setState(() {
      _pending = _Lookup.gps;
    });
    try {
      final position = await widget.deviceLocation();
      if (!_accepts(token)) return;
      _choose(position.latitude, position.longitude, place: 'Home');
    } on DeviceLocationException catch (e) {
      if (!_accepts(token)) return;
      setState(() {
        _pending = null;
        _error = e.message;
      });
    }
  }

  // ----------------------------------------------------------- map source

  Future<void> _pinOnMap() async {
    final start = _choice ?? widget.initial;
    final origin = start == null
        ? 'The map starts with a world view.'
        : 'The map starts around ${start.coordinates}.';
    final token = _discard();
    if (!await _confirm(
          token,
          'Load an online map?',
          '$origin OpenStreetMap receives tile requests that reveal the '
              'starting area and the areas you view as you pan or zoom. '
              'You can enter coordinates without loading a map.',
          'Load map',
        ) ||
        !mounted) return;
    final pin = await widget.pickOnMap(context,
        initial: start == null ? null : LatLng(start.latitude, start.longitude));
    if (!_accepts(token) || pin == null) return;
    _choose(pin.latitude, pin.longitude, place: 'Home');
  }

  // ---------------------------------------------------------------- label

  void _onPlaceChanged(String value) {
    final choice = _choice;
    if (choice == null) return;
    final next = choice.copyWith(place: value);
    setState(() => _choice = next);
    widget.onChanged(next);
  }

  // ----------------------------------------------------------------- view

  @override
  Widget build(BuildContext context) {
    final choice = _choice;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SegmentedButton<LocationSource>(
          showSelectedIcon: false,
          style: const ButtonStyle(visualDensity: VisualDensity.compact),
          segments: const <ButtonSegment<LocationSource>>[
            ButtonSegment<LocationSource>(
                value: LocationSource.zip, label: Text('City / ZIP')),
            ButtonSegment<LocationSource>(
                value: LocationSource.gps, label: Text('GPS')),
            ButtonSegment<LocationSource>(
                value: LocationSource.map, label: Text('Map')),
          ],
          selected: <LocationSource>{_source},
          onSelectionChanged: widget.enabled
              ? (s) => _discard(source: s.first, clearQuery: true)
              : null,
        ),
        const SizedBox(height: 12),
        switch (_source) {
          LocationSource.zip => _zipEntry(),
          LocationSource.gps => _gpsEntry(),
          LocationSource.map => _mapEntry(),
        },
        if (_source == LocationSource.zip || choice != null)
          const LocationDataCredits(),
        if (_results.isNotEmpty) ...<Widget>[
          const Padding(
            padding: EdgeInsets.only(top: 12, bottom: 4),
            child: Text('Did you mean:',
                style: TextStyle(color: Colors.grey, fontSize: 13)),
          ),
          for (final r in _results)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.place_outlined, size: 18),
              title: Text(r.fullLabel),
              subtitle: Text(
                '${r.latitude.toStringAsFixed(4)}, '
                '${r.longitude.toStringAsFixed(4)}'
                '${r.timezone == null ? '' : '  •  ${r.timezone}'}',
                style: const TextStyle(fontSize: 12),
              ),
              onTap: widget.enabled ? () => _applySelection(r) : null,
            ),
        ],
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _error!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 13,
              ),
            ),
          ),
        if (choice != null) ...<Widget>[
          const SizedBox(height: 12),
          _choiceCard(choice),
        ],
        if (widget.keepLabel != null &&
            (choice != widget.initial ||
                _pending != null ||
                _query.text.isNotEmpty))
          TextButton(
            onPressed: widget.enabled
                ? () => _discard(clearQuery: true, restore: true)
                : null,
            child: Text(widget.keepLabel!),
          ),
      ],
    );
  }

  Widget _zipEntry() {
    return Row(
      children: <Widget>[
        Expanded(
          child: TextField(
            controller: _query,
            onChanged: (_) => _discard(),
            enabled: widget.enabled,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _search(),
            decoration: InputDecoration(
              hintText: 'ZIP or city name',
              helperText: 'Or enter lat, lon offline',
              helperMaxLines: 2,
              isDense: true,
              border: const OutlineInputBorder(),
              suffixIcon: _pending == _Lookup.search
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox(
                        width: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : null,
            ),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: widget.enabled &&
                  _query.text.trim().isNotEmpty &&
                  _pending != _Lookup.search
              ? _search
              : null,
          child: const Text('Find'),
        ),
      ],
    );
  }

  Widget _gpsEntry() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        FilledButton.tonalIcon(
          onPressed: widget.enabled && _pending != _Lookup.gps
              ? _useDeviceLocation
              : null,
          icon: const Icon(Icons.my_location, size: 18),
          label: Text(
              _pending == _Lookup.gps ? 'Finding you...' : 'Use my location'),
        ),
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text(
            'Reads your approximate location once. This does not look up a timezone.',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
        ),
      ],
    );
  }

  Widget _mapEntry() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        FilledButton.tonalIcon(
          onPressed: widget.enabled ? _pinOnMap : null,
          icon: const Icon(Icons.map_outlined, size: 18),
          label: const Text('Pin it on a map'),
        ),
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text(
            'Uses an online map from OpenStreetMap.',
            style: TextStyle(color: Colors.grey, fontSize: 12),
          ),
        ),
      ],
    );
  }

  Widget _choiceCard(LocationChoice choice) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.check_circle,
                    size: 18, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(child: Text(choice.coordinates)),
              ],
            ),
            if (widget.timezoneLookup != null) ...[
              const SizedBox(height: 8),
              TextField(
                controller: _place,
                enabled: widget.enabled,
                maxLength: 23,
                onChanged: _onPlaceChanged,
                decoration: const InputDecoration(
                  labelText: 'Place name',
                  helperText: 'Shown by weather widgets',
                  isDense: true,
                  counterText: '',
                ),
              ),
              if (choice.timezoneIana case final zone?)
                Text(posixTzForIana(zone) == null
                    ? 'No mirror preset for $zone. You can choose a timezone manually.'
                    : 'Timezone: $zone')
              else
                TextButton(
                  onPressed: widget.enabled && _pending == null
                      ? _resolveTimezone
                      : null,
                  child: Text(_pending == _Lookup.timezone
                      ? 'Looking up timezone...'
                      : 'Look up timezone'),
                ),
              if (_tzNote != null) Text(_tzNote!),
            ],
          ],
        ),
      ),
    );
  }
}
