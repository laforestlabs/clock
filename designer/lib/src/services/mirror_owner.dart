import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

const mirrorPairingWindow = Duration(seconds: 90);

/// Only supplied for a nearby mirror explicitly selected for pairing. No
/// expected code, certificate or bearer ever goes to the UI.
typedef OwnerCheckPrompt = Future<String?> Function({required bool replacing});

class OwnerAccessException implements Exception {
  const OwnerAccessException(this.message);
  final String message;

  static const enroll = OwnerAccessException(
      'This phone has not verified this mirror. Choose Add device → Scan '
      'beside the mirror to pair it.');
  static const lostBond = OwnerAccessException(
      'The Bluetooth bond is missing or was refused. Open Pairing help in '
      'Add device before pairing again.');
  static const pairingInterrupted = OwnerAccessException(
      'Pairing did not finish. Hold BOOT for 3 seconds and release for a new '
      'attempt. Select the mirror when it says PAIR. If it shows BT PIN, '
      'open Android’s Bluetooth pairing notification and enter it there.');
  static const legacy = OwnerAccessException(
      'This device does not offer secure mirror pairing. If it runs older '
      'firmware, update the application partition by trusted USB, keeping '
      'the mirror’s settings, then scan again. Do not send Wi-Fi details '
      'or updates over the old wireless connection.');
  static const differentMirror = OwnerAccessException(
      'This is a different mirror. Its identity was not changed or saved.');
  static const changed = OwnerAccessException(
      'The mirror’s owner credentials have changed. Nothing was replaced. '
      'If you revoked access or reset this mirror yourself, pair it again '
      'from Add device and verify the new CHECK on its panel.');
  static const stale = OwnerAccessException(
      'Pairing or the connection changed. Start again beside the mirror.');

  @override
  String toString() => message;
}

final _notHex = RegExp('[^0-9a-f]');
bool _hex(String s, int length) => s.length == length && !_notHex.hasMatch(s);

/// Material from the protected owner characteristic or Android Keystore.
/// No toString/JSON serializer: never put this in prefs, UI or diagnostics.
final class MirrorOwner {
  MirrorOwner({required this.id, required this.pin, required this.token}) {
    if (!_hex(id, 12) || !_hex(pin, 64) || !_hex(token, 64)) throw _invalid;
  }

  final String id;
  final String pin;
  final String token;

  static const _invalid = OwnerAccessException(
      'The mirror did not supply a valid owner identity. Access is locked.');

  factory MirrorOwner.fromCharacteristic(List<int> bytes) {
    // The compact wire object has exactly 29 syntax bytes + 12 + 64 + 64.
    // Together with strict decoded lengths this also rejects duplicate keys,
    // escapes, trailing NULs or extra fields, without depending on key order.
    if (bytes.length != 169) throw _invalid;
    try {
      final Object? map = jsonDecode(utf8.decode(bytes));
      if (map is Map<String, dynamic> && map.length == 3) {
        final id = map['id'], pin = map['pin'], token = map['token'];
        if (id is String && pin is String && token is String) {
          return MirrorOwner(id: id, pin: pin, token: token);
        }
      }
    } on FormatException {
      // FormatException can include its input. Never rethrow it.
      throw _invalid;
    }
    throw _invalid;
  }

  bool _matches(MirrorOwner other) {
    if (id != other.id) return false;
    var difference = 0;
    for (var i = 0; i < 64; i++) {
      difference |= pin.codeUnitAt(i) ^ other.pin.codeUnitAt(i);
      difference |= token.codeUnitAt(i) ^ other.token.codeUnitAt(i);
    }
    return difference == 0;
  }

  /// Verify the independent six digits *entered*, never return the expected
  /// digits to a caller. Leading zeros are significant.
  bool verifiesCheck(String entered) {
    if (entered.length != 6) return false;
    final hash = sha256.convert(ascii.encode('mirror-owner-v1:$id:$pin:$token'));
    final b = hash.bytes;
    var n = (((b[0] * 256 + b[1]) * 256 + b[2]) * 256 + b[3]) % 1000000;
    var difference = 0;
    for (var i = 5; i >= 0; i--) {
      difference |= entered.codeUnitAt(i) ^ (0x30 + n % 10);
      n ~/= 10;
    }
    return difference == 0;
  }

  Uint8List _pack() => Uint8List(128)
    ..setRange(0, 64, pin.codeUnits)
    ..setRange(64, 128, token.codeUnits);
}

/// A verified link keeps only this revocable reference, not the bearer. An
/// in-flight Forget or a new enrollment invalidates even queued BLE writes.
final class VerifiedOwner {
  const VerifiedOwner._(this.id, this._revision);
  final String id;
  final int? _revision;
  bool get isCurrent => _revision == OwnerStore._revision[id];
}

/// The one native owner store. Only a successful panel proof can insert or
/// replace material. The compare-and-set also runs inside the serial native
/// vault: a late response cannot overwrite a changed or forgotten record.
abstract final class OwnerStore {
  static const _channel = MethodChannel('com.example.mirror_designer/owners');
  static const _unavailable = OwnerAccessException(
      'Secure owner storage is unavailable or damaged. Access is locked. '
      'If it remains unavailable on Android, use Device settings → Forget '
      'this mirror, then pair again beside the mirror.');
  static final _revision = <String, int>{};

  static Future<T?> _call<T>(String method, String id, [Map<String, Object?>? args]) async {
    if (!_hex(id, 12)) throw MirrorOwner._invalid;
    try {
      return await _channel.invokeMethod<T>(method, {'id': id, ...?args});
    } on PlatformException {
      throw _unavailable;
    } on MissingPluginException {
      throw _unavailable;
    }
  }

  static Future<MirrorOwner?> read(String id) async {
    // StandardMessageCodec can return an immutable view backed by the engine.
    // The native vault wipes its plaintext after encoding the result.
    final data = await _call<Uint8List>('read', id);
    if (data == null) return null;
    try {
      if (data.length != 128) throw _unavailable;
      return MirrorOwner(id: id, pin: ascii.decoder.convert(data, 0, 64),
          token: ascii.decoder.convert(data, 64, 128));
    } on FormatException {
      throw _unavailable;
    } on OwnerAccessException {
      throw _unavailable;
    }
  }

  static Future<void> forget(String id) async {
    _revision[id] = (_revision[id] ?? 0) + 1;
    await _call<void>('forget', id);
  }

  /// Called before any reconnect radio traffic and OS pairing prompts.
  static Future<void> requireRemembered(String? expectedId) async {
    if (expectedId == null || await read(expectedId) == null) {
      throw OwnerAccessException.enroll;
    }
  }

  /// Authenticate the characteristic on this specific link. A fresh bond
  /// also needs CHECK when the mirror's TLS credentials happen not to change.
  static Future<VerifiedOwner> verify({
    required MirrorOwner candidate,
    required String? expectedId,
    required bool freshBond,
    required OwnerCheckPrompt? prompt,
    required bool Function() isCurrent,
  }) async {
    final id = candidate.id;
    if (expectedId != null && id != expectedId) throw OwnerAccessException.differentMirror;
    if (expectedId == null && prompt == null) throw OwnerAccessException.enroll;
    final revision = _revision[id];
    void guard() {
      if (!isCurrent() || revision != _revision[id]) throw OwnerAccessException.stale;
    }

    guard();
    final previous = await read(id);
    guard();
    final unchanged = previous != null && candidate._matches(previous);
    if (unchanged && !freshBond && expectedId != null) {
      return VerifiedOwner._(id, revision);
    }
    if (prompt == null) {
      throw previous == null ? OwnerAccessException.enroll : OwnerAccessException.changed;
    }
    final elapsed = Stopwatch()..start();
    final entered = await prompt(replacing: previous != null && !unchanged);
    guard();
    if (entered == null) {
      throw const OwnerAccessException('Pairing cancelled. Nothing was saved.');
    }
    if (elapsed.elapsed >= mirrorPairingWindow || !candidate.verifiesCheck(entered)) {
      throw const OwnerAccessException('CHECK did not match or expired. Nothing '
          'was saved. Open a new pairing window and read CHECK on the mirror.');
    }
    if (unchanged) return VerifiedOwner._(id, revision);
    final old = previous?._pack();
    final next = candidate._pack();
    try {
      final saved = await _call<bool>('compareAndSet', id, {'previous': old, 'next': next});
      if (saved != true || revision != _revision[id]) throw OwnerAccessException.stale;
      final committed = (revision ?? 0) + 1;
      _revision[id] = committed;
      if (!isCurrent()) {
        // The user left while the native transaction was committing. Undo
        // only our write, never a later Forget or another phone's record.
        await _call<bool>('compareAndSet', id, {'previous': next, 'next': old});
        throw OwnerAccessException.stale;
      }
      return VerifiedOwner._(id, committed);
    } finally {
      if (old != null) old.fillRange(0, old.length, 0);
      next.fillRange(0, next.length, 0);
    }
  }
}
