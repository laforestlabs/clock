// The guided Wi-Fi pick: search, choose a network (or type one manually), and
// enter a password. The Mirror dialog and setup wizard own the push/await flow.

import 'package:flutter/material.dart';

import '../services/mirror_ble.dart';
import '../services/mirror_wifi.dart';
import '../services/mirror_wifi_status.dart';

class WifiSetupForm extends StatefulWidget {
  const WifiSetupForm({
    super.key,
    required this.scan,
    required this.onDraft,
    this.enabled = true,
  });

  /// The device scan: normally [BleSession.scanWifi], injectable for previews
  /// and tests.
  final Future<List<BleWifiNetwork>> Function() scan;

  /// Called with the current draft on every change, and null when the draft
  /// cannot be submitted yet (no network selected or a search is running).
  final ValueChanged<WifiConfig?> onDraft;

  final bool enabled;

  @override
  State<WifiSetupForm> createState() => _WifiSetupFormState();
}

class _WifiSetupFormState extends State<WifiSetupForm> {
  bool _scanning = false;
  bool _scanFailed = false;
  List<BleWifiNetwork> _networks = const <BleWifiNetwork>[];
  String? _selected;
  WifiSecurity _security = WifiSecurity.secured;
  bool _manual = false;
  bool _showPassword = false;
  final _networkName = TextEditingController();
  final _password = TextEditingController();

  @override
  void initState() {
    super.initState();
    _scan();
  }

  @override
  void dispose() {
    _networkName.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    if (_scanning || !widget.enabled) return;
    setState(() {
      _scanning = true;
      _scanFailed = false;
    });
    // Keep the draft in the form, but don't send it while the mirror is
    // searching. The initial search has no draft and needs no notification.
    if (_networkName.text.trim().isNotEmpty) _emitDraft();
    try {
      final nets = await widget.scan();
      if (!mounted) return;
      _networks = nets;
      for (final net in nets) {
        if (net.ssid != _selected) continue;
        _security = net.security;
        break;
      }
    } catch (_) {
      if (!mounted) return;
      _scanFailed = true;
    }
    setState(() => _scanning = false);
    if (_networkName.text.trim().isNotEmpty) _emitDraft();
  }

  void _emitDraft() {
    final name = _networkName.text.trim();
    widget.onDraft(_scanning || name.isEmpty
        ? null
        : WifiConfig(ssid: name, pass: _password.text));
  }

  void _pick(BleWifiNetwork net) {
    if (_selected == net.ssid) return;
    setState(() {
      _selected = net.ssid;
      _security = net.security;
      _manual = false;
      _showPassword = false;
      _networkName.text = net.ssid;
      _password.clear();
    });
    _emitDraft();
  }

  void _pickManual() {
    setState(() {
      _selected = null;
      _security = WifiSecurity.secured;
      _manual = true;
      _showPassword = false;
      _networkName.clear();
      _password.clear();
    });
    _emitDraft();
  }

  @override
  Widget build(BuildContext context) {
    final hasNetwork = _manual || _selected != null;
    final theme = Theme.of(context);
    final status = _scanning
        ? 'Looking for Wi-Fi networks…'
        : _scanFailed
            ? 'Couldn’t look for Wi-Fi networks. Search again or enter the name.'
            : _networks.isEmpty
                ? 'No Wi-Fi networks found. Search again or enter the name.'
                : null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (status != null)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  if (_scanning) ...[
                    const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(child: Text(status)),
                ],
              ),
            ),
          ),
        if (_networks.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: ListView(
              primary: false,
              shrinkWrap: true,
              children: <Widget>[
                for (final net in _networks)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(net.ssid),
                    leading: Icon(net.security == WifiSecurity.open
                        ? Icons.wifi
                        : Icons.wifi_lock),
                    subtitle: net.security == WifiSecurity.unsupported
                        ? const Text('May not work with this mirror')
                        : null,
                    selected: _selected == net.ssid,
                    trailing: _selected == net.ssid
                        ? const Icon(Icons.check)
                        : null,
                    onTap: widget.enabled ? () => _pick(net) : null,
                  ),
              ],
            ),
          ),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: widget.enabled && !_scanning ? _scan : null,
              child: const Text('Search again'),
            ),
            if (!_manual)
              TextButton(
                onPressed: widget.enabled ? _pickManual : null,
                child: const Text('Enter network name'),
              ),
          ],
        ),
        if (hasNetwork) ...[
          const SizedBox(height: 8),
          if (_manual)
            TextField(
              controller: _networkName,
              enabled: widget.enabled,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.next,
              maxLength: 31,
              onChanged: (_) => _emitDraft(),
              decoration: const InputDecoration(
                labelText: 'Network name',
                counterText: '',
              ),
            )
          else
            Text('Network: $_selected', style: theme.textTheme.titleSmall),
          const SizedBox(height: 12),
          TextField(
            controller: _password,
            enabled: widget.enabled,
            maxLength: 63,
            obscureText: !_showPassword,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            onChanged: (_) => _emitDraft(),
            decoration: InputDecoration(
              labelText: 'Password',
              counterText: '',
              // Keep the field available even when scan metadata says open.
              helperText: _security == WifiSecurity.open
                  ? 'No password needed'
                  : _manual
                      ? 'Leave blank if the network has no password'
                      : null,
              helperMaxLines: 3,
              suffixIcon: IconButton(
                tooltip: _showPassword ? 'Hide password' : 'Show password',
                icon: Icon(_showPassword
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined),
                onPressed: widget.enabled
                    ? () => setState(() => _showPassword = !_showPassword)
                    : null,
              ),
            ),
          ),
          if (_security == WifiSecurity.unsupported)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'This network uses a type of security the mirror may not '
                'support. Try another network if it won’t connect.',
                style: theme.textTheme.bodySmall,
              ),
            ),
        ],
      ],
    );
  }
}
