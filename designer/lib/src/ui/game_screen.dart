// The game screen.
//
// Shows the game running on a simulated LED panel, driven by a ticker that
// steps the simulation every frame and renders the RGBA8888 bytes through the
// same paint path the layout preview uses: one emitter disc per lit cell with
// dead space between pixels, and the same veneer diffusion pass.
//
// The veneer and LED settings are shared with the designer through the
// DesignerController: changing them here changes the layout preview too, and
// vice versa. They are display-layer settings, not game state.
//
// Controls: the play surface is the same set of buttons whether the simulation
// runs here or on a connected mirror - movement under the left thumb, actions
// under the right, the local panel in the middle and nothing there in mirror
// mode. Pad presses and releases are dispatched on the edge they arrive on, so
// a tap that fits inside one frame still lands, and the ticker keeps feeding
// the full held state as recovery. Every control is owned by its sources - a
// pointer, a physical key, tilt, or a semantic activation - so two fingers (or
// a finger and a key) can hold the same control without one release cancelling
// the other.
//
// Keyboard: arrow keys / WASD drive the round's declared direction controls
// (Up/W, Down/S, Left/A, Right/D), Space is Shoot while a round is live and
// starts or replays one otherwise, P or Escape toggles pause. The preview is
// display-only: the pads are the only local input.
//
// Keyboard and pointer input belongs to whichever round the screen is feeding,
// local or mirror: the Focus around the play surface resolves key labels from
// that round's control metadata. An interruption - the app leaving the
// foreground, or the play surface losing keyboard focus - pauses a live round
// (and stops it on firmware that cannot pause), because a round nobody is
// holding must not keep running. Resuming is always an explicit request.
//
// Choosing and learning a game happen before it starts: the setup view states
// the selected game's goal, its actual controls, and which screen shows the
// game (the preview here, or the mirror's panel). The picker is a list of
// compact tiles - a small screenshot of the game's own panel and its name -
// because the goal sentence belongs to the selected game, not to every tile;
// stating it once beside the picker is what leaves room for the details and
// the mode on a phone. The start action is pinned under all of it and never
// scrolls: on a phone held sideways the setup is taller than the screen, and
// an action that has to be scrolled to looks unavailable. A window with the
// width for it - a phone in landscape, a tablet, a desktop window - puts the
// picker beside the details instead of above them. During play only Pause, Help
// and the controls are prominent; panel size, veneer/LED, tick count, latency
// live in a closed-by-default Display & diagnostics sheet, and Help and that
// sheet pause the round before they open. The round's actions - Resume,
// Restart, Choose game, and Play again once it is terminal - are on the screen
// it applies to; anything that would throw away a nonterminal round asks once
// first, and backing out of the screen uses the same question.
//
// Tilt is calibrated deliberately: a motion round calibrates before its first
// start, keeps that mapper (and its sensor subscription) across an ordinary
// pause, and rebuilds it for Recalibrate or after the app was suspended. While
// neutral samples are still pending the round does not start at all, and a
// sensor that fails leaves the manual pad in charge.
//
// The local preview always shows the newest frame the simulation produced, and
// only ever one decode is in flight. The simulation keeps its cadence while
// the decoder is busy - the frames it skips are never copied - and the panel
// catches up to the state the engine is in the moment the decoder frees, so a
// round that outruns its decoder shows where it is rather than where it was. A
// decoded frame belongs to the round that made it: a frame that lands after
// that round was replaced, paused, or thrown away is disposed instead of drawn
// over the round that took its place, and the picture on screen when a round
// is paused is the picture it is frozen on. A round whose frames cannot be
// produced at all says so, with the way back to setup, instead of going blank.

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:mirror_core_ffi/mirror_core_ffi.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../controller.dart';
import '../services/mirror_ble.dart';
import '../services/mirror_ble_game.dart';
import '../services/mirror_ble_status.dart';
import '../services/mirror_connection.dart';
import '../services/motion_control.dart';
import '../services/tilt_sensor.dart';

/// How the mirror game is controlled: the on-screen gamepad or phone tilt.
enum _InputMode { manual, motion }

/// How many phones a mirror round is started with, chosen at Start.
///
/// Only offered where this build's catalogue says the game takes a second
/// player; the default is two, because a two-phone round is the point of the
/// feature and the solo one is one tap away. A solo round is exactly what the
/// screen did before two phones were possible.
enum _PlayerMode {
  solo,
  two,
}

/// The actions behind the screen's overflow menu. They all apply to the round
/// on screen, so they are disabled when there is none.
enum _MenuAction { diagnostics, restart, choose }

/// Where the round on screen stands, local or mirror. This replaces the
/// overlapping booleans that used to track "running" and "mirror game over":
/// every play action and every asynchronous mirror transition reads one
/// value, so a stale reply can never flip two flags out of step.
///
/// Loading of the mirror's game catalogue is deliberately not part of this
/// enum: a catalogue that is still loading says nothing about the round.
enum _PlayPhase {
  /// Nothing is running. The local setup view, or the mirror's game picker.
  idle,

  /// `game start <id>` is in flight on the mirror.
  starting,

  /// A round is live and this screen is feeding it input.
  playing,

  /// The mirror is holding a round that has not started yet: this phone holds
  /// its first seat and the second one is still free. The panel shows the
  /// served board waiting for the second controller, and this screen sends no
  /// input until the round is actually running.
  waiting,

  /// A pause request is in flight (mirror rounds only).
  pausing,

  /// The round is frozen and every input is released: the mirror accepted
  /// `game pause`, or the local preview retained its engine without stepping
  /// it. The round itself is still there to be resumed.
  paused,

  /// A resume request is in flight (mirror rounds only).
  resuming,

  /// `game stop` is in flight on the mirror.
  stopping,

  /// The round reached its terminal state (game over, or a win).
  over,
}

/// One thing holding a control. Sources compare by identity, so a second
/// press from the same pointer, or a repeated key-down from the same physical
/// key, is not a new press and does not restart a hold.
sealed class _InputSource {
  const _InputSource();
}

/// A finger on a pad.
final class _PointerSource extends _InputSource {
  const _PointerSource(this.pointer);

  final int pointer;

  @override
  bool operator ==(Object other) =>
      other is _PointerSource && other.pointer == pointer;

  @override
  int get hashCode => Object.hash('pointer', pointer);
}

/// A physical key. Identified by the key, not the event, so its key-repeat
/// events keep holding the same control instead of pressing it again.
final class _KeySource extends _InputSource {
  const _KeySource(this.key);

  final LogicalKeyboardKey key;

  @override
  bool operator ==(Object other) => other is _KeySource && other.key == key;

  @override
  int get hashCode => Object.hash('key', key);
}

/// An accessibility activation of one pad: a discrete press, and for a
/// movement control a hold long enough to span a game tick.
final class _SemanticSource extends _InputSource {
  const _SemanticSource(this.control);

  final int control;

  @override
  bool operator ==(Object other) =>
      other is _SemanticSource && other.control == control;

  @override
  int get hashCode => Object.hash('semantic', control);
}

/// The name, goal and player-side descriptions used on either display.
class _GameCopy {
  const _GameCopy(this.name, {required this.goal, this.sides = const []});

  final String name;
  final String goal;

  /// What each player's half is called, by seat: seat N is `sides[N - 1]`.
  /// Empty for a game with a single seat, which has no second half to name.
  final List<String> sides;
}

/// How the phone is currently reading tilt, for a round that is steered by it.
enum _MotionPhase {
  /// Not reading tilt: manual mode, or no round being set up.
  off,

  /// Waiting for the player to hold the phone still: neutral is being
  /// established from the first samples, and no game starts until it is.
  calibrating,
}

/// One pad button's input code, wire label and keyboard hint.
class _PadSpec {
  const _PadSpec({
    required this.index,
    required this.wire,
    required this.hint,
  });

  final int index;
  final String wire;
  final String hint;

  /// Whether this pad is a movement direction rather than an action.
  bool get isDirection => _GameScreenState._directionWires.contains(wire);
}

/// The largest zoom that shows a [canvasWidth]x[canvasHeight] game inside a
/// [maxWidth]x[maxHeight] box, filling the tighter axis exactly. Never below 1,
/// so a game never gets shrunk past one screen pixel per cell.
double fitGameZoom({
  required double maxWidth,
  required double maxHeight,
  required int canvasWidth,
  required int canvasHeight,
}) {
  final zw = maxWidth / canvasWidth;
  final zh = maxHeight / canvasHeight;
  final zoom = zw < zh ? zw : zh;
  return zoom < 1 ? 1 : zoom;
}

/// A game running on a simulated panel.
class GameScreen extends StatefulWidget {
  const GameScreen({
    super.key,
    required this.controller,
    required this.connection,
    this.decodeFrame,
    this.simplified = false,
    this.requireDevice = false,
  }) : assert(requireDevice || controller != null);

  /// Shares veneer and LED settings with the layout designer. A device-only
  /// route still works when the native preview engine is unavailable.
  final DesignerController? controller;

  /// The app-scoped BLE link. While connected, this screen becomes a gamepad
  /// for the game the mirror runs on its panel; the simulation below is only
  /// for the not-connected case.
  final MirrorConnection connection;

  /// How a rendered frame becomes a panel image. The default - the engine's
  /// own decoder, which reads pixels off `dart:ui` - is what the app always
  /// uses; the seam exists so a regression can hold one decode open across a
  /// restart and show that a frame from the round that is gone never draws
  /// over the round that replaced it. The simulation itself is never
  /// replaced: the bytes handed here are the ones the native game rendered.
  final Future<ui.Image?> Function(GameEngine engine, Uint8List bytes)?
      decodeFrame;

  /// Trimmed surface, for the app's default view: tilt is how a round is
  /// steered and the pads are what a device without a working accelerometer
  /// falls back to, so there is no mode to choose, and the panel size, the
  /// display settings and the round's diagnostics stay in the developer
  /// workspace.
  final bool simplified;

  /// Whether this route is a device's own Games surface, which has no panel
  /// of its own to simulate on.
  ///
  /// The mirror runs a device game; this screen is only the gamepad. Without a
  /// Bluetooth link there is nothing to play, so the screen says so and offers
  /// to reconnect rather than starting the local simulation in the device's
  /// place - a local round on the phone would never reach the device and would
  /// be mistaken for it. A local simulator route leaves this false: there the
  /// panel on this screen *is* the display.
  final bool requireDevice;

  @override
  State<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends State<GameScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late Ticker _ticker;

  /// The gameplay focus: the node every key the round understands arrives on.
  /// Both the local and the mirror play surface sit inside it, so it is also
  /// how the screen notices that the player walked away from the controls.
  late FocusNode _gameplayFocus;
  GameEngine? _engine;
  ui.Image? _image;
  Uint8List? _frame;
  Duration _lastTime = Duration.zero;

  /// Why the local round cannot go on: a frame the engine would not render, a
  /// decode that failed, or a step the engine refused. Shown in place of the
  /// play surface with a way back to setup, so a round that breaks is never a
  /// permanently blank panel.
  String? _playError;

  /// The generation of the local session on screen. Every start, pause, stop
  /// and disposal bumps it, and a decode carries the generation it was begun
  /// in: a frame whose round has since been replaced, frozen, or thrown away
  /// is rejected and its image disposed rather than drawn. This is what keeps
  /// a pre-pause decode from landing on a resumed round, and a previous
  /// game's frame from flashing into the next one.
  int _localGeneration = 0;

  /// Whether a decode is in flight. Exactly one runs at a time - across
  /// restarts and stops too, since the old future keeps the slot until it
  /// resolves - so a round that outruns the decoder cannot pile up images.
  bool _decodeBusy = false;

  /// Whether a frame was wanted while the decode slot was busy. Set instead of
  /// copying another set of stale bytes, drained by rendering the state the
  /// engine is in when the slot frees: the panel catches up to the newest
  /// frame instead of replaying the ones nobody saw.
  bool _decodePending = false;

  // Panel sizes the game can run at, same set the hardware supports.
  static const _panelSizes = <_PanelPreset>[
    _PanelPreset('Mini (64x32)', 64, 32),
    _PanelPreset('Square (64x64)', 64, 64),
    _PanelPreset('Wide (128x64)', 128, 64),
    _PanelPreset('Large (128x128)', 128, 128),
  ];

  /// The reason a mirror gives when the round a command was about has already
  /// reached its terminal state (`game error game over`). A pause or resume
  /// refused with it means the session is finished, not that the command was
  /// rejected.
  static const String _gameOverReason = 'game over';

  /// The reason a mirror gives when a round cannot resume because it is short
  /// of a seat (`game error waiting`). That is a two-player round that lost a
  /// phone, not a rejected command: the round is still there, and it needs the
  /// other phone back before it can continue.
  static const String _gameWaitingReason = 'waiting';

  /// The lowest side a pad button may shrink to. A play surface that cannot
  /// give every button this much room is refused, not clipped.
  static const double _minPadSide = 48;

  /// The gap between the movement grid, the panel, and the action column, and
  /// between two buttons. Also the unit the shared button-size formula
  /// reserves its spacing in.
  static const double _padGap = 8;

  /// The width of axis readouts when there are no action buttons beside them.
  static const double _axisReadoutWidth = 96;

  /// The wire labels that mean movement. Everything else a round declares
  /// (Shoot today, any action tomorrow) is an action button.
  static const Set<String> _directionWires = <String>{
    'Up',
    'Down',
    'Left',
    'Right',
  };

  /// The labels that name the phone's two accelerometer axes on the wire. A
  /// control is tilt-driven when it is declared as an axis under one of these
  /// labels: the label says which way the phone is held, the type says it is
  /// positional rather than something to press.
  static const Set<String> _tiltLabels = <String>{'TiltX', 'TiltY'};

  /// Presentation for the supported catalogue. Mirror labels do not depend
  /// on the phone having a local copy of the native game library.
  static const Map<String, _GameCopy> _gameCopy = <String, _GameCopy>{
    'rally': _GameCopy(
      'Rally',
      goal: 'Move your paddle up and down. Get the ball past the computer.',
      // The two halves of the board, so a two-phone round can name the paddle
      // the player actually steers instead of leaving them to work it out.
      sides: <String>['left paddle (cyan)', 'right paddle (pink)'],
    ),
    'snake': _GameCopy(
      'Snake',
      goal: 'Eat the food and avoid the walls and your tail. '
          'You cannot reverse direction.',
    ),
    'probe': _GameCopy(
      'Probe',
      goal: 'The tilt visualiser: the red dot sits where the phone points. '
          'Move it with the buttons or with tilt.',
    ),
    'racer': _GameCopy(
      'Tilt Racer',
      goal: 'Tilt left and right to dodge traffic. Three crashes end the run.',
    ),
    'cave': _GameCopy(
      'Cave Flyer',
      goal:
          'Tilt forward and back to guide your ship through the cave. Avoid the walls.',
    ),
    'maze': _GameCopy(
      'Maze Collector',
      goal:
          'Tilt toward a passage to move. Collect three keys and reach the exit before time runs out.',
    ),
    'gallery': _GameCopy(
      'Target Gallery',
      goal:
          'Tilt to aim and hold Shoot to hit targets. Consecutive hits earn more points.',
    ),
  };

  /// The keys each control answers to, shown on its pad so the mapping is
  /// visible without opening anything.
  static const Map<String, String> _keyHints = <String, String>{
    'Up': 'Up / W',
    'Down': 'Down / S',
    'Left': 'Left / A',
    'Right': 'Right / D',
    'Shoot': 'Space',
  };

  int _sizeIndex = 0;

  int _seed = 1;

  /// Where the round on screen stands. Set by the local start/stop and by the
  /// mirror's start/stop/pause transitions; never by a superseded transition.
  _PlayPhase _phase = _PlayPhase.idle;

  /// The resolved held state of the round on screen, sized when a local game
  /// is opened or the mirror acknowledges a start. This is what the local
  /// engine is fed and what the mirror receives; it is rebuilt from [_sources]
  /// and [_axes] on every change rather than written directly by a handler, so
  /// opposing directions cancel and two sources can hold one control.
  List<int> _held = const <int>[];

  /// Which sources hold each button control. A source is a pointer id, a
  /// physical key, tilt, or a semantic activation; ownership is per source, so
  /// releasing one of two sources holding the same control leaves it held.
  final Map<int, Set<Object>> _sources = <int, Set<Object>>{};

  /// Raw axis values (the probe's two tilt axes) by control index. Axes are
  /// not buttons: they never take part in source ownership, and they are
  /// rendered as readouts rather than pads.
  final Map<int, int> _axes = <int, int>{};

  /// The local game actually on screen. Restart replays this game, not
  /// whatever the picker happens to show afterwards.
  GameInfo? _localGame;

  /// The running local game's controls in code order, captured when the engine
  /// was opened. Keyboard and pad input resolve their labels from here, so a
  /// restart with another game cannot feed the previous one's controls. The
  /// declared type travels with each label: an axis is driven by tilt and
  /// drawn as a readout, never as a pad.
  List<GameControl> _localControls = const <GameControl>[];

  /// The control each movement-pad pointer is currently steering, so sliding
  /// from one direction button onto the next releases the first.
  final Map<int, int> _padPointers = <int, int>{};

  /// Pointers whose action button released them by leaving its rectangle. A
  /// button is never re-armed by sliding back into it.
  final Set<int> _deadPointers = <int>{};

  /// The 50 ms holds behind accessibility activation of a movement control,
  /// keyed by control index.
  final Map<int, Timer> _semanticHold = <int, Timer>{};

  /// Set while a build has found the play surface too small for its minimum
  /// pad size, so the one pause it schedules is not scheduled again.
  bool _spacePauseScheduled = false;

  Map<String, GameInfo> _games = const <String, GameInfo>{};
  GameInfo? _localSelection;

  /// Why the local game library is unavailable, or null when it loaded. A
  /// missing library is presented in place of the picker instead of crashing
  /// the screen during startup.
  String? _libraryError;

  DesignerController get _previewController => widget.controller!;
  MirrorConnection get _connection => widget.connection;

  // Controller mode: the mirror runs the game, this phone streams buttons.
  //
  // The catalogue (ids, loading, listing error) is tracked separately from
  // the round on purpose: a list that is still loading or failed says nothing
  // about whether a game is running.
  List<String>? _mirrorGameIds;

  /// Keep the selection by identity across reconnects. If it disappears,
  /// starting another game requires picking it explicitly.
  String? _mirrorSelected;
  bool _mirrorUnsupported = false;
  bool _mirrorLoading = false;

  /// The device's reason for refusing to list its games, or null. A named
  /// error is retryable: the link is still up and the mirror answered.
  String? _mirrorListError;

  /// The mirror game this screen believes is running, or null. Set before the
  /// start command is written and kept until the round is stopped or the link
  /// is lost, so a late terminal notification can still be matched to it.
  String? _mirrorGameId;
  MirrorGame? _mirrorGame;

  /// What the device says about the round it is running: its id, how many
  /// seats it was started with, how many are filled, its state, and which
  /// seat this phone holds. Null when the device does not know `game session`
  /// (an older build), when nothing is running, or when the reply could not be
  /// requested; the setup view then offers no join, exactly as before two
  /// phones were possible.
  MirrorSessionInfo? _mirrorSession;

  /// This phone's seat in the mirror round, 0 when it holds none. Kept
  /// separately from [_mirrorSession] because it survives a reply this build
  /// could not parse, and because every frame the screen sends is stamped with
  /// it by the device: the app only has to know whose paddle it is.
  int _playerId = 0;

  /// How many seats the round on screen was started with, 1 for a solo round.
  /// This is what tells a two-phone round from a solo one when the device's
  /// own session reply never arrives.
  int _mirrorNeed = 1;

  /// Whether a fresh Start asks for one seat or two. Two is the default: the
  /// two-phone round is what this screen is for, and the chips make the solo
  /// round one tap away.
  _PlayerMode _playerMode = _PlayerMode.two;

  /// Whether the mirror paused the round while `game start` was still in
  /// flight: `game ok <id>` must then leave the round paused, not running.
  bool _pendingPaused = false;

  /// Whether the mirror reported the round over while `game start` was still
  /// in flight: the acknowledged start must not overwrite it with `playing`.
  bool _pendingOver = false;

  /// Whether the player walked away (or the app left the foreground) while a
  /// transition was still in flight. The round is then paused the moment the
  /// transition lands in `playing`, instead of running unattended until the
  /// next interruption.
  bool _pendingInterruption = false;

  /// Whether that deferred interruption was one the player did not ask for.
  /// An automatic one stops a round whose firmware cannot pause; a deliberate
  /// one (Help, Display & diagnostics, the discard question) just reports the
  /// refusal and leaves the round running.
  bool _pendingInterruptionAutomatic = true;

  /// Monotonic generation of the newest mirror transition. Combined with the
  /// captured session identity it lets every await inside a transition check
  /// that its operation was not superseded by a newer one, a disconnect, or
  /// the route being disposed.
  int _opGeneration = 0;

  /// The session the screen last reacted to, so a replacement is noticed even
  /// when both the old and the new session are non-null.
  BleSession? _seenSession;

  StreamSubscription<String>? _gameOverSub;
  int _lastMirrorSendMs = 0;
  BleLatency? _latency;
  int _roundTripMs = 0;
  _InputMode _inputMode = _InputMode.manual;

  /// Whether this device's accelerometer reports. Asked once for this screen,
  /// before any calibration: the answer decides whether tilt is offered at all,
  /// and a device that has none is never asked to hold still.
  final TiltSensor _tilt = TiltSensor();

  /// The local simulation ticks (and mirror heartbeat ticks) of the round on
  /// screen. A diagnostic readout, reset with every round.
  int _ticks = 0;

  /// The tilt mapper the current motion round is steered by. Built while the
  /// player holds the phone still, kept across an ordinary pause, and thrown
  /// away by Recalibrate, a suspension, or the end of the round.
  MotionControl? _motion;

  /// The accelerometer subscription feeding [_motion], or null while it is
  /// detached (paused, or calibrating).
  StreamSubscription<AccelerometerEvent>? _motionSub;
  _MotionPhase _motionPhase = _MotionPhase.off;

  /// Samples collected into the mapper being calibrated, for the "hold still"
  /// progress. Mirrors [MotionControl.calibrationSamples]; the mapper itself
  /// decides when neutral is established.
  int _calibrationSamples = 0;
  static const int _calibrationTarget = 20;

  /// Completes when calibration finishes, fails, or is cancelled. Only one
  /// calibration is pending at a time, and a superseded one never completes
  /// the newest request.
  Completer<bool>? _calibration;

  /// Fires when no sample has arrived for two seconds while neutral is still
  /// pending: a sensor that is not reporting must not leave the player
  /// waiting on a game that will never start.
  Timer? _calibrationTimer;

  /// Milestone for the sensor subscription and the calibration watchdog, so a
  /// stale sample or timer cannot touch a newer calibration.
  int _motionGeneration = 0;

  /// The gyroscope subscription feeding [_motion]. Its life is the
  /// accelerometer's, but its failure is not: a device without a gyroscope
  /// still steers, on the accelerometer alone.
  StreamSubscription<GyroscopeEvent>? _gyroSub;

  /// Whether the gyroscope has reported that this device has none. The mapper
  /// falls back to the accelerometer and the surface says which estimator is
  /// running, so a degraded round never looks like a healthy one.
  bool _gyroUnavailable = false;

  /// Whether the player has been told about the missing gyroscope, so it is
  /// said once and not on every round.
  bool _gyroWarned = false;

  /// Fires when a calibration hold has not become still enough in time. The
  /// accelerometer watchdog cannot see this: samples are arriving, they are
  /// all being refused as "not at rest", and the hold would never complete.
  Timer? _calibrationStillTimer;

  /// How long a hold may take before that is reported as a failure rather than
  /// left running. Twenty still samples take 0.4 s at 50 Hz, so this is the
  /// time a player gets to stop moving, not the time the measurement needs.
  static const Duration _calibrationStill = Duration(seconds: 5);

  /// The last time an axis value was sent to the mirror. Analog tilt is
  /// throttled to one send per 20 ms; the heartbeat carries the newest value
  /// in between.
  int _lastAxisSendMs = 0;

  /// How many screen-owned modals (Help, Display & diagnostics, the discard
  /// question) are open. While one is, the gameplay Focus is expected to move
  /// away from the play surface, and the automatic interruption stands down:
  /// the caller already paused deliberately.
  int _modalDepth = 0;

  /// Whether the Display & diagnostics sheet is on screen. Latency is polled
  /// only while it is.
  bool _diagSheetOpen = false;

  /// The periodic poll behind the open Display & diagnostics sheet.
  Timer? _latencyTimer;

  /// The diagnostics request in flight, if any: one at a time, and a game
  /// transition waits for it.
  Future<void>? _diagPending;

  /// Bumped when a diagnostic readout changes, so the open sheet rebuilds.
  final ValueNotifier<int> _diagRevision = ValueNotifier<int>(0);

  /// Whether this screen is a gamepad for a connected mirror.
  ///
  /// A device-required route is in controller mode with or without a live
  /// link: its device is the display, and a local round must never stand in
  /// for one. Everything that starts, pauses, or discards a round reads this,
  /// so an absent or lost session leaves nothing local to fall back to.
  bool get _isControllerMode =>
      widget.requireDevice || _connection.session != null;

  /// Whether a mirror transition is in flight. Conflicting and duplicate
  /// actions stay disabled until it settles.
  bool get _mirrorBusy =>
      _phase == _PlayPhase.starting ||
      _phase == _PlayPhase.stopping ||
      _phase == _PlayPhase.pausing ||
      _phase == _PlayPhase.resuming;

  /// Whether neutral is still being established for a motion round. The
  /// calibration view owns the screen while it is, so nothing else may start.
  bool get _motionBusy => _motionPhase == _MotionPhase.calibrating;

  /// Whether the local preview has a round on screen: live, paused, or
  /// finished but not yet discarded. A mirror round never counts, even though
  /// it shares the phase.
  bool get _localRound =>
      !_isControllerMode &&
      (_phase == _PlayPhase.playing ||
          _phase == _PlayPhase.paused ||
          _phase == _PlayPhase.over);

  @override
  void initState() {
    super.initState();
    // The game screen is operated like a handheld controller, and a motion
    // round's tilt mapping is the landscape-left one. Ask for that single
    // orientation while this screen is up; the rest of the designer goes back
    // to both orientations on the way out (see dispose).
    unawaited(SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
      DeviceOrientation.landscapeLeft,
    ]));
    if (widget.controller != null) {
      try {
        _games = <String, GameInfo>{
          for (final game in GameEngine.games)
            if (kSupportedGameIds.contains(game.id)) game.id: game,
        };
        _localSelection = _games.values.firstOrNull;
      } on GameLibraryException catch (e) {
        _libraryError = e.message;
      }
    }
    _ticker = Ticker(_onTick);
    _gameplayFocus = FocusNode();
    // The app leaving the foreground is an interruption like any other: a
    // suspended phone must not keep driving (or keep a mirror game running
    // unattended).
    WidgetsBinding.instance.addObserver(this);
    _connection.addListener(_onConnectionChanged);
    // First evaluation after the first build: the connection may already be
    // up when the screen opens, and a listener that setStates during build
    // would assert.
    WidgetsBinding.instance.addPostFrameCallback((_) => _onConnectionChanged());
    // Ask about the accelerometer now rather than when a round is about to
    // start: the answer is what decides whether tilt is on offer, and asking it
    // while the player is still choosing a game costs nobody anything. On a
    // device that has no sensor the fallback is settled before Start is
    // reached, so no round pays for the discovery.
    _startInputMode();
  }

  /// The mode a fresh screen starts in, and the sensor question behind it.
  ///
  /// The developer workspace starts on the pads, because the player there
  /// picks the mode and the screen must not choose for them. The default view
  /// has no mode to pick, so it starts on tilt and drops to the pads the
  /// moment the accelerometer says it does not report.
  void _startInputMode() {
    _inputMode = widget.simplified ? _InputMode.motion : _InputMode.manual;
    if (widget.simplified) {
      // The panel an offline preview round runs on is the mirror's, when the
      // mirror has said what it is: the size picker that would otherwise offer
      // this lives in the developer workspace.
      _sizeIndex = _presetFor(_connection.panelWidth, _connection.panelHeight);
    }
    unawaited(_tilt.present().then((present) {
      if (!mounted) return;
      // A device that does report needs nothing said about it. One that does
      // not has the default view moved off tilt here, so a round started later
      // never waits on a calibration that cannot finish. The workspace keeps
      // the player's own choice and explains in place of the picker why it
      // cannot work; its start refuses rather than running unsteerable.
      if (present || !widget.simplified) {
        setState(() {});
        return;
      }
      setState(() {
        if (_phase == _PlayPhase.idle || _phase == _PlayPhase.paused) {
          _inputMode = _InputMode.manual;
        }
      });
      _showMessage('No tilt sensor on this device: the pads steer the game');
    }));
  }

  /// The panel preset matching a geometry, or the 64x32 reference build when
  /// the size is unknown or is not one of the presets.
  int _presetFor(int w, int h) {
    final index = _panelSizes.indexWhere((p) => p.w == w && p.h == h);
    return index < 0 ? 0 : index;
  }

  @override
  void dispose() {
    // The rest of the designer supports either phone orientation.
    unawaited(SystemChrome.setPreferredOrientations(const <DeviceOrientation>[
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]));
    _connection.removeListener(_onConnectionChanged);
    WidgetsBinding.instance.removeObserver(this);
    // Any mirror transition still awaiting its reply must not apply its
    // result to a disposed route.
    _opGeneration++;
    _gameOverSub?.cancel();
    _gameOverSub = null;
    // Nothing may be left awaiting the sensor: the probe ends as "no sensor"
    // with the screen that asked about it.
    _tilt.dispose();
    final session = _connection.session;
    if (_mirrorGameId != null && session != null) {
      // Leaving the screen stops the mirror's game. The device may already be
      // gone or refuse the command, and the route is gone either way.
      unawaited(_stopMirrorOnLeave(session));
    }
    // The route is going away: drop every held control, tell the mirror
    // explicitly, and stop the sources that kept the round alive.
    _releaseMirrorInput();
    _stopLatencyPoll();
    _discardMotion();
    _diagRevision.dispose();
    // The local round goes with the route: its engine and its last frame are
    // destroyed and the decode in flight for it is invalidated - that
    // completion finds the route gone and disposes its own image - so a frame
    // can never draw into a disposed screen.
    _disposeLocalSession();
    // Disposed, not only stopped: a stopped ticker still holds the callback
    // and the vsync registration.
    _ticker.dispose();
    _gameplayFocus.dispose();
    super.dispose();
  }

  /// This link must have advertised the id as well as this app supporting it.
  /// The catalogue contains only the intersection, never a native game index.
  bool _mirrorOffers(String? id) =>
      id != null && (_mirrorGameIds?.contains(id) ?? false);

  String? get _mirrorPlayableSelection =>
      _mirrorOffers(_mirrorSelected) ? _mirrorSelected : null;

  /// Hand keyboard control back to the round after a picker selection. The
  /// setup view lives inside the gameplay Focus, so without this a keyboard
  /// player would leave Space and the arrows with the dropdown they just used
  /// (a focused dropdown owns its own keys - including re-opening itself on
  /// Space).
  void _reclaimGameplayFocus() {
    if (!mounted) return;
    _gameplayFocus.requestFocus();
  }

  /// The BLE catalogue lists ids rather than seat counts. If the local
  /// engine is absent, the known two-player sides still allow a hardware
  /// round to be started from this phone.
  bool _mirrorTakesTwo(String id) =>
      (_games[id]?.maxPlayers ?? _gameCopy[id]!.sides.length) > 1;

  /// Start the game the picker shows.
  void _startGame() {
    if (_isControllerMode) return;
    final game = _localSelection;
    if (game != null) _startLocalGame(game);
  }

  /// Start the game the picker shows, establishing tilt neutral first when the
  /// round is to be steered by the phone. A calibration the player cancelled
  /// or a sensor that never reported leaves the setup view alone.
  Future<void> _startLocalFromSetup() async {
    // A device-required route has no local panel: the setup view it would
    // start from is not on screen there, and the round would never reach the
    // device. Refused here as well as in [_startGame], because a keyboard
    // activation can reach this path without the button that draws it.
    if (_isControllerMode) return;
    final game = _localSelection;
    if (game == null) return;
    if (!await _motionAllowsPlay()) return;
    if (!mounted) return;
    _startLocalGame(game);
  }

  /// Whether play may go ahead with the mode the screen is in.
  ///
  /// A motion round establishes neutral first, and a calibration that failed
  /// or was cancelled declines the action. The default view is the exception:
  /// the player there never chose tilt, so a device that cannot calibrate
  /// falls back to the pads instead of being unable to play at all. A
  /// deliberate cancel is still a cancel in either view - the mode is still
  /// motion, so nothing happens until the player asks again.
  Future<bool> _motionAllowsPlay() async {
    if (_inputMode != _InputMode.motion) return true;
    if (await _ensureMotionReady()) return true;
    return widget.simplified && _inputMode != _InputMode.motion;
  }

  /// Start (or restart) one local game. A library failure leaves the setup
  /// view in place with the reason on screen: nothing is indexed blindly.
  ///
  /// A restart opens a fresh session: the previous engine and its frame are
  /// destroyed rather than resumed, its decode - if one is still in flight -
  /// is invalidated so it cannot draw over the new round, and every input
  /// source is released so a key that was down in the old round cannot appear
  /// pressed in the new one.
  void _startLocalGame(GameInfo game) {
    // The last line of defence for the device contract, whatever called in:
    // while this screen is a device's gamepad, no native round is opened
    // here. A session that went away is not a reason to simulate instead.
    if (_isControllerMode) return;
    final panel = _panelSizes[_sizeIndex];
    _disposeLocalSession();
    final GameEngine engine;
    try {
      engine = GameEngine.open(
        gameId: game.id,
        panelWidth: panel.w,
        panelHeight: panel.h,
        seed: _seed,
        // This screen has one input route, so it opens a single-player
        // engine. Rally's absent second player is the AI the runtime attaches;
        // multiplayer support stays in the runtime, the FFI, and the CLI.
        players: 1,
      );
    } on GameLibraryException catch (e) {
      setState(() {
        _phase = _PlayPhase.idle;
        _libraryError = e.message;
        _playError = null;
        _image = null;
        _frame = null;
        _held = const <int>[];
        _localGame = null;
        _localControls = const <GameControl>[];
      });
      return;
    }
    setState(() {
      _engine = engine;
      _localGame = game;
      _localControls = game.controls;
      _phase = _PlayPhase.playing;
      _libraryError = null;
      _playError = null;
      _image = null;
      _frame = null;
      // The resolved state is built from the round's own controls, so an axis
      // starts idle - not at the middle of its travel, which would fight the
      // phone from the first frame.
      _held = List<int>.filled(game.controls.length, 0);
      // The ticker's clock restarts with the round: zero means "the next
      // frame is the first one, use the nominal step".
      _lastTime = Duration.zero;
      _ticks = 0;
    });
    _recomputeHeld();
    // Motion only means something for a round that declares a tilt axis. A
    // game that takes none (nothing this build ships) is played on the pads
    // and told so, rather than started unsteerable.
    if (_inputMode == _InputMode.motion && !_tiltDrivesAxes) {
      _discardMotion();
      setState(() => _inputMode = _InputMode.manual);
      _showMessage('This game does not take tilt; use manual controls');
    }
    // Opening the round discarded the local session, and with it the sensor
    // subscription the calibration was reading. A motion round re-attaches the
    // mapper it was calibrated with - the same rule the mirror path follows,
    // and the reason a preview round is steerable at all.
    if (_inputMode == _InputMode.motion) _attachMotion();
    // Restarting (start over) runs while the ticker may already be active.
    if (!_ticker.isActive) unawaited(_ticker.start());
    // Critical: reclaim focus after the button was tapped, so the Focus
    // wrapping the body gets keyboard events before the traversal system.
    _gameplayFocus.requestFocus();
    _seed++;
  }

  /// Pause the local preview where it is. The engine, its board, and the last
  /// decoded frame are all retained: Resume continues this round, and only
  /// Choose game (or a fresh Start) discards it. Every input source is
  /// released first - in the engine as well as in Dart - so nothing stays held
  /// across the pause, and a decode that is still in flight is invalidated so
  /// the panel keeps the frame the pause froze.
  void _pauseLocalGame() {
    if (_isControllerMode || _phase != _PlayPhase.playing) return;
    _sendLocalRelease();
    // The sensor is dropped with the ticker but the mapper is kept: an
    // ordinary pause keeps the neutral this round was calibrated with, and a
    // resume carries on from it.
    _detachMotion();
    _ticker.stop();
    setState(() {
      _phase = _PlayPhase.paused;
      // The frame on screen is the one the round is frozen on. Anything the
      // decoder is still working on belongs to the running round and must not
      // replace it, even if Resume arrives before that decode lands.
      _localGeneration++;
      _releaseAllInput();
    });
  }

  /// Continue the retained local round. Held sources are released and
  /// `_lastTime` is cleared, so a key pressed while paused cannot leak into
  /// the round and the time spent paused is not simulated as elapsed time.
  void _resumeLocalGame() {
    if (_isControllerMode || _phase != _PlayPhase.paused) return;
    // A round whose frames cannot be drawn is not a round to continue: the
    // way out of it is the failure view's Return to setup, Restart, or
    // Choose game.
    if (_playError != null) return;
    setState(() {
      _phase = _PlayPhase.playing;
      _releaseAllInput();
      _lastTime = Duration.zero;
    });
    if (_inputMode == _InputMode.motion) _attachMotion();
    if (!_ticker.isActive) unawaited(_ticker.start());
    _gameplayFocus.requestFocus();
  }

  /// Discard the local round: the engine and its last frame are destroyed, so
  /// the next Start opens a fresh session rather than resuming this one, and
  /// the setup view is back.
  void _stopGame() {
    _disposeLocalSession();
    _discardMotion();
    setState(() => _phase = _PlayPhase.idle);
  }

  // -------------------------------------------------- local frame lifecycle
  //
  // The rules this section keeps, in one place: exactly one decode is in
  // flight; the panel shows the newest frame the engine has, not the newest
  // one the decoder finished; a frame belongs to the session that produced it
  // and is dropped - image and all - when that session is gone; and a round
  // that cannot be drawn says so instead of going blank.

  /// Whether the newest frame the engine renders is one the screen wants: a
  /// live round, or a finished one whose final panel stays on screen. A paused
  /// round keeps the frame it was frozen on, so nothing is wanted for it.
  bool get _wantsLocalFrame =>
      _phase == _PlayPhase.playing || _phase == _PlayPhase.over;

  /// Destroy the local session: its engine, its frame, the sources that held
  /// its controls, and any decode still in flight for it. The phase is the
  /// caller's, since stopping the round returns to setup while a mirror taking
  /// over has its own screen to show.
  ///
  /// The generation bump is what makes a late decode harmless: it carries the
  /// generation it began in and finds it stale, so the image it produced is
  /// disposed instead of drawn into whatever is on screen by then.
  void _disposeLocalSession() {
    _sendLocalRelease();
    _detachMotion();
    _ticker.stop();
    // The sources go too: a held pad pointer or a pending semantic activation
    // must not outlive the round it was holding.
    _releaseAllInput();
    _localGeneration++;
    _decodePending = false;
    final engine = _engine;
    final image = _image;
    // Cleared before disposing, so nothing that runs between the two - a
    // decode completion, a queued callback - can reach a dead session.
    _engine = null;
    _image = null;
    _frame = null;
    _localGame = null;
    _localControls = const <GameControl>[];
    _held = const <int>[];
    _playError = null;
    _lastTime = Duration.zero;
    _ticks = 0;
    engine?.dispose();
    image?.dispose();
  }

  /// Render the round's current pixels and decode them into the panel image.
  /// Does nothing while a decode is already in flight beyond remembering that
  /// a frame is wanted: the slot is freed by rendering the state the engine is
  /// in *then*, so a round that outruns the decoder catches up to its newest
  /// frame instead of replaying stale copies nobody saw.
  void _requestLocalFrame(GameEngine engine) {
    if (_decodeBusy) {
      _decodePending = true;
      return;
    }
    _decodePending = false;
    final Uint8List? bytes;
    try {
      bytes = engine.renderBytes();
    } on StateError {
      _failLocalRound('the game could not be rendered');
      return;
    }
    if (bytes == null) {
      _failLocalRound('the game could not be rendered');
      return;
    }
    _decodeBusy = true;
    final generation = _localGeneration;
    final terminal = _phase == _PlayPhase.over;
    final Future<ui.Image?> decoded;
    try {
      decoded = _decodeFrame(engine, bytes);
    } catch (error) {
      // A decoder that refuses the frame outright rather than returning a
      // failed future: the slot must not stay busy for a decode that never
      // started.
      _decodeBusy = false;
      _failLocalRound('the frame could not be decoded: $error');
      return;
    }
    decoded.then<void>((ui.Image? img) {
      _decodeBusy = false;
      if (!mounted ||
          generation != _localGeneration ||
          !identical(_engine, engine) ||
          !_wantsLocalFrame) {
        // A frame for a round that is gone - replaced, paused, stopped, or a
        // disposed route: never let it flash into the round on screen.
        img?.dispose();
      } else if (img == null) {
        _failLocalRound('the frame could not be decoded');
      } else {
        setState(() {
          _frame = bytes;
          _image?.dispose();
          _image = img;
        });
        if (terminal) _ticker.stop();
      }
      _drainPendingLocalFrame();
    }, onError: (Object error) {
      _decodeBusy = false;
      if (mounted && generation == _localGeneration) {
        _failLocalRound('the frame could not be decoded: $error');
      }
      _drainPendingLocalFrame();
    });
  }

  /// The slot is free again. A frame was wanted while it was busy: render and
  /// decode the state the engine is in now, which is the one the player should
  /// be looking at.
  void _drainPendingLocalFrame() {
    if (!_decodePending || !mounted) return;
    final engine = _engine;
    if (engine == null || _playError != null || !_wantsLocalFrame) {
      // The round this frame belonged to is gone, is frozen on the frame it
      // was paused on, or has already said it cannot draw one.
      _decodePending = false;
      return;
    }
    _requestLocalFrame(engine);
  }

  /// Decode one rendered frame. The default is the engine's own decoder, which
  /// keeps the app on the exact pixels the native game rendered; a regression
  /// can substitute a decoder it holds open to exercise the stale-frame rules
  /// against the real simulation.
  Future<ui.Image?> _decodeFrame(GameEngine engine, Uint8List bytes) =>
      widget.decodeFrame?.call(engine, bytes) ?? engine.decodeImage(bytes);

  /// The local round cannot go on: the engine would not render a frame, the
  /// decoder returned nothing, or a step failed. Stop feeding it, freeze where
  /// it stands, and put the reason on screen with the one action that still
  /// works - back to setup. A broken round is never a blank panel, and a
  /// resume that would only break again is not offered.
  void _failLocalRound(String reason) {
    if (!mounted) return;
    _ticker.stop();
    if (_playError != null) return;
    _sendLocalRelease();
    setState(() {
      _playError = reason;
      // A live round is frozen where it stands. A finished one stays finished:
      // its phase is what says whether Restart still has progress to ask about.
      if (_phase == _PlayPhase.playing) _phase = _PlayPhase.paused;
      // Whatever the decoder is still working on belongs to the frame that
      // failed; it is not the frame this round should show.
      _localGeneration++;
      _releaseAllInput();
    });
  }

  /// Drop every held control of the round on screen without touching the
  /// round itself: the sources that held them, the axis values, and the
  /// pointers steering the movement pad. The local engine reads the rebuilt
  /// zero list on its next frame; callers that need the mirror told about the
  /// release send the zero packet themselves.
  void _releaseAllInput() {
    _cancelSemanticHolds();
    _sources.clear();
    _axes.clear();
    _padPointers.clear();
    _deadPointers.clear();
    // Through the ordinary resolution, so an axis slot ends up idle rather
    // than at zero: zero is the middle of an axis's travel, and a still phone
    // must not recentre the player.
    _recomputeHeld();
  }

  // ------------------------------------------------------------ input edges

  /// Hold control [index] for [source] and dispatch the state that results.
  /// A source that already holds the control is not a new press, and a round
  /// that is not live takes no input at all.
  void _pressControl(int index, _InputSource source) {
    if (_phase != _PlayPhase.playing) return;
    if (index < 0 || index >= _held.length) return;
    final owners = _sources.putIfAbsent(index, () => <Object>{});
    if (!owners.add(source)) return;
    _applyInput();
  }

  /// Release [source] from control [index]. A source that does not hold it
  /// changes nothing, so releasing one of two sources holding the same
  /// control leaves it held.
  void _releaseControl(int index, _InputSource source) {
    final owners = _sources[index];
    if (owners == null || !owners.remove(source)) return;
    if (owners.isEmpty) _sources.remove(index);
    _applyInput();
  }

  /// Rebuild the held state from its sources and send it on when anything
  /// changed. Every edge goes through here, so a press and a release that fit
  /// inside one frame still reach the round.
  void _applyInput() {
    final before = List<int>.of(_held);
    _recomputeHeld();
    var changed = false;
    for (var i = 0; i < _held.length; i++) {
      if (_held[i] != before[i]) {
        changed = true;
        break;
      }
    }
    if (!changed) return;
    if (mounted) setState(() {});
    _dispatchInput();
  }

  /// The resolved state: every button from its sources, every axis from its
  /// raw value. A button nobody holds is 0 (released) and an axis nobody
  /// drives is [MotionControl.idle] — never 0, which would be the middle of
  /// the axis's travel and would recentre a tilted player's paddle.
  void _recomputeHeld() {
    for (var i = 0; i < _held.length; i++) {
      _held[i] = _isAxisAt(i) ? MotionControl.idle : 0;
    }
    _sources.forEach((index, owners) {
      if (index < _held.length && owners.isNotEmpty) _held[index] = 1;
    });
    _axes.forEach((index, value) {
      if (index < _held.length) _held[index] = value;
    });
    _neutralizeOpposites('Up', 'Down');
    _neutralizeOpposites('Left', 'Right');
  }

  /// Whether control [index] of the round on screen is an axis. The declared
  /// type decides, on both paths: the mirror states it per control in its
  /// start reply, and the local catalogue carries it from the engine.
  bool _isAxisAt(int index) {
    if (_isControllerMode) {
      final game = _mirrorGame;
      if (game == null || index >= game.controls.length) return false;
      return game.controls[index].isAxis;
    }
    if (index >= _localControls.length) return false;
    return _localControls[index].isAxis;
  }

  /// Two opposing directions held at once resolve to neutral for that axis: a
  /// round must never receive whichever one happens to sit last in the list.
  void _neutralizeOpposites(String a, String b) {
    final first = _indexOfWire(a);
    final second = _indexOfWire(b);
    if (first == null || second == null) return;
    if (first >= _held.length || second >= _held.length) return;
    if (_held[first] != 0 && _held[second] != 0) {
      _held[first] = 0;
      _held[second] = 0;
    }
  }

  /// Hand the current held state to whichever round is on screen, now.
  void _dispatchInput() {
    if (_phase != _PlayPhase.playing) return;
    if (_isControllerMode) {
      _sendMirrorInput();
    } else {
      _sendLocalInput();
    }
  }

  /// Feed the local engine the full held state right now. Every pad and key
  /// edge calls this, so a short tap is not sampled away by the ticker; the
  /// ticker calls it each frame as held-state recovery and to keep a held
  /// direction moving. The values go through as they are: the native side
  /// resolves each control's declared type, so a button arrives as a level and
  /// an axis keeps its whole range (see GameEngine.input).
  void _sendLocalInput() {
    final engine = _engine;
    if (engine == null || _phase != _PlayPhase.playing) return;
    for (var i = 0; i < _held.length; i++) {
      engine.input(
        playerId: 1,
        code: i,
        value: _held[i],
      );
    }
  }

  /// Tell the local engine that every declared control is up. Clearing the
  /// Dart sources alone would leave the native controller holding whatever was
  /// down when the round stopped being fed, so this is what actually releases
  /// a held direction before the round is paused or thrown away.
  void _sendLocalRelease() {
    final engine = _engine;
    if (engine == null) return;
    try {
      for (var i = 0; i < _held.length; i++) {
        engine.input(
          playerId: 1,
          code: i,
          value: _isAxisAt(i) ? MotionControl.idle : 0,
        );
      }
    } on StateError {
      // The engine is already gone: there is nothing left to release.
    }
  }

  /// One pointer is gone: release the direction it was steering and any
  /// control it held, whichever pad that was.
  void _releasePointer(int pointer) {
    final source = _PointerSource(pointer);
    final steered = _padPointers.remove(pointer);
    _deadPointers.remove(pointer);
    final held = <int>[];
    _sources.forEach((index, owners) {
      if (owners.contains(source)) held.add(index);
    });
    if (steered == null && held.isEmpty) return;
    if (steered != null) _releaseControl(steered, source);
    for (final index in held) {
      _releaseControl(index, source);
    }
  }

  /// The movement pad's single pointer surface: [index] is the direction
  /// button under the pointer, or null over the gaps and outside the pad.
  /// Sliding changes direction; nothing under the finger means neutral, and
  /// the control the pointer left is released.
  void _trackPadPointer(int pointer, int? index) {
    final source = _PointerSource(pointer);
    final previous = _padPointers[pointer];
    if (previous == index) return;
    if (previous != null) _releaseControl(previous, source);
    if (index == null) {
      _padPointers.remove(pointer);
      return;
    }
    _padPointers[pointer] = index;
    _pressControl(index, source);
  }

  /// A press on an action button. A pointer that already left its rectangle
  /// cannot press it again.
  void _pressAction(int pointer, int index) {
    if (_deadPointers.contains(pointer)) return;
    _pressControl(index, _PointerSource(pointer));
  }

  /// An action button's pointer moved. Leaving the rectangle releases the
  /// button and kills the pointer's press: the button is not re-armed by
  /// sliding back into it.
  void _moveAction(int pointer, int index, bool inside) {
    if (_deadPointers.contains(pointer)) return;
    if (inside) return;
    _deadPointers.add(pointer);
    _releaseControl(index, _PointerSource(pointer));
  }

  /// Activate a pad the way an accessibility action does: one discrete press
  /// and one release, through the same edge path a finger uses. A movement
  /// direction is held for 50 ms so it spans at least one 25 ms game tick - a
  /// press and release inside one frame would not move such a game at all.
  void _activatePad(_PadSpec spec) {
    final source = _SemanticSource(spec.index);
    _pressControl(spec.index, source);
    if (!spec.isDirection) {
      _releaseControl(spec.index, source);
      return;
    }
    _semanticHold[spec.index]?.cancel();
    _semanticHold[spec.index] = Timer(const Duration(milliseconds: 50), () {
      _semanticHold.remove(spec.index);
      if (!mounted) return;
      _releaseControl(spec.index, source);
    });
  }

  /// Cancel the holds behind in-flight accessibility activations. Called
  /// whenever the round's inputs are dropped, so no source outlives it.
  void _cancelSemanticHolds() {
    for (final timer in _semanticHold.values) {
      timer.cancel();
    }
    _semanticHold.clear();
  }

  /// True while [session] is still the live link, [generation] is still the
  /// newest mirror operation, and the route is still mounted. Every async
  /// boundary inside a mirror transition re-checks this before touching
  /// state, so a superseded reply is dropped instead of reviving a dead
  /// session.
  bool _opStillValid(BleSession session, int generation) =>
      mounted &&
      generation == _opGeneration &&
      identical(_connection.session, session);

  /// The check an await that is not part of a numbered operation - closing the
  /// diagnostics sheet, establishing tilt neutral - makes before it touches
  /// state: the link is still the same one and the route is still mounted.
  bool _opStillValidSession(BleSession? session) =>
      mounted && identical(_connection.session, session);

  /// Release every held control, tell the mirror so, and stop the sources
  /// that would keep the round alive. Used before every transition, before
  /// the input mode changes, and on the way out of the route.
  void _releaseMirrorInput({bool sendRelease = true}) {
    _releaseAllInput();
    _lastMirrorSendMs = 0;
    _stopMirrorSources();
    if (sendRelease) _sendReleasePacket();
  }

  /// Tell the mirror that every control is released, without touching the
  /// round's own sources. The packet is a full-state list sized to the running
  /// game's control count: an *empty* packet is not a release, and a short one
  /// would leave the device holding whatever the missing controls last
  /// carried. A button is released to 0; an axis is released to idle, because
  /// 0 is the middle of its travel and would recentre the player's paddle.
  void _sendReleasePacket() {
    final session = _connection.session;
    final game = _mirrorGame;
    if (session == null || game == null) return;
    unawaited(session.sendGameInput(<int>[
      for (var i = 0; i < game.controls.length; i++)
        game.controls[i].isAxis ? MotionControl.idle : 0,
    ]));
  }

  /// Stop the sources that drive a mirror round without touching the round
  /// itself: the frame heartbeat and the motion sensor subscription. A paused
  /// round keeps neither running, and the calibrated tilt mapper is kept for
  /// the resume. The latency poll is not one of these: it belongs to the open
  /// Display & diagnostics sheet, not to the round.
  void _stopMirrorSources() {
    _detachMotion();
    _ticker.stop();
  }

  /// Start the sources that keep a live mirror round alive. Only called once
  /// a round is acknowledged as playing: a paused round has no heartbeat and
  /// no sensor subscription. The tilt mapper re-attached here is the one this
  /// round was calibrated with, never a silent replacement; latency belongs to
  /// the Display & diagnostics sheet and is not polled for a plain round.
  void _startMirrorSources() {
    if (_phase != _PlayPhase.playing) return;
    if (_inputMode == _InputMode.motion) _attachMotion();
    if (!_ticker.isActive) unawaited(_ticker.start());
  }

  /// Drop everything this screen tracks about the mirror's round: the game id
  /// and controls, the pending transition flags, the tilt mapper, the
  /// diagnostic numbers, the input sources, and the phase. The link itself is
  /// left alone, so a replacement session can be adopted right after, and the
  /// open diagnostics sheet is not closed here - it simply stops having
  /// numbers to show.
  ///
  /// The status subscription is deliberately *not* dropped: it belongs to the
  /// link, not to the round. Clearing the round leaves every handler with
  /// nothing to act on, and keeping the subscription is what lets the setup
  /// view notice a round another phone starts or stops without a reconnect.
  void _clearMirrorPlay() {
    // The old round has stopped, changed links or is no longer identifiable.
    // Release locally; a packet here could be delivered to its replacement.
    _releaseMirrorInput(sendRelease: false);
    _mirrorGameId = null;
    _mirrorGame = null;
    _mirrorSession = null;
    _playerId = 0;
    _mirrorNeed = 1;
    _pendingPaused = false;
    _pendingOver = false;
    _pendingInterruption = false;
    _pendingInterruptionAutomatic = true;
    // The diagnostics poll is not stopped here: it belongs to the open
    // Display & diagnostics sheet, and this only forgets the numbers.
    // The round's tilt mapper and its calibration end with the round, though:
    // the next motion round calibrates again instead of inheriting this one's
    // neutral.
    _discardMotion();
    _latency = null;
    _roundTripMs = 0;
    _ticks = 0;
    _phase = _PlayPhase.idle;
  }

  /// The remote state is unknown (a timeout, a malformed reply, or a dead
  /// link): release input, drop the round, and take the link down so the
  /// player reconnects deliberately instead of driving a game that may not be
  /// there.
  Future<void> _loseConnection() async {
    _opGeneration++;
    if (mounted) {
      setState(() {
        _clearMirrorPlay();
        _mirrorLoading = false;
        _mirrorListError = null;
      });
    }
    _showMessage('Game connection lost. Reconnect to play again.',
        dismissible: true);
    await _connection.disconnect();
  }

  void _showMessage(String message, {bool dismissible = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: Duration(seconds: dismissible ? 8 : 4),
        action: dismissible
            ? SnackBarAction(
                label: 'Dismiss',
                onPressed: () => messenger.hideCurrentSnackBar(),
              )
            : null,
      ),
    );
  }

  /// The connection changed (connected, disconnected, failed). Keeps the
  /// controller-mode state in sync with the link.
  ///
  /// Everything here is keyed on the session identity changing: a rename or
  /// any other notification on the same link must not throw away a loaded
  /// catalogue or a running round.
  void _onConnectionChanged() {
    if (!mounted) return;
    final session = _connection.session;
    if (identical(session, _seenSession)) return;
    _seenSession = session;
    // A new link (or none) supersedes every transition still in flight.
    _opGeneration++;
    _gameOverSub?.cancel();
    _gameOverSub = null;

    if (session != null) {
      // Fresh link: reload the catalogue, or show the old-firmware view when
      // the gamepad channel itself is missing. A round from the previous link
      // cannot survive the replacement.
      final unsupported = !session.supportsGameInput;
      final stale = _mirrorGameId != null || _mirrorGame != null;
      // This screen is the mirror's gamepad from here on, so a local preview
      // cannot stay behind it: an engine nobody can see or steer would keep
      // stepping at every frame. It is destroyed, its decode invalidated, and
      // the setup view - this time the mirror's - is what shows.
      final local = _localRound || _engine != null;
      setState(() {
        _mirrorUnsupported = unsupported;
        _mirrorGameIds = null;
        _mirrorLoading = false;
        _mirrorListError = null;
        if (local) _disposeLocalSession();
        _clearMirrorPlay();
      });
      if (stale) {
        _showMessage('Mirror disconnected; the game ended.', dismissible: true);
      }
      if (!unsupported) {
        // Listen for the link's whole life, not from the first start: a seat
        // count, a stop or a resume another phone causes has to reach this
        // screen while it is still only offering a join.
        _gameOverSub = session.statusLines.listen(_onMirrorStatus);
        unawaited(_loadMirrorGames());
      }
      return;
    }

    // The link is gone. The firmware stops its game on disconnect, so this is
    // local cleanup; a round this screen was driving ended with the link, and
    // the local preview starts from setup rather than from a phase the mirror
    // left behind.
    final ended = _mirrorGameId != null || _mirrorGame != null;
    setState(() {
      _mirrorUnsupported = false;
      _mirrorGameIds = null;
      _mirrorLoading = false;
      _mirrorListError = null;
      _clearMirrorPlay();
    });
    if (ended) {
      // Never fall through to local setup without saying why.
      _showMessage('Mirror disconnected; the game ended.', dismissible: true);
    }
  }

  /// The app left the foreground (or came back). Leaving pauses the round:
  /// a phone in a pocket must not keep a game running, and on firmware that
  /// cannot pause the round is stopped instead of left unattended. Coming
  /// back deliberately does *not* resume - the player asks for that.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        // A phone that was put down has no meaningful neutral any more, and a
        // sensor that was suspended mid-calibration will not deliver the
        // samples it promised: the mapper is dropped, so the next Resume
        // establishes neutral again before it moves anything.
        if (_inputMode == _InputMode.motion &&
            (_motion != null || _motionSub != null)) {
          setState(_discardMotion);
        }
        _interrupt(automatic: true);
      case AppLifecycleState.resumed:
        break;
    }
  }

  /// The play surface stopped being the focus path for keyboard input.
  ///
  /// The check is deliberately subtree-aware (_gameplayFocus.hasFocus, not
  /// hasPrimaryFocus): moving between the controls inside the play surface is
  /// still playing, while a dialog, another route, or an unfocused window is
  /// the player leaving. It is deferred by a microtask so a focus change
  /// delivered mid-build cannot mutate state, and re-checked so a focus that
  /// bounced straight back does not pause anything.
  void _onGameplayFocusChange(bool hasFocus) {
    if (hasFocus) return;
    scheduleMicrotask(() {
      if (!mounted || _gameplayFocus.hasFocus) return;
      // A screen-owned modal (Help, Display & diagnostics, the discard
      // question) takes the focus away on purpose, and the code that opened it
      // already paused the round with the intent it wanted.
      if (_modalDepth > 0) return;
      _interrupt(automatic: true);
    });
  }

  /// The round is no longer being watched or driven: pause it.
  ///
  /// [automatic] marks an interruption the player did not ask for (the app
  /// leaving the foreground, lost gameplay focus, or running out of room).
  /// Firmware that refuses a pause is then stopped rather than left running,
  /// while a pause the player asked for just reports the refusal and keeps
  /// playing.
  ///
  /// Repeated interruptions are free: each phase below is handled once, so
  /// losing focus while a pause is already in flight starts nothing new.
  void _interrupt({required bool automatic}) {
    if (!mounted) return;
    if (!_isControllerMode) {
      if (_phase == _PlayPhase.playing) _pauseLocalGame();
      return;
    }
    switch (_phase) {
      case _PlayPhase.playing:
        unawaited(_pauseMirrorGame(automatic: automatic));
      case _PlayPhase.starting:
      case _PlayPhase.resuming:
        // The transition is on its way to `playing`: pause the moment it
        // lands instead of letting the round run for even one frame.
        _pendingInterruption = true;
        _pendingInterruptionAutomatic = automatic;
      case _PlayPhase.idle:
      case _PlayPhase.pausing:
      case _PlayPhase.paused:
      case _PlayPhase.stopping:
      case _PlayPhase.over:
      case _PlayPhase.waiting:
        // Not running, already frozen, already being frozen, or a round the
        // mirror is holding before its first tick: nothing to pause.
        break;
    }
  }

  /// A sheet interrupts play. Wait for a real pause before covering controls;
  /// old firmware stops instead, so no modal pretends to preserve its round.
  Future<bool> _pauseForModal() async {
    if (_mirrorBusy || _motionBusy) return false;
    if (_phase != _PlayPhase.playing) return mounted;
    final session = _connection.session;
    if (session == null) {
      _pauseLocalGame();
      return true;
    }
    final generation = _opGeneration + 1;
    await _pauseMirrorGame(automatic: true);
    return _opStillValid(session, generation) &&
        (_phase == _PlayPhase.paused || _phase == _PlayPhase.over);
  }

  /// Open one of this screen's own modals around [open]. While it is up the
  /// gameplay focus is expected to leave the play surface, so the automatic
  /// interruption stands down and the caller's own pause decision is what
  /// applies. Keyboard control comes back to the play surface afterwards.
  Future<T?> _showModal<T>(Future<T?> Function() open) async {
    _modalDepth++;
    try {
      return await open();
    } finally {
      _modalDepth--;
      _reclaimGameplayFocus();
    }
  }

  /// The overflow menu took the gameplay focus. It is a modal like the sheets,
  /// so the focus move is not an interruption in itself.
  void _onMenuOpened() => _modalDepth++;

  /// The overflow menu closed, with or without a selection. Keyboard control
  /// goes back to the play surface, and the next focus move is an interruption
  /// again.
  void _onMenuClosed() {
    if (_modalDepth > 0) _modalDepth--;
    _reclaimGameplayFocus();
  }

  /// Whether a round exists that throwing away would end: a local preview, or
  /// the mirror's round. A round that already finished has nothing to discard.
  bool get _roundInProgress {
    if (_phase == _PlayPhase.over) return false;
    if (_isControllerMode) {
      return _mirrorGame != null || _mirrorGameId != null;
    }
    return _localRound;
  }

  /// Return the acknowledged operation generation after confirmation, or null.
  /// Callers must still own that generation before discarding the round.
  Future<int?> _confirmDiscard() async {
    if (_modalDepth > 0) return null;
    if (!_roundInProgress) return _opGeneration;
    if (!await _pauseForModal()) return null;
    if (!mounted) return null;
    final generation = _opGeneration;
    final session = _connection.session;
    final discard = await _showModal<bool>(
      () => showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          key: const ValueKey<String>('discard-round-dialog'),
          title: const Text('Discard round?'),
          content: Text(
            // A two-phone round belongs to the shared panel: leaving ends it
            // for the other player too, which is worth saying before it is
            // thrown away rather than after.
            _isControllerMode && _mirrorNeed > 1
                ? 'The round is thrown away for both players and cannot be '
                    'resumed.'
                : 'The round on screen is thrown away and cannot be resumed.',
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey<String>('discard-cancel'),
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const ValueKey<String>('discard-confirm'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Discard'),
            ),
          ],
        ),
      ),
    );
    if (!_opStillValidSession(session) || generation != _opGeneration) {
      return null;
    }
    return discard == true ? generation : null;
  }

  /// Start the round on screen over: Restart while a round exists, Play again
  /// once it is terminal. Both ask first when there is progress to lose.
  Future<void> _restartRound() async {
    if (_mirrorBusy) return;
    final generation = await _confirmDiscard();
    if (!mounted || generation == null || generation != _opGeneration) return;
    if (_isControllerMode) {
      await _restartMirrorGame();
      return;
    }
    await _replayOrStartLocal();
  }

  /// Leave the round for the picker. The round is discarded first - asked for
  /// once when it is not terminal - so the setup view never appears over a
  /// session that is still running.
  Future<void> _chooseGame() async {
    if (_mirrorBusy) return;
    final generation = await _confirmDiscard();
    if (!mounted || generation == null || generation != _opGeneration) return;
    if (_isControllerMode) {
      await _stopMirrorGame();
      return;
    }
    _stopGame();
  }

  /// Continue the round that is on screen.
  void _resumeRound() {
    if (_isControllerMode) {
      unawaited(_resumeMirrorGame());
    } else {
      _resumeLocalGame();
    }
  }

  /// The actions of the round on screen: while it is live, the ways to
  /// continue it, start it over, or leave it; once it finished, the ways to
  /// play it again or choose another. Never a Stop: choosing a game is the
  /// way out, and it asks before it discards anything.
  Widget _buildRoundActions({required bool terminal}) {
    if (terminal) {
      return Wrap(
        spacing: 12,
        runSpacing: 12,
        alignment: WrapAlignment.center,
        children: <Widget>[
          FilledButton.icon(
            key: const ValueKey<String>('over-play-again'),
            onPressed: _mirrorBusy ? null : _restartRound,
            icon: const Icon(Icons.replay),
            label: const Text('Play again'),
          ),
          OutlinedButton.icon(
            key: const ValueKey<String>('over-choose'),
            onPressed: _mirrorBusy ? null : _chooseGame,
            icon: const Icon(Icons.sports_esports),
            label: const Text('Choose game'),
          ),
        ],
      );
    }
    return Wrap(
      spacing: 12,
      runSpacing: 12,
      alignment: WrapAlignment.center,
      children: <Widget>[
        FilledButton.icon(
          key: const ValueKey<String>('round-resume'),
          onPressed: _canTogglePause ? _resumeRound : null,
          icon: const Icon(Icons.play_arrow),
          label: const Text('Resume'),
        ),
        OutlinedButton.icon(
          key: const ValueKey<String>('round-restart'),
          onPressed: _mirrorBusy ? null : _restartRound,
          icon: const Icon(Icons.replay),
          label: const Text('Restart'),
        ),
        OutlinedButton.icon(
          key: const ValueKey<String>('round-choose'),
          onPressed: _mirrorBusy ? null : _chooseGame,
          icon: const Icon(Icons.sports_esports),
          label: const Text('Choose game'),
        ),
      ],
    );
  }

  /// Pause or resume whichever round is on screen. One key-down (or one tap)
  /// is one toggle.
  void _togglePause() {
    if (_isControllerMode) {
      switch (_phase) {
        case _PlayPhase.playing:
          unawaited(_pauseMirrorGame(automatic: false));
        case _PlayPhase.paused:
          unawaited(_resumeMirrorGame());
        case _PlayPhase.idle:
        case _PlayPhase.starting:
        case _PlayPhase.pausing:
        case _PlayPhase.resuming:
        case _PlayPhase.stopping:
        case _PlayPhase.over:
        case _PlayPhase.waiting:
          break;
      }
      return;
    }
    if (_phase == _PlayPhase.playing) {
      _pauseLocalGame();
    } else if (_phase == _PlayPhase.paused) {
      _resumeLocalGame();
    }
  }

  /// Whether the round on screen is frozen and could be resumed. A round that
  /// broke - a frame the engine or the decoder would not produce - is not one
  /// of them: the failure view's way out is Return to setup.
  bool get _canTogglePause =>
      !_mirrorBusy &&
      _playError == null &&
      (_phase == _PlayPhase.playing || _phase == _PlayPhase.paused);

  /// Change how the mirror round is controlled. The current source is released
  /// first. Switching a paused round to motion establishes neutral but never
  /// resumes it; manual selection also cancels a pending calibration.
  Future<void> _setInputMode(_InputMode mode) async {
    if (_inputMode == mode || _mirrorBusy) return;
    if (_phase != _PlayPhase.idle && _phase != _PlayPhase.paused) return;
    // Release whatever the round on screen is holding, on whichever path it
    // runs: a direction the pads were holding must not stay held across a
    // change of how the round is steered.
    if (_isControllerMode) {
      _releaseMirrorInput();
    } else {
      _sendLocalRelease();
      _releaseAllInput();
    }
    if (mode == _InputMode.manual) _discardMotion();
    setState(() => _inputMode = mode);
    if (mode == _InputMode.motion && _phase == _PlayPhase.paused) {
      await _calibrateMotion();
    }
  }

  /// Read the advertised catalogue and the active round before offering a
  /// start or a seat. A missing session command is ordinary old firmware;
  /// a failed or unreadable exchange is retryable, not proof of an idle board.
  Future<void> _loadMirrorGames() async {
    final session = _connection.session;
    if (session == null || _mirrorLoading) return;
    final generation = ++_opGeneration;
    setState(() {
      // A seat broadcast can supersede a pending Start or Join mid-calibration.
      if (_motion != null) _discardMotion();
      _mirrorLoading = true;
      _mirrorListError = null;
    });
    try {
      if (_mirrorGameIds == null) {
        final advertised = await session.listGames();
        if (!_opStillValid(session, generation)) return;
        if (advertised == null) {
          setState(() {
            _mirrorUnsupported = true;
            _mirrorLoading = false;
          });
          return;
        }
        // Keep catalogue order and ignore every unrecognised id, including
        // games known to an older firmware but not supported by this app.
        final ids =
            kSupportedGameIds.where(advertised.contains).toList(growable: false);
        _mirrorGameIds = ids;
        if (_mirrorSelected == null && ids.isNotEmpty) {
          _mirrorSelected =
              ids.firstWhere((id) => id != 'probe', orElse: () => ids.first);
        }
      }
      final info = await session.gameSession();
      if (!_opStillValid(session, generation)) return;
      setState(() {
        _mirrorLoading = false;
        _mirrorSession = info;
      });
    } on BlePushException {
      // No verified game here: do not display arbitrary IDs in a wire refusal.
      if (!_opStillValid(session, generation)) return;
      _setListError('the mirror refused the request');
    } on TimeoutException {
      if (!_opStillValid(session, generation)) return;
      _setListError('the mirror did not answer');
    } catch (e) {
      // Either the reply was unreadable or the write failed; the mirror's own
      // link listener owns the connection, and the catalogue stays retryable.
      if (!_opStillValid(session, generation)) return;
      _setListError(e is FormatException
          ? 'the mirror sent an unexpected reply'
          : 'the game list could not be requested');
    }
  }

  /// Record a retryable catalogue failure with [reason] and stop the spinner.
  void _setListError(String reason) {
    setState(() {
      _mirrorLoading = false;
      _mirrorListError = reason;
    });
  }

  /// The mirror pushed a status line. Only a terminal notification for the
  /// round this screen started, the pause the mirror applies when input stops
  /// arriving, or a seat count that changed - which is how a two-phone round
  /// starts - changes the phase.
  void _onMirrorStatus(String line) {
    if (!mounted) return;
    final over = parseGameOver(line);
    if (over != null) {
      // Another game's end, or none of ours: it must not end this round.
      if (over != _mirrorGameId) return;
      _onMirrorTerminal();
      return;
    }
    final seats = parseGamePlayers(line);
    if (seats != null) {
      _onMirrorPlayers(seats.seats, seats.need);
      return;
    }
    if (line == 'game stopped') {
      _onMirrorStopped();
      return;
    }
    if (line == 'game resumed' && _mirrorGameId != null) {
      _onMirrorResumed();
      return;
    }
    if (line == 'game paused' && _mirrorGameId != null) {
      _onMirrorPaused();
    }
  }

  /// Another phone ended the shared round. The panel has gone back to its
  /// layout, so this screen goes back to its picker: a gamepad - or a seat
  /// offer - for a round the device is no longer running is a control surface
  /// for nothing.
  ///
  /// A stop this screen asked for is not handled here: that command's own
  /// acknowledgment owns the transition, and acting on the push as well would
  /// race it.
  void _onMirrorStopped() {
    if (!mounted || _phase == _PlayPhase.stopping) return;
    if (_mirrorGameId == null && _mirrorGame == null) {
      // The stop also supersedes a session reply still in flight. A list
      // still being fetched has not asked about the round yet.
      if (_mirrorSession != null || (_mirrorLoading && _mirrorGameIds != null)) {
        _opGeneration++;
        setState(() {
          if (_motion != null) _discardMotion();
          _mirrorSession = null;
          _mirrorLoading = false;
        });
      }
      return;
    }
    _opGeneration++;
    setState(_clearMirrorPlay);
    _showMessage('The round was stopped on the other phone.');
  }

  /// Another phone continued the shared round. This phone holds a seat in it,
  /// so its silence would freeze the round all over again: it starts playing
  /// from the state it was frozen in, with every control released.
  void _onMirrorResumed() {
    if (_phase != _PlayPhase.paused) return;
    setState(() {
      _phase = _PlayPhase.playing;
      _releaseAllInput();
      _lastMirrorSendMs = 0;
      _ticks = 0;
    });
    _gameplayFocus.requestFocus();
    _startMirrorSources();
  }

  /// A seat-count broadcast has no game id. A phone already controlling the
  /// round updates its seats; an observer must learn which round they are for.
  void _onMirrorPlayers(int seats, int need) {
    if (_phase == _PlayPhase.idle) {
      if (_mirrorGameIds != null) unawaited(_loadMirrorGames());
      return;
    }
    final previous = _mirrorSession;
    final started =
        _phase == _PlayPhase.waiting && _playerId != 0 && seats >= need;
    setState(() {
      _mirrorSession = MirrorSessionInfo(
        id: previous?.id ?? _mirrorGameId,
        seats: seats,
        need: need,
        state: started ? 'playing' : (previous?.state ?? 'waiting'),
        me: previous?.me ?? _playerId,
      );
      if (started) {
        _mirrorNeed = need;
        _playerId = _playerId == 0 ? 1 : _playerId;
      }
    });
    if (!started) return;
    // The last seat is filled, so the round this phone already holds a seat in
    // is running: the mirror opened its grace window when the seat was taken,
    // so a frame goes out at once rather than waiting for the first heartbeat.
    _enterMirrorPlaying(sendFirstFrame: true);
  }

  /// Move a two-phone round from waiting to running, starting the sources that
  /// keep it alive and - on the seat that just completed it - putting one
  /// input frame on the wire immediately, because the round's grace window
  /// opened when the last seat was filled.
  void _enterMirrorPlaying({required bool sendFirstFrame}) {
    if (_phase != _PlayPhase.waiting || _mirrorGame == null) return;
    setState(() {
      _phase = _PlayPhase.playing;
      _releaseAllInput();
      _lastMirrorSendMs = 0;
      _ticks = 0;
    });
    _gameplayFocus.requestFocus();
    _startMirrorSources();
    if (sendFirstFrame) _sendMirrorInput();
  }

  void _onMirrorTerminal() {
    if (_phase == _PlayPhase.starting ||
        _phase == _PlayPhase.pausing ||
        _phase == _PlayPhase.resuming) {
      // The round ended while a command was still in flight: `_pendingOver`
      // keeps the command's acknowledgment from reviving it as running or
      // merely paused.
      _pendingOver = true;
      return;
    }
    if (_phase != _PlayPhase.playing && _phase != _PlayPhase.paused) return;
    setState(() {
      _phase = _PlayPhase.over;
      _releaseMirrorInput();
      // A finished round keeps no tilt neutral: playing it again calibrates.
      _discardMotion();
    });
  }

  /// The mirror answered that the round it was asked about is already over.
  /// Nothing else can be done with a terminal session, so show it as ended
  /// rather than as a rejection.
  void _mirrorTerminalFromReply() {
    if (!mounted) return;
    setState(() {
      _phase = _PlayPhase.over;
      _releaseMirrorInput();
      _discardMotion();
    });
  }

  void _onMirrorPaused() {
    if (_phase == _PlayPhase.starting) {
      // The watchdog paused while the start was in flight; `game ok` must
      // leave the round paused, not running.
      _pendingPaused = true;
      return;
    }
    if (_phase != _PlayPhase.playing) return;
    setState(() {
      _phase = _PlayPhase.paused;
      _releaseMirrorInput();
    });
  }

  /// A join is offered only for the observed, advertised game, and Start
  /// only for an idle mirror. Check again after motion calibration: a seat
  /// offer or selection can disappear while the player holds the phone still.
  bool _canBeginMirrorRound(String id, {required bool join}) {
    if (_phase != _PlayPhase.idle ||
        _mirrorLoading ||
        _mirrorListError != null ||
        !_mirrorOffers(id)) {
      return false;
    }
    final round = _mirrorSession;
    if (!join) return round?.id == null;
    return round != null &&
        round.id == id &&
        (round.me > 0 || (round.state != 'over' && round.seats < round.need));
  }

  /// Start the requested game, or take a seat in that exact game. A wire
  /// join has no id argument, so neither its acknowledgment nor the seat
  /// report that follows may supply controls for a replacement round.
  Future<void> _beginMirrorRound(String id,
      {bool join = false, int? players}) async {
    final session = _connection.session;
    if (session == null || !_canBeginMirrorRound(id, join: join)) return;
    final preparing = _opGeneration;
    await _closeDiagnostics();
    if (!_opStillValid(session, preparing) ||
        !_canBeginMirrorRound(id, join: join)) {
      return;
    }
    if (!await _motionAllowsPlay()) return;
    if (!_opStillValid(session, preparing) ||
        !_canBeginMirrorRound(id, join: join)) {
      return;
    }
    final generation = ++_opGeneration;
    final seats = players ??
        (_playerMode == _PlayerMode.two && _mirrorTakesTwo(id) ? 2 : 1);
    _releaseMirrorInput();
    setState(() {
      _phase = _PlayPhase.starting;
      _mirrorGameId = id;
      _pendingOver = false;
      _pendingPaused = false;
      _pendingInterruption = false;
      _pendingInterruptionAutomatic = true;
      _latency = null;
      _roundTripMs = 0;
      _ticks = 0;
    });
    final MirrorGame game;
    try {
      game = join
          ? await session.joinGame()
          : await session.startGame(id, players: seats);
    } on BlePushException {
      if (!_opStillValid(session, generation)) return;
      setState(() {
        _phase = _PlayPhase.idle;
        _mirrorGameId = null;
      });
      _showMessage(join
          ? 'Could not join the round. Check the available seats.'
          : 'Could not start the game. Check the mirror’s current round.');
      unawaited(_loadMirrorGames());
      return;
    } catch (_) {
      if (_opStillValid(session, generation)) await _loseConnection();
      return;
    }
    if (!_opStillValid(session, generation)) return;
    if (game.id != id) {
      await _loseConnection();
      return;
    }
    final MirrorSessionInfo? info;
    try {
      info = await session.gameSession();
    } catch (_) {
      if (_opStillValid(session, generation)) await _loseConnection();
      return;
    }
    if (!_opStillValid(session, generation)) return;
    // Older mirrors may acknowledge a Start without supporting sessions.
    // A Join, however, must correspond to a real seat in the observed round.
    if ((info == null && join) ||
        (info != null && (info.id != id || info.me == 0))) {
      await _loseConnection();
      return;
    }
    final interrupted = _pendingInterruption;
    final reported = info ??
        MirrorSessionInfo(
          id: id,
          seats: 1,
          need: seats,
          state: seats > 1 ? 'waiting' : 'playing',
          me: 1,
        );
    setState(() {
      _mirrorGame = game;
      _playerId = reported.me;
      _mirrorNeed = reported.need;
      _mirrorSession = reported;
      _releaseAllInput();
      _held = List<int>.filled(game.controls.length, 0);
      _phase = _pendingOver || reported.state == 'over'
          ? _PlayPhase.over
          : _pendingPaused || reported.state == 'paused'
              ? _PlayPhase.paused
              : reported.state == 'waiting'
                  ? _PlayPhase.waiting
                  : _PlayPhase.playing;
      _pendingOver = false;
      _pendingPaused = false;
      _pendingInterruption = false;
    });
    _recomputeHeld();
    if (_inputMode == _InputMode.motion && !_tiltDrivesAxes) {
      _discardMotion();
      setState(() => _inputMode = _InputMode.manual);
      _showMessage("This mirror's firmware does not support tilt control; "
          'update the firmware to play with motion');
    }
    _gameplayFocus.requestFocus();
    if (_phase == _PlayPhase.waiting) return;
    if (_phase != _PlayPhase.playing) {
      _releaseMirrorInput();
      return;
    }
    if (interrupted) {
      unawaited(_pauseMirrorGame(automatic: _pendingInterruptionAutomatic));
      return;
    }
    _startMirrorSources();
  }

  /// Give up waiting and play this round alone: stop the held round and start
  /// it again with the one seat, so the round that was waiting for a partner
  /// becomes an ordinary solo round against the computer's paddle.
  Future<void> _playMirrorSolo() async {
    final session = _connection.session;
    final id = _mirrorGame?.id ?? _mirrorGameId;
    if (session == null || id == null || _mirrorBusy) return;
    final generation = _opGeneration + 1;
    final stopped = await _stopMirrorGame();
    if (!stopped || !_opStillValid(session, generation)) return;
    if (_phase != _PlayPhase.idle) return;
    if (!identical(_connection.session, session)) return;
    await _beginMirrorRound(id, players: 1);
  }

  /// Stop the mirror's game. The local round is cleared only once the device
  /// has acknowledged the stop: tapping Stop while the reply is in flight must
  /// not make the screen forget which round it is looking at.
  ///
  /// Returns true when the device acknowledged the stop (the screen is back
  /// at its setup view).
  Future<bool> _stopMirrorGame({String? observedId}) async {
    final session = _connection.session;
    if (session == null) {
      if (mounted) setState(_clearMirrorPlay);
      return true;
    }
    if (_mirrorBusy) return false;
    // Nothing to stop: the device answers "game error no game", and the
    // screen must not sit in `stopping` over a round that never existed.
    if (observedId != null) {
      // Only an explicit Stop may end a round this screen is not driving.
      if (_mirrorSession?.id != observedId || _mirrorOffers(observedId)) {
        return false;
      }
    } else if (_mirrorGame == null && _mirrorGameId == null) {
      return true;
    }
    final preparingGeneration = _opGeneration;
    await _closeDiagnostics();
    if (!_opStillValid(session, preparingGeneration) || _mirrorBusy) {
      return false;
    }
    if (observedId != null && _mirrorSession?.id != observedId) return false;
    final generation = ++_opGeneration;
    final previous = _phase;
    setState(() => _phase = _PlayPhase.stopping);
    _releaseMirrorInput();
    try {
      await session.stopGame();
    } on BlePushException catch (e) {
      // The device answered and refused: keep the last acknowledged state and
      // show why.
      if (!_opStillValid(session, generation)) return false;
      setState(() => _phase = previous);
      _showMessage(observedId == null
          ? 'Could not stop the game: ${e.message}'
          : 'The mirror could not stop this game.');
      return false;
    } on TimeoutException {
      if (!_opStillValid(session, generation)) return false;
      await _loseConnection();
      return false;
    } on FormatException {
      if (!_opStillValid(session, generation)) return false;
      await _loseConnection();
      return false;
    } catch (_) {
      if (!_opStillValid(session, generation)) return false;
      await _loseConnection();
      return false;
    }
    if (!_opStillValid(session, generation)) return false;
    setState(_clearMirrorPlay);
    return true;
  }

  /// Pause the mirror's round. The device freezes the simulation where it is;
  /// this screen releases every control and stops its own sources instead of
  /// drawing a paused-looking gamepad over a running game.
  ///
  /// [automatic] marks an interruption the player did not ask for. Firmware
  /// that refuses to pause is then stopped - unattended play is worse than an
  /// ended round - while a pause the player asked for reports the refusal and
  /// keeps playing.
  Future<void> _pauseMirrorGame({required bool automatic}) async {
    final session = _connection.session;
    if (session == null) return;
    if (_phase != _PlayPhase.playing) return;
    final preparingGeneration = _opGeneration;
    await _closeDiagnostics();
    if (!_opStillValid(session, preparingGeneration) ||
        _phase != _PlayPhase.playing) {
      return;
    }
    final generation = ++_opGeneration;
    setState(() => _phase = _PlayPhase.pausing);
    _releaseMirrorInput();
    try {
      await session.pauseGame();
    } on BlePushException catch (e) {
      if (!_opStillValid(session, generation)) return;
      if (e.message == _gameOverReason) {
        // The device says the round is finished; there is nothing to pause.
        _mirrorTerminalFromReply();
        return;
      }
      if (automatic &&
          e.message == 'Update the mirror firmware to use Pause.') {
        await _stopAfterPauseRefusal(session, generation);
        return;
      }
      // A pause the player asked for: the round is still live, so put the
      // heartbeat back with every control released and show the device's
      // reason - `Update the mirror firmware to use Pause.` for firmware that
      // has no pause at all. Nothing here pretends the game is paused.
      if (!_opStillValid(session, generation)) return;
      _restorePlayingAfterRefusal('Could not pause the game: ${e.message}');
      return;
    } on TimeoutException {
      if (!_opStillValid(session, generation)) return;
      await _loseConnection();
      return;
    } on FormatException {
      if (!_opStillValid(session, generation)) return;
      await _loseConnection();
      return;
    } catch (_) {
      if (!_opStillValid(session, generation)) return;
      await _loseConnection();
      return;
    }
    if (!_opStillValid(session, generation)) return;
    if (_pendingOver) {
      // The round ended while the pause was in flight; the acknowledgment
      // must not bring it back as merely paused.
      _pendingOver = false;
      _mirrorTerminalFromReply();
      return;
    }
    setState(() => _phase = _PlayPhase.paused);
  }

  /// Firmware refused to pause an interruption. Stop the round instead: the
  /// player is not there to play it, and the mirror must not keep it running.
  /// Stopping is the acknowledged path, so the screen reports exactly what
  /// happened and returns to setup.
  Future<void> _stopAfterPauseRefusal(
      BleSession session, int generation) async {
    if (!_opStillValid(session, generation)) return;
    setState(() => _phase = _PlayPhase.stopping);
    try {
      await session.stopGame();
    } catch (_) {
      if (!_opStillValid(session, generation)) return;
      await _loseConnection();
      return;
    }
    if (!_opStillValid(session, generation)) return;
    setState(_clearMirrorPlay);
    _showMessage('This firmware cannot pause; the game was stopped.');
  }

  /// A refusal of a pause the player asked for: the round never stopped, so
  /// the heartbeat comes back with every control released, and the reason
  /// stays on screen.
  void _restorePlayingAfterRefusal(String message) {
    setState(() {
      _phase = _PlayPhase.playing;
      _releaseAllInput();
    });
    _startMirrorSources();
    _showMessage(message);
  }

  /// Resume the mirror's round after the device acknowledged the pause. The
  /// sources that were stopped with the pause - the heartbeat and the sensor
  /// subscription - come back only here, so a resume that was never
  /// acknowledged leaves the round untouched and frozen.
  ///
  /// A motion round that has no mapper left - the app was suspended, or the
  /// player switched to motion just now - establishes neutral first, behind
  /// the same "hold the phone still" view the first start uses.
  Future<void> _resumeMirrorGame() async {
    final session = _connection.session;
    if (session == null) return;
    if (_phase != _PlayPhase.paused) return;
    final preparingGeneration = _opGeneration;
    await _closeDiagnostics();
    if (!_opStillValid(session, preparingGeneration) ||
        _phase != _PlayPhase.paused) {
      return;
    }
    if (!await _motionAllowsPlay()) return;
    if (!_opStillValid(session, preparingGeneration) ||
        _phase != _PlayPhase.paused) {
      return;
    }
    final generation = ++_opGeneration;
    setState(() => _phase = _PlayPhase.resuming);
    try {
      await session.resumeGame();
    } on BlePushException catch (e) {
      if (!_opStillValid(session, generation)) return;
      if (e.message == _gameOverReason) {
        // A terminal session cannot be resumed.
        _mirrorTerminalFromReply();
        return;
      }
      if (e.message == _gameWaitingReason) {
        // The round is short of a seat. The device is holding it, so the
        // frozen board stays and the way forward is named rather than left as
        // a generic refusal.
        if (!_opStillValid(session, generation)) return;
        setState(() => _phase = _PlayPhase.paused);
        _showMessage('This round needs both phones. The other phone must join '
            'again before it can continue.');
        return;
      }
      // Still paused on the device: keep the frozen view and say why.
      if (!_opStillValid(session, generation)) return;
      setState(() => _phase = _PlayPhase.paused);
      _showMessage('Could not resume the game: ${e.message}');
      return;
    } on TimeoutException {
      if (!_opStillValid(session, generation)) return;
      await _loseConnection();
      return;
    } on FormatException {
      if (!_opStillValid(session, generation)) return;
      await _loseConnection();
      return;
    } catch (_) {
      if (!_opStillValid(session, generation)) return;
      await _loseConnection();
      return;
    }
    if (!_opStillValid(session, generation)) return;
    if (_pendingOver) {
      _pendingOver = false;
      _mirrorTerminalFromReply();
      return;
    }
    final interrupted = _pendingInterruption;
    final interruptedAutomatic = _pendingInterruptionAutomatic;
    setState(() {
      _phase = _PlayPhase.playing;
      _pendingInterruption = false;
      _pendingInterruptionAutomatic = true;
      // Nothing held while paused may leak into the resumed round, and the
      // heartbeat starts a fresh interval.
      _releaseAllInput();
      _lastMirrorSendMs = 0;
      _ticks = 0;
    });
    _gameplayFocus.requestFocus();
    _startMirrorSources();
    if (interrupted) {
      // The player walked away again while the resume was in flight.
      unawaited(_pauseMirrorGame(automatic: interruptedAutomatic));
    }
  }

  /// Stop the mirror's game on the way out of the route. There is nothing
  /// left to report a rejection to, so the outcome is discarded.
  Future<void> _stopMirrorOnLeave(BleSession session) async {
    try {
      await session.stopGame();
    } catch (_) {
      // The route is gone; a rejection or a dead link has nowhere to go.
    }
  }

  /// Start over: one serialized stop-then-start for the round that is on
  /// screen, using the id captured before the stop so a replaced picker
  /// cannot redirect it.
  Future<void> _restartMirrorGame() async {
    final session = _connection.session;
    final id = _mirrorGame?.id ?? _mirrorGameId;
    if (session == null || id == null || _mirrorBusy) return;
    final generation = _opGeneration + 1;
    final stopped = await _stopMirrorGame();
    if (!stopped || !_opStillValid(session, generation)) return;
    // The stop must have been acknowledged on the same link before a new
    // round is opened; otherwise the screen shows what the device last
    // acknowledged.
    if (_phase != _PlayPhase.idle) return;
    if (!identical(_connection.session, session)) return;
    await _beginMirrorRound(id);
  }

  /// Whether a round that is about to start may run with the current
  /// controller mode. Motion mode calibrates first: a mapper that never
  /// established neutral - or a sensor that failed - declines the start
  /// instead of starting a round nothing can steer.
  Future<bool> _ensureMotionReady() async {
    if (_inputMode != _InputMode.motion) return true;
    // A local round's controls are known from the catalogue before it starts,
    // so a game that declares no accelerometer axis is caught here rather than
    // started unsteerable. A mirror only reports its controls with the start
    // acknowledgment, which is why that path keeps its own check after the
    // reply.
    if (!_isControllerMode && !_tiltDrivesAxes) {
      _failMotion('This game does not take tilt; use the on-screen pads');
      return false;
    }
    if (_motion?.calibrated ?? false) return true;
    return _calibrateMotion();
  }

  /// Establish neutral for a motion round: build a fresh mapper, subscribe to
  /// the accelerometer, and wait for the player to hold the phone still long
  /// enough for its samples to define "level". Returns false when the player
  /// cancelled or the sensor never reported.
  ///
  /// The sensor is proven to report before any of that. A device without a
  /// working accelerometer cannot establish neutral, and asking its owner to
  /// hold still to discover that is time spent on nothing; the probe is shared
  /// by the screen, so the question is asked once for all of them.
  Future<bool> _calibrateMotion() async {
    if (_motionPhase == _MotionPhase.calibrating) return false;
    final session = _connection.session;
    final generation = _opGeneration;
    final present = await _tilt.present();
    if (!_opStillValidSession(session) || generation != _opGeneration) {
      return false;
    }
    if (!present) {
      _failMotion();
      return false;
    }
    // The await above is the one place another action can land first: a mode
    // change, or a round that went away while the sensor was being asked.
    if (_inputMode != _InputMode.motion) return false;
    _detachMotion();
    _calibrationSamples = 0;
    _motion = MotionControl();
    final request = Completer<bool>();
    _calibration = request;
    setState(() => _motionPhase = _MotionPhase.calibrating);
    _attachMotion();
    _restartCalibrationWatchdog(_motionGeneration);
    _restartStillTimer();
    final motionGeneration = _motionGeneration;
    final ok = await request.future;
    if (!_opStillValidSession(session) ||
        generation != _opGeneration ||
        motionGeneration != _motionGeneration) {
      return false;
    }
    if (identical(_calibration, request)) _calibration = null;
    _calibrationTimer?.cancel();
    _calibrationTimer = null;
    if (_motionPhase == _MotionPhase.calibrating) {
      setState(() => _motionPhase = _MotionPhase.off);
    }
    return ok;
  }

  /// Subscribe the mapper the round is steered by. Idempotent, so a resume
  /// re-attaches the subscription a pause detached without rebuilding the
  /// neutral the round was calibrated with.
  void _attachMotion() {
    final motion = _motion;
    if (motion == null || _motionSub != null) return;
    final generation = ++_motionGeneration;
    _motionSub = accelerometerEventStream(
      samplingPeriod: SensorInterval.gameInterval,
    ).listen(
      (event) => _onMotionSample(generation, motion, event),
      onError: (Object _) => _onMotionFailure(generation),
    );
    // The gyroscope is what lets the mapper tell a translation from a tilt: the
    // accelerometer alone reads the hand's acceleration as gravity. A device
    // without one is handled, not refused — see _onGyroFailure.
    _gyroSub = gyroscopeEventStream(
      samplingPeriod: SensorInterval.gameInterval,
    ).listen(
      (event) => _onGyroSample(generation, motion, event),
      onError: (Object _) => _onGyroFailure(generation),
    );
  }

  /// Stop reading tilt but keep the mapper: a pause detaches the sensor and
  /// the resume carries on with the neutral this round already has.
  void _detachMotion() {
    _motionSub?.cancel();
    _motionSub = null;
    _gyroSub?.cancel();
    _gyroSub = null;
    // Anything already queued belongs to the subscription just dropped.
    _motionGeneration++;
  }

  /// Forget the mapper as well as the subscription: the round ended (or ended
  /// up manual), the app was suspended, or the player asked for a fresh
  /// calibration. The next motion round establishes neutral again.
  void _discardMotion() {
    _detachMotion();
    _motion = null;
    _calibrationTimer?.cancel();
    _calibrationTimer = null;
    _calibrationStillTimer?.cancel();
    _calibrationStillTimer = null;
    // Re-detected from the next round's own subscription: the message
    // (_gyroWarned) is said once, but whether this round has a gyroscope is a
    // question each round asks its own stream.
    _gyroUnavailable = false;
    _motionPhase = _MotionPhase.off;
    _finishCalibration(false);
  }

  /// Complete a pending calibration, if there is one. Cancelling and failing
  /// both report false, so no caller starts a round on a mapper that never
  /// established neutral.
  void _finishCalibration(bool ok) {
    final request = _calibration;
    _calibration = null;
    if (request != null && !request.isCompleted) request.complete(ok);
  }

  /// Restart the "the sensor went quiet" watchdog around a pending
  /// calibration. Two seconds without a sample means neutral is not going to
  /// arrive, and no game may start on a mapper that has none.
  void _restartCalibrationWatchdog(int generation) {
    _calibrationTimer?.cancel();
    _calibrationTimer =
        Timer(const Duration(seconds: 2), () => _onMotionFailure(generation));
  }

  /// Start the "this hold is not becoming still" budget. Unlike the watchdog,
  /// this one is not restarted by samples: it is the time the player gets to
  /// stop moving, and samples arriving is exactly what it is watching.
  void _restartStillTimer() {
    _calibrationStillTimer?.cancel();
    _calibrationStillTimer = Timer(_calibrationStill, _onCalibrationStalled);
  }

  /// The hold never became still enough for neutral to be established. Nothing
  /// is wrong with the sensors — the phone was moving throughout — so the
  /// round is left on motion mode for another attempt rather than pushed to
  /// manual controls.
  void _onCalibrationStalled() {
    if (!mounted || _motionPhase != _MotionPhase.calibrating) return;
    // _discardMotion only mutates: without a rebuild the calibration view would
    // stay on screen with nothing left driving it.
    setState(_discardMotion);
    _showMessage('Could not calibrate: hold the phone still');
  }

  /// One accelerometer sample. While neutral is still pending the sample only
  /// feeds the mapper (and the "hold still" progress); once the round is live
  /// the same values drive it through the ordinary source path.
  void _onMotionSample(
    int generation,
    MotionControl motion,
    AccelerometerEvent event,
  ) {
    if (!mounted || generation != _motionGeneration) return;
    motion.addAccelSample(event.x, event.y, event.z, stamp: event.timestamp);
    if (_motionPhase == _MotionPhase.calibrating) {
      if (!motion.calibrated) {
        // A sample also proves the sensor is reporting: the watchdog restarts.
        // The progress counts only the samples the mapper accepted, so a phone
        // moving through the hold reads as the hold it is: a player who moves
        // cannot be shown 20/20 and then steered from a wrong middle.
        _restartCalibrationWatchdog(generation);
        final int accepted = motion.calibrationProgress;
        if (accepted != _calibrationSamples) {
          setState(() => _calibrationSamples = accepted);
        }
        return;
      }
      _calibrationTimer?.cancel();
      _calibrationTimer = null;
      _calibrationStillTimer?.cancel();
      _calibrationStillTimer = null;
      _calibrationSamples = _calibrationTarget;
      setState(() => _motionPhase = _MotionPhase.off);
      _finishCalibration(true);
      // A missing gyroscope is said now rather than during the hold, where it
      // would be read over a count the player is trying to finish.
      _warnNoGyroscope();
      return;
    }
    // A paused, finished, or superseded round takes no input.
    if (_phase != _PlayPhase.playing) return;
    // The angle the phone is held at is the position the round is driven to.
    // Which axes a round takes is its own declaration, on the mirror and in
    // the local simulation alike: a round that declares no accelerometer axis
    // cannot be steered by tilt, and motion mode is refused before it starts
    // (see _motionUnavailable).
    _setAxis('TiltX', motion.posX);
    _setAxis('TiltY', motion.posY);
  }

  /// One gyroscope sample. It goes to the same mapper, which uses it to carry
  /// the estimate through a movement the accelerometer would read as a tilt;
  /// it is never the reason a round cannot be steered.
  void _onGyroSample(
    int generation,
    MotionControl motion,
    GyroscopeEvent event,
  ) {
    if (!mounted || generation != _motionGeneration) return;
    motion.addGyroSample(event.x, event.y, event.z, stamp: event.timestamp);
    if (_motionPhase == _MotionPhase.calibrating) return;
    if (_phase != _PlayPhase.playing) return;
    // A gyro sample can move the position on its own — that is the point of
    // fusing it — so it drives the axes exactly as an accelerometer sample
    // does. The 20 ms send throttle collapses the two streams into one write.
    _setAxis('TiltX', motion.posX);
    _setAxis('TiltY', motion.posY);
  }

  /// The gyroscope reported that this device has none. That is a degradation,
  /// not a failure: the mapper falls back to the accelerometer alone, the
  /// round runs, and the player is told.
  void _onGyroFailure(int generation) {
    if (!mounted || generation != _motionGeneration) return;
    _motion?.gyroscopeUnavailable();
    if (_gyroUnavailable) return;
    // The caption reads this, so it is a rebuild and not just a flag.
    setState(() => _gyroUnavailable = true);
    if (_motionPhase == _MotionPhase.calibrating) return;
    _warnNoGyroscope();
  }

  /// Say once that tilt is running on the accelerometer alone. Without a gyro
  /// the mapper cannot tell a brisk hand movement from a tilt, and pretending
  /// otherwise would be the silent degradation the motion contract exists to
  /// avoid.
  void _warnNoGyroscope() {
    if (!_gyroUnavailable || _gyroWarned) return;
    _gyroWarned = true;
    _showMessage(
        'No gyroscope on this device: moving the phone will still read as tilt');
  }

  /// The accelerometer failed, or stopped reporting while neutral was still
  /// pending. Guarded by the subscription generation: an error from a
  /// subscription already dropped belongs to the round that was replaced.
  void _onMotionFailure(int generation) {
    if (!mounted || generation != _motionGeneration) return;
    _failMotion();
  }

  /// Give up on tilt for the round on screen: the mapper and its sensor go,
  /// every held control is released, the round is put on the pads, and the
  /// player is told why. [message] names a reason the screen knows better than
  /// "motion is unavailable".
  void _failMotion(
      [String message = 'Motion unavailable; use manual controls']) {
    _discardMotion();
    _releaseAllInput();
    _sendReleasePacket();
    setState(() => _inputMode = _InputMode.manual);
    _showMessage(message);
  }

  /// The player declined to hold the phone still, or reached for the pad
  /// instead: stop reading tilt and leave the round where it was.
  void _cancelCalibration({required bool manual}) {
    _discardMotion();
    setState(() {
      if (manual) _inputMode = _InputMode.manual;
    });
  }

  /// The controls of the local round on screen, or of the game the picker has
  /// selected while nothing is running: the catalogue states a game's controls
  /// before its session exists, so motion can be refused for a game that
  /// declares no accelerometer axis without opening one.
  Iterable<GameControl> get _localCatalogueControls =>
      (_localGame ?? _localSelection)?.controls ?? const <GameControl>[];

  /// The tilt axes of the round on screen, by wire label. The mirror's
  /// controls and the local catalogue's are separate types - one comes off the
  /// wire, the other off the FFI - so each is walked as itself.
  Set<String> get _tiltAxes {
    final out = <String>{};
    if (_isControllerMode) {
      for (final control in _mirrorGame?.controls ?? const <MirrorControl>[]) {
        if (control.isAxis && _tiltLabels.contains(control.label)) {
          out.add(control.label);
        }
      }
      return out;
    }
    for (final control in _localCatalogueControls) {
      if (control.isAxis && _tiltLabels.contains(control.label)) {
        out.add(control.label);
      }
    }
    return out;
  }

  /// Whether the round on screen can be steered by tilt at all.
  bool get _tiltDrivesAxes => _tiltAxes.isNotEmpty;

  /// Why motion mode cannot be used for the round on screen, or null when it
  /// can. The device comes first, because a phone whose accelerometer does not
  /// report cannot steer anything, whatever the round declares and whatever the
  /// firmware supports. After that: a mirror running firmware that predates
  /// positional tilt declares no accelerometer axis, and is told so rather than
  /// left silently unsteerable.
  String? get _motionUnavailable {
    if (_tilt.status == false) {
      return 'No tilt sensor on this device: the on-screen pads steer the game.';
    }
    if (_isControllerMode) {
      final game = _mirrorGame;
      if (game == null) return null; // no round yet: setup offers both modes
      if (_tiltDrivesAxes) return null;
      return 'This mirror\'s firmware does not support tilt control. '
          'Update the firmware to play with motion.';
    }
    if (_localCatalogueControls.isEmpty) return null;
    if (_tiltDrivesAxes) return null;
    return 'This game does not take tilt.';
  }

  /// Set one of the round's tilt axes, by wire label, to a position in
  /// -32767..32767 ([MotionControl.idle] when nobody is driving it). The
  /// control's own index is found on whichever path the round runs on, so a
  /// local round and a mirror round are driven by the same code.
  ///
  /// Tilt is sampled far faster than either path needs, so a changed axis is
  /// sent at most once per 20 ms while the readout follows every sample; the
  /// 100 ms heartbeat carries the newest value in between.
  void _setAxis(String label, int value) {
    if (!_tiltLabels.contains(label)) return;
    final index = _indexOfWire(label);
    if (index == null || index >= _held.length) return;
    if (!_isAxisAt(index)) return;
    if (_axes[index] == value) return;
    _axes[index] = value;
    // The resolved state follows every sample; only the *send* is throttled.
    // Leaving this behind the throttle would leave the local ticker's frame
    // and the mirror's next heartbeat carrying a stale position.
    _recomputeHeld();
    if (mounted) setState(() {});
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastAxisSendMs < 20) return;
    _lastAxisSendMs = now;
    _dispatchInput();
  }

  /// The index of the control declared under [label] on the round on screen,
  /// or null when it declares none.
  int? _indexOfWire(String label) {
    if (_isControllerMode) {
      final game = _mirrorGame;
      if (game == null) return null;
      for (var i = 0; i < game.controls.length; i++) {
        if (game.controls[i].label == label) return i;
      }
      return null;
    }
    for (var i = 0; i < _localControls.length; i++) {
      if (_localControls[i].label == label) return i;
    }
    return null;
  }

  /// Send the current full input state to the mirror immediately. Edges call
  /// this on every press/release so a quick tap is never sampled away.
  void _sendMirrorInput() {
    final session = _connection.session;
    if (session == null || _mirrorGame == null) return;
    // Only a live round takes input: a paused, finished, or transitioning
    // session must never be moved by a stray held pad.
    if (_phase != _PlayPhase.playing) return;
    unawaited(session.sendGameInput(_held));
  }

  // ------------------------------------------------- display & diagnostics

  /// Poll the mirror's latency numbers for the open Display & diagnostics
  /// sheet. One request at a time, best effort: a dead link or firmware that
  /// does not answer leaves the readout stale, and the sheet is the only
  /// caller - a plain round never polls.
  Future<void> _refreshLatency() async {
    final session = _connection.session;
    if (session == null) return;
    final generation = _opGeneration;
    try {
      final lat = await session.getLatency();
      if (!_opStillValid(session, generation) || !_diagSheetOpen) return;
      final rtt = await session.measureRoundTrip();
      if (!_opStillValid(session, generation) || !_diagSheetOpen) return;
      _latency = lat;
      _roundTripMs = rtt.inMilliseconds;
      _diagRevision.value++;
    } catch (_) {
      // A dead link or older firmware leaves the optional readout unchanged.
    }
  }

  /// Ask for one diagnostic exchange, unless one is already in flight: the
  /// sheet's numbers must not queue up behind each other.
  void _pollDiagnostics() {
    if (!_diagSheetOpen || _diagPending != null) return;
    final request = _refreshLatency();
    _diagPending = request;
    unawaited(request.whenComplete(() {
      if (identical(_diagPending, request)) _diagPending = null;
    }));
  }

  /// Start polling while the sheet is open. Latency is a diagnostic, not part
  /// of playing: nothing polls it unless the player is looking at it.
  void _startLatencyPoll() {
    _stopLatencyPoll();
    if (!_diagSheetOpen) return;
    _pollDiagnostics();
    _latencyTimer =
        Timer.periodic(const Duration(seconds: 1), (_) => _pollDiagnostics());
  }

  void _stopLatencyPoll() {
    _latencyTimer?.cancel();
    _latencyTimer = null;
  }

  /// Open the Display & diagnostics sheet: the panel size and the display
  /// settings that used to sit on the play surface, plus the round's tick
  /// count and the mirror's latency. The round is paused first, so nothing is
  /// running behind an open sheet.
  Future<void> _openDiagnostics() async {
    if (_diagSheetOpen) return;
    if (!await _pauseForModal() || !mounted) return;
    _diagSheetOpen = true;
    _startLatencyPoll();
    await _showModal<Object?>(
      () => showModalBottomSheet<Object?>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (context) => _buildDiagnosticsSheet(),
      ),
    );
    if (!mounted) return;
    _diagSheetOpen = false;
    _stopLatencyPoll();
  }

  /// Close the sheet if it is up and wait for the diagnostic request in
  /// flight. Every game transition calls this first, so a latency exchange can
  /// never interleave with a start, stop, pause, or resume.
  Future<void> _closeDiagnostics() async {
    if (_diagSheetOpen) {
      _diagSheetOpen = false;
      _stopLatencyPoll();
      if (mounted) await Navigator.of(context).maybePop();
    }
    final pending = _diagPending;
    if (pending != null) await pending;
  }

  Widget _buildDiagnosticsSheet() {
    final controller = widget.controller;
    return AnimatedBuilder(
      // The controller carries the shared veneer/LED settings; the revision
      // carries the numbers this screen polls.
      animation: Listenable.merge(<Listenable?>[controller, _diagRevision]),
      builder: (context, _) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          key: const ValueKey<String>('diagnostics-sheet'),
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              'Display & diagnostics',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            if (_isControllerMode)
              _diagnosticsRow(
                'Panel',
                _connection.panelWidth > 0 && _connection.panelHeight > 0
                    ? '${_connection.panelWidth}x${_connection.panelHeight}'
                    : 'not reported',
              )
            else
              DropdownButton<int>(
                key: const ValueKey<String>('panel-size'),
                value: _sizeIndex,
                isExpanded: true,
                items: <DropdownMenuItem<int>>[
                  for (var i = 0; i < _panelSizes.length; i++)
                    DropdownMenuItem<int>(
                      value: i,
                      child: Text(_panelSizes[i].label),
                    ),
                ],
                onChanged: _localRound
                    ? null
                    : (value) {
                        if (value == null) return;
                        setState(() => _sizeIndex = value);
                        _diagRevision.value++;
                      },
              ),
            _diagnosticsRow('Ticks', '$_ticks'),
            if (_isControllerMode)
              _diagnosticsRow('Link', _latencyRowValue())
            else
              _diagnosticsRow('Link', 'not connected'),
            if (controller != null) ...<Widget>[
              const Divider(),
              Row(
                children: <Widget>[
                  const Text('veneer', style: TextStyle(fontSize: 12)),
                  Expanded(
                    child: Slider(
                      value: controller.veneer,
                      min: 0,
                      max: 100,
                      onChanged: (v) => controller.veneer = v,
                    ),
                  ),
                ],
              ),
              Row(
                children: <Widget>[
                  const Text('LED', style: TextStyle(fontSize: 12)),
                  Switch(
                    value: controller.ledPixels,
                    onChanged: (v) => controller.ledPixels = v,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// The mirror numbers as one line: round trip first, then what the device
  /// reports about its own connection and render path.
  String _latencyRowValue() {
    final lat = _latency;
    final parts = <String>[
      'RTT ${_roundTripMs}ms',
      if (lat != null) 'conn ${lat.connItvlMs}ms',
      if (lat != null)
        'input->render ${(lat.inputToRenderUs / 1000).toStringAsFixed(1)}ms',
    ];
    return parts.join('  |  ');
  }

  Widget _diagnosticsRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
              width: 72,
              child: Text(label, style: const TextStyle(fontSize: 12))),
          Expanded(
            child: Text(value, style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------ help sheet

  /// Open Help: what this round asks for, which controls do it, and the keys
  /// that reach them. The round is paused first and stays paused afterwards,
  /// so nothing runs while the player reads.
  Future<void> _openHelp() async {
    if (!await _pauseForModal() || !mounted) return;
    await _showModal<Object?>(
      () => showModalBottomSheet<Object?>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (context) => _buildHelpSheet(),
      ),
    );
  }

  Widget _buildHelpSheet() {
    final id = _copyGameId;
    final name = id == null ? 'No game selected' : _gameLabel(id);
    final goal = _gameCopy[id]?.goal;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      child: Column(
        key: const ValueKey<String>('game-help-sheet'),
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text('Help', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(name, style: Theme.of(context).textTheme.titleSmall),
          if (goal != null) ...<Widget>[
            const SizedBox(height: 4),
            Text(goal),
          ],
          // Where the round is shown. The setup view states it in one line
          // above the picker; the sentence that used to sit under the mirror's
          // picker belongs here, with the long-form explanation.
          if (id != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              _isControllerMode
                  ? "Shown on the mirror's panel; this phone is the gamepad."
                  : 'Shown on the preview panel on this screen.',
              style: const TextStyle(fontSize: 13, color: Colors.grey),
            ),
          ],
          const SizedBox(height: 12),
          _buildControlSummary(id),
          const SizedBox(height: 12),
          const Text(
            'Space starts or replays a round. In games with Shoot, press Space '
            'to fire. P or Escape pauses and resumes. Restart or Choose game '
            'asks before discarding an unfinished round.',
            style: TextStyle(fontSize: 13, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  /// What the player can press, as the pads label it: the human name plus the
  /// keys that reach it. Axis controls are tilt, not buttons, and a game this
  /// build does not know has no controls to name.
  ///
  /// [compact] lays the same entries out as a wrapping run instead of one per
  /// line: the setup view has a phone screen to fit the picker, the details,
  /// the steering mode and the start action on, and it is the same list either
  /// way. Help keeps one entry per line, where there is room for it.
  Widget _buildControlSummary(String? id,
      {String? keyName, bool compact = false}) {
    if (id == null) return const SizedBox.shrink();
    final labels = _copyControlLabels(id);
    if (labels.isEmpty) return const SizedBox.shrink();
    return Column(
      key: keyName == null ? null : ValueKey<String>(keyName),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const Text('Controls',
            style: TextStyle(fontSize: 12, color: Colors.grey)),
        const SizedBox(height: 4),
        if (compact)
          Wrap(
            spacing: 16,
            runSpacing: 2,
            children: <Widget>[
              for (final wire in labels)
                Text(_controlLabel(wire),
                    style: const TextStyle(fontSize: 13)),
            ],
          )
        else
          for (final wire in labels)
            Text(
              _controlLabel(wire),
              style: const TextStyle(fontSize: 13),
            ),
      ],
    );
  }

  /// One control as the copy lists it: the human name, the keys that reach it,
  /// or "tilt" for an axis that has no key.
  String _controlLabel(String wire) {
    final hint = _keyHints[wire];
    if (hint != null) return '$wire  -  $hint';
    return _tiltLabels.contains(wire) ? '$wire  -  tilt' : wire;
  }

  /// The controls to describe on screen: the running round's own when there is
  /// one, the local catalogue's for the selected game otherwise. Without a
  /// local renderer the mirror supplies its controls in the start/join reply.
  List<String> _copyControlLabels(String id) {
    final mirror = _mirrorGame;
    if (_isControllerMode && mirror != null && mirror.id == id) {
      return <String>[for (final c in mirror.controls) c.label];
    }
    return <String>[
      for (final c in _games[id]?.controls ?? const <GameControl>[]) c.label,
    ];
  }

  /// The game the copy on screen describes: the round that is on screen when
  /// one is, otherwise whatever the picker currently selects.
  String? get _copyGameId {
    if (_isControllerMode) {
      if (_mirrorLoading || _mirrorListError != null) return null;
      final id = _mirrorGameId ?? _mirrorSession?.id ?? _mirrorPlayableSelection;
      return _mirrorOffers(id) ? id : null;
    }
    return (_localGame ?? _localSelection)?.id;
  }

  String _gameLabel(String id) => _gameCopy[id]!.name;

  void _onTick(Duration elapsed) {
    final mirrorGame = _mirrorGame;
    if (mirrorGame != null) {
      // Controller mode: press/release edges are sent immediately by the pad
      // handlers, so the ticker only keeps a slow heartbeat as loss recovery.
      // A held button keeps moving on the mirror without any resend: the game
      // retains the press until a release arrives.
      if (_phase != _PlayPhase.playing) return;
      _ticks++;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastMirrorSendMs >= 100) {
        _lastMirrorSendMs = now;
        _sendMirrorInput();
      }
      return;
    }

    final engine = _engine;
    if (engine == null || _phase != _PlayPhase.playing || _isControllerMode) {
      return;
    }

    _ticks++;
    final dt = _lastTime == Duration.zero
        ? const Duration(milliseconds: 16)
        : elapsed - _lastTime;
    _lastTime = elapsed;

    // Feed held state every frame so motion continues while held. The full
    // held state is delivered each frame (every control, pressed or not),
    // which is the contract the runtime's held-input tests pin down; the pad
    // and key edges have already sent their own transitions the moment they
    // arrived, so a short tap is not sampled away here.

    final ms = dt.inMilliseconds.clamp(1, 100);
    final bool over;
    try {
      _sendLocalInput();
      engine.step(ms);
      over = engine.isOver;
    } on StateError {
      _failLocalRound('the game stopped responding');
      return;
    }
    if (over) {
      // Terminal: the round stops stepping here, so nothing is simulated
      // past the state the player finished on. Its final panel still has to
      // be decoded once, which the request below does - directly if the
      // decode slot is free, otherwise the moment the one in flight frees it.
      setState(() => _phase = _PlayPhase.over);
      _sendLocalRelease();
      _releaseAllInput();
    }

    // The simulation keeps its cadence whether or not the decoder is busy;
    // only the copy-and-decode is skipped, so a slow decode costs the round
    // no time and the skipped frames cost it no allocation.
    _requestLocalFrame(engine);
  }

  // The onKeyEvent handler returns KeyEventResult.handled for the round's
  // keys, which consumes them before Flutter's directional focus traversal can
  // act on them. As long as the Focus wrapping the play surface is the primary
  // focus, arrows never escape to move focus between widgets.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    // The play surface is only the gamepad while it is the primary focus. A
    // child control - a menu, a dropdown, a sheet button, or a pad button that
    // took focus itself - owns its keys, so hand them back instead of
    // consuming arrows and space as game input.
    if (FocusManager.instance.primaryFocus != node) {
      return KeyEventResult.ignored;
    }

    // Handle the key events of the round on every event type, including
    // KeyRepeatEvent. A held arrow key produces KeyDown then a stream of
    // KeyRepeatEvents; returning ignored for those lets Flutter's directional
    // focus traversal see the arrows and move focus to another widget,
    // stealing control mid-game. A repeat is still not a new press.
    if (event is! KeyDownEvent &&
        event is! KeyRepeatEvent &&
        event is! KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final down = event is KeyDownEvent;
    final up = event is KeyUpEvent;

    // P and Escape toggle Pause/Resume for whichever round is on screen. Only
    // the key-down counts: holding the key down is still one request. Escape
    // never discards a round - Restart is the only way to throw one away.
    if (event.logicalKey == LogicalKeyboardKey.keyP ||
        event.logicalKey == LogicalKeyboardKey.escape) {
      if (down) _togglePause();
      return KeyEventResult.handled;
    }

    // Space fires Shoot if declared; otherwise it starts or replays a round
    // only while idle or terminal. A repeat is not a fresh press.
    if (event.logicalKey == LogicalKeyboardKey.space) {
      const key = _KeySource(LogicalKeyboardKey.space);
      final action = _indexOfWire('Shoot');
      if (action != null && _phase == _PlayPhase.playing) {
        if (down) _pressControl(action, key);
        if (up) _releaseControl(action, key);
      } else if (down &&
          (_phase == _PlayPhase.idle || _phase == _PlayPhase.over)) {
        _startFromSpace();
      }
      return KeyEventResult.handled;
    }

    // Direction keys map to the round's controls by label, so rally (Up/Down)
    // and snake (Up/Down/Left/Right) share one handler and a game that
    // reorders its controls keeps working - locally and on the mirror.
    final control = _controlIndexFor(event.logicalKey);
    if (control != null) {
      final source = _KeySource(event.logicalKey);
      if (down) _pressControl(control, source);
      if (up) _releaseControl(control, source);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  /// Space with nothing on screen: start the picker's game, replay the round
  /// that just finished, or start the mirror's selection. It never touches a
  /// round that is still being played.
  void _startFromSpace() {
    if (_isControllerMode) {
      if (_phase == _PlayPhase.over) {
        unawaited(_restartMirrorGame());
        return;
      }
      final id = _mirrorPlayableSelection;
      if (id != null) unawaited(_beginMirrorRound(id));
      return;
    }
    if (_phase == _PlayPhase.over) {
      unawaited(_replayOrStartLocal());
      return;
    }
    _startGame();
  }

  /// Play the local round again: the game that is on screen when one was
  /// started, otherwise the picker's selection. Restart, Play again and Space
  /// all go through this, so none of them can quietly swap the round for
  /// another game.
  Future<void> _replayOrStartLocal() async {
    // A round replayed after the app was suspended has no neutral left: the
    // suspension discarded it, so a motion replay asks for it again first.
    if (!await _motionAllowsPlay()) return;
    if (!mounted) return;
    final current = _localGame;
    if (current != null) {
      _startLocalGame(current);
      return;
    }
    _startGame();
  }

  @override
  Widget build(BuildContext context) {
    // Leaving the screen is a round decision like Restart or Choose game: a
    // round that is still live asks once before it is discarded. Terminal and
    // idle rounds have nothing to lose and just leave.
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        unawaited(_leaveRoute());
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Games'),
          actions: <Widget>[
            // Pause/Resume for whichever round is on screen. It is the same
            // action as the P key, and the only way to freeze a mirror round
            // that the player is still holding.
            IconButton(
              key: const ValueKey<String>('game-pause'),
              icon: Icon(
                  _phase == _PlayPhase.paused ? Icons.play_arrow : Icons.pause),
              tooltip: _phase == _PlayPhase.paused ? 'Resume' : 'Pause',
              onPressed: _canTogglePause ? _togglePause : null,
            ),
            IconButton(
              key: const ValueKey<String>('game-help'),
              icon: const Icon(Icons.help_outline),
              tooltip: 'Help',
              onPressed: _copyGameId == null ? null : _openHelp,
            ),
            // Panel size, display settings, tick count and latency are a
            // sheet, closed by default: the play surface keeps its room for
            // the pads. Restart and Choose game live here while a round is
            // live and on the paused view, and each asks once before it
            // throws the round away.
            PopupMenuButton<_MenuAction>(
              key: const ValueKey<String>('game-menu'),
              tooltip: 'More actions',
              // The menu takes the gameplay focus while it is open, exactly
              // like a sheet or a dialog. It is treated as one of this
              // screen's modals, so merely looking at the actions does not
              // read as the player walking away from the round; whatever is
              // chosen from it pauses deliberately if it needs to.
              onOpened: _onMenuOpened,
              onCanceled: _onMenuClosed,
              onSelected: (item) {
                _onMenuClosed();
                switch (item) {
                  case _MenuAction.diagnostics:
                    unawaited(_openDiagnostics());
                  case _MenuAction.restart:
                    unawaited(_restartRound());
                  case _MenuAction.choose:
                    unawaited(_chooseGame());
                }
              },
              itemBuilder: (context) => <PopupMenuEntry<_MenuAction>>[
                // The panel size, the display settings and the round's
                // diagnostics are design-time knobs: the default view plays,
                // it does not tune.
                if (!widget.simplified)
                  const PopupMenuItem<_MenuAction>(
                    key: ValueKey<String>('menu-diagnostics'),
                    value: _MenuAction.diagnostics,
                    child: Text('Display & diagnostics'),
                  ),
                PopupMenuItem<_MenuAction>(
                  key: const ValueKey<String>('menu-restart'),
                  value: _MenuAction.restart,
                  enabled: _roundInProgress && !_mirrorBusy,
                  child: const Text('Restart'),
                ),
                PopupMenuItem<_MenuAction>(
                  key: const ValueKey<String>('menu-choose'),
                  value: _MenuAction.choose,
                  enabled: _roundInProgress && !_mirrorBusy,
                  child: const Text('Choose game'),
                ),
              ],
            ),
          ],
        ),
        // The play surface, local or mirror, is one Focus: it owns the keys the
        // round understands, it hands keys back to any child that takes focus,
        // and losing it is how the screen notices the player walked away.
        body: Focus(
          focusNode: _gameplayFocus,
          onKeyEvent: _onKey,
          onFocusChange: _onGameplayFocusChange,
          autofocus: true,
          child: _isControllerMode ? _buildControllerBody() : _buildLocalBody(),
        ),
      ),
    );
  }

  /// Leave the Games route. A nonterminal round asks once first, exactly like
  /// Restart and Choose game; cancelling keeps the round - paused, with
  /// nothing reset - and stays on the screen.
  Future<void> _leaveRoute() async {
    if (!mounted) return;
    final confirmed = await _confirmDiscard();
    if (!mounted || confirmed == null || confirmed != _opGeneration) return;
    final discarded = await _discardRound();
    if (!mounted || discarded == null || discarded != _opGeneration) return;
    Navigator.of(context).pop();
  }

  /// Throw the round on screen away without a question: the local preview's
  /// engine, or the mirror's session once it acknowledges the stop.
  Future<int?> _discardRound() async {
    if (_isControllerMode) {
      if (!await _stopMirrorGame() || !mounted) return null;
      return _opGeneration;
    }
    if (_localRound) _stopGame();
    return _opGeneration;
  }

  /// The local body: the setup view while nothing is on screen, and the
  /// landscape play surface - movement left, panel centre, actions right -
  /// once a round is there to drive.
  Widget _buildLocalBody() {
    if (_games.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _libraryError ?? 'No games compiled into this build.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    // Neutral comes first: while it is being established there is no round to
    // show and nothing may start, on the preview exactly as on a mirror.
    if (_motionPhase == _MotionPhase.calibrating) {
      return _buildCalibrationView();
    }
    if (!_localRound) return _buildLocalSetup();
    // The panel is painted with the designer's veneer and LED settings, and
    // the round's controls are built from the same theme: listen to the
    // controller so a change repaints the frame instead of waiting for the
    // next tick to notice.
    return AnimatedBuilder(
      animation: _previewController,
      builder: (context, _) => _buildLocalPlay(),
    );
  }

  /// The width at which the setup view stops stacking the picker above the
  /// selected game's details and puts them side by side. A phone in portrait is
  /// under it; a phone in landscape, a tablet and a desktop window are over it,
  /// and those are the cases where the height is the scarce axis.
  static const double _setupWideWidth = 600;

  /// The narrowest a picker tile may be. Below it there is no room for the
  /// game's name beside its screenshot, so the picker drops to fewer columns
  /// rather than ellipsising every title.
  static const double _tileMinWidth = 185;

  /// The gap between two picker tiles.
  static const double _tileGap = 8;

  /// The height of a picker tile: the tap-target minimum. The picker is a list
  /// to choose from, not a card to read, and every pixel it saves is a pixel
  /// the details and the start action keep. Scaled-up text makes a tile taller
  /// than this, never clipped.
  static const double _tileHeight = 48;

  /// The picker: one compact tile per game, in as many columns as the width
  /// holds without squeezing a title. The paragraph the tiles used to repeat is
  /// gone - what the selected game asks for is stated once, beside the picker,
  /// instead of once per tile, which is what pushed the start action off the
  /// bottom of a phone screen.
  Widget _buildGameTiles(
      Iterable<String> ids, String? selected, ValueChanged<String> onSelected) {
    return LayoutBuilder(builder: (context, constraints) {
      final columns =
          (constraints.maxWidth / _tileMinWidth).floor().clamp(1, 4);
      final width = (constraints.maxWidth - (columns - 1) * _tileGap) / columns;
      // The screenshot stays a screenshot of the game's own 64x32 panel: small
      // enough to sit in a tile, large enough to recognise a game by, and never
      // the thing that decides how tall the tile is.
      final shotWidth = (width * 0.3).clamp(48.0, 64.0).toDouble();
      // A tile is the tap-target minimum, and as much taller as a scaled-up
      // title needs: it never clips the name of the game it offers, and large
      // text makes the picker scroll rather than overflow.
      final titleLine = MediaQuery.textScalerOf(context).scale(20);
      final tileHeight =
          _tileHeight > titleLine + 16 ? _tileHeight : titleLine + 16;
      return Wrap(
        key: const ValueKey<String>('game-picker'),
        spacing: _tileGap,
        runSpacing: _tileGap,
        children: <Widget>[
          for (final id in ids)
            SizedBox(
              width: width,
              height: tileHeight,
              child: _buildGameTile(
                id: id,
                selected: id == selected,
                shotWidth: shotWidth,
                onTap: () => onSelected(id),
              ),
            ),
        ],
      );
    });
  }

  /// One picker tile: the game's screenshot, its name, and the mark that says
  /// it is the selected one. The whole tile is the tap target.
  Widget _buildGameTile({
    required String id,
    required bool selected,
    required double shotWidth,
    required VoidCallback onTap,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        color: selected ? colors.primaryContainer : null,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: selected ? colors.primary : colors.outlineVariant,
            width: selected ? 2 : 1,
          ),
        ),
        child: InkWell(
          key: ValueKey<String>('game-tile-$id'),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: <Widget>[
                _buildGameShot(id: id, width: shotWidth),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _gameLabel(id),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                if (selected) ...<Widget>[
                  const SizedBox(width: 6),
                  Icon(Icons.check_circle, color: colors.primary, size: 18),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The game's own panel at thumbnail size: the same 64x32 screenshot the
  /// picker always showed, bounded to the tile instead of filling it. The
  /// nearest-neighbour filter keeps the LED grid crisp, and the picture still
  /// carries the game's name as its accessible label.
  Widget _buildGameShot({required String id, required double width}) {
    return SizedBox(
      width: width,
      height: width / 2,
      child: ColoredBox(
        color: Colors.black,
        child: Image.asset(
          'assets/games/$id.png',
          fit: BoxFit.contain,
          filterQuality: FilterQuality.none,
          semanticLabel: '${_gameLabel(id)} screenshot',
        ),
      ),
    );
  }

  /// The setup view, local or mirror: where the round will be shown, the
  /// picker, the selected game's details, and the action that starts it.
  ///
  /// A window wide enough for two panes puts the picker beside the details -
  /// the picker is a list, the details are what was picked, and a phone held
  /// sideways has the width for both but not the height. A phone in portrait
  /// stacks them. Whatever does not fit scrolls; the start action never does.
  Widget _buildSetupView({
    required Widget destination,
    required Widget picker,
    Widget? details,
    Widget? footer,
  }) {
    return Column(
      children: <Widget>[
        Expanded(
          // The side insets of a cutout or a landscape navigation bar are the
          // setup view's too, and the width it decides on is the width it has
          // to lay out in; the bottom inset belongs to the pinned footer.
          child: SafeArea(
            top: false,
            bottom: false,
            child: LayoutBuilder(builder: (context, constraints) {
              final pickerPane = Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  destination,
                  const SizedBox(height: 10),
                  picker,
                ],
              );
              final split =
                  details != null && constraints.maxWidth >= _setupWideWidth;
              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: split
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Expanded(flex: 3, child: pickerPane),
                          const SizedBox(width: 20),
                          Expanded(flex: 2, child: details),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          pickerPane,
                          if (details != null) ...<Widget>[
                            const SizedBox(height: 12),
                            details,
                          ],
                        ],
                      ),
              );
            }),
          ),
        ),
        if (footer != null) footer,
      ],
    );
  }

  /// The one action that starts the round, pinned under the setup view: the
  /// picker and the details scroll, this does not. An action that has to be
  /// scrolled to looks unavailable, and on a phone held sideways the setup is
  /// taller than the screen it has to fit on.
  Widget _buildStartFooter(String hint, VoidCallback? onStart,
      {Widget? above}) {
    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: Align(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      // A start decision that is not a button - how many
                      // phones the round is for - belongs with the button it
                      // decides, above the action it changes.
                      if (above != null) ...<Widget>[
                        Center(child: above),
                        const SizedBox(height: 8),
                      ],
                      FilledButton.icon(
                        key: const ValueKey<String>('start-game'),
                        onPressed: onStart,
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('Start Game'),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        hint,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        style:
                            const TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// What the picker selected, stated once: the game's name, what it asks for,
  /// and the controls that do it.
  Widget _buildSelectedDetails({required String id, String? note}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          _gameLabel(id),
          key: const ValueKey<String>('game-name'),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        if (note != null) ...<Widget>[
          const SizedBox(height: 2),
          Text(note, style: const TextStyle(fontSize: 12, color: Colors.grey)),
        ],
        const SizedBox(height: 4),
        Text(
          _gameCopy[id]!.goal,
          key: const ValueKey<String>('game-goal'),
          style: const TextStyle(fontSize: 14),
        ),
        if (_copyControlLabels(id).isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          _buildControlSummary(id, keyName: 'game-controls', compact: true),
        ],
        const SizedBox(height: 12),
        _buildInputModePicker(verbose: true),
      ],
    );
  }

  /// The one line under the start action: which surface steers the round. The
  /// same sentence on both setup paths, because the choice it describes is the
  /// same one; where the round is *shown* is stated once, above the picker.
  String get _setupHint => _inputMode == _InputMode.motion
      ? 'Tilt steers; actions stay on the right.'
      : 'Movement on the left, actions on the right.';

  /// The local setup view: pick a game, read what it asks for and which
  /// controls do it, choose how it is steered, then start. The picker and the
  /// details scroll on their own; the start action does not, so a small window
  /// or large text never puts it out of reach. The display settings live in the
  /// Display & diagnostics sheet.
  Widget _buildLocalSetup() {
    final selected = _localSelection!;
    return _buildSetupView(
      // Where the game is shown: the panel painted right here, not the
      // mirror's hardware.
      destination: const Text(
        'Preview',
        key: ValueKey<String>('game-destination'),
        style: TextStyle(fontSize: 12, color: Colors.grey),
      ),
      picker: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (_libraryError != null) ...<Widget>[
            Text(
              'The game library is unavailable: ${_libraryError!}',
              style: const TextStyle(color: Colors.red),
            ),
            const SizedBox(height: 12),
          ],
          _buildGameTiles(
            _games.keys,
            selected.id,
            (id) {
              setState(() => _localSelection = _games[id]);
              _reclaimGameplayFocus();
            },
          ),
        ],
      ),
      details: _buildSelectedDetails(
        id: selected.id,
        // The one thing about the selection the tiles cannot say: this game
        // takes a second player, and it is the computer.
        note: selected.maxPlayers > 1 ? 'Solo vs computer' : null,
      ),
      footer: _buildStartFooter(
        _setupHint,
        _motionBusy ? null : _startLocalFromSetup,
      ),
    );
  }

  /// The local play surface: the round's name and state above the pads, the
  /// panel in the middle of them, and the round's actions below. Nothing here
  /// is discarded by accident - the round is thrown away only by Restart or
  /// Choose game, and both ask first while it is still live. The final frame
  /// stays on screen when the round finishes, with its actions beside it
  /// rather than a banner over it.
  Widget _buildLocalPlay() {
    final failure = _playError;
    if (failure != null) return _buildLocalFailure(failure);
    final game = _localGame;
    final terminal = _phase == _PlayPhase.over;
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
          child: Row(
            children: <Widget>[
              Flexible(
                child: Text(
                  game?.name ?? 'Game',
                  style: Theme.of(context).textTheme.titleMedium,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  switch (_phase) {
                    _PlayPhase.paused => 'Paused',
                    _PlayPhase.over => 'Round finished',
                    _ => 'Playing',
                  },
                  style: const TextStyle(fontSize: 13, color: Colors.grey),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
        // Motion mode draws no movement pad - a pad under a thumb that is not
        // steering would fight the tilt - but the panel stays on screen, which
        // is where the probe's dot shows what the phone is doing.
        Expanded(
          child: _inputMode == _InputMode.motion
              ? _buildMotionGamepad(preview: _buildPreview())
              : _buildPlaySurface(preview: _buildPreview()),
        ),
        if (_phase == _PlayPhase.paused || terminal)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _buildRoundActions(terminal: terminal),
                // The way a paused round is steered is part of the same
                // decision as resuming it, exactly as on a mirror.
                if (!terminal) ...<Widget>[
                  const SizedBox(height: 4),
                  _buildInputModePicker(verbose: false),
                  if (_inputMode == _InputMode.motion)
                    OutlinedButton.icon(
                      key: const ValueKey<String>('paused-recalibrate'),
                      onPressed: () => unawaited(_recalibrate()),
                      icon: const Icon(Icons.screen_rotation),
                      label: const Text('Recalibrate'),
                    ),
                ],
              ],
            ),
          ),
      ],
    );
  }

  /// The round on screen broke - the engine will not render, or a frame will
  /// not decode. Rather than a blank panel or a frozen controls surface that
  /// feeds nothing, this says what happened and offers the one action that
  /// still works: back to setup, where a fresh round can be started. The pads
  /// and the round's own actions are gone with it, so nothing here can feed a
  /// session that cannot draw a frame.
  Widget _buildLocalFailure(String reason) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              reason,
              key: const ValueKey<String>('play-error'),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.red),
            ),
            const SizedBox(height: 16),
            FilledButton(
              key: const ValueKey<String>('play-error-back'),
              onPressed: _stopGame,
              child: const Text('Return to setup'),
            ),
          ],
        ),
      ),
    );
  }

  /// The controller-mode body: a gamepad for the game the mirror runs. The
  /// mirror is the display, so there is no simulated panel here.
  Widget _buildControllerBody() {
    // No link to the device this route belongs to. Only a device-required
    // route can get here (an ordinary one is not in controller mode without a
    // session), and it has no local panel to stand in for the device: the way
    // forward is the link, not a simulated round.
    if (_connection.session == null) return _buildDeviceUnavailable();

    if (_mirrorUnsupported) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            "This mirror's firmware does not support games over Bluetooth. "
            'Update the firmware to enable the gamepad.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    // Tilt comes first: while neutral is being established there is no round
    // to show and nothing may start, and the player needs the one instruction
    // that makes it happen.
    if (_motionPhase == _MotionPhase.calibrating) {
      return _buildCalibrationView();
    }

    if (_phase == _PlayPhase.starting) {
      final id = _mirrorGameId;
      final label = id == null ? 'the game' : _gameLabel(id);
      return _transitionView('Starting $label...');
    }

    if (_phase == _PlayPhase.stopping) {
      // The round is still the mirror's until it acknowledges the stop, but
      // the controls are dead while the command is in flight.
      return _transitionView('Stopping the game...');
    }
    final game = _mirrorGame;
    if (game == null) return _buildMirrorSetup();

    if (_phase == _PlayPhase.pausing) {
      return _transitionView('Pausing the game...');
    }

    if (_phase == _PlayPhase.resuming) {
      return _transitionView('Resuming the game...');
    }

    if (_phase == _PlayPhase.paused) {
      return _buildMirrorPaused(game);
    }

    // The round is on the mirror but has not started: a two-phone round holds
    // the board until its second seat is filled, and there is nothing to drive
    // until it does.
    if (_phase == _PlayPhase.waiting) {
      return _buildMirrorWaiting(game);
    }

    // The mirror pushed "game over <id>", or answered that the round it was
    // asked about had finished. The panel holds the result; this screen keeps
    // the ways to play it again or choose another.
    if (_phase == _PlayPhase.over) {
      return Column(
        children: <Widget>[
          Expanded(
            child: Center(
              child: Text(
                'Round finished',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
            child: _buildRoundActions(terminal: true),
          ),
        ],
      );
    }

    if (_phase != _PlayPhase.playing) {
      // Every other phase returned above. A gamepad for a round that is not
      // running would be a control surface that lies about what it drives,
      // so an unexpected phase falls back to the picker.
      return _buildMirrorSetup();
    }

    return _buildMirrorPlaying(game);
  }

  /// The live mirror round: the seat this phone holds, when there is more
  /// than one, above the same play surface a solo
  /// round uses. The header is the only thing a two-phone round adds here, and
  /// it is what tells the two players apart on a panel that shows both paddles
  /// at once.
  Widget _buildMirrorPlaying(MirrorGame game) {
    final surface = _inputMode == _InputMode.motion
        ? _buildMotionGamepad()
        : _buildPlaySurface(preview: null);
    final header = _mirrorSeatHeader(game);
    if (header == null) return surface;
    return Column(
      children: <Widget>[
        header,
        Expanded(child: surface),
      ],
    );
  }

  /// "Player 2 of 2" and, where this build can name it, which half of the
  /// board that is. Null for a solo round and for a seat the device never
  /// confirmed: a wrong seat number is worse than none.
  Widget? _mirrorSeatHeader(MirrorGame game) {
    if (_mirrorNeed <= 1 || _playerId <= 0) return null;
    final sides = _gameCopy[game.id]?.sides ?? const <String>[];
    final side = _playerId <= sides.length ? sides[_playerId - 1] : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      child: Text(
        side == null
            ? 'Player $_playerId of $_mirrorNeed'
            : 'Player $_playerId of $_mirrorNeed · $side',
        key: const ValueKey<String>('player-seat'),
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 13, color: Colors.grey),
      ),
    );
  }

  /// No Bluetooth link to the device this route belongs to.
  ///
  /// This is a deviceless state, not an offline one: the device's panel is
  /// where the game would be shown, and this screen cannot reach it. Nothing
  /// local starts here, and the panel on this phone is not offered as a
  /// substitute - so the copy says what is missing and the one action that
  /// can fix it is to bring the link back.
  Widget _buildDeviceUnavailable() {
    final name = _connection.deviceName ?? 'this device';
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.bluetooth_disabled, size: 48),
            const SizedBox(height: 16),
            Text(
              'Not connected to $name',
              key: const ValueKey<String>('device-not-connected'),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            const Text(
              'The game runs on the device itself, so it cannot be played from '
              'here without a Bluetooth link. Reconnect to play on its panel.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              key: const ValueKey<String>('device-reconnect'),
              onPressed: _reconnectDevice,
              icon: const Icon(Icons.refresh),
              label: const Text('Reconnect'),
            ),
          ],
        ),
      ),
    );
  }

  /// Try to bring this device's link back. The connection owns the target it
  /// is bound to, so this can only reconnect the device this route belongs to
  /// - never a different one, and never a device chosen here.
  void _reconnectDevice() {
    unawaited(_connection.reconnect());
  }

  /// The "hold the phone still" view a motion round passes through before it
  /// starts or resumes. Nothing is started from here, and the pad stays one
  /// tap away for a player who would rather not use tilt at all.
  Widget _buildCalibrationView() {
    return Center(
      key: const ValueKey<String>('motion-calibration'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.screen_rotation, size: 48),
            const SizedBox(height: 16),
            Text(
              'Hold the phone still',
              style: Theme.of(context).textTheme.titleMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'Establishing neutral from '
              '$_calibrationSamples/$_calibrationTarget samples. Tilt steers '
              'the game from there.',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13, color: Colors.grey),
            ),
            const SizedBox(height: 16),
            LinearProgressIndicator(
              value: _calibrationTarget == 0
                  ? null
                  : _calibrationSamples / _calibrationTarget,
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              alignment: WrapAlignment.center,
              children: <Widget>[
                OutlinedButton(
                  key: const ValueKey<String>('calibration-cancel'),
                  onPressed: () => _cancelCalibration(manual: false),
                  child: const Text('Cancel'),
                ),
                FilledButton.icon(
                  key: const ValueKey<String>('calibration-manual'),
                  onPressed: () => _cancelCalibration(manual: true),
                  icon: const Icon(Icons.gamepad),
                  label: const Text('Use manual controls'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// The mirror's setup view: a picker for the round to start, with each
  /// catalogue state shown as itself. Loading, an empty catalogue, an
  /// unsupported firmware, and a retryable listing error are four different
  /// answers and must not all read "Loading games...".
  Widget _buildMirrorSetup() {
    // Never display a cached seat or a start action during session discovery.
    final running = _mirrorSession;
    final error = _mirrorListError;
    if (!_mirrorLoading &&
        error == null &&
        running != null &&
        running.id != null) {
      return _mirrorOffers(running.id)
          ? _buildMirrorJoin(running)
          : _buildIncompatibleRound(running.id!);
    }
    final ids = _mirrorGameIds;
    final selected =
        _mirrorLoading || error != null ? null : _mirrorPlayableSelection;

    final Widget catalogue;
    if (error != null) {
      catalogue = Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            "Could not load the mirror's games: $error",
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _loadMirrorGames,
            icon: const Icon(Icons.refresh),
            label: const Text('Retry'),
          ),
        ],
      );
    } else if (_mirrorLoading || ids == null) {
      catalogue = const Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          CircularProgressIndicator(),
          SizedBox(height: 16),
          Text('Loading games...'),
        ],
      );
    } else if (ids.isEmpty) {
      catalogue = const Text(
        'No compatible games on this mirror. '
        'Update the mirror firmware in Settings to play.',
      );
    } else {
      catalogue = _buildGameTiles(
        ids,
        selected,
        (id) {
          setState(() => _mirrorSelected = id);
          _reclaimGameplayFocus();
        },
      );
    }

    return _buildSetupView(
      // Where the game is shown: the mirror's own panel, not this screen. The
      // same statement the local setup makes about its preview, and the only
      // one it needs: the details and the start action beside it say the rest.
      destination: Text(
        'Playing on ${_connection.deviceName ?? 'the mirror'}',
        key: const ValueKey<String>('game-destination'),
        style: Theme.of(context).textTheme.titleMedium,
      ),
      picker: catalogue,
      details: selected != null
          ? _buildSelectedDetails(id: selected)
          : ids != null && ids.isNotEmpty && !_mirrorLoading && error == null
              ? const Text('Choose an available game on this mirror.')
              : null,
      footer: selected != null
          ? _buildStartFooter(
              _setupHint,
              _mirrorBusy || _motionBusy
                  ? null
                  : () => _beginMirrorRound(selected),
              // The mode row is a start decision, so it sits with the start
              // action. Drawn only where the catalogue knows the game takes a
              // second player: a chip that cannot do anything is worse than no
              // chip.
              above: _mirrorTakesTwo(selected)
                  ? _buildPlayerModePicker()
                  : null,
            )
          : null,
    );
  }

  /// A legacy or unadvertised round can be stopped, not joined. Never use
  /// its wire id as a title, an asset name or a source of controls.
  Widget _buildIncompatibleRound(String id) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Text(
              'This app cannot control the game running on the mirror. '
              'Stop it to choose another game, or update the mirror firmware in Settings.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: () => unawaited(_stopMirrorGame(observedId: id)),
              icon: const Icon(Icons.stop),
              label: const Text('Stop game'),
            ),
          ],
        ),
      ),
    );
  }

  /// A round is already on the mirror and this phone is not driving it, or
  /// holds a seat it is not currently feeding. Shown in place of the picker:
  /// the running game's name, how full the round is, and the one action that
  /// changes either - a join, which is idempotent on the device and therefore
  /// also the way back into a round this phone dropped out of.
  Widget _buildMirrorJoin(MirrorSessionInfo running) {
    final id = running.id!;
    final seated = running.me > 0;
    final open = running.seats < running.need;
    final String summary;
    final Widget? join;
    if (seated) {
      summary = 'This phone is in the round as player ${running.me}.';
      join = _buildJoinButton(id, 'Rejoin the round');
    } else if (running.state == 'over') {
      // The round is over and its board stays on the panel: a seat in it can
      // never be played, so offering one would be a lie about the button.
      summary = 'The round on the mirror has finished.';
      join = null;
    } else if (running.need <= 1) {
      summary = 'A solo round is running, and its one seat is taken.';
      join = null;
    } else if (open) {
      summary = '${running.seats} of ${running.need} players are in.';
      join = _buildJoinButton(id, 'Join as Player ${running.seats + 1}');
    } else {
      summary = 'This round already has both players.';
      join = null;
    }

    return _buildSetupView(
      destination: Text(
        'Playing on ${_connection.deviceName ?? 'the mirror'}',
        key: const ValueKey<String>('game-destination'),
        style: Theme.of(context).textTheme.titleMedium,
      ),
      picker: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            _gameLabel(id),
            key: const ValueKey<String>('game-name'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 4),
          Text(summary, key: const ValueKey<String>('join-summary')),
          if (join != null) ...<Widget>[
            const SizedBox(height: 16),
            join,
          ],
        ],
      ),
    );
  }

  /// The one button a join block offers. Disabled while a transition is in
  /// flight, exactly like Start: a second join into a round that is being
  /// taken would be answered by the device with a busy line.
  Widget _buildJoinButton(String id, String label) {
    return FilledButton.icon(
      key: const ValueKey<String>('join-round'),
      onPressed: _mirrorBusy || _motionBusy
          ? null
          : () => unawaited(_beginMirrorRound(id, join: true)),
      icon: const Icon(Icons.login),
      label: Text(label),
    );
  }

  /// How many phones the round is for, as two chips. The default is two: the
  /// two-phone round is what the mode is for, and the solo round - exactly
  /// what this screen did before it - is one tap away.
  Widget _buildPlayerModePicker() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.center,
      children: <Widget>[
        ChoiceChip(
          key: const ValueKey<String>('players-solo'),
          label: const Text('Solo vs computer'),
          selected: _playerMode == _PlayerMode.solo,
          onSelected: (_) => _setPlayerMode(_PlayerMode.solo),
        ),
        ChoiceChip(
          key: const ValueKey<String>('players-two'),
          label: const Text('Two phones'),
          selected: _playerMode == _PlayerMode.two,
          onSelected: (_) => _setPlayerMode(_PlayerMode.two),
        ),
      ],
    );
  }

  void _setPlayerMode(_PlayerMode mode) {
    if (_playerMode == mode) return;
    setState(() => _playerMode = mode);
  }

  /// The round is on the mirror but holding for its second phone: the panel
  /// shows the served board, and this screen says what is missing, how full
  /// the table is, and the two ways out - wait, or stop waiting and play the
  /// round alone.
  Widget _buildMirrorWaiting(MirrorGame game) {
    final session = _mirrorSession;
    final need = session?.need ?? _mirrorNeed;
    final seats = session?.seats ?? (_playerId > 0 ? 1 : 0);
    return Center(
      key: const ValueKey<String>('mirror-waiting'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.phonelink_ring, size: 48),
            const SizedBox(height: 16),
            Text(
              'Waiting for the second phone',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              '${_gameLabel(game.id)} is holding the board. Open Games on the '
              'other phone and tap Join as Player ${seats < need ? seats + 1 : need}.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 4),
            Text(
              '$seats of $need players are in.',
              key: const ValueKey<String>('waiting-seats'),
              style: const TextStyle(fontSize: 13, color: Colors.grey),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              alignment: WrapAlignment.center,
              children: <Widget>[
                OutlinedButton.icon(
                  key: const ValueKey<String>('waiting-stop'),
                  onPressed:
                      _mirrorBusy ? null : () => unawaited(_stopMirrorGame()),
                  icon: const Icon(Icons.stop),
                  label: const Text('Stop'),
                ),
                FilledButton.icon(
                  key: const ValueKey<String>('waiting-solo'),
                  onPressed:
                      _mirrorBusy ? null : () => unawaited(_playMirrorSolo()),
                  icon: const Icon(Icons.person),
                  label: const Text('Play solo instead'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// A transition is in flight; the round's controls stay off the screen so
  /// nothing can be pressed into a session that is being replaced.
  Widget _transitionView(String label) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(label),
        ],
      ),
    );
  }

  /// How the round on screen is steered: the pads and the keyboard, or the
  /// phone's tilt. Shared by the mirror path and the local preview, so the
  /// choice means the same thing on both and a round that cannot be steered by
  /// tilt says so instead of offering a mode that would do nothing.
  ///
  /// The default view has no choice to make - it steers by tilt and falls back
  /// to the pads by itself - so it draws nothing here, and the reason a round
  /// cannot take tilt is said where the game is chosen.
  Widget _buildInputModePicker({required bool verbose}) {
    if (widget.simplified) return const SizedBox.shrink();
    final problem = _motionUnavailable;
    if (problem != null) {
      return Text(
        problem,
        key: const ValueKey<String>('motion-unavailable'),
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12, color: Colors.grey),
      );
    }
    return RadioGroup<_InputMode>(
      groupValue: _inputMode,
      onChanged: (v) => unawaited(_setInputMode(v ?? _InputMode.manual)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // Dense keeps the two choices at the 48-pixel tap target without the
          // extra padding a full list tile carries: the setup view has a phone
          // screen to fit the picker, the details and the start action on.
          RadioListTile<_InputMode>(
            value: _InputMode.manual,
            key: const ValueKey<String>('mode-manual'),
            dense: true,
            title: Text(verbose ? 'Manual controls' : 'Manual'),
            contentPadding: EdgeInsets.zero,
          ),
          RadioListTile<_InputMode>(
            value: _InputMode.motion,
            key: const ValueKey<String>('mode-motion'),
            dense: true,
            title: Text(verbose ? 'Motion controls' : 'Motion'),
            contentPadding: EdgeInsets.zero,
          ),
        ],
      ),
    );
  }

  /// The round is frozen on the mirror and every control here is released.
  /// The round itself is still live on the device, so the player chooses
  /// between continuing it, starting it over, and leaving it for the picker.
  /// The way it is steered is part of the same decision: switching to motion
  /// re-establishes neutral before the resume it leads to.
  Widget _buildMirrorPaused(MirrorGame game) {
    // How the round is steered is a decision the default view does not offer:
    // it is on tilt, and the pads are the fallback when the device cannot
    // report. Recalibrate stays either way - a fresh neutral is part of
    // playing, not a mode.
    final canRecalibrate = widget.simplified || _inputMode == _InputMode.motion;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text('Paused', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              '${_gameLabel(game.id)} is frozen on the mirror. It stays '
              'there until it is resumed, restarted, or left behind.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            _buildRoundActions(terminal: false),
            const SizedBox(height: 20),
            if (!widget.simplified) ...<Widget>[
              const Divider(),
              RadioGroup<_InputMode>(
                groupValue: _inputMode,
                onChanged: (v) =>
                    unawaited(_setInputMode(v ?? _InputMode.manual)),
                child: const Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    RadioListTile<_InputMode>(
                      value: _InputMode.manual,
                      key: ValueKey<String>('mode-manual'),
                      title: Text('Manual'),
                      contentPadding: EdgeInsets.zero,
                    ),
                    RadioListTile<_InputMode>(
                      value: _InputMode.motion,
                      key: ValueKey<String>('mode-motion'),
                      title: Text('Motion'),
                      contentPadding: EdgeInsets.zero,
                    ),
                  ],
                ),
              ),
            ],
            if (canRecalibrate) ...<Widget>[
              const SizedBox(height: 8),
              // A fresh neutral for this round: the pause is kept, and the
              // resume stays the player's explicit next move.
              OutlinedButton.icon(
                key: const ValueKey<String>('paused-recalibrate'),
                onPressed: _mirrorBusy ? null : () => unawaited(_recalibrate()),
                icon: const Icon(Icons.screen_rotation),
                label: const Text('Recalibrate'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Re-establish neutral while the round is paused. Directions are cleared
  /// first - a stale tilt must not survive the new baseline - and the round
  /// stays frozen until the player resumes it.
  Future<void> _recalibrate() async {
    if (_phase != _PlayPhase.paused) return;
    if (_isControllerMode) {
      _releaseMirrorInput();
    } else {
      _sendLocalRelease();
      _releaseAllInput();
    }
    await _calibrateMotion();
  }

  // --------------------------------------------------------- control surface

  /// Shared local and mirror controls fill the available height, with
  /// rectangular direction targets and a large action column.
  ///
  /// A surface that cannot give every button its 48-pixel minimum is refused
  /// rather than clipped: nothing is clamped upward into an overflow, and
  /// whatever was running is paused instead of stepping behind a pad nobody
  /// can reach.
  Widget _buildPlaySurface({required Widget? preview}) {
    final specs = _padSpecs();
    final axes = _axisSpecs();
    final directions = <_PadSpec>[
      for (final spec in specs)
        if (spec.isDirection) spec,
    ];
    return SafeArea(
      minimum: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final actions = specs.where((spec) => !spec.isDirection).toList();
          final previewWidth =
              preview == null ? 0.0 : constraints.maxWidth * .3;
          final readoutWidth =
              actions.isEmpty && axes.isNotEmpty ? _axisReadoutWidth : 0.0;
          final groups =
              (directions.isEmpty ? 0 : 1) + (actions.isEmpty ? 0 : 1);
          final groupWidth = (constraints.maxWidth -
                  previewWidth -
                  readoutWidth -
                  2 * _padGap) /
              (groups == 0 ? 1 : groups);
          final horizontal = directions
              .any((spec) => spec.wire == 'Left' || spec.wire == 'Right');
          final vertical = directions
              .any((spec) => spec.wire == 'Up' || spec.wire == 'Down');
          final movementSize = Size(
            (groupWidth - (horizontal ? _padGap : 0)) / (horizontal ? 2 : 1),
            (constraints.maxHeight - (vertical ? _padGap : 0)) /
                (vertical ? 2 : 1),
          );
          final actionHeight = (constraints.maxHeight -
                  axes.length *
                      (MediaQuery.textScalerOf(context).scale(32) + 16) -
                  (actions.length - 1).clamp(0, actions.length) * _padGap) /
              (actions.isEmpty ? 1 : actions.length);
          if ((directions.isNotEmpty && movementSize.shortestSide < _minPadSide) ||
              (actions.isNotEmpty &&
                  (groupWidth < _minPadSide || actionHeight < _minPadSide))) {
            _noteInsufficientSpace();
            return _insufficientSpaceView();
          }
          return Row(
            children: <Widget>[
              if (directions.isNotEmpty)
                _MovementPad(
                  specs: directions,
                  size: movementSize,
                  gap: _padGap,
                  heldAt: _heldAt,
                  onTrack: _trackPadPointer,
                  onEnd: _releasePointer,
                  onActivate: _activatePad,
                ),
              const SizedBox(width: _padGap),
              if (preview != null)
                SizedBox(width: previewWidth, child: preview)
              else if (groups < 2)
                const Spacer(),
              const SizedBox(width: _padGap),
              if (actions.isNotEmpty || axes.isNotEmpty)
                _buildActionColumn(
                    actions, axes, actions.isEmpty ? readoutWidth : groupWidth,
                    size: Size(groupWidth, actionHeight)),
            ],
          );
        },
      ),
    );
  }

  /// The action buttons under the right thumb, with the axis readouts of a
  /// round that takes tilt below them.
  Widget _buildActionColumn(
    List<_PadSpec> actions,
    List<_PadSpec> axes,
    double readoutWidth, {
    required Size size,
  }) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (var i = 0; i < actions.length; i++) ...<Widget>[
          if (i > 0) const SizedBox(height: _padGap),
          _ActionButton(
            spec: actions[i],
            size: size,
            pressed: _heldAt(actions[i].index),
            onPress: _pressAction,
            onMove: _moveAction,
            onRelease: _releasePointer,
            onActivate: _activatePad,
          ),
        ],
        for (final axis in axes) ...<Widget>[
          const SizedBox(height: _padGap),
          _AxisReadout(spec: axis, side: readoutWidth, value: _axes[axis.index] ?? 0),
        ],
      ],
    );
  }

  /// Motion mode: tilt steers, so no movement grid is drawn - a pad under a
  /// thumb that is not steering the game would fight the tilt. Action buttons
  /// stay reachable, and a round steered by tilt axes shows them as readouts.
  Widget _buildMotionGamepad({Widget? preview}) {
    final actions = <_PadSpec>[
      for (final spec in _padSpecs())
        if (!spec.isDirection) spec,
    ];
    final axes = _axisSpecs();
    // Which estimator is running is worth a word: without a gyroscope a brisk
    // hand movement still reads as tilt, and a round that cannot do better
    // should not look like one that can. Before a round has a mapper there is
    // nothing to claim either way, so it claims nothing.
    final MotionControl? motion = _motion;
    final String steerCaption = motion == null
        ? 'Tilt the phone to steer'
        : motion.gyroscopeAssisted
            ? 'Tilt the phone to steer — gyro-assisted'
            : 'Tilt the phone to steer — accelerometer only';
    return SafeArea(
      minimum: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: Column(
        children: <Widget>[
          Text(
            steerCaption,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 12, color: Colors.grey),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final width =
                    constraints.maxWidth * (preview == null ? 1 : .5) - _padGap;
                final height = (constraints.maxHeight -
                        axes.length *
                            (MediaQuery.textScalerOf(context).scale(32) + 16) -
                        (actions.length - 1).clamp(0, actions.length) *
                            _padGap) /
                    (actions.isEmpty ? 1 : actions.length);
                final side = width < height ? width : height;
                if (side < _minPadSide) {
                  _noteInsufficientSpace();
                  return _insufficientSpaceView();
                }
                // The board gets the remaining height, not an unbounded
                // scroll extent. Actions stay beside it, under the right thumb.
                return Row(
                  children: <Widget>[
                    Expanded(child: preview ?? const SizedBox.shrink()),
                    if (actions.isNotEmpty || axes.isNotEmpty) ...<Widget>[
                      const SizedBox(width: _padGap),
                      _buildActionColumn(actions, axes, width,
                          size: Size(width, height)),
                    ],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// The pad buttons of the round on screen, in control order. Axes are not
  /// buttons and never appear here.
  List<_PadSpec> _padSpecs() {
    final out = <_PadSpec>[];
    if (_isControllerMode) {
      final game = _mirrorGame;
      if (game == null) return out;
      for (var i = 0; i < game.controls.length; i++) {
        final control = game.controls[i];
        if (control.isAxis) continue;
        out.add(_specFor(i, control.label));
      }
      return out;
    }
    for (var i = 0; i < _localControls.length; i++) {
      if (_localControls[i].isAxis) continue;
      out.add(_specFor(i, _localControls[i].label));
    }
    return out;
  }

  /// The axis controls of the round on screen: readouts, never pads.
  List<_PadSpec> _axisSpecs() {
    final out = <_PadSpec>[];
    if (_isControllerMode) {
      final game = _mirrorGame;
      if (game == null) return out;
      for (var i = 0; i < game.controls.length; i++) {
        final control = game.controls[i];
        if (!control.isAxis) continue;
        out.add(_specFor(i, control.label));
      }
      return out;
    }
    for (var i = 0; i < _localControls.length; i++) {
      if (!_localControls[i].isAxis) continue;
      out.add(_specFor(i, _localControls[i].label));
    }
    return out;
  }

  /// One control as the pads draw it, labelled with its keyboard hint.
  _PadSpec _specFor(int index, String wire) => _PadSpec(
        index: index,
        wire: wire,
        hint: _keyHints[wire] ?? '',
      );

  /// Whether a control is held right now, for the pads' pressed state.
  bool _heldAt(int index) =>
      index >= 0 && index < _held.length && _held[index] != 0;

  /// The play layout cannot fit at its minimum button size. Shown instead of a
  /// cropped control surface, and scrollable on its own.
  Widget _insufficientSpaceView() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.aspect_ratio, size: 48, color: Colors.grey),
            const SizedBox(height: 16),
            Text(
              'More space needed to play',
              style: Theme.of(context).textTheme.titleMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            const Text(
              'Give the window more room - or turn the phone back to '
              'landscape - so every control gets at least 48 pixels.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: Colors.grey),
            ),
          ],
        ),
      ),
    );
  }

  /// Every button needs its 48-pixel minimum and the build found a surface
  /// that cannot give it. Pause whatever was running: a round nobody can
  /// steer must not keep stepping (or keep a mirror game running) behind a
  /// layout with no controls. Scheduled after the frame, because it comes out
  /// of a build.
  void _noteInsufficientSpace() {
    if (_spacePauseScheduled) return;
    _spacePauseScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _spacePauseScheduled = false;
      if (!mounted) return;
      if (_phase == _PlayPhase.playing) _interrupt(automatic: true);
    });
  }

  /// The local panel: the round's frame drawn with the same LED + veneer paint
  /// path the layout preview uses. Display-only - the pads are the only local
  /// input - so nothing here consumes a gesture.
  Widget _buildPreview() {
    final libraryError = _libraryError;
    if (libraryError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            'The game library is unavailable: $libraryError',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    final engine = _engine;
    final image = _image;
    if (engine == null || image == null) {
      return const Center(
        child: Text(
          'Preparing the game...',
          style: TextStyle(fontSize: 14, color: Colors.grey),
        ),
      );
    }

    final cw = engine.width;
    final ch = engine.height;

    return LayoutBuilder(
      builder: (context, constraints) {
        // Fill the tighter axis exactly, like the layout preview: a
        // whole-number multiplier leaves dead space on a phone's screen.
        final zoom = fitGameZoom(
          maxWidth: constraints.maxWidth,
          maxHeight: constraints.maxHeight,
          canvasWidth: cw,
          canvasHeight: ch,
        );

        final w = cw * zoom;
        final h = ch * zoom;

        return Center(
          child: Stack(
            alignment: Alignment.center,
            children: <Widget>[
              SizedBox(
                width: w,
                height: h,
                child: CustomPaint(
                  isComplex: true,
                  painter: _GamePainter(
                    image: image,
                    frame: _frame,
                    zoom: zoom,
                    ledPixels: _previewController.ledPixels,
                    veneer: _previewController.veneer,
                    canvasWidth: cw,
                    canvasHeight: ch,
                  ),
                ),
              ),
              if (_phase == _PlayPhase.paused)
                // A frozen frame with no explanation reads as a hung game. A
                // corner label rather than a banner: the paused board is still
                // worth looking at, and Resume is one tap away.
                Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    margin: const EdgeInsets.only(top: 4),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.72),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                          color: Theme.of(context).colorScheme.primary),
                    ),
                    child: const Text(
                      'Paused - Resume to continue',
                      style: TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// Map a key to the index of the control it drives, by control label.
  /// Not const: LogicalKeyboardKey overrides ==/hashCode, which a const map
  /// key cannot do.
  static final Map<LogicalKeyboardKey, String> _keyLabels =
      <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.arrowUp: 'Up',
    LogicalKeyboardKey.keyW: 'Up',
    LogicalKeyboardKey.arrowDown: 'Down',
    LogicalKeyboardKey.keyS: 'Down',
    LogicalKeyboardKey.arrowLeft: 'Left',
    LogicalKeyboardKey.keyA: 'Left',
    LogicalKeyboardKey.arrowRight: 'Right',
    LogicalKeyboardKey.keyD: 'Right',
  };

  int? _controlIndexFor(LogicalKeyboardKey key) {
    final label = _keyLabels[key];
    if (label == null) return null;
    return _indexOfWire(label);
  }
}

// ------------------------------------------------------------ control pads

/// One pad button's face: the pressed state, the human label, the keys that
/// reach it, and the accessible name. Pointer handling belongs to the surface
/// that owns the geometry - the movement grid's single pointer surface, or an
/// action button's own rectangle - so this widget never reads a pointer.
class _PadFace extends StatelessWidget {
  const _PadFace({
    super.key,
    required this.spec,
    required this.size,
    required this.pressed,
    required this.onActivate,
  });

  final _PadSpec spec;
  final Size size;
  final bool pressed;

  /// An accessibility or keyboard activation of this pad.
  final void Function(_PadSpec spec) onActivate;

  IconData get _icon => switch (spec.wire) {
        'Up' => Icons.keyboard_arrow_up,
        'Down' => Icons.keyboard_arrow_down,
        'Left' => Icons.keyboard_arrow_left,
        _ => Icons.keyboard_arrow_right,
      };

  /// A pad that has focus answers Enter and Space itself, so its activation
  /// never reaches the round as an unrelated press.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.select) {
      onActivate(spec);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = pressed ? scheme.onPrimary : scheme.onSurface;
    final Widget content = spec.isDirection
        ? Icon(_icon, size: size.shortestSide * 0.52, color: foreground)
        : Padding(
            padding: const EdgeInsets.all(4),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    spec.wire,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                      color: foreground,
                    ),
                  ),
                  if (spec.hint.isNotEmpty)
                    Text(
                      spec.hint,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 10,
                        color: pressed ? scheme.onPrimary : Colors.grey,
                      ),
                    ),
                ],
              ),
            ),
          );

    return Semantics(
      container: true,
      button: true,
      label: spec.wire,
      onTap: () => onActivate(spec),
      child: ExcludeSemantics(
        child: Focus(
          canRequestFocus: true,
          onKeyEvent: _onKey,
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 70),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                color:
                    pressed ? scheme.primary : scheme.surfaceContainerHighest,
              ),
              child: content,
            ),
          ),
        ),
      ),
    );
  }
}

/// The movement grid: one parent pointer surface over the visible direction
/// rectangles. Sliding from one direction onto the next changes direction,
/// the gaps and the empty centre are neutral, and a second pointer steers
/// independently of the first.
class _MovementPad extends StatelessWidget {
  const _MovementPad({
    required this.specs,
    required this.size,
    required this.gap,
    required this.heldAt,
    required this.onTrack,
    required this.onEnd,
    required this.onActivate,
  });

  /// The directions this round declares, keyed by their wire labels.
  final List<_PadSpec> specs;
  final Size size;
  final double gap;

  /// Whether a control is held right now, for the pressed state.
  final bool Function(int index) heldAt;

  /// The pointer is over [index], or over nothing when [index] is null.
  final void Function(int pointer, int? index) onTrack;

  /// The pointer is gone: up or cancelled.
  final void Function(int pointer) onEnd;

  final void Function(_PadSpec spec) onActivate;

  /// Horizontal and vertical directions are paired in compact rows.
  Offset _cell(String wire) {
    final horizontal =
        specs.any((spec) => spec.wire == 'Left' || spec.wire == 'Right');
    return switch (wire) {
      'Right' => Offset(size.width + gap, 0),
      'Up' => Offset(0, horizontal ? size.height + gap : 0),
      'Down' => Offset(horizontal ? size.width + gap : 0, size.height + gap),
      _ => Offset.zero,
    };
  }

  /// The direction whose rectangle contains [point], or null over the gaps,
  /// the empty centre, and anywhere outside the grid.
  int? _hit(Offset point) {
    for (final spec in specs) {
      final rect = _cell(spec.wire) & size;
      if (rect.contains(point)) return spec.index;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final width = specs.fold<double>(
        0, (extent, spec) => math.max(extent, _cell(spec.wire).dx + size.width));
    final height = specs.fold<double>(
        0, (extent, spec) => math.max(extent, _cell(spec.wire).dy + size.height));
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) =>
          onTrack(event.pointer, _hit(event.localPosition)),
      onPointerMove: (event) =>
          onTrack(event.pointer, _hit(event.localPosition)),
      onPointerUp: (event) => onEnd(event.pointer),
      onPointerCancel: (event) => onEnd(event.pointer),
      child: SizedBox(
        width: width,
        height: height,
        child: Stack(
          children: <Widget>[
            for (final spec in specs)
              Positioned(
                left: _cell(spec.wire).dx,
                top: _cell(spec.wire).dy,
                child: _PadFace(
                  key: ValueKey<String>('control-${spec.wire}'),
                  spec: spec,
                  size: size,
                  pressed: heldAt(spec.index),
                  onActivate: onActivate,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// One action button: its own pointer rectangle. A press starts inside it, a
/// pointer that leaves the rectangle releases it and cannot press it again by
/// sliding back in, and up or cancel releases it wherever the pointer is.
class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.spec,
    required this.size,
    required this.pressed,
    required this.onPress,
    required this.onMove,
    required this.onRelease,
    required this.onActivate,
  });

  final _PadSpec spec;
  final Size size;
  final bool pressed;

  /// The pointer went down inside this button.
  final void Function(int pointer, int index) onPress;

  /// The pointer moved: [inside] says whether it is still over the button.
  final void Function(int pointer, int index, bool inside) onMove;

  /// The pointer is gone: up or cancelled.
  final void Function(int pointer) onRelease;

  final void Function(_PadSpec spec) onActivate;

  @override
  Widget build(BuildContext context) {
    final rect = Offset.zero & size;
    return Listener(
      key: ValueKey<String>('control-${spec.wire}'),
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) => onPress(event.pointer, spec.index),
      onPointerMove: (event) => onMove(
        event.pointer,
        spec.index,
        rect.contains(event.localPosition),
      ),
      onPointerUp: (event) => onRelease(event.pointer),
      onPointerCancel: (event) => onRelease(event.pointer),
      child: _PadFace(
        spec: spec,
        size: size,
        pressed: pressed,
        onActivate: onActivate,
      ),
    );
  }
}

/// One axis control of the round on screen. An axis is not a button: the
/// mirror drives it from tilt, and this shows the value instead of offering
/// something to press.
class _AxisReadout extends StatelessWidget {
  const _AxisReadout({
    required this.spec,
    required this.side,
    required this.value,
  });

  final _PadSpec spec;
  final double side;
  final int value;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      key: ValueKey<String>('axis-${spec.wire}'),
      container: true,
      label: '${spec.wire} axis',
      value: '$value',
      child: ExcludeSemantics(
        child: SizedBox(
          width: side,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  spec.wire,
                  style: const TextStyle(fontSize: 11, color: Colors.grey),
                ),
              ),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text('$value', style: const TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Paints the game frame as a pixel-exact LED panel.
///
/// Same two-pass approach as _PanelPainter in panel_view.dart: first the
/// emitter discs (or the crisp bitmap when LED is off), then the veneer scatter
/// pass for the diffusion that a wood face over the matrix would add.
class _GamePainter extends CustomPainter {
  _GamePainter({
    required this.image,
    required this.frame,
    required this.zoom,
    required this.ledPixels,
    required this.veneer,
    required this.canvasWidth,
    required this.canvasHeight,
  });

  final ui.Image? image;
  final Uint8List? frame;
  final double zoom;

  /// Whether to draw discrete emitters rather than the smooth bitmap.
  final bool ledPixels;

  /// Veneer diffusion strength, 0 to 100.
  final double veneer;
  final int canvasWidth;
  final int canvasHeight;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..color = const Color(0xFF000000));

    final img = image;
    if (img == null) return;

    // Calibrated so 100% is what 50% meant before the slider was rebased:
    // the diffusion strength is half the slider value.
    final v = veneer / 200;
    final src =
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble());
    final dst = Rect.fromLTWH(0, 0, canvasWidth * zoom, canvasHeight * zoom);

    if (!ledPixels || frame == null || zoom < 3) {
      final paint = Paint()
        ..filterQuality = FilterQuality.none
        ..isAntiAlias = false;
      if (v <= 0) {
        canvas.drawImageRect(img, src, dst, paint);
      } else {
        canvas.saveLayer(
          bounds,
          Paint()
            ..imageFilter =
                ui.ImageFilter.blur(sigmaX: zoom * 8 * v, sigmaY: zoom * 8 * v),
        );
        canvas.drawImageRect(img, src, dst, paint);
        canvas.restore();
      }
      return;
    }

    _paintLed(canvas, img, bounds, v);
  }

  /// The panel as a field of point sources, ported from _PanelPainter.
  void _paintLed(Canvas canvas, ui.Image img, Rect bounds, double v) {
    final pixels = frame!;
    const emitterPitch = 0.68;
    final radius = zoom * emitterPitch / 2;
    final half = zoom * 0.5;
    final paint = Paint()..isAntiAlias = true;
    if (v > 0) {
      paint.maskFilter = ui.MaskFilter.blur(ui.BlurStyle.normal, zoom * 2 * v);
    }

    if (v > 0) {
      _drawScatter(canvas, img, bounds, zoom * 5 * v, 0.50 * v);
      _drawScatter(canvas, img, bounds, zoom * 1.8 * v, 0.65 * v);
    }

    for (var y = 0; y < canvasHeight; y++) {
      final cy = y * zoom + half;
      final row = y * canvasWidth * 4;
      for (var x = 0; x < canvasWidth; x++) {
        final i = row + x * 4;
        final r = pixels[i];
        final g = pixels[i + 1];
        final b = pixels[i + 2];
        if (r == 0 && g == 0 && b == 0) continue;
        paint.color = Color.fromARGB(255, r, g, b);
        canvas.drawCircle(Offset(x * zoom + half, cy), radius, paint);
      }
    }
  }

  void _drawScatter(
      Canvas canvas, ui.Image img, Rect bounds, double sigma, double opacity) {
    canvas.saveLayer(
      bounds,
      Paint()..imageFilter = ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
    );
    canvas.drawImageRect(
      img,
      Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
      Rect.fromLTWH(0, 0, canvasWidth * zoom, canvasHeight * zoom),
      Paint()
        ..filterQuality = FilterQuality.none
        ..isAntiAlias = false
        ..colorFilter = ColorFilter.mode(
            Color.fromRGBO(255, 255, 255, opacity), BlendMode.modulate),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GamePainter old) =>
      old.image != image ||
      old.frame != frame ||
      old.zoom != zoom ||
      old.ledPixels != ledPixels ||
      old.veneer != veneer ||
      old.canvasWidth != canvasWidth ||
      old.canvasHeight != canvasHeight;
}

class _PanelPreset {
  const _PanelPreset(this.label, this.w, this.h);
  final String label;
  final int w, h;
}
