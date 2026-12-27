// Framing one picture for a panel and sending it to the mirror.
//
// A mirror stores one still picture as raw pre-gamma RGB888 and renders it
// itself, so this screen is a composer rather than a file dropper: the chosen
// image is fitted to the panel's exact pixel grid here, shown at a whole-pixel
// zoom so the user can see what the panel will show, and only then sent over
// Wi-Fi. Nothing is written to the device until the user presses Display —
// choosing, re-framing and switching Fit/Fill are all local work.
//
// The phone preview is the app's own composition. The mirror preview comes
// only from the mirror itself. Nothing local is ever stored on the record,
// so a tile can never show a picture the mirror has not received.

import 'dart:async';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../services/mirror_devices.dart';
import '../services/mirror_display.dart';
import '../services/picture_encoder.dart';
import 'device_preview.dart';
import 'firmware_prompt.dart';
import 'picture_crop_screen.dart';

/// Picks one picture file, or null when the user cancelled.
///
/// A seam for tests: the app always opens the platform picker.
typedef PictureChooser = Future<XFile?> Function();

/// Composes [encoded] into panel-sized pre-gamma RGB888. The default is
/// [encodePicture]; tests replace it to control timing and pixels.
typedef PictureRenderer = Future<Uint8List> Function(
  Uint8List encoded, {
  required int width,
  required int height,
  required PictureFit fit,
  Rect? crop,
});

/// Asks whether this phone can securely reach the selected mirror, offering to
/// retry. The default is [ensureMirrorReachable].
typedef PictureReachability = Future<bool> Function(
  BuildContext context,
  MirrorDevice device,
);

/// PNG and JPEG only: the mirror has no decoder, so the app must decode the
/// file itself, and these are the two formats the codec handles.
const XTypeGroup _pictureTypes = XTypeGroup(
  label: 'Pictures',
  extensions: <String>['png', 'jpg', 'jpeg'],
  mimeTypes: <String>['image/png', 'image/jpeg'],
  uniformTypeIdentifiers: <String>['public.png', 'public.jpeg'],
);

/// Opens the platform picker for one picture. Cancel returns null.
Future<XFile?> openPictureFile() =>
    openFile(acceptedTypeGroups: <XTypeGroup>[_pictureTypes]);

/// The composed bytes as the shared pixel-exact preview's input.
///
/// The pixels are the app's own pre-gamma RGB for the target panel, so the
/// remaining fields only fill the shape: [FramePreview] draws the RGB exactly
/// as given and reads none of them.
MirrorFrame framingPreviewFrame(Uint8List rgb, int width, int height) =>
    MirrorFrame(
      width: width,
      height: height,
      sequence: 0,
      brightness: 255,
      mode: DisplayMode.picture,
      flip180: false,
      rgb: rgb,
    );

/// The largest whole-pixel zoom the framing preview uses, in logical pixels.
const double framingPreviewMaxExtent = 192;

/// The zoom factor for a [width]×[height] panel.
///
/// Whole multiples only: a 64-wide panel is drawn 64, 128 or 192 logical
/// pixels wide, never smeared into 137, so every panel pixel stays a crisp
/// square the user can count.
int framingPreviewScale(
  int width,
  int height, {
  double maxExtent = framingPreviewMaxExtent,
}) {
  final longest = width > height ? width : height;
  if (longest <= 0) return 1;
  final scale = maxExtent ~/ longest;
  return scale < 1 ? 1 : scale;
}

/// What the mirror's answer to an upload means, in one sentence.
///
/// A game overrides the saved display while it runs, so a committed picture
/// behind a running game is *saved*, not showing: saying "now showing" there
/// would claim the panel switched when it did not.
String pictureOutcomeMessage(String name, DisplayResult result) {
  if (result.mode == DisplayMode.games) {
    return 'Picture saved; it will appear when the game ends.';
  }
  if (result.baseMode == DisplayMode.picture) {
    return 'Picture saved and now showing on $name.';
  }
  return 'Picture saved. Choose Picture display to show it on the panel.';
}

/// Compose one picture for a mirror's panel and send it.
///
/// The record is captured once, and every send goes to it: opening the picture
/// screen for one mirror and then selecting another in the dashboard must
/// never redirect an in-flight upload to the replacement.
class PictureScreen extends StatefulWidget {
  const PictureScreen({
    super.key,
    required this.devices,
    required this.device,
    this.chooser,
    this.renderer,
    this.reachability,
  });

  /// The registry that owns [device]; every write goes through it.
  final MirrorDevices devices;

  /// The mirror this screen frames for.
  final MirrorDevice device;

  /// Test seams; null uses the platform picker, the real encoder and the
  /// real reachability prompt.
  final PictureChooser? chooser;
  final PictureRenderer? renderer;
  final PictureReachability? reachability;

  @override
  State<PictureScreen> createState() => _PictureScreenState();
}

enum _SendStep { checking, sending }

class _PictureScreenState extends State<PictureScreen> {
  /// The chosen file's original bytes. Every re-frame starts here rather than
  /// from a previous scaling, which would compound resampling artefacts.
  Uint8List? _source;
  String? _sourceName;

  PictureFit _fit = PictureFit.fit;
  Rect? _crop;
  bool _cropping = false;

  /// The composed RGB888 and the geometry it was composed for. Kept together
  /// so a send can prove the bytes match the panel they were framed for.
  Uint8List? _prepared;
  int _preparedWidth = 0;
  int _preparedHeight = 0;

  /// Cached so [FramePreview] sees the same frame object across rebuilds and
  /// does not re-decode it on every poll tick.
  MirrorFrame? _framingFrame;

  /// Bumped for every composition round: a decode that finishes after a newer
  /// selection must not draw over the framing the user is looking at.
  int _generation = 0;

  bool _preparing = false;
  _SendStep? _sendStep;
  bool get _sending => _sendStep != null;
  String? _error;
  String? _notice;

  static const _wifiHelp =
      'Connect this phone and the mirror to the same Wi-Fi to send pictures.';
  static const _screenSizeHelp =
      'The mirror’s screen size isn’t available. Go back to the mirror’s '
      'page and try again.';

  @override
  void dispose() {
    // A late decode has nothing to update once this screen is gone.
    _generation++;
    super.dispose();
  }

  // ------------------------------------------------------------- choosing

  /// Opens the picker and composes the chosen file.
  ///
  /// Cancel is a no-op, and a file this build cannot read leaves the previous
  /// selection and framing exactly as they were.
  Future<void> _choose() async {
    if (_sending) return;
    final XFile? file;
    try {
      file = await (widget.chooser ?? openPictureFile)();
    } on Object {
      if (mounted) _showError('Couldn’t open the picture picker. Try again.');
      return;
    }
    if (file == null) return; // the user cancelled: nothing changed

    // The length is read before the bytes so an oversized file is refused
    // without pulling it into memory.
    final Uint8List bytes;
    try {
      validatePictureFileSize(await file.length());
      bytes = await file.readAsBytes();
    } on PictureEncodeException {
      if (mounted) {
        _showError(
          'That picture is too large. Choose one up to '
          '${pictureMaxFileBytes >> 20} MB.',
        );
      }
      return;
    } on Object {
      if (mounted) _showError('Couldn’t read that picture. Try another.');
      return;
    }
    if (!mounted) return;
    if (bytes.isEmpty) {
      _showError('That file is empty. Choose another picture.');
      return;
    }
    if (!pictureGeometrySupported(widget.device.width, widget.device.height)) {
      _showError(_screenSizeHelp);
      return;
    }
    await _compose(
      bytes,
      name: _label(file),
      width: widget.device.width,
      height: widget.device.height,
    );
  }

  void _showError(String message) => setState(() {
        _notice = null;
        _error = message;
      });

  /// The name to show for a chosen file. A document URI or an in-memory file
  /// need not carry one, so the path is the fallback and nothing is invented.
  String _label(XFile file) {
    final name = file.name;
    if (name.isNotEmpty) return name;
    final path = file.path;
    if (path.isEmpty) return 'Selected picture';
    final cut = path.lastIndexOf(RegExp(r'[/\\]'));
    return cut == -1 ? path : path.substring(cut + 1);
  }

  // ------------------------------------------------------------ composing

  /// Re-composes the current source for the panel's current geometry.
  ///
  /// Called when Fit/Fill changes and when the panel turned out to have
  /// changed shape: both regenerate from the original file, never from a
  /// previously scaled copy.
  Future<void> _reframe() async {
    final source = _source;
    if (source == null) return;
    final width = widget.device.width;
    final height = widget.device.height;
    if (!pictureGeometrySupported(width, height)) {
      _showError(_screenSizeHelp);
      return;
    }
    await _compose(source, width: width, height: height, crop: _crop);
  }

  Future<void> _compose(
    Uint8List source, {
    String? name,
    required int width,
    required int height,
    Rect? crop,
  }) async {
    final generation = ++_generation;
    setState(() {
      _preparing = true;
      _error = null;
      _notice = null;
    });
    final expected = width * height * 3;
    try {
      final rgb = await (widget.renderer ?? encodePicture)(
        source,
        width: width,
        height: height,
        fit: _fit,
        crop: crop,
      );
      if (!mounted || generation != _generation) return;
      if (rgb.length != expected) {
        setState(() {
          _preparing = false;
          _error = _composeError(null, choosing: name != null);
        });
        return;
      }
      setState(() {
        _source = source;
        if (name != null) _sourceName = name;
        _crop = crop;
        _prepared = rgb;
        _preparedWidth = width;
        _preparedHeight = height;
        _framingFrame = framingPreviewFrame(rgb, width, height);
        _preparing = false;
      });
    } on Object catch (e) {
      if (!mounted || generation != _generation) return;
      // The previous framing stays: a file this build cannot read is not a
      // reason to lose a picture that already works.
      setState(() {
        _preparing = false;
        _error = _composeError(e, choosing: name != null);
      });
    }
  }

  String _composeError(Object? error, {bool choosing = false}) {
    final problem = error is PictureEncodeException
        ? error.message
        : 'Couldn’t prepare that picture.';
    if (choosing && _source != null) {
      return '$problem Your previous picture is still selected.';
    }
    return choosing ? '$problem Try another picture.' : '$problem Try again.';
  }

  void _setFit(PictureFit fit) {
    if (_fit == fit || _sending) return;
    setState(() => _fit = fit);
    if (_source != null) unawaited(_reframe());
  }

  Future<void> _editCrop() async {
    final source = _source;
    if (source == null || _sending || _preparing || _cropping) return;
    setState(() => _cropping = true);
    try {
      final image = await decodePicture(source);
      try {
        if (!mounted) return;
        final route = MaterialPageRoute<Rect>(
          builder: (_) => PictureCropScreen(
            image: image,
            panelWidth: widget.device.width,
            panelHeight: widget.device.height,
            initialCrop: _crop,
          ),
        );
        final crop = await Navigator.of(context).push<Rect>(route);
        await route.completed;
        if (!mounted || crop == null) return;
        await _compose(
          source,
          width: widget.device.width,
          height: widget.device.height,
          crop: crop,
        );
      } finally {
        image.dispose();
      }
    } on Object catch (e) {
      if (mounted) _showError(_composeError(e));
    } finally {
      if (mounted) setState(() => _cropping = false);
    }
  }

  // -------------------------------------------------------------- sending

  /// Re-reads the device, then sends the prepared bytes.
  ///
  /// The bytes were framed for a panel size, so both the reachability of the
  /// endpoint and the panel's current geometry are established first. A mirror
  /// that changed shape is re-framed for the new geometry and needs a second
  /// press: uploading bytes cropped to a size it no longer has would be a
  /// silent edit of the user's picture.
  Future<void> _display() async {
    final device = widget.device;
    final prepared = _prepared;
    if (prepared == null || _sending || _preparing) return;
    final preparedWidth = _preparedWidth;
    final preparedHeight = _preparedHeight;
    final endpoint = device.endpoint;
    if (endpoint == null) {
      _showError(_wifiHelp);
      return;
    }
    setState(() {
      _sendStep = _SendStep.checking;
      _error = null;
      _notice = null;
    });
    try {
      // Megabytes travel over Wi-Fi, and Bluetooth and Wi-Fi are separate
      // paths, so this is checked before anything is sent.
      final reachable = await (widget.reachability ?? ensureMirrorReachable)(
          context, device);
      if (!mounted) return;
      if (!reachable) {
        setState(() => _sendStep = null);
        return;
      }
      await widget.devices.refresh(device, includeFrame: false);
      if (!mounted) return;
      if (device.removed) {
        // The record was folded into another one while this screen was open:
        // it is no longer a target, so nothing is sent from here.
        setState(() {
          _sendStep = null;
          _error = 'Nothing was sent. Find your mirror in the mirror list '
              'and open it again.';
        });
        return;
      }
      if (!device.lanReachable) {
        setState(() {
          _sendStep = null;
          _error = 'Nothing was sent. Check that the mirror is on and '
              'connected to the same Wi-Fi, then try again.';
        });
        return;
      }
      final width = device.width;
      final height = device.height;
      if (width != preparedWidth || height != preparedHeight) {
        // The bytes are framed for a panel the mirror no longer has: re-frame
        // rather than let it crop them blindly, and ask for another press.
        await _reframeAfterPanelChange();
        return;
      }
      setState(() => _sendStep = _SendStep.sending);
      final result = await widget.devices.uploadPicture(
        device,
        prepared,
        width: preparedWidth,
        height: preparedHeight,
      );
      if (!mounted) return;
      setState(() {
        _sendStep = null;
        _notice = pictureOutcomeMessage(device.displayName, result);
      });
    } on Object catch (e) {
      if (!mounted) return;
      final width = device.width;
      final height = device.height;
      final panelChanged = width != preparedWidth || height != preparedHeight;
      if (panelChanged ||
          (e is MirrorRegistryException && e.statusCode == 409)) {
        // Read the panel back first: a refusal is the device saying its size
        // is not the one these bytes were framed for, so the size to re-frame
        // for is whatever it reports now, not what this screen last saw.
        await widget.devices.refresh(device, includeFrame: false);
        if (!mounted) return;
        await _reframeAfterPanelChange();
        return;
      }
      // An HTTP status means the mirror answered and refused; the registry's
      // own "no address" refusal means nothing was ever sent. Both are
      // certain. Anything else — no answer, a timeout, a socket that died
      // mid-body — leaves the upload's fate unknown: the device may have
      // committed and lost the reply, so this screen says what is true of both
      // outcomes and reads the device back instead of guessing.
      final needsWifi = e is MirrorRegistryException &&
          e.message == MirrorDevices.uploadNeedsWifiMessage;
      final certain =
          needsWifi || (e is MirrorRegistryException && e.statusCode != null);
      setState(() {
        _sendStep = null;
        _error = needsWifi
            ? _wifiHelp
            : certain
                ? 'The mirror didn’t accept the picture. Try again.'
                : 'Couldn’t tell if the picture reached the mirror. '
                    'Check the mirror before trying again.';
      });
      if (!certain) {
        unawaited(widget.devices.refresh(device, includeFrame: true));
      }
    }
  }

  /// Handles a panel that turned out not to be the size the prepared bytes
  /// were framed for: regenerates the framing from the original file and asks
  /// for another press. Nothing is sent until the user has looked at it.
  ///
  /// A geometry this build cannot frame for leaves the error from [_reframe]
  /// in place instead of the "press again" notice, because there is nothing
  /// to send.
  Future<void> _reframeAfterPanelChange() async {
    setState(() => _sendStep = null);
    await _reframe();
    if (!mounted || _error != null) return;
    setState(
      () => _notice = 'The mirror’s screen size changed. Check the new phone '
          'preview, then tap Show on mirror again.',
    );
  }

  // --------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final device = widget.device;
    return PopScope<Object?>(
      // A bounded upload is already committed to the device; leaving mid
      // request would leave the user with no answer at all.
      canPop: !_sending,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || !_sending) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('The picture is still being sent.'),
            duration: Duration(seconds: 2),
          ),
        );
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('Show a picture')),
        body: ListenableBuilder(
          listenable: device,
          builder: (context, _) => SafeArea(
            child: LayoutBuilder(builder: (context, constraints) {
              final hasPicture = _source != null;
              final textTheme = Theme.of(context).textTheme;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 640),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              Text(device.displayName,
                                  style: textTheme.titleLarge),
                              const SizedBox(height: 12),
                              _chooser(context, device, hasPicture),
                              if (!hasPicture) ...<Widget>[
                                ..._guidance(context, device),
                                ..._feedback(),
                              ] else ...<Widget>[
                                const SizedBox(height: 8),
                                Text(_sourceName ?? 'Selected picture'),
                                const SizedBox(height: 16),
                                _framingControls(context),
                                const SizedBox(height: 16),
                                _framingPreview(context),
                              ],
                              const Divider(height: 32),
                              _actualPreview(context, device),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (hasPicture) ...<Widget>[
                    const Divider(height: 1),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: constraints.maxHeight * .45,
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 640),
                            child: SizedBox(
                              width: double.infinity,
                              child: _sendControls(context, device),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              );
            }),
          ),
        ),
      ),
    );
  }

  Widget _chooser(BuildContext context, MirrorDevice device, bool hasPicture) {
    final supported = device.supportsDisplay &&
        pictureGeometrySupported(device.width, device.height);
    final VoidCallback? choose = !_sending && !_cropping ? _choose : null;
    const key = ValueKey<String>('picture-choose');
    const icon = Icon(Icons.image_outlined);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (hasPicture)
          OutlinedButton.icon(
            key: key,
            onPressed: supported ? choose : null,
            icon: icon,
            label: const Text('Choose another picture'),
          )
        else if (supported) ...<Widget>[
          const Text('Pick a picture to show on this mirror.'),
          const SizedBox(height: 8),
          FilledButton.icon(
            key: key,
            onPressed: choose,
            icon: icon,
            label: const Text('Choose picture'),
          ),
          const SizedBox(height: 4),
          Text(
            'Still PNG or JPEG, up to ${pictureMaxFileBytes >> 20} MB.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
        if (_preparing)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
              liveRegion: true,
              child: const Text(
                'Preparing picture…',
                key: ValueKey<String>('picture-preparing'),
              ),
            ),
          ),
      ],
    );
  }

  Widget _framingControls(BuildContext context) {
    final enabled = !_sending && !_preparing && !_cropping;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('Frame your picture',
            style: Theme.of(context).textTheme.titleMedium),
        Wrap(
          spacing: 8,
          children: <Widget>[
            ChoiceChip(
              label: const Text('Fit'),
              selected: _fit == PictureFit.fit,
              onSelected: enabled ? (_) => _setFit(PictureFit.fit) : null,
            ),
            ChoiceChip(
              label: const Text('Fill'),
              selected: _fit == PictureFit.fill,
              onSelected: enabled ? (_) => _setFit(PictureFit.fill) : null,
            ),
          ],
        ),
        Text(
          _crop == null
              ? 'Fit shows the whole picture and may leave black borders.'
              : 'Fit shows the whole crop and may leave black borders.',
        ),
        const Text('Fill covers the screen and may cut off the edges.'),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const ValueKey<String>('picture-crop'),
          onPressed: enabled ? _editCrop : null,
          icon: const Icon(Icons.crop),
          label: Text(_cropping ? 'Opening…' : 'Crop or zoom'),
        ),
      ],
    );
  }

  Widget _framingPreview(BuildContext context) {
    final frame = _framingFrame!;
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('Phone preview', style: textTheme.titleMedium),
        const Text(
          'Check the framing here. Colors may look different on the mirror.',
        ),
        const SizedBox(height: 8),
        KeyedSubtree(
          key: const ValueKey<String>('picture-framing'),
          child: FramePreview(
            frame: frame,
            height: (frame.height *
                    framingPreviewScale(frame.width, frame.height))
                .clamp(64, 160)
                .toDouble(),
            semanticLabel: 'Picture as framed on this phone',
          ),
        ),
      ],
    );
  }

  Widget _actualPreview(BuildContext context, MirrorDevice device) {
    final textTheme = Theme.of(context).textTheme;
    final at = device.frameAt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('Mirror display', style: textTheme.titleMedium),
        Text(
          device.frame == null
              ? 'No preview received from the mirror yet.'
              : at == null
                  ? 'Last view received from the mirror.'
                  : 'Last seen ${relativeTime(at)}',
          style: textTheme.bodySmall,
        ),
        const SizedBox(height: 4),
        // Only the frame received from the mirror, never the phone preview.
        DevicePreview(
          device: device,
          height: 64,
          semanticLabel: device.frame == null
              ? null
              : 'Last display received from ${device.displayName}',
        ),
      ],
    );
  }

  Widget _sendControls(BuildContext context, MirrorDevice device) {
    final style = Theme.of(context).textTheme.bodySmall;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (_sending) ...<Widget>[
          Semantics(
            liveRegion: true,
            child: Text(
              _sendStep == _SendStep.checking
                  ? 'Checking ${device.displayName}…'
                  : 'Sending picture to ${device.displayName}…',
              key: const ValueKey<String>('picture-sending'),
            ),
          ),
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
          const SizedBox(height: 8),
          Text('Keep this screen open.', style: style),
        ] else ...<Widget>[
          FilledButton(
            key: const ValueKey<String>('picture-display'),
            onPressed: _canSend(device) ? _display : null,
            child: const Text('Show on mirror'),
          ),
          ..._feedback(),
          if (_geometryChanged(device))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'The mirror’s screen size changed. The preview will update '
                'before anything is sent.',
                key: const ValueKey<String>('picture-geometry-change'),
                style: style,
              ),
            ),
          if (device.gamesRunning)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'A game is running. Your picture will show when it ends.',
                key: const ValueKey<String>('picture-game-running'),
                style: style,
              ),
            ),
          ..._guidance(context, device),
        ],
      ],
    );
  }

  List<Widget> _feedback() => <Widget>[
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _Note(
              key: const ValueKey<String>('picture-error'),
              icon: Icons.error_outline,
              text: _error!,
              isError: true,
            ),
          ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _Note(
              key: const ValueKey<String>('picture-notice'),
              icon: Icons.check_circle_outline,
              text: _notice!,
            ),
          ),
      ];

  List<Widget> _guidance(BuildContext context, MirrorDevice device) {
    final style = Theme.of(context).textTheme.bodySmall;
    return <Widget>[
      if (!device.supportsDisplay)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'Update the mirror from its device page to show pictures.',
            key: const ValueKey<String>('picture-unsupported'),
            style: style,
          ),
        )
      else if (!pictureGeometrySupported(device.width, device.height))
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(_screenSizeHelp, style: style),
        ),
      if (device.endpoint == null || !device.lanReachable)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            device.endpoint == null
                ? _wifiHelp
                : 'The mirror isn’t responding. Make sure it’s on and '
                    'connected to the same Wi-Fi as this phone.',
            key: ValueKey<String>(
              device.endpoint == null
                  ? 'picture-needs-wifi'
                  : 'picture-unreachable',
            ),
            style: style,
          ),
        ),
    ];
  }

  bool _canSend(MirrorDevice device) =>
      _prepared != null &&
      !_preparing &&
      !_cropping &&
      !_sending &&
      !device.uploading &&
      device.supportsDisplay &&
      device.endpoint != null &&
      device.lanReachable;

  bool _geometryChanged(MirrorDevice device) =>
      _prepared != null &&
      pictureGeometrySupported(device.width, device.height) &&
      (device.width != _preparedWidth || device.height != _preparedHeight);
}

/// An outcome or problem, inline rather than in a transient snack bar:
/// an upload that could or could not be confirmed is worth reading twice.
class _Note extends StatelessWidget {
  const _Note({
    super.key,
    required this.icon,
    required this.text,
    this.isError = false,
  });

  final IconData icon;
  final String text;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isError ? scheme.errorContainer : scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(icon, size: 18, color: isError ? scheme.onErrorContainer : null),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                  color: isError ? scheme.onErrorContainer : null,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
