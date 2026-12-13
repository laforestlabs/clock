// This device's own position: the setup wizard's GPS source.
//
// A mirror is installed where the phone is standing, so "use this device's
// location" is the least typing an owner can do. Geolocator covers the
// platforms the app runs on (Android, iOS, macOS, Windows, Linux through
// GeoClue, web), and every failure it can report is a sentence an owner can
// act on rather than an exception dump.
//
// This is the only file that imports geolocator, so the platform plugins stay
// behind one seam and the picker that calls it stays widget-testable.

import 'dart:async';

import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

/// A position failure, worded as a sentence the setup screen can show.
class DeviceLocationException implements Exception {
  const DeviceLocationException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A hundredth of a degree is enough for a weather location or a timezone
/// suggestion. Do not copy a more precise phone fix into a mirror setting.
double approximateDegrees(double degrees) => (degrees * 100).round() / 100;

/// This device's own position, for the wizard's GPS source.
///
/// Throws [DeviceLocationException] with an actionable sentence: services off,
/// permission denied or permanently denied, a timed-out fix, or a host with no
/// location provider (a desktop without GeoClue).
Future<LatLng> currentDeviceLocation() async {
  try {
    if (!await Geolocator.isLocationServiceEnabled()) {
      throw const DeviceLocationException(
          'Location services are turned off on this device.');
    }
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      // Ask once: the first tap is the owner telling us what they want.
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.deniedForever) {
      throw const DeviceLocationException(
          'Location permission is blocked; allow it in the device settings.');
    }
    if (permission == LocationPermission.denied) {
      throw const DeviceLocationException('Location permission was denied.');
    }
    final position = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.low,
        timeLimit: Duration(seconds: 15),
      ),
    );
    // Even a low-power request can return a precise cached fix. Only keep
    // hundredths of a degree for the mirror, including on older Android
    // versions where a fine permission is also needed for Bluetooth scans.
    return LatLng(approximateDegrees(position.latitude),
        approximateDegrees(position.longitude));
  } on DeviceLocationException {
    rethrow;
  } on TimeoutException {
    throw const DeviceLocationException(
        'Timed out waiting for a position fix.');
  } on Exception {
    throw const DeviceLocationException(
        'Could not get a position. Try a city or enter coordinates instead.');
  }
}
