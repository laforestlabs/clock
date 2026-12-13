// The device registry: what the app remembers about every mirror it has met.
//
// The dashboard is a list of devices, not one selected connection, so the
// state that used to live in a single `MirrorConnection` (the remembered
// device, the panel size, the last screenshot) lives here instead. One
// [MirrorDevice] stands for one physical mirror: a local `key` that never
// changes, one [MirrorConnection] for its Bluetooth link, one mutable LAN
// endpoint, and the last actual frame the mirror sent.
//
// Only the owner identity verified during physical Bluetooth pairing can bind
// a record. LAN addresses and mDNS records are routing hints. Each network
// request independently authenticates the stored pin and bearer for that
// identity, even when DHCP reuses an unchanged address between two requests.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'mirror_ble.dart';
import 'mirror_config.dart';
import 'mirror_connection.dart';
import 'mirror_display.dart';
import 'mirror_discovery.dart';
import 'mirror_lan.dart';
import 'mirror_owner.dart';

/// Creates the BLE link for a record. The real implementation binds the seed
/// fields into a [MirrorConnection]; tests replace it with a fake so the
/// registry can be exercised without a radio.
typedef MirrorConnectionFactory = MirrorConnection Function({
  String? deviceId,
  String? deviceName,
  int panelWidth,
  int panelHeight,
});

/// Creates the LAN transport bound to one endpoint *and* selected owner ID.
typedef LanFactory = MirrorLan Function(String endpoint, String ownerId);

/// Browses mDNS for mirrors. Defaults to [browseMdns].
typedef LanBrowser = Stream<LanDevice> Function({Duration timeout});

/// Scans for nearby BLE mirrors. Defaults to [scanForMirrors].
typedef BleScanner = Future<List<BleScanEntry>> Function({Duration timeout});

/// Requests BLE permissions before a scan. Defaults to [ensureBlePermissions].
typedef BleReadyProbe = Future<void> Function();

/// Where the preview cache lives. Defaults to
/// `<application support>/device-previews`.
typedef PreviewDirectory = Future<Directory> Function();

/// A registry operation that could not be carried out, with a sentence the UI
/// can show as-is.
///
/// Transport failures arrive here too, so a caller catches one type: the
/// firmware's own status code rides along, because 409 and 503 are things the
/// UI says differently ("frame the picture again", "no picture saved yet").
class MirrorRegistryException implements Exception {
  MirrorRegistryException(this.message, {this.statusCode});

  final String message;

  /// The HTTP status the device answered with, null when the failure never
  /// reached the device (no address, refused identity, socket failure).
  final int? statusCode;

  @override
  String toString() => message;
}

/// One mirror the app has met.
///
/// A record outlives the connection and the route: it is what makes an offline
/// device still worth showing, with its last actual frame and the time it was
/// captured, instead of inventing a live preview.
class MirrorDevice extends ChangeNotifier {
  MirrorDevice._(
    this._registry,
    this._connection, {
    required this.key,
    String? id,
    required String name,
    String? bleId,
    String? host,
    int port = mirrorHttpsPort,
    int width = 0,
    int height = 0,
    bool flip180 = false,
    DateTime? lastSeen,
    DateTime? frameAt,
    MirrorFrame? frame,
    MirrorStatus? status,
    DisplayMode? mode,
    DisplayMode? baseMode,
    bool pictureReady = false,
    int displayApi = 0,
    bool lanReachable = false,
  })  : _id = id,
        _name = name,
        _bleId = bleId,
        _host = host,
        _port = port,
        _width = width,
        _height = height,
        _flip180 = flip180,
        _lastSeen = lastSeen,
        _frameAt = frameAt,
        _frame = frame,
        _status = status,
        _mode = mode,
        _baseMode = baseMode,
        _pictureReady = pictureReady,
        _displayApi = displayApi,
        _lanReachable = lanReachable;

  final MirrorDevices _registry;

  /// Registry that owns this record and its target-safe operations.
  MirrorDevices get owner => _registry;

  /// The local identity of this record. `ble:<remote id>` or
  /// `lan:<host>:<port>` when it was first seen, and stable from then on: it
  /// names the record, the preview cache file and the open route, so it must
  /// survive learning the firmware ID or gaining a transport.
  final String key;

  final MirrorConnection _connection;

  /// The device's own BLE link. Registry-owned metadata is persisted by the
  /// registry, not by the connection.
  MirrorConnection get connection => _connection;

  String? _id;
  String _name;
  String? _bleId;
  String? _host;
  int _port;
  int _width;
  int _height;
  bool _flip180;
  DateTime? _lastSeen;
  DateTime? _frameAt;
  MirrorFrame? _frame;
  bool _frameFresh = false;
  MirrorStatus? _status;
  DisplayMode? _mode;
  DisplayMode? _baseMode;
  bool _pictureReady;
  int _displayApi;
  bool _lanReachable;
  bool _uploading = false;
  String? _error;
  bool _removed = false;
  Future<void>? _forgetting;
  MirrorDevice? _mergedInto;

  /// The selected owner's client, plus any address hint being verified.
  MirrorLan? _lan;
  MirrorLan? _candidateLan;

  /// Bumped whenever the endpoint changes or is invalidated. A mutation only
  /// trusts a captured endpoint while this is unchanged.
  int _lanGeneration = 0;

  /// The generation whose stable identity has already been confirmed, so the
  /// pre-flight check costs one request per endpoint, not one per mutation.
  int? _verifiedLanGeneration;

  /// The BLE session whose identity has already been confirmed.
  BleSession? _verifiedSession;

  /// Serializes BLE connects for this record: a handover must not race a
  /// second connect, and a late success must not be adopted.
  int _bleAttempt = 0;

  /// When the bytes currently on disk were captured. The persisted
  /// `frame_at` is this value, never the held frame's, so the document and
  /// the cached file always describe the same image.
  DateTime? _savedFrameAt;
  DateTime? _queuedFrameAt;
  Future<void> _frameWrites = Future<void>.value();

  /// When this record's volatile fields were last written to prefs.
  DateTime? _persistedAt;

  /// The firmware identity: 12 lowercase hex digits from the Wi-Fi station
  /// MAC, null until a transport reports it.
  String? get id => _id;

  /// The owner's name for the mirror: the firmware's friendly name once a
  /// transport reports it, empty until one does. Never the address the record
  /// was added or discovered at: that is where the mirror is, not what it is
  /// called.
  String get name => _name;

  /// The label a screen shows for this mirror.
  ///
  /// A record no transport has named yet has no name to show. What an older
  /// build wrote instead — the address it answers on, or the mDNS name it was
  /// discovered under — was not a name either, so the tile says the mirror is
  /// unnamed rather than labelling a mirror with its address. The label gives
  /// way as soon as the mirror reports what it calls itself.
  String get displayName => _name.isEmpty ? unnamedLabel : _name;

  /// What a tile shows for a record whose mirror has not named itself yet.
  static const String unnamedLabel = 'Unnamed mirror';

  /// The BLE remote id this record is bound to over Bluetooth, null for a
  /// LAN-only record that has not been paired yet.
  String? get bleId => _bleId;

  /// The LAN host, null when the record has no usable address.
  String? get host => _host;

  /// The LAN port. Preserved from discovery or manual entry; the firmware's
  /// reported `ip` never replaces it.
  int get port => _port;

  /// Panel geometry in pixels, 0 while unknown.
  int get width => _width;
  int get height => _height;

  /// Whether the panel is rotated 180 degrees as the mirror last reported.
  bool get flip180 => _flip180;

  /// The last time the mirror was reached on either transport.
  DateTime? get lastSeen => _lastSeen;

  /// When the frame in [frame] was captured on the mirror. It describes those
  /// bytes, never a later poll that failed.
  DateTime? get frameAt => _frameAt;

  /// The last actual frame from the mirror's framebuffer. Only bytes the
  /// device sent appear here; a local framing preview never does.
  MirrorFrame? get frame => _frame;

  /// Completes after the preview and its timestamp already queued for disk
  /// have been written. This does not force a throttled frame into the cache.
  Future<void> get pendingPreviewWrite => _frameWrites;

  /// Whether the latest snapshot request succeeded on the current LAN link.
  bool get frameFresh => _frameFresh && lanReachable;

  /// The last `/api/status` body, or null before the first contact.
  MirrorStatus? get status => _status;

  /// Whether the last HTTP call to this device succeeded. The Bluetooth link
  /// and this are independent: a phone can hold a session to a mirror it
  /// cannot reach over Wi-Fi.
  bool get lanReachable => _lanReachable;

  /// A live BLE session proves Bluetooth connectivity.
  bool get bleConnected => _connection.session != null;

  /// Whether a BLE connect is in flight.
  bool get bleConnecting =>
      _connection.status == MirrorConnectionStatus.connecting;

  /// The effective display: `games` while a game overrides the base.
  DisplayMode? get mode => _mode;

  /// The saved base display (clock or picture), never `games`.
  DisplayMode? get baseMode => _baseMode;

  /// Whether the mirror reports a stored picture matching its panel.
  bool get pictureReady => _pictureReady;

  /// The firmware's display API version, 0 when it never advertised one.
  int get displayApi => _displayApi;

  /// Whether this firmware supports picture upload and framebuffer previews.
  bool get supportsDisplay => _displayApi >= 1;

  /// Whether a game is overriding the saved display right now.
  bool get gamesRunning => _mode == DisplayMode.games;

  /// Whether this record is the one an open route is bound to.
  bool get isActive => _registry._activeKey == key;

  /// Whether a picture upload is in flight; the tile stops polling previews
  /// while it is, because the device serves one transfer at a time.
  bool get uploading => _uploading;

  /// Whether this record still belongs to the registry. A merged or forgotten
  /// device is dropped, and late results for it must not resurrect it.
  bool get removed => _removed;

  /// When this record turned out to name the same hardware as one already
  /// known, the record that survived the merge; null while it stands alone.
  /// A caller holding the record it asked for follows this to a live record.
  MirrorDevice? get mergedInto => _mergedInto;

  /// The last failure worth showing, from the registry or the BLE link.
  String? get error => _error ?? _connection.error;

  /// `host:port` for the LAN transport, null when there is no address.
  String? get endpoint => _host == null ? null : '$_host:$_port';

  /// Whether a firmware update can be sent over a live Bluetooth link.
  bool get canUpdateFirmware => _connection.session != null;

  /// Why an update cannot be sent right now, or null when it can.
  ///
  /// Read live rather than captured by whoever shows the reason: the answer
  /// turns on a link that a device page opens when it is pushed, and the
  /// version an update offer is raised on arrives over Wi-Fi, which answers in
  /// milliseconds. A captured answer leaves a disabled action on screen after
  /// the radio has come up behind it.
  String? get firmwareUpdateBlocker {
    if (canUpdateFirmware) return null;
    return bleConnecting ? openingBluetooth : needsBluetooth;
  }

  /// Shown when [canUpdateFirmware] is false, because no link is open.
  static const String needsBluetooth =
      'A firmware update is sent over Bluetooth, so this mirror needs a live '
      'Bluetooth connection. Connect to it and try again.';

  /// Shown instead while this app is opening that link.
  static const String openingBluetooth =
      'The Bluetooth link to this mirror is being opened; the update is sent '
      'over that link, so it becomes available once the link is up.';

  @override
  String toString() => '$name ($key)';

  void _startListening() => _connection.addListener(_onConnectionChanged);
  void _stopListening() => _connection.removeListener(_onConnectionChanged);

  void _onConnectionChanged() {
    if (_removed) return;
    _registry._connectionChanged(this);
  }

  void _notify() {
    if (!_removed) notifyListeners();
  }

  void _touch({bool structural = false}) {
    if (_removed) return;
    _registry._noteChanged(this, structural: structural);
  }
}

/// The dashboard's registry: the list of known mirrors, their persistence and
/// every operation that touches a device's transports.
///
/// The registry owns the records and their connections (it disposes them); a
/// screen owns the widget lifecycle. At startup the remembered list is read
/// from prefs and shown without contacting it; a radio opens for an explicit
/// [activate], [addBle] or [connect], or for the single link the dashboard
/// arms with [setAutoConnect].
class MirrorDevices extends ChangeNotifier {
  MirrorDevices({
    MirrorConnectionFactory connectionFactory = _defaultConnectionFactory,
    LanFactory? lanFactory,
    OwnerReader readOwner = OwnerStore.read,
    Future<void> Function(String) forgetOwner = OwnerStore.forget,
    LanBrowser browse = browseMdns,
    BleScanner scan = scanForMirrors,
    BleReadyProbe ensureBleReady = _defaultBleReady,
    PreviewDirectory? previewDirectory,
    DateTime Function() now = DateTime.now,
  })  : _connectionFactory = connectionFactory,
        _readOwner = readOwner,
        _forgetOwner = forgetOwner,
        _lanFactory = lanFactory ?? ((endpoint, id) =>
            MirrorLan(endpoint, ownerId: id, readOwner: readOwner)),
        _browse = browse,
        _scan = scan,
        _ensureBleReady = ensureBleReady,
        _previewDirectoryOf = previewDirectory ?? _defaultPreviewDirectory,
        _now = now;

  /// The prefs key holding the registry document.
  static const String storeKey = 'mirror_devices_v1';

  /// Shown when a picture cannot be uploaded because only Bluetooth is
  /// available. The LAN path is what carries image bytes.
  static const String uploadNeedsWifiMessage =
      'Connect phone and device to the same Wi-Fi to upload pictures';

  /// The four prefs keys the single-device build wrote, imported once.
  static const List<String> _legacyKeys = <String>[
    'last_ble_device_id',
    'last_ble_device_name',
    'last_panel_width',
    'last_panel_height',
  ];

  /// Previews are written at most this often per device: a 5-second poll
  /// would otherwise rewrite a 6 KB file (and prefs) twelve times a minute.
  static const Duration _previewInterval = Duration(seconds: 30);

  /// Volatile fields (last seen, reachability, frame time) follow the same
  /// throttle; structural changes are written at once.
  static const Duration _volatileInterval = Duration(seconds: 30);

  /// How long a BLE connect may take before it is reported as failed. Short on
  /// purpose: a launch-time hang is worse than a retry.
  static const Duration _bleConnectTimeout = Duration(seconds: 20);

  /// How long the armed dashboard waits before trying an absent mirror again.
  ///
  /// Tiles poll on seconds; a mirror that is switched off must not cost a
  /// connect attempt on every poll, and must not be given up on either — the
  /// owner powers it on and expects the tile to come up on its own.
  static const Duration autoConnectRetry = Duration(seconds: 30);

  /// How many device refreshes may be in flight at once. A screenful of
  /// tiles must not open every socket at the same moment.
  static const int _refreshLimit = 2;

  final MirrorConnectionFactory _connectionFactory;
  final LanFactory _lanFactory;
  final OwnerReader _readOwner;
  final Future<void> Function(String) _forgetOwner;
  final LanBrowser _browse;
  final BleScanner _scan;
  final BleReadyProbe _ensureBleReady;
  final PreviewDirectory _previewDirectoryOf;
  final DateTime Function() _now;

  /// The picture preflight uses the same selected owner and pinned transport
  /// as the subsequent upload; a raw TCP listener is not a reachable mirror.
  Future<bool> reachable(MirrorDevice device) async {
    _require(device);
    return await _lanFor(device)?.reachable() ?? false;
  }

  final List<MirrorDevice> _devices = <MirrorDevice>[];
  MirrorDevice? _pairingCandidate;
  final _RefreshGate _refreshGate = _RefreshGate(_refreshLimit);

  /// One refresh in flight per record; a second call joins it.
  final Map<String, _RefreshRun> _refreshes = <String, _RefreshRun>{};

  Future<void>? _discovery;
  String? _discoveryError;
  String? _warning;
  String? _activeKey;

  /// Whether the dashboard is holding a Bluetooth link open, and which record
  /// that link belongs to.
  ///
  /// The one link here that no route owns: the dashboard is the surface that
  /// reads it, and it survives the app opening and closing device pages.
  bool _autoWanted = false;
  String? _autoKey;

  /// When the armed dashboard last tried to open its link, so a mirror that is
  /// not there is retried on [autoConnectRetry] rather than on every poll.
  DateTime? _autoAttemptAt;
  bool _loaded = false;
  bool _disposed = false;
  Directory? _previewDir;

  late Future<void> _persistTail = Future<void>.value();
  bool _persistDirty = false;
  Future<void>? _persistPending;
  late Future<void> _handoverTail = Future<void>.value();

  /// The known devices, in the order they were persisted.
  List<MirrorDevice> get devices => List<MirrorDevice>.unmodifiable(_devices);

  /// The record an open route is bound to, if any.
  MirrorDevice? get active {
    final key = _activeKey;
    if (key == null) return null;
    for (final device in _devices) {
      if (device.key == key) return device;
    }
    return null;
  }

  /// A restore problem worth showing once: unreadable saved data, or a
  /// preview cache that could not be read or written. Null when all is well.
  String? get warning => _warning;

  /// Why the last discovery run failed, for the retryable inline message.
  String? get discoveryError => _discoveryError;

  /// Whether the persisted list has been read.
  bool get loaded => _loaded;

  // ---------------------------------------------------------------- loading

  /// Reads the persisted registry, importing the single-device build's keys
  /// and the preview cache. Shows the remembered devices immediately; no
  /// radio is opened and no device is contacted.
  Future<void> load() async {
    if (_loaded) return;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(storeKey);
    var legacy = false;

    if (raw == null) {
      await _migrateLegacy(prefs);
    } else {
      final parsed = _parseStore(raw);
      legacy = parsed.legacy;
      _devices.addAll(parsed.devices);
      if (parsed.warning != null) _setWarning(parsed.warning!);
    }
    for (final device in _devices) {
      device._startListening();
    }
    _loaded = true;
    await _loadPreviews(legacy: legacy);
    await _healDuplicates();
    notifyListeners();
    // A dashboard that armed while the document was still being read gets its
    // link now, without waiting out a poll.
    if (_autoWanted) unawaited(retryAutoConnect());
  }

  /// Folds records that share a confirmed identity.
  ///
  /// Reaching the merge path is normally enough, but a crash between reading a
  /// status that confirms the identity and writing the merged document leaves
  /// both the old and the provisional record behind — two tiles for one
  /// mirror. The earlier record is the one that survives, as in [_merge].
  Future<void> _healDuplicates() async {
    final seenIds = <String, MirrorDevice>{};
    for (final device in List<MirrorDevice>.of(_devices)) {
      final id = device._id;
      if (id != null) {
        final twin = seenIds[id];
        if (twin != null) {
          await _merge(twin, device);
          continue;
        }
        seenIds[id] = device;
      }
    }
  }

  /// Imports `last_ble_device_id` and friends once, when no registry exists.
  ///
  /// A size with no device id is not a device: only a remembered BLE id makes
  /// a provisional record, and the old keys are dropped only after the new
  /// document has been written successfully.
  Future<void> _migrateLegacy(SharedPreferences prefs) async {
    final remoteId = prefs.getString(_legacyKeys[0]);
    if (remoteId == null || remoteId.isEmpty) return;
    final name = prefs.getString(_legacyKeys[1]);
    final width = prefs.getInt(_legacyKeys[2]) ?? 0;
    final height = prefs.getInt(_legacyKeys[3]) ?? 0;
    final device = _create(
      key: 'ble:$remoteId',
      bleId: remoteId,
      name: name ?? '',
      width: math.max(0, width),
      height: math.max(0, height),
    );
    _devices.add(device);
    final saved = await _persist();
    if (!saved) return;
    for (final key in _legacyKeys) {
      await prefs.remove(key);
    }
  }

  /// Reads the document. A corrupt record is skipped without taking the rest
  /// of the list with it; a corrupt document leaves an empty registry and a
  /// visible warning rather than pretending the devices were never there.
  ({List<MirrorDevice> devices, String? warning, bool legacy}) _parseStore(String raw) {
    final devices = <MirrorDevice>[];
    String? warning;
    Object? root;
    try {
      root = jsonDecode(raw);
    } on FormatException {
      return (
        devices: devices,
        legacy: false,
        warning: 'The saved device list could not be read; starting empty.',
      );
    }
    if (root is! Map<String, dynamic> ||
        (root['version'] != null && root['version'] != 1 && root['version'] != 2) ||
        root['devices'] is! List) {
      return (
        devices: devices,
        warning: 'The saved device list could not be read; starting empty.',
        legacy: false,
      );
    }
    final keys = <String>{};
    for (final entry in (root['devices'] as List).cast<Object?>()) {
      if (entry is! Map<String, dynamic>) {
        warning ??= 'One saved device was unreadable and was skipped.';
        continue;
      }
      final device = _recordFromJson(entry, legacy: root['version'] != 2);
      if (device == null || !keys.add(device.key)) {
        warning ??= 'One saved device was unreadable and was skipped.';
        continue;
      }
      devices.add(device);
    }
    return (devices: devices, warning: warning, legacy: root['version'] != 2);
  }

  /// A stored name as an older build may have written it.
  ///
  /// Records from before the registry waited for a name listed their mirror
  /// under whatever discovery or manual entry had: an IPv4 address
  /// (`192.168.4.1`), an mDNS hostname (`smart-mirror-e072a1f66570.local`) or
  /// the service instance FQDN (`Smart Mirror._smartmirror._tcp.local`). None
  /// of those is a name — each is a place or a discovery key, and the firmware
  /// never reports one — so they are dropped and the record stays unnamed
  /// until the mirror names itself. A wrong guess costs nothing: the friendly
  /// name is re-read from the device on the next contact.
  String _migratedName(String? stored) {
    final name = stored?.trim() ?? '';
    if (name.isEmpty) return '';
    if (_ipv4Pattern.hasMatch(name)) return '';
    if (name.toLowerCase().endsWith('.local')) return '';
    return name;
  }

  MirrorDevice? _recordFromJson(Map<String, dynamic> json, {required bool legacy}) {
    final key = json['key'];
    if (key is! String || key.isEmpty) return null;
    String? text(Object? value) =>
        value is String && value.isNotEmpty ? value : null;
    int count(Object? value, int fallback) =>
        value is num && value.toInt() >= 0 ? value.toInt() : fallback;
    final host = text(json['host']);
    final bleId = text(json['ble_id']);
    if (host == null && bleId == null) return null;
    final port = json['port'];
    final id = text(json['id']);
    return _create(
      key: key,
      // The old app accepted a firmware ID from plain HTTP or mDNS. Keep its
      // tile and address, but only a new owner proof can bind an identity.
      id: !legacy && id != null && _ownerIdPattern.hasMatch(id) ? id : null,
      name: _migratedName(text(json['name'])),
      bleId: bleId,
      host: host,
      port: port is int && port > 0 && port != 80 ? port : mirrorHttpsPort,
      width: count(json['width'], 0),
      height: count(json['height'], 0),
      flip180: json['flip180'] == true,
      lastSeen: _parseTime(json['last_seen']),
      frameAt: _parseTime(json['frame_at']),
    );
  }

  static DateTime? _parseTime(Object? value) {
    if (value is! String) return null;
    final parsed = DateTime.tryParse(value);
    return parsed?.toUtc();
  }

  /// Loads each record's saved frame. The bytes are validated by decoding
  /// them: a truncated or foreign file drops the preview and its timestamp
  /// rather than showing an image no mirror ever sent.
  Future<void> _loadPreviews({required bool legacy}) async {
    var changed = legacy;
    for (final device in _devices) {
      final at = device._frameAt;
      if (at == null && !legacy) continue;
      final id = device.id;
      try {
        final file = await _previewFile(device.key, legacy ? null : id);
        if (legacy || id == null || (await _readOwner(id))?.id != id) {
          // The old app accepted frames from any HTTP server. Even an owner
          // credential acquired later cannot authenticate those old bytes.
          if (await file.exists()) await file.delete();
        } else {
          final bytes = await file.readAsBytes();
          if (_disposed || device._removed) continue;
          device._frame = decodeMirrorFrame(bytes);
          device._savedFrameAt = at;
          continue;
        }
      } on FileSystemException {
        // Missing or inaccessible cache.
      } on MirrorApiException {
        // Invalid snapshot.
      } on OwnerAccessException {
        // No verified local owner available; never show the cached image.
      }
      device._frameAt = null;
      changed = true;
    }
    if (changed) await _persist();
  }

  // ------------------------------------------------------------ persistence

  String _encodeStore() => jsonEncode(<String, Object?>{
        'version': 2,
        'devices': <Object?>[
          for (final device in _devices)
            <String, Object?>{
              'key': device.key,
              'id': device._id,
              'name': device._name,
              'ble_id': device._bleId,
              'host': device._host,
              'port': device._port,
              'width': device._width,
              'height': device._height,
              'flip180': device._flip180,
              'last_seen': device._lastSeen?.toUtc().toIso8601String(),
              'frame_at': device._savedFrameAt?.toUtc().toIso8601String(),
            },
        ],
      });

  /// Writes the document and resolves once the write that includes this
  /// call's changes has finished. Concurrent writers coalesce: a burst of
  /// record changes costs one document write.
  Future<bool> _persist() {
    // After disposal the record list is empty; writing would erase the
    // document on the way out.
    if (_disposed) return Future<bool>.value(false);
    _persistDirty = true;
    final pending = _persistPending;
    if (pending != null) return pending.then((_) => _lastPersistOk);
    final completer = Completer<void>();
    _persistPending = completer.future;
    _persistTail = _persistTail.then((_) async {
      try {
        while (_persistDirty) {
          _persistDirty = false;
          try {
            final prefs = await SharedPreferences.getInstance();
            _lastPersistOk = await prefs.setString(storeKey, _encodeStore());
          } catch (_) {
            _lastPersistOk = false;
            _setWarning('Could not save the device list.');
          }
        }
      } finally {
        _persistPending = null;
        completer.complete();
      }
    });
    return completer.future.then((_) => _lastPersistOk);
  }

  bool _lastPersistOk = true;

  /// Writes this record's metadata now, including a preview held back by the
  /// 30-second throttle. The UI calls this when it leaves the foreground or
  /// marks a device offline, so the last actual frame is not the one from
  /// before the app went away.
  Future<void> saveMetadata(MirrorDevice device) async {
    if (_disposed || device._removed) return;
    if (device._frame != null && device._savedFrameAt != device._frameAt) {
      await _saveFrame(device);
    }
    await _persist();
  }

  /// Records a change: notifies listeners, and persists at once for
  /// structural changes or on the 30-second throttle for volatile ones.
  void _noteChanged(MirrorDevice device, {bool structural = false}) {
    if (_disposed || device._removed) return;
    device._notify();
    if (structural) {
      device._persistedAt = _now();
      unawaited(_persist());
      notifyListeners();
      return;
    }
    final at = _now();
    final last = device._persistedAt;
    if (last == null || at.difference(last) >= _volatileInterval) {
      device._persistedAt = at;
      unawaited(_persist());
    }
    notifyListeners();
  }

  void _setWarning(String message) {
    if (_disposed) return;
    _warning = message;
    if (_loaded) notifyListeners();
  }

  /// Clears the restore warning once the user has seen it.
  void clearWarning() {
    if (_warning == null) return;
    _warning = null;
    notifyListeners();
  }

  Future<Directory> _previewDirectory() async {
    final cached = _previewDir;
    if (cached != null) return cached;
    final dir = await _previewDirectoryOf();
    await dir.create(recursive: true);
    return _previewDir = dir;
  }

  Future<File> _previewFile(String key, String? ownerId) async {
    final dir = await _previewDirectory();
    final name = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    // The unqualified path is only ever used to discard a legacy preview.
    final suffix = ownerId == null ? '' : '.${base64Url.encode(utf8.encode(ownerId))}';
    return File('${dir.path}/$name$suffix.frame');
  }

  /// Writes the held frame, then the timestamp that describes it. The bytes
  /// and `frame_at` are written together so a reload never claims an age for
  /// an image it does not have.
  Future<void> _saveFrame(MirrorDevice device) {
    final frame = device._frame;
    final at = device._frameAt;
    final id = device.id;
    if (frame == null || at == null || id == null || device._queuedFrameAt == at) {
      return device._frameWrites;
    }
    device._queuedFrameAt = at;
    return device._frameWrites = device._frameWrites.then((_) async {
      try {
        if (device._removed || _disposed || device._savedFrameAt == at) return;
        final file = await _previewFile(device.key, id);
        await file.writeAsBytes(encodeMirrorFrame(frame), flush: true);
        if (device._removed || _disposed) return;
        device._savedFrameAt = at;
        await _persist();
      } on FileSystemException {
        _setWarning('Could not save the device preview.');
      } finally {
        if (device._queuedFrameAt == at) device._queuedFrameAt = null;
      }
    });
  }

  Future<void> _deletePreview(MirrorDevice device) async {
    await device.pendingPreviewWrite;
    final file = await _previewFile(device.key, device.id);
    if (await file.exists()) await file.delete();
  }

  static MirrorConnection _defaultConnectionFactory({
    String? deviceId,
    String? deviceName,
    int panelWidth = 0,
    int panelHeight = 0,
  }) =>
      MirrorConnection(
        deviceId: deviceId,
        deviceName: deviceName,
        panelWidth: panelWidth,
        panelHeight: panelHeight,
      );

  static Future<Directory> _defaultPreviewDirectory() async {
    final base = await getApplicationSupportDirectory();
    return Directory('${base.path}/device-previews');
  }

  static Future<void> _defaultBleReady() async {
    final gate = await ensureBlePermissions();
    if (gate.granted) return;
    throw MirrorRegistryException(
      gate.permanentDenied
          ? 'Bluetooth permission is off. Enable it in system settings, then '
              'scan again.'
          : 'Bluetooth permission is needed to find mirrors nearby.',
    );
  }

  MirrorDevice _create({
    required String key,
    String? id,
    required String name,
    String? bleId,
    String? host,
    int port = mirrorHttpsPort,
    int width = 0,
    int height = 0,
    bool flip180 = false,
    DateTime? lastSeen,
    DateTime? frameAt,
    MirrorStatus? status,
    DisplayMode? mode,
    DisplayMode? baseMode,
    bool pictureReady = false,
    int displayApi = 0,
    bool lanReachable = false,
  }) {
    // The connection is bound to the BLE remote id, never to the firmware id:
    // the link is what gets addressed, and the firmware id only says which
    // hardware that link should turn out to be.
    final connection = _connectionFactory(
      deviceId: bleId,
      deviceName: name,
      panelWidth: width,
      panelHeight: height,
    );
    return MirrorDevice._(
      this,
      connection,
      key: key,
      id: id,
      name: name,
      bleId: bleId,
      host: host,
      port: port,
      width: width,
      height: height,
      flip180: flip180,
      lastSeen: lastSeen,
      frameAt: frameAt,
      status: status,
      mode: mode,
      baseMode: baseMode,
      pictureReady: pictureReady,
      displayApi: displayApi,
      lanReachable: lanReachable,
    );
  }

  MirrorDevice? _byKey(String key) {
    for (final device in _devices) {
      if (device.key == key) return device;
    }
    return null;
  }

  /// The record for a confirmed firmware identity, if one is known.
  MirrorDevice? deviceForId(String id) {
    for (final device in _devices) {
      if (device.id == id) return device;
    }
    return null;
  }

  /// The record bound to a BLE remote id, if one is known.
  MirrorDevice? deviceForBleId(String bleId) {
    for (final device in _devices) {
      if (device.bleId == bleId) return device;
    }
    return null;
  }

  void _require(MirrorDevice device) {
    _checkAlive();
    if (device._removed || !_devices.contains(device)) {
      throw MirrorRegistryException('This device is no longer in the list.');
    }
    if (device._forgetting != null) {
      throw MirrorRegistryException('This mirror is being forgotten.');
    }
  }

  void _checkAlive() {
    if (_disposed) {
      throw MirrorRegistryException('The device list has been closed.');
    }
  }

  // -------------------------------------------------------------- discovery

  /// Updates addresses of already-enrolled mirrors. Concurrent callers share
  /// one browse; a network announcement never creates an owner record.
  Future<void> refreshDiscovery() {
    if (_disposed) return Future<void>.value();
    final running = _discovery;
    if (running != null) return running;
    final run = _runDiscovery();
    _discovery = run;
    return run.whenComplete(() {
      _discovery = null;
    });
  }

  Future<void> _runDiscovery() async {
    if (_disposed) return;
    if (_discoveryError != null) {
      _discoveryError = null;
      notifyListeners();
    }
    try {
      await for (final found in _browse(timeout: const Duration(seconds: 5))) {
        await _consider(found);
      }
    } catch (e) {
      _discoveryError = 'Could not search the network: ${_message(e)}';
      notifyListeners();
    }
  }

  /// A TXT ID can suggest a *known* record whose address may have changed.
  /// Never add a device, change a Bluetooth alias, or use a friendly name
  /// based on what multicast says.
  Future<void> _consider(LanDevice found) async {
    if (_disposed || found.port != mirrorHttpsPort || found.ip.isEmpty) return;
    final device = deviceForId(found.id);
    if (device == null || device.endpoint == '${found.ip}:${found.port}') return;
    try {
      await _confirmAddress(device, found.ip, found.port);
    } on MirrorApiException {
      // Not this mirror, not enrolled, or no longer reachable.
    } on MirrorRegistryException {
      // Removed or rehomed since discovery started.
    }
  }

  /// Confirm a candidate without disturbing the current endpoint on failure.
  Future<void> _confirmAddress(MirrorDevice device, String host, int port) async {
    _require(device);
    final id = device.id!;
    final generation = device._lanGeneration;
    final lan = _lanFactory('$host:$port', id);
    final previous = device._candidateLan;
    if (!identical(previous, lan)) previous?.close();
    device._candidateLan = lan;
    var adopted = false;
    try {
      final status = await lan.status();
      _require(device);
      if (!identical(device._candidateLan, lan) || device.id != id ||
          status.id != id || generation != device._lanGeneration) {
        throw MirrorRegistryException('That address did not confirm the selected mirror.');
      }
      _setEndpoint(device, host, port, client: lan);
      adopted = true;
      _markLanSuccess(device);
      _applyStatus(device, status, structural: true);
    } finally {
      if (identical(device._candidateLan, lan)) device._candidateLan = null;
      if (!adopted && !identical(device._lan, lan)) lan.close();
    }
  }

  void _setEndpoint(MirrorDevice device, String host, int port, {MirrorLan? client}) {
    if (!identical(device._lan, client)) device._lan?.close();
    device._host = host;
    device._port = port;
    device._lan = client;
    device._lanGeneration++;
    device._verifiedLanGeneration = null;
    device._lanReachable = false;
    device._frameFresh = false;
  }

  // --------------------------------------------------------------- add/remove

  /// Adds (or returns) a device at a manually entered address.
  ///
  /// An address the user typed is kept even when it does not answer: an
  /// offline tile the user can retry is more useful than a silent rejection.
  /// It is not the device's name: the tile is unnamed until the mirror
  /// answers and reports one.
  Future<MirrorDevice> addLan(String host, int port, {String? pairedId}) async {
    _checkAlive();
    final trimmed = host.trim();
    if (trimmed.isEmpty) {
      throw MirrorRegistryException('Enter the mirror\'s address.');
    }
    final wanted = port <= 0 || port == 80 ? mirrorHttpsPort : port;
    final key = 'lan:$trimmed:$wanted';
    final selected = pairedId == null ? null : deviceForId(pairedId);
    if (selected != null) {
      await _confirmAddress(selected, trimmed, wanted);
      return selected;
    }
    final existing = _byKey(key) ?? _devices.where(
        (device) => device.host == trimmed && device.port == wanted).firstOrNull;
    if (existing != null) {
      // Typing an address may remember a placeholder, not select a grant.
      // Require the enrolled tile to be selected by identity, even when its
      // saved address currently matches what was typed.
      if (pairedId != null || existing.id != null) {
        throw MirrorRegistryException('Select the paired mirror for this address.');
      }
      return existing;
    }
    final device = _create(key: key, name: '', host: trimmed, port: wanted);
    MirrorStatus? confirmed;
    if (pairedId != null) {
      // A selected Keystore ID may have outlived its dashboard record. A
      // status authenticated for that exact ID can restore it, never TXT.
      final lan = _lanFactory('$trimmed:$wanted', pairedId);
      try {
        final status = await lan.status();
        if (_disposed || status.id != pairedId || _byKey(key) != null ||
            deviceForId(pairedId) != null) {
          throw MirrorRegistryException('Could not confirm the selected mirror.');
        }
        device._id = pairedId;
        device._lan = lan;
        confirmed = status;
        _markLanSuccess(device);
      } catch (_) {
        lan.close();
        device._connection.dispose();
        device.dispose();
        rethrow;
      }
    }
    _devices.add(device);
    device._startListening();
    if (confirmed != null) {
      _applyStatus(device, confirmed, structural: true);
    } else {
      _noteChanged(device, structural: true);
    }
    return device;
  }

  /// Adds (or returns) a mirror found by a BLE scan, and connects to it to
  /// read its identity. The identity decides whether this is a new device or
  /// the Bluetooth side of one already known over LAN.
  Future<MirrorDevice> addBle(BleScanEntry entry, {OwnerCheckPrompt? verifyOwner}) async {
    _checkAlive();
    final remoteId = entry.device.remoteId.str;
    if (remoteId.isEmpty) {
      throw MirrorRegistryException('That Bluetooth device has no address.');
    }
    late MirrorDevice result;
    await _serializeHandover(() async {
      _checkAlive();
      final known = deviceForBleId(remoteId) ?? _byKey('ble:$remoteId');
      // A public advertisement is not a tile, a display name or an identity.
      // Don't publish/persist a new record before a verified session exists.
      final device = known ?? _create(key: 'ble:$remoteId', bleId: remoteId, name: '');
      if (known == null) _pairingCandidate = device;
      try {
        final survivor = await _connectDevice(device, verifyOwner: verifyOwner);
        if (survivor == null) {
          throw MirrorRegistryException(device.error ?? 'Could not verify the Bluetooth owner.');
        }
        result = survivor;
      } finally {
        if (identical(_pairingCandidate, device)) {
          _pairingCandidate = null;
          await _closeQuietly(device._connection);
          device.dispose();
        }
      }
    });
    return result;
  }

  /// Forgets only this phone's owner grant, private cache and saved tile.
  Future<void> remove(MirrorDevice device) {
    if (device._removed) return Future.value();
    final running = device._forgetting;
    if (running != null) return running;
    _require(device);
    return device._forgetting = _forget(device).whenComplete(() {
      device._forgetting = null;
    });
  }

  Future<void> _forget(MirrorDevice device) async {
    device._lan?.close();
    device._candidateLan?.close();
    device._lan = device._candidateLan = null;
    device._verifiedLanGeneration = null;
    device._lanGeneration++;
    device._lanReachable = false;
    device._frameFresh = false;
    final id = device.id ?? device._connection.session?.ownerId;
    if (id != null) {
      // On a Keystore failure retain the record so Forget can be retried.
      try {
        await _forgetOwner(id);
      } on OwnerAccessException {
        throw MirrorRegistryException('Could not erase the owner credentials. Try Forget again.');
      }
    }
    if (device._removed) return;
    device._frame = null;
    device._frameAt = null;
    _devices.remove(device);
    if (_activeKey == device.key) _activeKey = null;
    if (_autoKey == device.key) _autoKey = null;
    device._removed = true;
    device._stopListening();
    try {
      await device._connection.disconnect();
    } catch (_) {
      // A link that will not close must not keep the record alive.
    }
    device._connection.dispose();
    device.dispose();
    try {
      await _deletePreview(device);
    } on FileSystemException {
      _setWarning('Could not delete the cached preview.');
    }
    await _persist();
    if (!_disposed) notifyListeners();
  }

  // -------------------------------------------------------------- activation

  /// Binds the open route to [device] and connects its Bluetooth link when
  /// the identity is known.
  ///
  /// The page takes the link over from the dashboard: a link the policy held
  /// to another mirror is dropped, and the record this route holds stops being
  /// the policy's, so the app never holds two links at once and [deactivate]
  /// alone decides what happens to this one.
  Future<void> activate(MirrorDevice device) async {
    _require(device);
    await _serializeHandover(() async {
      if (_disposed || device._removed) return;
      if (_autoKey != null && _autoKey != device.key) {
        await _releaseAutoConnect();
      }
      _autoKey = null;
      _activeKey = device.key;
      notifyListeners();
      if (device._bleId == null) return;
      if (device._connection.session != null) return;
      await _connectDevice(device);
    });
  }

  /// Releases a route. The BLE link the route owned is closed here, which is
  /// why handover goes through this and not through a blind disconnect: a
  /// route that has already exited cannot drop the link a newer route opened.
  ///
  /// An armed dashboard takes the link over rather than losing it, so closing
  /// a device page returns to a tile that still reads Bluetooth instead of one
  /// that has to open the radio again.
  Future<void> deactivate(MirrorDevice device) async {
    if (device._removed) return;
    await _serializeHandover(() async {
      if (_disposed || device._removed) return;
      if (_activeKey == device.key) _activeKey = null;
      device._bleAttempt++; // a connect landing after this is not adopted
      if (_autoWanted && device._connection.session != null) {
        _autoKey = device.key;
        await saveMetadata(device);
        if (!_disposed) notifyListeners();
        return;
      }
      await device._connection.disconnect();
      await saveMetadata(device);
      if (!_disposed) notifyListeners();
    });
  }

  /// Runs handovers one at a time, in call order.
  Future<void> _serializeHandover(Future<void> Function() op) {
    final next = _handoverTail.then((_) => op());
    _handoverTail = next.catchError((Object _) {});
    return next;
  }

  // ---------------------------------------------------------- dashboard link

  /// Whether the dashboard has asked for a Bluetooth link to be held open.
  bool get autoConnectWanted => _autoWanted;

  /// The record the dashboard's link is open to, null when there is none.
  ///
  /// A link whose session has dropped is not one: the record it was opened for
  /// is still a candidate for the next attempt.
  MirrorDevice? get autoConnected {
    final key = _autoKey;
    if (key == null) return null;
    final device = _byKey(key);
    if (device == null || device._connection.session == null) return null;
    return device;
  }

  /// Arms or disarms the dashboard's own Bluetooth link.
  ///
  /// While armed the registry holds exactly one link: to the mirror the owner
  /// has used most recently. That is what makes a tile a reading rather than a
  /// memory — a mirror reachable only over Bluetooth says `Bluetooth` on the
  /// dashboard instead of `Offline` until its page is opened, and the page
  /// itself opens onto a link that is already up.
  ///
  /// Only the dashboard's surface arms this, and only while the app is in the
  /// foreground: a link nobody is looking at is a radio left on.
  Future<void> setAutoConnect(bool wanted) {
    if (_disposed) return Future<void>.value();
    if (wanted == _autoWanted) {
      return wanted ? Future<void>.value() : _releaseAutoConnect();
    }
    _autoWanted = wanted;
    if (!wanted) return _releaseAutoConnect();
    _autoAttemptAt = null; // a fresh arm is not a retry
    return _serializeHandover(_autoConnect);
  }

  /// Tries the armed link again, no more often than [autoConnectRetry].
  ///
  /// Called from the dashboard's poll, which is what brings a mirror up when
  /// the owner powers it on with the app already open.
  Future<void> retryAutoConnect() {
    if (_disposed || !_autoWanted) return Future<void>.value();
    return _serializeHandover(_autoConnect);
  }

  /// The mirror the dashboard's link should belong to.
  ///
  /// One link serves the whole dashboard, so it goes to the mirror that is
  /// actually in play: an open page's device first (its route owns that link,
  /// and nothing else may take it), then a record with a live session, then
  /// the most recently seen — a launch reads the persisted recency, which is
  /// the mirror the owner was last working with. Records with no Bluetooth
  /// address are not candidates at all.
  MirrorDevice? _autoTarget() {
    MirrorDevice? best;
    var bestRank = 0;
    for (final device in _devices) {
      if (device._removed || device._bleId == null || device.id == null) continue;
      final rank = device.key == _activeKey
          ? 3
          : device._connection.session != null
              ? 2
              : 1;
      if (best == null || rank > bestRank) {
        best = device;
        bestRank = rank;
        continue;
      }
      if (rank < bestRank) continue;
      // Equal rank: the most recent answer wins, and a tie keeps the record
      // that came first, which is the order the document was loaded in.
      final seen = device._lastSeen;
      final bestSeen = best._lastSeen;
      if (seen != null && (bestSeen == null || seen.isAfter(bestSeen))) {
        best = device;
      }
    }
    return best;
  }

  Future<void> _autoConnect() async {
    if (_disposed || !_autoWanted) return;
    final target = _autoTarget();
    final held = autoConnected;
    if (target == null) {
      if (held != null) await _releaseAutoConnect();
      return;
    }
    if (held != null && identical(held, target)) return;
    if (held != null) await _releaseAutoConnect();
    if (_disposed || !_autoWanted) return;
    if (target._connection.session != null) {
      // Already up, whether the armed policy or an open page opened it. The
      // policy claims only what the page is not holding.
      if (target.key != _activeKey) _autoKey = target.key;
      notifyListeners();
      return;
    }
    final at = _autoAttemptAt;
    if (at != null && _now().difference(at) < autoConnectRetry) return;
    _autoAttemptAt = _now();
    final survivor = await _connectDevice(target);
    if (_disposed || !_autoWanted) return;
    final live = survivor ?? target;
    if (live.key != _activeKey) {
      _autoKey = live._connection.session != null ? live.key : null;
    }
    notifyListeners();
  }

  /// Closes the link the dashboard opened, and only that one: a link an open
  /// route owns is closed by [deactivate], not from under it.
  Future<void> _releaseAutoConnect() async {
    final key = _autoKey;
    _autoKey = null;
    if (key == null || key == _activeKey) return;
    final device = _byKey(key);
    if (device == null || device._removed) return;
    device._bleAttempt++; // a connect landing after this is not adopted
    try {
      await device._connection.disconnect();
    } catch (_) {
      // A link that will not close must not keep the policy stuck on it.
    }
    if (!_disposed) notifyListeners();
  }

  // ----------------------------------------------------------------- reading

  /// Refreshes one record: LAN status, identity, and optionally the actual
  /// frame. At most two records are refreshed at once, and a record has at
  /// most one refresh in flight — a second call joins the first.
  Future<void> refresh(MirrorDevice device, {bool includeFrame = false}) {
    if (device._removed) return Future<void>.value();
    var run = _refreshes[device.key];
    if (run != null) {
      if (includeFrame) run.wantsFrame = true;
      return run.done;
    }
    run = _RefreshRun();
    _refreshes[device.key] = run;
    run.done = _refreshLoop(device, run, includeFrame);
    return run.done;
  }

  Future<void> _refreshLoop(
    MirrorDevice device,
    _RefreshRun run,
    bool includeFrame,
  ) async {
    try {
      var wantFrame = includeFrame;
      while (true) {
        await _refreshOnce(device, includeFrame: wantFrame);
        run.servedFrame = run.servedFrame || wantFrame;
        if (!run.wantsFrame || run.servedFrame) break;
        wantFrame = true; // a caller asked for a frame while we were polling
        if (device._removed) break;
      }
    } finally {
      _refreshes.remove(device.key);
    }
  }

  Future<void> _refreshOnce(MirrorDevice device,
      {required bool includeFrame}) async {
    if (device._removed || device._uploading) return;
    final lan = _lanFor(device);
    // BLE changes already arrive from this record's connection listener.
    // An unpaired address or BLE-only tile has no LAN work to report.
    if (lan == null) return;
    final release = await _refreshGate.acquire();
    try {
      if (device._removed || device._uploading) return;
      final MirrorStatus status;
      try {
        status = await lan.status();
      } catch (e) {
        if (identical(device._lan, lan)) _markLanFailure(device, e);
        return;
      }
      if (device._removed || !identical(device._lan, lan)) return;
      _markLanSuccess(device);
      _applyStatus(device, status);
      if (device._removed || !identical(device._lan, lan)) return;
      if (!includeFrame || !device.supportsDisplay) return;
      try {
        final frame = await lan.frame();
        if (device._removed || !identical(device._lan, lan)) return;
        _storeFrame(device, frame, _now());
      } catch (_) {
        // A busy or missing snapshot is a preview problem, not an offline
        // device: the last actual frame and its timestamp stay as they were.
        if (!device._removed && identical(device._lan, lan)) {
          device._frameFresh = false;
          _noteChanged(device);
        }
      }
    } finally {
      release();
    }
  }

  /// The LAN client for the record's current endpoint, rebuilt when the
  /// address changes. A new endpoint invalidates the identity check that
  /// belonged to the old one.
  MirrorLan? _lanFor(MirrorDevice device) {
    final endpoint = device.endpoint;
    final id = device.id;
    if (endpoint == null || id == null || device._forgetting != null) return null;
    return device._lan ??= _lanFactory(endpoint, id);
  }

  /// A successful HTTP response is what proves the LAN path works. The
  /// firmware's `online` flag describes its Wi-Fi state, not our reachability.
  void _markLanSuccess(MirrorDevice device) {
    device._lanReachable = true;
    device._lastSeen = _now();
    if (device._error != null) device._error = null;
  }

  void _markLanFailure(MirrorDevice device, Object error) {
    device._lanReachable = false;
    device._frameFresh = false;
    device._error = _message(error);
    device._touch();
  }

  /// Only metadata authenticated for the selected owner belongs on this tile.
  void _applyStatus(MirrorDevice device, MirrorStatus status, {bool structural = false}) {
    if (device._id == null || status.id != device._id) {
      _invalidateEndpoint(
          device, 'That address no longer confirms this mirror’s identity.');
      return;
    }
    device._status = status;

    if (status.name != null && status.name != device._name) {
      device._name = status.name!;
      structural = true;
    }

    if (device._mode != status.mode ||
        device._baseMode != status.baseMode ||
        device._pictureReady != (status.pictureReady ?? false) ||
        device._displayApi != status.displayApi) {
      device._mode = status.mode;
      device._baseMode = status.baseMode;
      device._pictureReady = status.pictureReady ?? false;
      device._displayApi = status.displayApi;
      structural = true;
    }
    if (status.width > 0 &&
        status.height > 0 &&
        (status.width != device._width || status.height != device._height)) {
      device._width = status.width;
      device._height = status.height;
      structural = true;
    }
    if (status.flip180 != null && status.flip180 != device._flip180) {
      device._flip180 = status.flip180!;
      structural = true;
    }
    // Note: a routine status read does not mark the endpoint as verified for
    // writes — see [_verifyLanIdentity]. An address can be handed to another
    // mirror between a poll and a mutation.
    _noteChanged(device, structural: structural);
  }

  /// Replaces the record's endpoint because it no longer answers as this
  /// device. The record stays (its history and preview are still its own) but
  /// it has no address until discovery finds it again.
  void _invalidateEndpoint(MirrorDevice device, String reason) {
    device._lan?.close();
    device._host = null;
    device._lan = null;
    device._lanGeneration++;
    device._verifiedLanGeneration = null;
    device._lanReachable = false;
    device._frameFresh = false;
    device._error = reason;
    unawaited(_persist());
    device._touch(structural: false);
    unawaited(refreshDiscovery());
  }

  /// Stores an actual frame from the mirror. The bytes are the device's own
  /// screenshot; the local framing preview is never written here.
  void _storeFrame(MirrorDevice device, MirrorFrame frame, DateTime at) {
    device._frame = frame;
    device._frameAt = at;
    device._frameFresh = true;
    final last = device._queuedFrameAt ?? device._savedFrameAt;
    if (last == null || at.difference(last) >= _previewInterval) {
      unawaited(_saveFrame(device));
    }
    _noteChanged(device);
  }

  /// Pulls geometry and reachability from a verified Bluetooth link.
  void _connectionChanged(MirrorDevice device) {
    if (device._removed) return;
    var structural = false;
    final connection = device._connection;
    final session = connection.session;
    if (session == null || (device.id != null && session.ownerId != device.id)) {
      device._touch();
      return;
    }
    final width = connection.panelWidth;
    final height = connection.panelHeight;
    if (width > 0 &&
        height > 0 &&
        (width != device._width || height != device._height)) {
      device._width = width;
      device._height = height;
      structural = true;
    }
    device._lastSeen = _now();
    _noteChanged(device, structural: structural);
  }

  /// The download a clock workspace starts from. LAN only: there is no BLE
  /// layout-download command, which is why a Bluetooth-only workspace is a
  /// local draft until a preset is sent.
  Future<String> loadLayout(MirrorDevice device) async {
    _require(device);
    final lan = _lanFor(device);
    if (lan == null) {
      throw MirrorRegistryException(
        'This device has no Wi-Fi address, so its layout cannot be read.',
      );
    }
    await _verifyLanIdentity(device, lan, forWrite: false);
    try {
      final json = await lan.getLayout();
      _markLanSuccess(device);
      return json;
    } catch (e) {
      _noteFailure(device, e);
      throw _wrapped(e);
    }
  }

  // --------------------------------------------------------------- identity

  /// Makes this record's identity the confirmed firmware ID [id], merging
  /// with an existing record for the same hardware when there is one.
  Future<void> _adoptIdentity(MirrorDevice device, String id) async {
    if (device._id == id) return;
    final twin = deviceForId(id);
    device._id = id; // comes only from the physically authenticated BLE session
    if (twin != null && twin.key != device.key) {
      final keep = _preferred(twin, device);
      final drop = identical(keep, twin) ? device : twin;
      await _merge(keep, drop);
      return;
    }
  }

  /// Which record survives a merge: the one an open route is bound to, else
  /// the earlier one, so the key a caller already holds keeps working.
  MirrorDevice _preferred(MirrorDevice a, MirrorDevice b) {
    final aActive = a.key == _activeKey;
    final bActive = b.key == _activeKey;
    if (aActive != bActive) return aActive ? a : b;
    return _devices.indexOf(a) <= _devices.indexOf(b) ? a : b;
  }

  /// Folds [drop] into [keep]: two records that turn out to be the same
  /// hardware become one, with the kept record's key and connection intact.
  /// The dropped connection is closed instead of transplanted — a live
  /// session's physical target never changes under it.
  Future<void> _merge(MirrorDevice keep, MirrorDevice drop) async {
    if (identical(keep, drop) || drop._removed) return;
    keep._id ??= drop._id;
    keep._bleId ??= drop._bleId;
    final host = drop._host;
    if (host != null && (keep._host == null || (!keep._lanReachable && drop._lanReachable))) {
      _setEndpoint(keep, host, drop._port);
    }
    if (keep._name.isEmpty) keep._name = drop._name;
    if (keep._width <= 0 && drop._width > 0) {
      keep._width = drop._width;
      keep._height = drop._height;
    }
    keep._displayApi = math.max(keep._displayApi, drop._displayApi);
    if (keep._status == null && drop._status != null) {
      keep._status = drop._status;
      keep._mode = drop._mode;
      keep._baseMode = drop._baseMode;
      keep._pictureReady = drop._pictureReady;
      if (drop._status!.flip180 != null) keep._flip180 = drop._flip180;
    }
    // A record that has never had a status report has no orientation of its
    // own to keep, so the other record's is the only thing known.
    if (keep._status == null && drop._flip180) keep._flip180 = true;
    if (keep._frame == null && drop._frame != null) {
      keep._frame = drop._frame;
      keep._frameAt = drop._frameAt;
      // The dropped record's cache file is about to be deleted, so the kept
      // record has nothing on disk until its own write lands.
      keep._savedFrameAt = null;
    }
    final lastSeen = drop._lastSeen;
    if (lastSeen != null &&
        (keep._lastSeen == null || lastSeen.isAfter(keep._lastSeen!))) {
      keep._lastSeen = lastSeen;
    }

    _devices.remove(drop);
    drop._removed = true;
    drop._lan?.close();
    drop._candidateLan?.close();
    drop._mergedInto = keep;
    drop._stopListening();
    final wasLive = drop._connection.session != null;
    try {
      await drop._connection.disconnect();
    } catch (_) {
      // Closing a candidate link is best effort; the record goes either way.
    }
    drop._connection.dispose();
    drop.dispose();
    try {
      await _deletePreview(drop);
    } catch (_) {
      // Preview cache only.
    }

    await _persist();
    // The kept record now holds an image that was cached under the dropped
    // key; write it under its own name so a restart keeps the preview.
    if (keep._frame != null && keep._savedFrameAt != keep._frameAt) {
      await _saveFrame(keep);
    }
    _noteChanged(keep, structural: true);
    // The link the dropped record held was the confirmed one; the retained
    // record reopens it under its own connection rather than inheriting a
    // session that was addressed to another record.
    if (wasLive && keep._bleId != null && keep._connection.session == null) {
      await _connectDevice(keep);
    }
    // A merge can fold away the record the dashboard's link belonged to: the
    // dropped link was closed above, so the policy picks up the survivor on
    // its next pass rather than waiting out the poll it did not change.
    if (_autoKey == drop.key) {
      _autoKey = null;
      if (_autoWanted) unawaited(retryAutoConnect());
    }
  }

  /// Confirms that the endpoint still answers as this device before the first
  /// write of an endpoint generation. A mismatch invalidates the address and
  /// never reaches the replacement device.
  Future<void> _verifyLanIdentity(
    MirrorDevice device,
    MirrorLan lan, {
    bool forWrite = true,
  }) async {
    if (device._verifiedLanGeneration == device._lanGeneration) return;
    final generation = device._lanGeneration;
    final MirrorStatus status;
    try {
      status = await lan.status();
    } catch (e) {
      if (forWrite) _noteFailure(device, e);
      rethrow;
    }
    _require(device);
    if (generation != device._lanGeneration) {
      throw MirrorRegistryException(
          'The device address changed; refresh before retrying.');
    }
    _markLanSuccess(device);
    _applyStatus(device, status);
    _require(device);
    if (device._host == null) {
      // _applyStatus dropped the endpoint: it answers as other hardware now.
      throw MirrorRegistryException(
        device._error ?? 'That address does not answer as this device.',
      );
    }
    device._verifiedLanGeneration = device._lanGeneration;
  }

  /// Confirms that the live BLE session belongs to this record, once per
  /// session. A session that reports a different firmware ID is dropped
  /// before any command is sent.
  Future<void> _verifyBleIdentity(
      MirrorDevice device, BleSession session) async {
    if (identical(device._verifiedSession, session)) return;
    final ownerId = session.ownerId;
    _require(device);
    if (!identical(device._connection.session, session)) {
      throw MirrorRegistryException(
          'The Bluetooth connection changed; reconnect before retrying.');
    }
    if (device._id != null && ownerId != device._id) {
      await device._connection.disconnect();
      throw MirrorRegistryException(
        'Bluetooth is connected to a different mirror.',
      );
    }
    if (device._id == null) {
      await _adoptIdentity(device, ownerId);
      _require(device);
    }
    device._verifiedSession = session;
  }

  // -------------------------------------------------------------- BLE links

  /// The nearby mirrors a scan found, after BLE permissions are granted. The
  /// adapter prompt and the picker belong to the Add device screen.
  Future<List<BleScanEntry>> scanBle({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    _checkAlive();
    await _ensureBleReady();
    return _scan(timeout: timeout);
  }

  /// Reconnects a known Bluetooth device. Does nothing useful without a known
  /// BLE remote id: use [attachBle] with a scan result for the first pairing.
  Future<void> connect(MirrorDevice device) async {
    _require(device);
    if (device._bleId == null) {
      throw MirrorRegistryException(
        'This device has no Bluetooth address yet. Add it from a scan.',
      );
    }
    await _serializeHandover(() => _connectDevice(device));
  }

  /// Pairs a scanned mirror with a record that has no Bluetooth alias yet,
  /// after confirming they are the same hardware. A different firmware ID is
  /// refused and disconnected before any mutation reaches it.
  Future<void> attachBle(MirrorDevice device, BleScanEntry entry,
      {OwnerCheckPrompt? verifyOwner}) async {
    _require(device);
    final remoteId = entry.device.remoteId.str;
    final owner = deviceForBleId(remoteId);
    if (owner != null && owner.key != device.key) {
      throw MirrorRegistryException(
        'That Bluetooth device is already paired with ${owner.displayName}.',
      );
    }
    final connection = _connectionFactory(
      deviceId: remoteId,
      deviceName: device._name,
      panelWidth: device._width,
      panelHeight: device._height,
    );
    MirrorDeviceInfo? info;
    late final String ownerId;
    try {
      await connection.connectDevice(
        id: remoteId,
        name: device._name,
        timeout: _bleConnectTimeout,
        expectedOwnerId: device.id,
        verifyOwner: verifyOwner,
      );
      final session = connection.session;
      if (session == null) {
        throw MirrorRegistryException(connection.error ?? 'Could not verify the Bluetooth owner.');
      }
      ownerId = session.ownerId;
      info = await session.getDeviceInfo();
    } catch (e) {
      await _closeQuietly(connection);
      device._error = _message(e);
      device._touch();
      throw _wrapped(e);
    }
    if (info == null || info.id != ownerId || (device.id != null && ownerId != device.id)) {
      await _closeQuietly(connection);
      device._error = info == null
          ? 'Update firmware before pairing: this mirror’s identity could not be confirmed.'
          : 'That Bluetooth device is a different mirror.';
      device._touch();
      throw MirrorRegistryException(device._error!);
    }
    // The candidate was only ever a way to read an identity; the record keeps
    // its own connection, now bound to the confirmed remote id.
    await _closeQuietly(connection);
    _require(device);
    device._bleId = remoteId;
    final newIdentity = device._id == null;
    if (newIdentity) await _adoptIdentity(device, ownerId);
    if (device._removed) return;
    _applyInfo(device, info);
    device._error = null;
    await _persist();
    _noteChanged(device, structural: true);
    // The record's own link, now addressing the confirmed remote id.
    await _serializeHandover(() => _connectDevice(device, refreshName: newIdentity));
  }

  /// Opens this record's own BLE link and confirms its identity. Returns the
  /// surviving record: an identity match can merge the candidate into the
  /// record that already knew the hardware.
  Future<MirrorDevice?> _connectDevice(
    MirrorDevice device, {
    OwnerCheckPrompt? verifyOwner,
    bool refreshName = false,
  }) async {
    if (device._removed || device._forgetting != null) return null;
    final bleId = device._bleId;
    if (bleId == null) return null;
    final attempt = ++device._bleAttempt;
    try {
      await device._connection.connectDevice(
        id: bleId,
        name: device._name,
        timeout: _bleConnectTimeout,
        expectedOwnerId: device.id,
        verifyOwner: verifyOwner,
      );
    } catch (e) {
      if (attempt != device._bleAttempt || device._removed) return null;
      device._error = _message(e);
      device._touch();
      return null;
    }
    if (attempt != device._bleAttempt || device._removed) return null;
    final session = device._connection.session;
    if (session == null) {
      device._error = device._connection.error ?? 'The mirror did not answer over Bluetooth.';
      device._touch();
      return null;
    }
    MirrorDeviceInfo? info;
    try {
      info = await session.getDeviceInfo();
    } catch (_) {
      info = null; // firmware that predates the command, or a dropped link
    }
    if (attempt != device._bleAttempt || device._removed) return null;
    final ownerId = session.ownerId;
    if ((device.id != null && ownerId != device.id) || (info != null && info.id != ownerId)) {
      await device._connection.disconnect();
      device._error = 'That Bluetooth device is a different mirror.';
      device._touch();
      return null;
    }
    final newIdentity = device._id == null;
    final publishing = identical(_pairingCandidate, device);
    if (publishing) {
      _pairingCandidate = null;
      _devices.add(device);
      device._startListening();
    }
    device._verifiedSession = session;
    if (newIdentity) {
      await _adoptIdentity(device, ownerId);
      if (device._removed) return device._mergedInto ?? deviceForId(ownerId);
    }
    if (publishing) _connectionChanged(device);
    if (info != null) _applyInfo(device, info);
    final ip = device._connection.pong?.ip;
    if (ip != null && ip != '0.0.0.0' &&
        InternetAddress.tryParse(ip)?.type == InternetAddressType.IPv4 &&
        (device.host != ip || device.port != mirrorHttpsPort)) {
      _setEndpoint(device, ip, mirrorHttpsPort);
    }
    // A migrated tile's name may have come from an old public advertisement,
    // and current advertisements expose only the hardware ID. Prefer the
    // actual friendly name from config on the first verified contact.
    if (newIdentity || refreshName || device._name.isEmpty || device._name == 'Mirror $ownerId') {
      final name = await _nameOverBle(session);
      if (attempt != device._bleAttempt || device._removed) return null;
      if (name.isNotEmpty) device._name = name;
    }
    device._error = null;
    device._lastSeen = _now();
    await _persist();
    _noteChanged(device, structural: true);
    return device;
  }

  Future<void> _closeQuietly(MirrorConnection connection) async {
    try {
      await connection.disconnect();
    } catch (_) {
      // A candidate link that will not close is still dropped.
    }
    connection.dispose();
  }

  /// The mirror's own name, asked for over Bluetooth, or empty when it will
  /// not say.
  ///
  /// `get config` is where the friendly name lives on the Bluetooth side; the
  /// `device` reply carries identity and display only. Best-effort: firmware
  /// that does not answer `get config`, or a link that drops mid-reply, leaves
  /// the record as it was rather than inventing a name for it.
  Future<String> _nameOverBle(BleSession session) async {
    String? raw;
    try {
      raw = await session.getConfigRaw();
    } catch (_) {
      return '';
    }
    if (raw == null || !raw.startsWith('config ')) return '';
    try {
      final decoded = jsonDecode(raw.substring('config '.length));
      if (decoded is! Map<String, dynamic>) return '';
      return MirrorConfig.fromJson(decoded)?.name?.trim() ?? '';
    } on FormatException {
      return '';
    }
  }

  void _applyInfo(MirrorDevice device, MirrorDeviceInfo info) {
    if (device._displayApi != info.displayApi) {
      device._displayApi = info.displayApi;
    }
    device._mode = info.mode;
    device._baseMode = info.baseMode;
    device._pictureReady = info.pictureReady;
  }

  // -------------------------------------------------------------- mutations

  /// Sets the saved base display, over the live BLE session when there is one
  /// and over LAN otherwise. The device's answer is what gets recorded.
  Future<void> setMode(MirrorDevice device, DisplayMode mode) async {
    _require(device);
    if (mode == DisplayMode.games) {
      throw MirrorRegistryException(
        'Games are started from the Games screen, not saved as a display mode.',
      );
    }
    final session = device._connection.session;
    final lan = session == null ? _lanFor(device) : null;
    if (session == null && lan == null) {
      throw MirrorRegistryException(
        'This device has no reachable transport for a display change.',
      );
    }
    try {
      if (session != null) {
        await _verifyBleIdentity(device, session);
        await session.setDisplayMode(mode);
        if (device._removed) return;
        final info = await session.getDeviceInfo();
        if (info != null && !device._removed) _applyInfo(device, info);
      } else {
        await _verifyLanIdentity(device, lan!, forWrite: false);
        final result = await lan.setDisplayMode(mode);
        _markLanSuccess(device);
        if (device._removed) return;
        _applyDisplayResult(device, result);
      }
      device._error = null;
      await _persist();
      _noteChanged(device, structural: true);
    } catch (e) {
      _noteFailure(device, e);
      throw _wrapped(e);
    }
    // The panel changed: read the real state and a fresh frame rather than
    // trusting the request we just sent.
    if (!device._removed) await refresh(device, includeFrame: true);
  }

  /// Uploads one prepared picture. The bytes are the app's own pre-gamma
  /// RGB888; a picture never travels over Bluetooth in this version.
  Future<DisplayResult> uploadPicture(
    MirrorDevice device,
    Uint8List rgb, {
    required int width,
    required int height,
  }) async {
    _require(device);
    if (device._uploading) {
      throw MirrorRegistryException('A picture upload is already in progress.');
    }
    final lan = _lanFor(device);
    if (lan == null) {
      throw MirrorRegistryException(uploadNeedsWifiMessage);
    }
    if (rgb.isEmpty) {
      throw MirrorRegistryException('There is no picture to send.');
    }
    device._uploading = true;
    device._touch();
    try {
      final result = await _sendPicture(
        device,
        lan,
        rgb,
        width: width,
        height: height,
      );
      // The mirror stores the image before answering 200; read the panel back
      // so the tile shows the picture the device actually has.
      if (!device._removed) {
        device._uploading = false;
        device._touch();
        await refresh(device, includeFrame: true);
      }
      return result;
    } catch (e) {
      _noteFailure(device, e);
      throw _wrapped(e);
    } finally {
      if (device._uploading) {
        device._uploading = false;
        if (!device._removed) device._touch();
      }
    }
  }

  /// Verifies identity and geometry, then sends the bytes. Kept apart from
  /// [uploadPicture] so the in-flight flag is cleared on every exit.
  Future<DisplayResult> _sendPicture(
    MirrorDevice device,
    MirrorLan lan,
    Uint8List rgb, {
    required int width,
    required int height,
  }) async {
    // Identity and geometry first: the picture is framed for a panel size, and
    // sending it to a mirror that changed shape would crop blindly.
    await _verifyLanIdentity(device, lan);
    if (device._width > 0 &&
        device._height > 0 &&
        (device._width != width || device._height != height)) {
      throw MirrorRegistryException(
        'The mirror\'s panel is ${device._width}×${device._height} now; '
        'frame the picture again for the new size.',
      );
    }
    final sent = await lan.uploadPicture(rgb, width: width, height: height);
    _markLanSuccess(device);
    if (!device._removed) {
      _applyDisplayResult(device, sent);
      device._error = null;
      await _persist();
    }
    return sent;
  }

  /// Pushes a layout over the device's own transports: a live BLE session
  /// first, otherwise the LAN endpoint.
  Future<void> sendLayout(MirrorDevice device, String json) async {
    _require(device);
    final session = device._connection.session;
    try {
      if (session != null) {
        await _verifyBleIdentity(device, session);
        await session.pushLayout(json);
      } else {
        final lan = _lanFor(device);
        if (lan == null) {
          throw MirrorRegistryException(
            'This device has no reachable transport for a layout.',
          );
        }
        await _verifyLanIdentity(device, lan);
        final result = await lan.putLayout(json);
        _markLanSuccess(device);
        if (!result.ok) {
          throw MirrorRegistryException(
            result.error ?? 'The mirror refused the layout.',
          );
        }
      }
      device._error = null;
      await _persist();
    } catch (e) {
      _noteFailure(device, e);
      throw _wrapped(e);
    }
    _noteChanged(device, structural: true);
    if (!device._removed) await refresh(device);
  }

  /// Records the panel size for a device. Only positive sizes are kept; the
  /// connection reports its own geometry separately.
  Future<void> updatePanelSize(
      MirrorDevice device, int width, int height) async {
    if (device._removed) return;
    if (width <= 0 || height <= 0) return;
    if (device._width == width && device._height == height) return;
    device._width = width;
    device._height = height;
    await _persist();
    _noteChanged(device, structural: true);
  }

  /// Adopts the name the owner chose. The device is told over a live session;
  /// the registry is what persists it.
  Future<void> rename(MirrorDevice device, String name) async {
    if (device._removed) return;
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed == device._name) return;
    device._name = trimmed;
    await _persist();
    _noteChanged(device, structural: true);
    if (device._connection.session != null) {
      try {
        await device._connection.renameDevice(trimmed);
      } catch (e) {
        device._error = _message(e);
        device._touch();
      }
    }
  }

  /// Records the panel orientation for this device. The transport that
  /// applies it belongs to the caller; a failure to apply leaves the record
  /// as the last confirmed value.
  Future<void> setFlip180(MirrorDevice device, bool flip180) async {
    if (device._removed) return;
    if (device._flip180 == flip180) return;
    device._flip180 = flip180;
    await _persist();
    _noteChanged(device, structural: true);
  }

  void _applyDisplayResult(MirrorDevice device, DisplayResult result) {
    device._mode = result.mode;
    device._baseMode = result.baseMode;
    device._pictureReady = result.pictureReady;
  }

  void _noteFailure(MirrorDevice device, Object error) {
    if (device._removed) return;
    device._error = _message(error);
    // A refused operation can still prove a live link. A refused owner
    // credential cannot: that endpoint is unavailable to the selected phone.
    if (error is MirrorApiException &&
        (error.statusCode == null || error.statusCode == 401 || error.statusCode == 403)) {
      device._lanReachable = false;
    } else if (error is SocketException ||
        error is TimeoutException ||
        error is HttpException) {
      device._lanReachable = false;
    }
    if (!device._lanReachable) device._frameFresh = false;
    device._touch();
  }

  static String _message(Object error) {
    if (error is MirrorRegistryException) return error.message;
    if (error is MirrorApiException) return error.message;
    return bleErrorMessage(error);
  }

  /// One error type at the registry boundary, keeping the device's status
  /// code: callers should not have to know which transport raised it.
  static MirrorRegistryException _wrapped(Object error) {
    if (error is MirrorRegistryException) return error;
    if (error is MirrorApiException) {
      return MirrorRegistryException(error.message,
          statusCode: error.statusCode);
    }
    return MirrorRegistryException(_message(error));
  }

  @override
  void dispose() {
    _disposed = true;
    final candidate = _pairingCandidate;
    if (candidate != null) {
      _pairingCandidate = null;
      candidate._removed = true;
      candidate._connection.dispose();
      candidate.dispose();
    }
    for (final device in _devices) {
      device._removed = true;
      device._lan?.close();
      device._candidateLan?.close();
      device._stopListening();
      device._connection.dispose();
      device.dispose();
    }
    _devices.clear();
    super.dispose();
  }
}

/// One refresh pass per record: a second caller joins the running pass, and a
/// frame request that arrives during a status-only pass gets one more pass.
class _RefreshRun {
  Future<void> done = Future<void>.value();
  bool wantsFrame = false;
  bool servedFrame = false;
}

/// A FIFO gate that runs at most [limit] operations at once. Polling a screen
/// of tiles must not open every socket in the same instant.
class _RefreshGate {
  _RefreshGate(this.limit);

  final int limit;
  int _active = 0;
  final Queue<Completer<void>> _waiting = Queue<Completer<void>>();

  Future<void Function()> acquire() async {
    if (_active < limit) {
      _active++;
      return _release;
    }
    final completer = Completer<void>();
    _waiting.add(completer);
    await completer.future;
    return _release;
  }

  void _release() {
    if (_waiting.isEmpty) {
      _active--;
      return;
    }
    // The slot moves to the next waiter without ever being free.
    _waiting.removeFirst().complete();
  }
}

/// An address a placeholder name may have been: dotted quad, with the port a
/// manual add would have kept.
final RegExp _ipv4Pattern = RegExp(r'^\d{1,3}(\.\d{1,3}){3}(:\d+)?$');

final RegExp _ownerIdPattern = RegExp(r'^[0-9a-f]{12}$');
