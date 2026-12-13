// The mirror's local API. A name, an address and even a successful earlier
// request are not authorization. Each exchange opens a fresh TLS connection
// pinned to the certificate enrolled for the selected mirror over Bluetooth.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kReleaseMode, visibleForTesting;

import 'mirror_display.dart';
import 'mirror_owner.dart';

const int mirrorHttpsPort = 443;

typedef OwnerReader = Future<MirrorOwner?> Function(String id);

/// The parsed /api/status body.
class MirrorStatus {
  const MirrorStatus({
    required this.version,
    required this.core,
    required this.ip,
    required this.online,
    required this.rssi,
    // ignore: non_constant_identifier_names
    required this.uptime_s,
    required this.layout,
    required this.width,
    required this.height,
    required this.brightness,
    this.id,
    this.name,
    this.mode,
    this.baseMode,
    this.pictureReady,
    this.flip180,
    this.displayApi = 0,
  });

  /// The app image version (esp_app_get_description on the device); what an
  /// OTA changes.
  final String version;

  /// The render core version (ML_VERSION_STR), empty on firmware older than
  /// the field's introduction; useful for designer/firmware render drift.
  final String core;
  final String ip;
  final bool online;
  final int rssi;
  // The JSON key is uptime_s; the field keeps the wire name.
  // ignore: non_constant_identifier_names
  final int uptime_s;
  final String layout;
  final int width;
  final int height;
  final int brightness;

  /// The firmware's reported hardware ID. A successful secure status must
  /// agree with the owner ID selected before this request.
  final String? id;

  /// The owner's friendly name, null on older firmware.
  final String? name;

  /// The effective display ("games" while a game runs), or null when the
  /// firmware did not report one this build understands.
  final DisplayMode? mode;

  /// The saved base display, or null when unknown. Never `games`.
  final DisplayMode? baseMode;

  /// Whether a stored picture matches the current panel, or null when the
  /// firmware does not report it.
  final bool? pictureReady;

  /// Whether the panel is rotated 180 degrees, or null when unreported.
  final bool? flip180;

  /// The display API version, 0 when absent. Absent means the picture and
  /// fresh-preview features are unsupported, not that the device is
  /// unreachable.
  final int displayApi;

  factory MirrorStatus.fromJson(Map<String, dynamic> json) {
    int asInt(dynamic v, int fallback) => v is num ? v.toInt() : fallback;
    String? asString(dynamic v) => v is String && v.isNotEmpty ? v : null;
    bool? asBool(dynamic v) => v is bool ? v : null;
    return MirrorStatus(
      version: json['version'] as String? ?? '',
      core: json['core'] as String? ?? '',
      ip: json['ip'] as String? ?? '',
      online: json['online'] as bool? ?? false,
      rssi: asInt(json['rssi'], 0),
      uptime_s: asInt(json['uptime_s'], 0),
      layout: json['layout'] as String? ?? '',
      width: asInt(json['width'], 0),
      height: asInt(json['height'], 0),
      brightness: asInt(json['brightness'], 0),
      id: asString(json['id']),
      name: asString(json['name']),
      mode: parseDisplayMode(asString(json['mode'])),
      baseMode: parseBaseDisplayMode(asString(json['base_mode'])),
      pictureReady: asBool(json['picture_ready']),
      flip180: asBool(json['flip180']),
      displayApi: asInt(json['display_api'], 0),
    );
  }
}

/// A successful layout push carries parser warnings. A rejected layout gets a
/// local error description, never a copy of the peer's response body.
typedef PutLayoutResult = ({bool ok, List<String> diag, String? error});

/// Thrown when the device answers with an error status or an unreadable
/// body. [message] is human-facing.
class MirrorApiException implements Exception {
  MirrorApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class MirrorLan {
  MirrorLan(this.ip, {required String? ownerId, OwnerReader readOwner = OwnerStore.read})
      : _ownerId = ownerId,
        _readOwner = readOwner,
        _port = mirrorHttpsPort;

  /// Same TLS exchange, using an unprivileged, kernel-assigned loopback port.
  @visibleForTesting
  MirrorLan.loopback(int port, {required String? ownerId, required OwnerReader readOwner})
      : ip = '127.0.0.1:$port',
        _port = port,
        _ownerId = ownerId,
        _readOwner = readOwner;

  final String ip;
  final String? _ownerId;
  final OwnerReader _readOwner;
  final int _port;
  final Set<HttpClient> _clients = {};
  bool _closed = false;

  static const Duration _timeout = Duration(seconds: 8);
  // Picture uploads include a SPIFFS write and a re-read, so allow the whole
  // exchange more time than the ordinary request timeout.
  static const Duration _uploadTimeout = Duration(seconds: 30);
  // A display result document is a few dozen bytes. The bound is not the
  // document's size; it keeps a server that answers with the wrong body from
  // streaming into the app.
  static const int _resultJsonCap = 4096;
  // The whole MRF1 snapshot: header plus the largest payload the firmware can
  // send. A frame that declares more is malformed before it is read.
  static const int _frameBodyCap =
      mirrorFrameHeaderSize + mirrorFrameMaxPayloadBytes;

  /// Stop outstanding requests as well as ones still awaiting the Keystore.
  void close() {
    _closed = true;
    for (final client in _clients) {
      client.close(force: true);
    }
  }

  Future<T> _request<T>(
    String what,
    String method,
    String path,
    Future<T> Function(HttpClientResponse) decode, {
    void Function(HttpClientRequest)? writeBody,
    Duration deadline = _timeout,
  }) async {
    final id = _ownerId;
    if (id == null || _closed) {
      throw MirrorApiException('Pair this mirror over Bluetooth before using Wi-Fi.');
    }
    final MirrorOwner owner;
    try {
      final record = await _readOwner(id);
      if (record == null || record.id != id || _closed) {
        throw MirrorApiException('Pair this mirror over Bluetooth before using Wi-Fi.');
      }
      owner = record;
    } on OwnerAccessException {
      throw MirrorApiException('Could not access the saved owner credentials.');
    }
    final Uri uri;
    try {
      uri = Uri.https(ip, path);
      if (uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.port != _port) {
        throw const FormatException();
      }
    } on FormatException {
      throw MirrorApiException('Enter the mirror’s HTTPS address (port 443).');
    }

    // No system roots, proxies, pooled connections or redirects. Even if
    // a platform trusted a certificate without invoking the callback, do not
    // write HTTP headers or data. openUrl completes after the TLS handshake;
    // dart:io starts sending only when a request is written or closed.
    var pinned = false;
    final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = deadline
      ..badCertificateCallback = (cert, host, port) {
        return pinned = host == uri.host &&
            port == uri.port &&
            sha256.convert(cert.der).toString() == owner.pin;
      };
    _clients.add(client);
    Future<T> exchange() async {
      // The non-release SDK's HTTP profiler records full headers and bodies.
      // Don't hand it a bearer or a picture, even when DevTools requests one.
      if (!kReleaseMode && HttpClient.enableTimelineLogging) {
        throw MirrorApiException('Turn off HTTP timeline logging before using this mirror over Wi-Fi.');
      }
      final req = await client.openUrl(method, uri);
      if (!pinned || _closed) {
        throw MirrorApiException('Could not verify this mirror’s certificate.');
      }
      req.followRedirects = false;
      req.persistentConnection = false;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${owner.token}');
      writeBody?.call(req);
      final resp = await req.close();
      if (resp.statusCode != HttpStatus.ok) throw _rejection(what, resp.statusCode);
      return decode(resp);
    }

    try {
      return await exchange().timeout(deadline);
    } on TimeoutException {
      throw MirrorApiException('$what: the mirror did not answer in time.');
    } on TlsException {
      throw MirrorApiException('Could not verify the secure connection to this mirror.');
    } on SocketException {
      throw MirrorApiException('$what: could not reach the mirror over Wi-Fi.');
    } on HttpException {
      throw MirrorApiException('$what: the secure request did not complete.');
    } on FormatException {
      throw MirrorApiException('$what: the mirror answered with unreadable data.');
    } on TypeError {
      throw MirrorApiException('$what: the mirror answered with an unexpected document.');
    } finally {
      _clients.remove(client);
      client.close(force: true);
    }
  }

  /// Reads a response body, refusing to accumulate more than [cap] bytes.
  ///
  /// A declared Content-Length over the cap is rejected before a byte is read;
  /// the running total catches a chunked or lying peer. The display bodies
  /// (a frame, a result document) all have a known ceiling, so nothing here
  /// needs to trust the device to stop sending.
  static Future<Uint8List> _readBounded(
    HttpClientResponse resp,
    int cap,
    String what,
  ) async {
    final declared = resp.contentLength;
    if (declared > cap) {
      throw MirrorApiException(
          '$what: the mirror announced $declared bytes, more than $cap');
    }
    final out = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      if (out.length + chunk.length > cap) {
        throw MirrorApiException('$what: the mirror sent more than $cap bytes');
      }
      out.add(chunk);
    }
    return out.takeBytes();
  }

  /// Decodes a body that must be a JSON object. A JSON array, a scalar or
  /// invalid UTF-8 is a format failure like any other, not a cast error that
  /// escapes the normalisation in [_request].
  static Map<String, dynamic> _jsonObject(String what, Uint8List body) {
    final decoded = jsonDecode(utf8.decode(body));
    if (decoded is! Map<String, dynamic>) {
      throw MirrorApiException(
          '$what: the mirror answered with an unexpected document');
    }
    return decoded;
  }

  // Only the code and operation are safe to report. An error page or reason
  // phrase can contain a submitted layout, key, or other private device data.
  static MirrorApiException _rejection(String what, int status) {
    final reason = switch ((what, status)) {
      (_, 401) || (_, 403) => 'owner access denied; reconnect over Bluetooth',
      ('frame', 503) => 'snapshot unavailable',
      ('mode', 409) => 'picture missing',
      ('picture', 409) => 'panel dimensions changed',
      _ => 'request refused',
    };
    return MirrorApiException('$what: HTTP $status ($reason)', statusCode: status);
  }

  /// A TCP listener alone says nothing about which mirror is at this address.
  Future<bool> reachable({Duration timeout = const Duration(seconds: 4)}) async {
    try {
      await _status(timeout);
      return true;
    } on MirrorApiException {
      return false;
    }
  }

  Future<MirrorStatus> status() => _status(_timeout);

  Future<MirrorStatus> _status(Duration timeout) =>
      _request('status', 'GET', '/api/status', (resp) async {
        final body = await _readBounded(resp, _resultJsonCap, 'status');
        final status = MirrorStatus.fromJson(_jsonObject('status', body));
        if (status.id != _ownerId) {
          throw MirrorApiException('The status does not identify the paired mirror.');
        }
        return status;
      }, deadline: timeout);

  Future<String> getLayout() =>
      _request('layout', 'GET', '/api/layout', (resp) async =>
          utf8.decode(await _readBounded(resp, 32768, 'layout')));

  // ESP-IDF does not de-chunk a request. Declare the exact *byte* count.
  static void _jsonBody(HttpClientRequest req, String json) {
    final bytes = utf8.encode(json);
    req.headers.contentType = ContentType.json;
    req.contentLength = bytes.length;
    req.add(bytes);
  }

  Future<PutLayoutResult> putLayout(String json) async {
    try {
      return await _request<PutLayoutResult>('layout', 'PUT', '/api/layout', (resp) async {
        final body = await _readBounded(resp, _resultJsonCap, 'layout');
        final result = _jsonObject('layout', body);
        if (result['ok'] != true) {
          throw MirrorApiException('The mirror did not confirm the layout.');
        }
        final warnings = result['diag'] ?? const <String>[];
        if (warnings is! List || warnings.any((w) => w is! String)) {
          throw MirrorApiException('layout: the mirror returned invalid diagnostics.');
        }
        return (ok: true, diag: warnings.cast<String>(), error: null);
      }, writeBody: (req) => _jsonBody(req, json));
    } on MirrorApiException catch (e) {
      if (e.statusCode != HttpStatus.badRequest) rethrow;
      return (ok: false, diag: const <String>[], error: e.message);
    }
  }

  static Future<DisplayResult> _displayResult(HttpClientResponse resp, String what) async {
    final body = await _readBounded(resp, _resultJsonCap, what);
    final json = _jsonObject(what, body);
    try {
      return DisplayResult.fromJson(json);
    } on MirrorApiException {
      throw MirrorApiException('$what: the mirror reported an invalid display result.');
    }
  }

  /// GET /api/frame: one frame the panel really showed, as `MRF1` plus RGB888.
  ///
  /// The bytes are the composited output — gamma corrected, brightness scaled
  /// and already rotated for a flipped panel — so a preview draws them as they
  /// arrive. The body is bounded to one frame and decoded strictly; a 503 means
  /// this poll found no frame (the render task is busy or the snapshot is
  /// unavailable), which the caller treats as "keep the last preview".
  Future<MirrorFrame> frame() => _request('frame', 'GET', '/api/frame', (resp) async {
        final body = await _readBounded(resp, _frameBodyCap, 'frame');
        return decodeMirrorFrame(body);
      });

  /// PUT /api/mode: save [mode] as the base display and report what the panel
  /// is showing.
  ///
  /// Only clock and picture can be saved; a game is a temporary BLE override,
  /// so [DisplayMode.games] is refused here without a request. The device
  /// commits the change before answering, so a returned [DisplayResult] means
  /// the choice survives a reboot. A 409 means picture mode was asked for with
  /// no stored image; the caller offers to upload one first.
  Future<DisplayResult> setDisplayMode(DisplayMode mode) async {
    if (mode == DisplayMode.games) {
      throw MirrorApiException(
          'mode: games are started over Bluetooth, not saved as a display');
    }
    return _request('mode', 'PUT', '/api/mode', (resp) => _displayResult(resp, 'mode'),
        writeBody: (req) => _jsonBody(req, '{"mode":"${displayModeName(mode)}"}'));
  }

  /// POST /api/image: replace the mirror's one picture with [rgb] and make it
  /// the base display.
  ///
  /// [rgb] is raw, row-major, top-left RGB888 *before* the firmware's gamma
  /// transform, exactly `width * height * 3` bytes for the panel it was framed
  /// for: the picture encoder's output, never an encoded PNG/JPEG. Geometry and
  /// size are checked here, before a socket opens, so a stale prepared image
  /// cannot be sent behind headers that describe a different panel. The device
  /// validates the same numbers against its own panel and answers 409 when they
  /// no longer match.
  ///
  /// No retry: the caller re-reads the device's state after an uncertain
  /// failure instead of sending the picture twice.
  Future<DisplayResult> uploadPicture(
    Uint8List rgb, {
    required int width,
    required int height,
  }) async {
    if (width <= 0 || height <= 0) {
      throw MirrorApiException('picture: invalid panel size ${width}x$height');
    }
    final expected = width * height * 3;
    if (expected > mirrorFrameMaxPayloadBytes) {
      throw MirrorApiException(
          'picture: ${width}x$height is larger than the panel payload cap');
    }
    if (rgb.length != expected) {
      throw MirrorApiException(
          'picture: expected $expected bytes for ${width}x$height, '
          'got ${rgb.length}');
    }
    return _request('picture', 'POST', '/api/image', (resp) => _displayResult(resp, 'picture'),
        deadline: _uploadTimeout, writeBody: (req) {
      req.headers.contentType = ContentType('application', 'octet-stream');
      req.headers.set('X-Mirror-Width', '$width');
      req.headers.set('X-Mirror-Height', '$height');
      // The length is the picture: the firmware refuses any other value before
      // reading a byte, and httpd ignores a chunked body entirely.
      req.contentLength = rgb.length;
      req.add(rgb);
    });
  }
}
