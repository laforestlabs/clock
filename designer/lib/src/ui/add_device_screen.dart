// Adding a mirror: an address on the network, or a Bluetooth device nearby.
//
// A LAN address is only a hint. The phone enrolls an owner from an explicit
// selection of a nearby radio and physical panel proof, not from discovery.
//
// Scanning and its permission request start from an explicit tap here.
// The dashboard also warns when the Bluetooth radio is off.

import 'dart:async';

import 'package:flutter/material.dart';

import '../services/mirror_ble.dart';
import '../services/mirror_devices.dart';
import '../services/mirror_lan.dart' show mirrorHttpsPort;
import '../services/mirror_owner.dart' show mirrorPairingWindow;
import 'owner_pairing.dart';

/// The mirror serves HTTPS on one port. An address is only a location hint;
/// it never chooses a certificate or allows HTTP, paths or embedded userinfo.
({String host, int port})? parseMirrorAddress(String input) {
  final address = input.trim();
  if (address.isEmpty || RegExp(r'[\s\\/@?#%]').hasMatch(address) ||
      address.endsWith(':')) return null;
  try {
    final uri = Uri.parse('https://$address');
    if (uri.host.isEmpty || uri.port != mirrorHttpsPort) return null;
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    return (host: host, port: mirrorHttpsPort);
  } on FormatException {
    return null;
  }
}

class AddDeviceScreen extends StatefulWidget {
  const AddDeviceScreen({super.key, required this.devices, this.pairWith});

  final MirrorDevices devices;

  /// Attach to or recover an existing tile, not an arbitrary new identity.
  final MirrorDevice? pairWith;

  @override
  State<AddDeviceScreen> createState() => _AddDeviceScreenState();
}

class _AddDeviceScreenState extends State<AddDeviceScreen> {
  final TextEditingController _host = TextEditingController();
  String? _addressOwnerId;

  final List<BleScanEntry> _nearby = <BleScanEntry>[];
  bool _addingAddress = false;
  bool _addingBle = false;
  bool get _adding => _addingAddress || _addingBle;
  bool _scanning = false;
  bool _scanned = false;
  String? _addressError;
  bool _searching = false;
  String? _error;
  String? _note;

  bool get _pairing => widget.pairWith != null;

  @override
  void initState() {
    super.initState();
    if (_pairing) {
      // The owner tapped "Connect Bluetooth" to get here; scanning is what
      // they asked for.
      WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_scan()));
    }
  }

  @override
  void dispose() {
    _host.dispose();
    super.dispose();
  }

  Future<void> _addManual() async {
    if (_adding || _scanning) return;
    final parsed = parseMirrorAddress(_host.text);
    if (parsed == null) {
      setState(() => _addressError =
          'Enter the mirror’s local address, such as 192.168.1.50.');
      return;
    }
    setState(() {
      _addingAddress = true;
      _addressError = null;
    });
    try {
      final device = await widget.devices.addLan(parsed.host, parsed.port,
          pairedId: _addressOwnerId);
      if (!mounted) return;
      Navigator.of(context).pop(device);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _addingAddress = false;
        _addressError = describeRegistryError(e);
      });
    }
  }

  Future<void> _scan() async {
    if (!mounted || _scanning || _adding) return;
    setState(() {
      _scanning = true;
      _scanned = false;
      _error = null;
      _nearby.clear();
    });
    try {
      // The registry requests runtime permissions first; the Android scanner
      // can then determine the real adapter state and offer its system prompt.
      final found = await widget.devices.scanBle();
      if (!mounted) return;
      setState(() {
        _scanned = true;
        _nearby.addAll(found);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e is BleUnavailableException
          ? 'Couldn’t look for nearby mirrors. Make sure Bluetooth is on, '
              'then try again.'
          : describeRegistryError(e));
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _pick(BleScanEntry entry, String label) async {
    if (_adding || _scanning) return;
    setState(() {
      _addingBle = true;
      _error = null;
    });
    final pairing = widget.pairWith;
    final sinceConsent = Stopwatch();
    Future<String?> check({required bool replacing}) async {
      final remaining = mirrorPairingWindow - sinceConsent.elapsed;
      if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
          remaining <= Duration.zero) return null;
      final entered = await askOwnerCheck(context, replacing: replacing, remaining: remaining);
      return mounted && sinceConsent.elapsed < mirrorPairingWindow ? entered : null;
    }
    try {
      final proceed = await confirmOwnerPairing(context, label);
      if (!mounted || !proceed) {
        if (mounted) setState(() => _addingBle = false);
        return;
      }
      sinceConsent.start();
      final MirrorDevice device;
      if (pairing == null) {
        device = await widget.devices.addBle(entry, verifyOwner: check);
      } else {
        await widget.devices.attachBle(pairing, entry, verifyOwner: check);
        device = pairing.mergedInto ?? pairing;
      }
      if (!mounted) return;
      Navigator.of(context).pop(device);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _addingBle = false;
        _error = describeRegistryError(e);
      });
    }
  }

  /// An advertisement may locate an enrolled mirror, never add a new owner.
  Future<void> _searchNetwork() async {
    setState(() {
      _searching = true;
      _note = null;
    });
    await widget.devices.refreshDiscovery();
    if (!mounted) return;
    setState(() {
      _searching = false;
      _note = widget.devices.discoveryError ??
          'Search complete. Check Devices for updated connections.';
    });
  }

  String _nameOf(BleScanEntry entry) {
    final name = entry.name.trim();
    return name.isEmpty ? 'Unnamed mirror' : name;
  }

  Map<String, int> _nameCounts(Iterable<String> names) {
    final counts = <String, int>{};
    for (final name in names) {
      counts.update(name, (count) => count + 1, ifAbsent: () => 1);
    }
    return counts;
  }

  Widget _nearbyMirror(BleScanEntry entry, Map<String, int> counts) {
    final name = _nameOf(entry);
    final id = counts[name]! > 1 ? entry.device.remoteId.str : null;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(name),
      subtitle: id == null ? null : Text('ID: $id'),
      trailing: const Icon(Icons.chevron_right),
      onTap: _adding || _scanning
          ? null
          : () => unawaited(_pick(entry, id == null ? name : '$name ($id)')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pairing = widget.pairWith;
    final nearbyNames = _nameCounts(_nearby.map(_nameOf));
    final known = widget.devices.devices.where((d) => !d.removed && d.id != null);
    final knownNames = pairing == null
        ? _nameCounts(known.map((d) => d.displayName))
        : const <String, int>{};
    return Scaffold(
      appBar: AppBar(
        title: Text(pairing == null ? 'Add a mirror' : 'Pair this mirror',
            overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Pairing help',
            icon: const Icon(Icons.help_outline),
            onPressed: () => showOwnerPairingHelp(context),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: <Widget>[
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(Icons.bluetooth, color: theme.colorScheme.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text('Nearby mirrors',
                            style: theme.textTheme.titleMedium),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    pairing == null
                        ? 'Turn on your mirror and stand nearby. Find it below '
                            'to pair this phone using the codes on the mirror.'
                        : 'Select ${pairing.displayName} below. You’ll need the '
                            'codes shown on the mirror to pair this phone.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _scanning || _adding
                        ? null
                        : () => unawaited(_scan()),
                    icon: _scanning
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.bluetooth_searching),
                    label: Text(_scanning
                        ? 'Looking for mirrors…'
                        : _scanned
                            ? 'Search again'
                            : 'Find nearby mirrors'),
                  ),
                  if (_addingBle || _error != null || (_scanned && _nearby.isEmpty))
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          _addingBle
                              ? 'Watch the mirror. Enter BT PIN in Android. '
                                  'If no dialog opens, tap the Bluetooth pairing '
                                  'notification. Then enter CHECK in this app.'
                              : _error ??
                                  'No mirrors found. Check that your mirror is '
                                  'on and nearby, then search again.',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: _error == null ? null : theme.colorScheme.error,
                          ),
                        ),
                      ),
                    ),
                  for (final entry in _nearby) _nearbyMirror(entry, nearbyNames),
                  if (nearbyNames.values.any((count) => count > 1))
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        'Seeing the same name twice? Leave only the mirror '
                        'you want turned on, then search again.',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (pairing == null) ...[
            const SizedBox(height: 24),
            Text('Already paired?', style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              'Find mirrors already paired to this phone on the same Wi-Fi.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _searching || _adding
                  ? null
                  : () => unawaited(_searchNetwork()),
              icon: const Icon(Icons.wifi_find),
              label: Text(_searching ? 'Searching…' : 'Find paired mirrors'),
            ),
            if (_note != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_note!, style: theme.textTheme.bodySmall),
              ),
            const SizedBox(height: 12),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Use a local address (advanced)'),
              childrenPadding: const EdgeInsets.symmetric(vertical: 12),
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Use this if you know your mirror’s local address. '
                  'New mirrors still need to be paired using the steps above.',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 16),
                if (known.isNotEmpty) ...[
                  DropdownButtonFormField<String>(
                    initialValue: _addressOwnerId,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Mirror for this address',
                    ),
                    items: [
                      const DropdownMenuItem<String>(
                        value: null,
                        child: Text('Add without choosing a mirror'),
                      ),
                      for (final d in known)
                        DropdownMenuItem(
                          value: d.id,
                          child: Text(
                            knownNames[d.displayName]! > 1
                                ? '${d.displayName} · ${d.id}'
                                : d.displayName,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _adding
                        ? null
                        : (id) => setState(() => _addressOwnerId = id),
                  ),
                  const SizedBox(height: 16),
                ],
                TextField(
                  controller: _host,
                  enabled: !_adding,
                  autocorrect: false,
                  keyboardType: TextInputType.url,
                  decoration: InputDecoration(
                    labelText: 'Address',
                    hintText: '192.168.1.50',
                    errorText: _addressError,
                    errorMaxLines: 5,
                  ),
                  onSubmitted: (_) => unawaited(_addManual()),
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _adding || _scanning
                      ? null
                      : () => unawaited(_addManual()),
                  icon: const Icon(Icons.add),
                  label: Text(_addingAddress ? 'Adding…' : 'Add address'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// A failure sentence for the owner: registry and transport errors both carry
/// human-facing text, with or without an `Exception:` prefix.
String describeRegistryError(Object error) {
  if (error is MirrorRegistryException) return error.message;
  return bleErrorMessage(error);
}
