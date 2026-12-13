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
    if (_adding) return;
    final parsed = parseMirrorAddress(_host.text);
    if (parsed == null) {
      setState(() => _error = 'Enter a hostname or IP address, such as '
          '192.168.1.50. Only HTTPS port 443 is supported.');
      return;
    }
    setState(() {
      _addingAddress = true;
      _error = null;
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
        _error = describeRegistryError(e);
      });
    }
  }

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _error = null;
      _nearby.clear();
    });
    try {
      // The registry requests runtime permissions first; the Android scanner
      // can then determine the real adapter state and offer its system prompt.
      final found = await widget.devices.scanBle();
      if (!mounted) return;
      setState(() => _nearby.addAll(found));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = describeRegistryError(e));
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _pick(BleScanEntry entry) async {
    if (_adding) return;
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
      final label = entry.name.isEmpty ? 'this mirror' : entry.name;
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
          'Finished looking for paired mirrors on this network. '
          'Use Bluetooth to pair a new one.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pairing = widget.pairWith;
    final known = widget.devices.devices.where((d) => !d.removed && d.id != null);
    return Scaffold(
      appBar: AppBar(
        title: Text(pairing == null ? 'Add device' : 'Connect Bluetooth'),
        actions: [IconButton(tooltip: 'Pairing help', icon: const Icon(Icons.help_outline),
            onPressed: () => showOwnerPairingHelp(context))],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text('Nearby', style: theme.textTheme.titleMedium),
              ),
              TextButton.icon(
                onPressed: _scanning || _adding ? null : () => unawaited(_scan()),
                icon: _scanning
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.bluetooth_searching),
                label: Text(_scanning ? 'Scanning…' : 'Scan'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_addingBle)
            Semantics(
              liveRegion: true,
              child: const Text('Watch the mirror. When it shows BT PIN, open the '
                  'Bluetooth pairing notification on your phone if Android '
                  'has not opened a dialog. Enter CHECK here afterward.'),
            ),
          if (_error != null) ...<Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(Icons.error_outline,
                    size: 18, color: theme.colorScheme.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_error!, style: theme.textTheme.bodySmall),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
          if (_nearby.isEmpty)
            Text(
              'No Bluetooth devices yet. Tap Scan with the mirror powered on '
              'and in range.',
              style: theme.textTheme.bodySmall,
            )
          else
            for (final entry in _nearby)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.bluetooth),
                title: Text(entry.name.isEmpty
                    ? entry.device.remoteId.str
                    : entry.name),
                subtitle:
                    Text('${entry.device.remoteId.str} · ${entry.rssi} dBm'),
                enabled: !_adding,
                onTap: () => unawaited(_pick(entry)),
              ),
          if (pairing != null)
            Text('Select the Bluetooth radio for ${pairing.displayName}. '
                'The mirror must prove its identity before this record changes.')
          else ...<Widget>[
            const Divider(height: 32),
            Text('On this network', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              'An address alone cannot unlock a mirror. Choose a saved mirror '
              'to verify its address with its owner credentials, or remember '
              'a new address and pair over Bluetooth before using it.',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            if (known.isNotEmpty)
              DropdownButtonFormField<String>(
                initialValue: _addressOwnerId,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Mirror for this address'),
                items: [
                  const DropdownMenuItem<String>(value: null, child: Text('New address only')),
                  for (final d in known)
                    DropdownMenuItem(value: d.id,
                      child: Text('${d.displayName} · ${d.id}', overflow: TextOverflow.ellipsis)),
                ],
                onChanged: _adding ? null : (id) => setState(() => _addressOwnerId = id),
              ),
            TextField(
              controller: _host,
              autocorrect: false,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Address', hintText: '192.168.1.50',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => unawaited(_addManual()),
            ),
            const SizedBox(height: 12),
            // A Wrap, not a Row: two labelled buttons do not fit a phone at
            // large text scale, and an overflow stripe is not a layout.
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.icon(
                  onPressed: _adding ? null : () => unawaited(_addManual()),
                  icon: const Icon(Icons.add),
                  label: const Text('Add address'),
                ),
                OutlinedButton.icon(
                  onPressed:
                      _searching ? null : () => unawaited(_searchNetwork()),
                  icon: _searching
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.wifi_find),
                  label: const Text('Find paired mirrors'),
                ),
              ],
            ),
            if (_note != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(_note!, style: theme.textTheme.bodySmall),
            ],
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
