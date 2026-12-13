// A full-screen "tap where you are" map for the setup wizard's location
// step, and the manual-coordinate fallback for owners who know their numbers.
//
// Interactive tiles come from OpenStreetMap, with the app identified on tile
// requests and the contributors credited on the map itself.

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import 'provider_credits.dart';

/// Opens the pin picker. Returns the chosen point, or null when cancelled.
/// [initial] centres the map there (a search the owner did not like, or the
/// mirror's current coordinates) so adjusting is a drag and a tap, not a
/// fresh search.
Future<LatLng?> showPlacePinPicker(
  BuildContext context, {
  LatLng? initial,
}) {
  return Navigator.of(context).push<LatLng>(
    MaterialPageRoute(builder: (_) => PlacePinPage(initial: initial)),
  );
}

class PlacePinPage extends StatefulWidget {
  const PlacePinPage({super.key, this.initial});

  final LatLng? initial;

  @override
  State<PlacePinPage> createState() => _PlacePinPageState();
}

class _PlacePinPageState extends State<PlacePinPage> {
  final MapController _controller = MapController();
  // One provider (and HTTP client) per map. TileLayer closes it on disposal.
  final _tiles = TileLayer(
    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    maxNativeZoom: 19,
    tileProvider: NetworkTileProvider(
      headers: <String, String>{
        'User-Agent': 'MirrorDesigner (ESP32 smart mirror companion)',
      },
      silenceExceptions: true,
    ),
  );
  late LatLng _center;
  late double _zoom;
  LatLng? _pin;

  @override
  void initState() {
    super.initState();
    _center = widget.initial ?? const LatLng(20, 0);
    _zoom = widget.initial == null ? 2 : 12;
  }

  void _zoomBy(double delta) {
    final zoom = (_zoom + delta).clamp(2.0, 19.0);
    try {
      if (_controller.move(_center, zoom)) _zoom = zoom;
    } catch (_) {
      // The map is not attached yet; a no-op.
    }
  }

  @override
  Widget build(BuildContext context) {
    final pin = _pin;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Pick your spot'),
      ),
      body: Column(
        children: <Widget>[
          Expanded(
            child: Stack(
              children: <Widget>[
                FlutterMap(
                  mapController: _controller,
                  options: MapOptions(
                    initialCenter: _center,
                    initialZoom: _zoom,
                    minZoom: 2,
                    maxZoom: 19,
                    interactionOptions: const InteractionOptions(
                      flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                    ),
                    onPositionChanged: (camera, _) {
                      _center = camera.center;
                      _zoom = camera.zoom;
                    },
                    onTap: (_, point) => setState(() => _pin = point),
                  ),
                  children: <Widget>[
                    _tiles,
                    if (pin != null)
                      CircleLayer(
                        circles: <CircleMarker<Object>>[
                          CircleMarker<Object>(
                            point: pin,
                            radius: 9,
                            color: const Color(0xCC00E5FF),
                            borderStrokeWidth: 2.5,
                            borderColor: const Color(0xFF00E5FF),
                          ),
                        ],
                      ),
                  ],
                ),
                if (pin == null)
                  // IgnorePointer so the bubble never eats the tap it asks
                  // for; the map beneath receives it.
                  IgnorePointer(
                    child: SafeArea(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: const Text(
                            'Tap the map where the mirror hangs',
                            style: TextStyle(color: Colors.white),
                          ),
                        ),
                      ),
                    ),
                  ),
                SafeArea(
                  child: Align(
                    alignment: Alignment.topRight,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 8, right: 12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          _zoomButton(Icons.add, () => _zoomBy(1)),
                          const SizedBox(height: 8),
                          _zoomButton(Icons.remove, () => _zoomBy(-1)),
                        ],
                      ),
                    ),
                  ),
                ),
                const SafeArea(
                  child: Align(
                    alignment: Alignment.bottomLeft,
                    child: OpenStreetMapCredit(),
                  ),
                ),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      pin == null
                          ? 'No spot picked yet'
                          : '${pin.latitude.toStringAsFixed(5)}, '
                              '${pin.longitude.toStringAsFixed(5)}',
                      style: const TextStyle(
                          fontFeatures: [FontFeature.tabularFigures()]),
                    ),
                  ),
                  FilledButton(
                    onPressed: pin == null
                        ? null
                        : () => Navigator.of(context).pop(pin),
                    child: const Text('Use this spot'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _zoomButton(IconData icon, VoidCallback onPressed) {
    return Material(
      color: Theme.of(context).colorScheme.surface,
      elevation: 2,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: IconButton(
        icon: Icon(icon),
        tooltip: icon == Icons.add ? 'Zoom in' : 'Zoom out',
        onPressed: onPressed,
      ),
    );
  }
}
