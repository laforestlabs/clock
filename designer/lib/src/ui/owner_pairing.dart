import 'dart:async';

import 'package:flutter/material.dart';

import '../services/mirror_owner.dart' show mirrorPairingWindow;

/// These dialogs belong to the explicit scan selection, not the registry. A
/// reconnect or background poll has no UI capability to enroll a phone.
Future<bool> confirmOwnerPairing(BuildContext context, String name) async =>
    await showDialog<bool>(
      context: context,
      useRootNavigator: true,
      builder: (dialog) => AlertDialog(
        title: Text('Pair with $name?'),
        scrollable: true,
        content: const Text('Stand by the running mirror. Hold BOOT for 3 seconds, '
            'then release. When the panel says PAIR, tap Continue.\n\n'
            'When the mirror shows BT PIN, enter it in Android. If no dialog '
            'appears, swipe down and tap the Bluetooth pairing notification. '
            'Then enter the separate CHECK in this app. Neither code is '
            'needed again for a verified connection.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Continue')),
        ],
      ),
    ) == true;

Future<void> showOwnerPairingHelp(BuildContext context) => showDialog<void>(
  context: context,
  useRootNavigator: true,
  builder: (dialog) => AlertDialog(
    title: const Text('Pairing help'),
    scrollable: true,
    content: const Text('Pair this phone or a second owner phone\n'
        'After the mirror has started, hold BOOT for 3 seconds and release. '
        'The pairing window lasts up to 90 seconds. In Add device, scan and '
        'select the nearby mirror. Enter its BT PIN in Android; if no dialog '
        'appears, open the Bluetooth pairing notification. Then enter CHECK '
        'in this app. If Android times out, start with a fresh BOOT hold. '
        'Each owner has full control.\n\n'
        'On Android 11 and earlier, allow Location and turn on Location '
        'Services for Bluetooth scanning. The scan does not read your '
        'coordinates.\n\n'
        'Reconnect\n'
        'Keep Bluetooth on and tap Reconnect. If CHECK was cancelled or '
        'expired, hold BOOT for 3 seconds, release, and select the mirror '
        'from a new scan. An intact bond needs no new Android PIN.\n\n'
        'Lost phone, missing bond or both owner slots full?\n'
        'To revoke ALL phones, hold BOOT for 10 seconds after startup and '
        'release. This keeps Wi-Fi, layouts and the saved picture. On each '
        'remaining phone, forget the old Bluetooth pairing in Android’s '
        'Connected devices settings. Hold BOOT for 3 seconds and release '
        'to pair each phone again, verifying the new CHECK. Do not replace '
        'changed credentials unless you deliberately reset or revoked this mirror.\n\n'
        'Forget this mirror in Device settings removes this app’s saved '
        'credentials and preview only. It does not revoke the other owner '
        'or remove Android’s own Bluetooth bond.\n\n'
        'Older firmware\n'
        'If secure pairing is unavailable, install current firmware over a '
        'trusted USB connection. Update only the application partition; '
        'do not erase flash or factory reset. Then scan again. There is '
        'no wireless setup or update fallback for unprotected firmware.'),
    actions: [TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Close'))],
  ),
);

Future<String?> askOwnerCheck(BuildContext context,
    {required bool replacing, Duration remaining = mirrorPairingWindow}) =>
    showDialog<String>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      builder: (_) => _PanelCheck(replacing: replacing, remaining: remaining),
    );

/// A local keypad avoids passing CHECK to an IME, autofill, clipboard, undo
/// history, route restoration, screen reader or the app-switcher preview.
/// Only the number of digits entered is drawn; there is no reveal button.
class _PanelCheck extends StatefulWidget {
  const _PanelCheck({required this.replacing, required this.remaining});
  final bool replacing;
  final Duration remaining;
  @override
  State<_PanelCheck> createState() => _PanelCheckState();
}

class _PanelCheckState extends State<_PanelCheck> with WidgetsBindingObserver {
  String _entry = '';
  late final Timer _expiry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _expiry = Timer(widget.remaining, _cancel);
  }

  void _cancel() {
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) route.navigator!.removeRoute(route);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) _cancel();
  }

  @override
  void dispose() {
    _entry = '';
    _expiry.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Widget _key(String digit) {
    if (digit.isEmpty) return const SizedBox.shrink();
    if (digit == 'delete') {
      return IconButton(
        tooltip: 'Delete last digit',
        onPressed: _entry.isEmpty
            ? null
            : () => setState(() => _entry = _entry.substring(0, _entry.length - 1)),
        icon: const Icon(Icons.backspace_outlined),
      );
    }
    return TextButton(
      onPressed: _entry.length == 6 ? null : () => setState(() => _entry += digit),
      child: Text(digit),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.replacing ? 'Replace owner credentials?' : 'Verify the panel CHECK'),
    scrollable: true,
    content: Column(mainAxisSize: MainAxisSize.min, children: [
      Text(widget.replacing
          ? 'The saved credentials differ. Cancel unless you deliberately reset '
            'or revoked this mirror. To replace them, enter the six digits '
            'under CHECK on its panel, not the Bluetooth PIN.'
          : 'Enter the six digits under CHECK, left to right, including any '
            'leading zeros. Do not use the Bluetooth PIN. If there is no '
            'CHECK, cancel and open a new pairing window.'),
      const SizedBox(height: 12),
      Semantics(liveRegion: true, label: '${_entry.length} of 6 digits entered',
          child: ExcludeSemantics(child: Text('${'●' * _entry.length}${'○' * (6 - _entry.length)}'))),
      for (final row in const [
        ['1', '2', '3'],
        ['4', '5', '6'],
        ['7', '8', '9'],
        ['', '0', 'delete'],
      ])
        Row(children: [for (final digit in row) Expanded(child: _key(digit))]),
    ]),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: _entry.length != 6 ? null : () => Navigator.pop(context, _entry),
          child: Text(widget.replacing ? 'Verify and replace' : 'Verify')),
    ],
  );
}
