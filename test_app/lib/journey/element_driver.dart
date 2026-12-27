// Desktop (mouse + keyboard) driver. It needs NO test framework: it walks the
// live element tree and injects real pointer and keyboard events through the
// engine bindings, so it runs inside the shipped GenoTV Test app as well as
// from flutter_test.
//
// Device slots (add a class implementing JourneyDriver, see README):
//   - TvDriver    (D-pad): activate = move focus to the target, then select();
//                 contextMenu = the remote menu key; hover = no-op.
//   - TouchDriver (phone/tablet): contextMenu = long-press, back = back gesture.
import 'dart:async';
import 'dart:ui' as ui;

import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show AppFailure;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ui/ui.dart';

import 'journey_core.dart';

class ElementDriver implements JourneyDriver {
  /// [tick] is called every ~16 ms while waiting (tests pass `tester.pump`).
  /// [viewportSetter] resizes the window when the host can (tests can; the
  /// shipped app reports NOT RUN for window-size steps).
  ElementDriver({
    this.tick,
    this.viewportSetter,
    this.pointerSink,
    this.platformName = 'macos',
  });

  /// Test hosts route pointer events through the test binding's own entry.
  final void Function(PointerEvent event)? pointerSink;
  final FutureOr<void> Function()? tick;
  final Future<void> Function(Size size)? viewportSetter;
  final String platformName;

  @override
  String get name => 'desktop-$platformName';
  @override
  String get kind => 'desktop';
  @override
  double get timeFactor => 1;

  ui.FlutterView get _view => WidgetsBinding.instance.platformDispatcher.views.first;
  @override
  Size get viewport => _view.physicalSize / _view.devicePixelRatio;

  // ---------------------------------------------------------------- tree
  Element? get _root => WidgetsBinding.instance.rootElement;

  bool _matches(Element e, Target t) {
    final w = e.widget;
    switch (t.kind) {
      case 'key':
        return w.key is ValueKey && (w.key! as ValueKey).value == t.value;
      case 'text':
        return w is Text && _plain(w) == t.value;
      case 'textContaining':
        return w is Text && (_plain(w)?.contains(t.value) ?? false);
      default:
        final re = RegExp(t.value, caseSensitive: false);
        return (w is Semantics && re.hasMatch(w.properties.label ?? '')) ||
            (w is Text && re.hasMatch(w.semanticsLabel ?? ''));
    }
  }

  String? _plain(Text w) => w.data ?? w.textSpan?.toPlainText();

  List<Element> _all(bool Function(Element) test, {Element? under}) {
    final out = <Element>[];
    void visit(Element e) {
      if (test(e)) out.add(e);
      e.debugVisitOnstageChildren(visit);
    }
    final r = under ?? _root;
    if (r != null) visit(r);
    return out;
  }

  List<Element> _find(Target t) => _all((e) => _matches(e, t));

  @override
  bool exists(Target target) => _find(target).isNotEmpty;

  bool hasWidgetType(String name) => _all((e) => e.widget.runtimeType.toString() == name).isNotEmpty;
  @override
  int count(Target target) => _find(target).length;

  double logicalWidth(Target target) {
    final elements = _find(target);
    if (elements.isEmpty) throw StepFail('missing $target');
    return MediaQuery.sizeOf(elements.first).width;
  }

  @override
  List<String> keysWithPrefix(String prefix) {
    final out = <String>[];
    for (final e in _all((e) {
      final k = e.widget.key;
      return k is ValueKey && k.value is String && (k.value as String).startsWith(prefix);
    })) {
      final v = (e.widget.key! as ValueKey).value as String;
      if (!out.contains(v)) out.add(v);
    }
    return out;
  }

  @override
  List<String> visibleTexts() => [
    for (final e in _all((e) => e.widget is Text))
      if (_plain(e.widget as Text) case final s?) s,
  ];

  @override
  List<String> textsWithin(Target target) {
    final f = _find(target);
    if (f.isEmpty) return const [];
    return [
      for (final e in _all((e) => e.widget is Text, under: f.first))
        if (_plain(e.widget as Text) case final s?) s,
    ];
  }

  Rect? _rect(Element e) {
    final ro = e.renderObject;
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
    return Rect.fromPoints(
      ro.localToGlobal(Offset.zero),
      ro.localToGlobal(ro.size.bottomRight(Offset.zero)),
    );
  }

  @override
  Rect? rectOf(Target target) {
    final f = _find(target);
    return f.isEmpty ? null : _rect(f.first);
  }

  @override
  Size? sizeOf(Target target) {
    final f = _find(target);
    return f.isEmpty ? null : _rect(f.first)?.size;
  }

  @override
  bool hasFocus() => FocusManager.instance.primaryFocus?.context != null;

  @override
  String focusInfo() {
    final n = FocusManager.instance.primaryFocus;
    final w = n?.context?.widget;
    return 'focus=${n?.debugLabel ?? w?.runtimeType ?? 'none'}${w?.key == null ? '' : ' key=${w!.key}'}';
  }

  @override
  bool focusWithin(Target target) {
    final anchors = _find(target).toSet();
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (anchors.isEmpty || ctx == null) return false;
    var hit = anchors.contains(ctx);
    ctx.visitAncestorElements((e) {
      if (anchors.contains(e)) hit = true;
      return !hit;
    });
    return hit;
  }

  Element? _switch(String key) {
    final f = _find(Target.key(key));
    if (f.isEmpty) return null;
    final s = _all((e) => e.widget.runtimeType.toString() == 'AppSwitch', under: f.first);
    return s.isEmpty ? null : s.first;
  }

  @override
  bool isToggle(String key) => _switch(key) != null;
  @override
  bool toggleValue(String key) => ((_switch(key)!.widget as dynamic).value as bool);

  @override
  PlaybackController? get player {
    // The topmost route is visited last: a PlayerScreen still under it is not the one playing.
    final f = _all((e) => e.widget is PlayerScreen);
    return f.isEmpty ? null : (f.last.widget as PlayerScreen).controller;
  }

  @override
  AppFailure? get playbackFailure {
    final overlays = _all((e) => e.widget is PlayerErrorOverlay);
    if (overlays.isNotEmpty) {
      return (overlays.last.widget as PlayerErrorOverlay).failure;
    }
    final opening = _all((e) => e.widget is StreamOpeningScreen);
    if (opening.isNotEmpty) {
      final failure = (opening.last.widget as StreamOpeningScreen).failure;
      if (failure != null) return failure;
    }
    final screens = _all((e) => e.widget is PlayerScreen);
    if (screens.isNotEmpty) {
      final screen = screens.last.widget as PlayerScreen;
      final playerFailure = screen.controller.currentState.failure;
      if (playerFailure != null) return playerFailure;
      final source = screen.sourceStatus;
      if (source != null &&
          source.state == SourceState.failed &&
          source.failure != null) {
        return source.failure;
      }
    }
    final errors = _all((e) => e.widget is ErrorView);
    if (errors.isNotEmpty) {
      return (errors.last.widget as ErrorView).failure;
    }
    return null;
  }

  @override
  String? get errorBannerMessage {
    final banners = _all((e) => e.widget is PartialStateBanner);
    if (banners.isEmpty) return null;
    final msg = (banners.last.widget as PartialStateBanner).message.trim();
    return msg.isEmpty ? null : msg;
  }

  /// True when the topmost detail screen has finished loading and
  /// `detail-play-action`, when present, has an active callback.
  bool isDetailSettled() {
    final movies = _all((e) => e.widget is MovieDetailScreen);
    if (movies.isNotEmpty && (movies.last.widget as MovieDetailScreen).loading) {
      return false;
    }
    final series = _all((e) => e.widget is SeriesDetailScreen);
    if (series.isNotEmpty && (series.last.widget as SeriesDetailScreen).loading) {
      return false;
    }
    final play = _find(const Target.key('detail-play-action'));
    if (play.isNotEmpty && play.last.widget is AppButton) {
      if ((play.last.widget as AppButton).onActivate == null) return false;
    }
    return true;
  }

  /// Every on-screen PlayerScreen's controller (diagnosis: more than one means a player is left under another).
  List<PlaybackController> get players =>
      [for (final e in _all((e) => e.widget is PlayerScreen)) (e.widget as PlayerScreen).controller];

  // ------------------------------------------------------------- timing
  @override
  Future<void> boot(Widget app) async {
    // The host (main() or a test wrapper) mounts the app; nothing to do here.
  }

  @override
  Future<void> pause(Duration d) async {
    final end = DateTime.now().add(d);
    do {
      await tick?.call();
      await Future<void>.delayed(const Duration(milliseconds: 16));
    } while (DateTime.now().isBefore(end));
  }

  // ------------------------------------------------------------ pointer
  int _seq = 0;
  int _ptr = 0;
  static const _mouse = 11;

  Rect _visibleBoundsFor(Element e) {
    var bounds = Offset.zero & viewport;
    e.visitAncestorElements((ancestor) {
      if (ancestor is StatefulElement && ancestor.state is ScrollableState) {
        final box = _rect(ancestor);
        if (box != null) bounds = bounds.intersect(box);
      }
      return true;
    });
    return bounds;
  }

  Future<void> _ensureVisible(Element e) async {
    try {
      final r = _rect(e);
      final bounds = _visibleBoundsFor(e);
      if (r != null &&
          r.top >= bounds.top &&
          r.left >= bounds.left &&
          r.bottom <= bounds.bottom &&
          r.right <= bounds.right) {
        return;
      }
      await Scrollable.ensureVisible(e, alignment: .5);
      await pause(const Duration(milliseconds: 120));
    } catch (_) {}
  }

  ScrollPosition? _scrollableWithin(Target target) {
    final scope = _find(target).lastOrNull;
    if (scope == null) return null;
    final scrollables = _all(
      (element) =>
          element is StatefulElement && element.state is ScrollableState,
      under: scope,
    );
    for (final element in scrollables) {
      final position = ((element as StatefulElement).state as ScrollableState).position;
      if (position.hasContentDimensions &&
          position.maxScrollExtent > position.minScrollExtent) {
        return position;
      }
    }
    return null;
  }

  @override
  Future<bool> ensureVisible(Target target, {Target? within}) async {
    var f = _find(target);
    if (f.isEmpty && within != null) {
      final position = _scrollableWithin(within);
      if (position != null) {
        final step = (position.viewportDimension * 0.6).clamp(80.0, 400.0);
        final min = position.minScrollExtent;
        final max = position.maxScrollExtent;
        // Scan down from current offset to max, then from min to max so lazy
        // ListView children above or below the viewport are built.
        for (final start in [position.pixels, min]) {
          for (var offset = start; offset <= max + step; offset += step) {
            final clamped = offset.clamp(min, max).toDouble();
            position.jumpTo(clamped);
            await pause(const Duration(milliseconds: 50));
            f = _find(target);
            if (f.isNotEmpty) break;
            if (clamped >= max) break;
          }
          if (f.isNotEmpty) break;
        }
      }
    }
    if (f.isEmpty) return false;
    await _ensureVisible(f.first);
    return exists(target);
  }

  Offset _centerOf(Target target, [Offset f = const Offset(.5, .5)]) {
    final found = _find(target);
    if (found.isEmpty) throw StepFail('missing $target');
    final r = _rect(found.first);
    if (r == null) throw StepFail('no box for $target');
    return r.topLeft + Offset(r.width * f.dx, r.height * f.dy);
  }

  void _send(PointerEvent e) => (pointerSink ?? GestureBinding.instance.handlePointerEvent)(e);

  Duration get _ts => Duration(milliseconds: ++_seq);
  int _newPointer() => ++_ptr;

  bool _added = false;
  void _ensureMouse(Offset p) {
    if (_added) return;
    _added = true;
    _send(PointerAddedEvent(
      timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, position: p,
      viewId: _view.viewId,
    ));
  }

  Future<void> _hoverTo(Offset p) async {
    _ensureMouse(p);
    _send(PointerHoverEvent(
      timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, position: p,
      viewId: _view.viewId,
    ));
    await pause(const Duration(milliseconds: 60));
  }

  Future<void> _click(Offset p, {int buttons = kPrimaryButton, int hold = 40}) async {
    await _hoverTo(p);
    _send(PointerDownEvent(
      timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, pointer: _newPointer(),
      position: p, buttons: buttons, viewId: _view.viewId,
    ));
    await pause(Duration(milliseconds: hold));
    _send(PointerUpEvent(
      timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, pointer: _ptr,
      position: p, viewId: _view.viewId,
    ));
    await pause(const Duration(milliseconds: 60));
  }

  @override
  Future<void> activate(Target target) async {
    final f = _find(target);
    if (f.isEmpty) throw StepFail('missing $target');
    await _ensureVisible(f.first);
    await _click(_centerOf(target));
  }

  @override
  Future<void> activateAt(Target target, Offset fraction) =>
      _click(_centerOf(target, fraction));

  @override
  Future<void> activateTwice(Target target) async {
    // Like a single click: bring the target on screen first.
    final f = _find(target);
    if (f.isEmpty) throw StepFail('missing $target');
    await _ensureVisible(f.first);
    final p = _centerOf(target);
    await _click(p, hold: 20);
    await _click(p, hold: 20);
  }

  @override
  Future<void> contextMenu(Target target) async {
    final f = _find(target);
    if (f.isEmpty) throw StepFail('missing $target');
    await _ensureVisible(f.first);
    await _click(_centerOf(target), buttons: kSecondaryMouseButton);
  }

  @override
  Future<void> hover(Target target) async {
    // A real mouse moves: a hover at the spot it is already on would not wake
    // controls that hid on inactivity.
    final p = _centerOf(target);
    await _hoverTo(p + const Offset(14, 9));
    await _hoverTo(p);
  }

  /// True when a pointer at the centre of [target] would reach it (not hidden
  /// behind an ignoring or covering widget).
  bool reachable(Target target) {
    final f = _find(target);
    if (f.isEmpty) return false;
    final ro = f.first.renderObject;
    final r = _rect(f.first);
    if (ro == null || r == null) return false;
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, r.center, _view.viewId);
    for (final entry in result.path) {
      final t = entry.target;
      if (t is! RenderObject) continue;
      for (RenderObject? o = t; o != null; o = o.parent) {
        if (identical(o, ro)) return true;
      }
    }
    return false;
  }

  @override
  Future<bool> wake(Target reach) async {
    final screen = Target.key('composed-player-screen');
    for (var i = 0; i < 5; i++) {
      if (reachable(reach)) return true;
      if (exists(screen)) await hover(screen);
      await pause(const Duration(milliseconds: 400));
    }
    return reachable(reach);
  }

  @override
  Future<void> scroll(Dir dir, {int ticks = 5, Target? over}) async {
    final c = over != null && exists(over)
        ? _centerOf(over)
        : Offset(viewport.width * .6, viewport.height * .5);
    await _hoverTo(c);
    final delta = switch (dir) {
      Dir.down => const Offset(0, 100),
      Dir.up => const Offset(0, -100),
      Dir.left => const Offset(-100, 0),
      Dir.right => const Offset(100, 0),
    };
    for (var i = 0; i < ticks; i++) {
      _send(PointerScrollEvent(
        timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, position: c,
        scrollDelta: delta, viewId: _view.viewId,
      ));
      await pause(const Duration(milliseconds: 40));
    }
  }

  @override
  Future<void> dragBy(Target target, Offset fractionDelta) async {
    final f = _find(target);
    if (f.isEmpty) throw StepFail('missing $target');
    final r = _rect(f.first)!;
    final from = r.center;
    final to = from + Offset(r.width * fractionDelta.dx, r.height * fractionDelta.dy);
    await _hoverTo(from);
    _send(PointerDownEvent(
      timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, pointer: _newPointer(),
      position: from, buttons: kPrimaryButton, viewId: _view.viewId,
    ));
    final id = _ptr;
    for (var i = 1; i <= 8; i++) {
      final p = Offset.lerp(from, to, i / 8)!;
      _send(PointerMoveEvent(
        timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, pointer: id,
        position: p, delta: (to - from) / 8, buttons: kPrimaryButton, viewId: _view.viewId,
      ));
      await pause(const Duration(milliseconds: 30));
    }
    _send(PointerUpEvent(
      timeStamp: _ts, kind: PointerDeviceKind.mouse, device: _mouse, pointer: id,
      position: to, viewId: _view.viewId,
    ));
    await pause(const Duration(milliseconds: 60));
  }

  // ----------------------------------------------------------- keyboard
  int _mods = 0;
  /// The engine delivers each key twice on macOS (key data, then the raw
  /// message that completes it); both are replayed here.
  void _keyData(LogicalKeyboardKey logical, PhysicalKeyboardKey physical,
      ui.KeyEventType type, String? character) {
    final down = type == ui.KeyEventType.down;
    final modBit = _modBit[logical];
    if (modBit != null) _mods = down ? (_mods | modBit) : (_mods & ~modBit);
    WidgetsBinding.instance.platformDispatcher.onKeyData?.call(ui.KeyData(
      timeStamp: _ts, type: type, physical: physical.usbHidUsage,
      logical: logical.keyId, character: character, synthesized: false,
    ));
    final chars = character ?? '';
    final Map<String, Object?> message;
    // The macOS key message format also drives Windows (A4/B3 pass on Windows,
    // 2026-11-06); phone and TV drivers use the Android one. platformName is only a label.
    if (kind == 'desktop') {
      final code = _macCode[logical];
      if (code == null) return;
      message = <String, Object?>{
        'type': down ? 'keydown' : 'keyup',
        'keymap': 'macos',
        'keyCode': code,
        'characters': chars,
        'charactersIgnoringModifiers': chars.toLowerCase(),
        'modifiers': _mods,
      };
    } else {
      final code = _androidCode[logical];
      if (code == null) return;
      final point = chars.isEmpty ? 0 : chars.codeUnitAt(0);
      message = <String, Object?>{
        'type': down ? 'keydown' : 'keyup',
        'keymap': 'android',
        'flags': 0,
        'codePoint': point,
        'plainCodePoint': point,
        'keyCode': code,
        'scanCode': 0,
        'metaState': 0,
        'source': 0x301,
        'vendorId': 0,
        'productId': 0,
        'deviceId': 0,
        'repeatCount': 0,
      };
    }
    // Key data is held back until the raw message that completes it arrives.
    ServicesBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/keyevent',
      SystemChannels.keyEvent.codec.encodeMessage(message),
      (_) {},
    );
  }

  // Android key codes (KeyEvent.KEYCODE_*).
  static final _androidCode = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.arrowUp: 19,
    LogicalKeyboardKey.arrowDown: 20,
    LogicalKeyboardKey.arrowLeft: 21,
    LogicalKeyboardKey.arrowRight: 22,
    LogicalKeyboardKey.select: 23,
    LogicalKeyboardKey.enter: 66,
    LogicalKeyboardKey.escape: 111,
    LogicalKeyboardKey.space: 62,
    LogicalKeyboardKey.contextMenu: 82,
    LogicalKeyboardKey.mediaPlayPause: 85,
    LogicalKeyboardKey.keyM: 41,
    LogicalKeyboardKey.keyC: 31,
    LogicalKeyboardKey.keyF: 34,
    LogicalKeyboardKey.keyR: 46,
    LogicalKeyboardKey.slash: 76,
    LogicalKeyboardKey.comma: 55,
  };

  static final _modBit = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.metaLeft: 0x100000,
    LogicalKeyboardKey.shiftLeft: 0x20000,
    LogicalKeyboardKey.controlLeft: 0x40000,
  };

  // macOS virtual key codes.
  static final _macCode = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.arrowLeft: 123,
    LogicalKeyboardKey.arrowRight: 124,
    LogicalKeyboardKey.arrowDown: 125,
    LogicalKeyboardKey.arrowUp: 126,
    LogicalKeyboardKey.enter: 36,
    LogicalKeyboardKey.escape: 53,
    LogicalKeyboardKey.space: 49,
    LogicalKeyboardKey.slash: 44,
    LogicalKeyboardKey.comma: 43,
    LogicalKeyboardKey.keyF: 3,
    LogicalKeyboardKey.keyR: 15,
    LogicalKeyboardKey.keyM: 46,
    LogicalKeyboardKey.keyC: 8,
    LogicalKeyboardKey.metaLeft: 55,
    LogicalKeyboardKey.shiftLeft: 56,
    LogicalKeyboardKey.controlLeft: 59,
  };

  static final _physical = <LogicalKeyboardKey, PhysicalKeyboardKey>{
    LogicalKeyboardKey.arrowUp: PhysicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown: PhysicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft: PhysicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight: PhysicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.enter: PhysicalKeyboardKey.enter,
    LogicalKeyboardKey.escape: PhysicalKeyboardKey.escape,
    LogicalKeyboardKey.space: PhysicalKeyboardKey.space,
    LogicalKeyboardKey.slash: PhysicalKeyboardKey.slash,
    LogicalKeyboardKey.comma: PhysicalKeyboardKey.comma,
    LogicalKeyboardKey.keyF: PhysicalKeyboardKey.keyF,
    LogicalKeyboardKey.keyR: PhysicalKeyboardKey.keyR,
    LogicalKeyboardKey.keyM: PhysicalKeyboardKey.keyM,
    LogicalKeyboardKey.keyC: PhysicalKeyboardKey.keyC,
    LogicalKeyboardKey.meta: PhysicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.shift: PhysicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.metaLeft: PhysicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.controlLeft: PhysicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.shiftLeft: PhysicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.select: PhysicalKeyboardKey.enter,
    LogicalKeyboardKey.contextMenu: PhysicalKeyboardKey.contextMenu,
    LogicalKeyboardKey.mediaPlayPause: PhysicalKeyboardKey.mediaPlayPause,
  };

  Future<void> _key(LogicalKeyboardKey key, {String? character}) async {
    await _ensureLeafFocus();
    final p = _physical[key]!;
    _keyData(key, p, ui.KeyEventType.down, character);
    await pause(const Duration(milliseconds: 30));
    _keyData(key, p, ui.KeyEventType.up, null);
    await pause(const Duration(milliseconds: 40));
  }

  /// A freshly mounted app can have focus on a bare scope; keys sent to a scope
  /// never reach the shell's handlers, so move to the first focusable once.
  /// How often a player key found the focus somewhere other than the video
  /// surface (and the driver had to put it back). Reported by section G.
  int playerFocusRepairs = 0;

  Future<void> _ensureLeafFocus() async {
    final focus = FocusManager.instance.primaryFocus;
    if (focus is FocusScopeNode && focus.parent != null && focus.nextFocus()) {
      await pause(Duration.zero);
    }
  }

  /// Keeps player keys going to the player: when a player is on screen but
  /// the focus is elsewhere, the surface takes it back (counted).
  /// What the focus looked like at each repair (chain of owners), for the report.
  final List<String> focusRepairNotes = [];
  String _lastIntent = '-';

  String _focusChain() {
    final n = FocusManager.instance.primaryFocus;
    if (n == null) return 'none';
    final parts = <String>[];
    for (final a in [n, ...n.ancestors]) {
      final w = a.context?.widget;
      parts.add('${a.debugLabel ?? a.runtimeType}${w?.key == null ? '' : '[${(w!.key as ValueKey?)?.value}]'}');
      if (parts.length >= 6) break;
    }
    return parts.join(' < ');
  }

  /// TV: D-pad focus on a control inside the player's own bar is normal (the
  /// remote moves into the controls); only focus outside the player is a repair.
  bool controlsKeepFocus = false;

  bool _focusPlayerSurface() {
    final primary = FocusManager.instance.primaryFocus;
    if (primary?.debugLabel == 'player-surface') return false;
    if (controlsKeepFocus && primary != null && primary.ancestors.any((a) => a.debugLabel == 'player-surface')) {
      return false;
    }
    focusRepairNotes.add('after $_lastIntent: ${_focusChain()}');
    for (final n in FocusManager.instance.rootScope.descendants) {
      if (n.debugLabel == 'player-surface' && n.canRequestFocus) {
        playerFocusRepairs++;
        n.requestFocus();
        return true;
      }
    }
    return false;
  }

  /// The shortcut modifier the app itself expects on this (framework) platform.
  LogicalKeyboardKey get _primary =>
      defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;

  Future<void> _mod(LogicalKeyboardKey mod, Future<void> Function() body) async {
    _keyData(mod, _physical[mod]!, ui.KeyEventType.down, null);
    await pause(const Duration(milliseconds: 30));
    await body();
    _keyData(mod, _physical[mod]!, ui.KeyEventType.up, null);
    await pause(const Duration(milliseconds: 40));
  }

  /// What the Android Back button delivers: the system "pop route" request.
  Future<void> _systemBack() async {
    ServicesBinding.instance.channelBuffers.push(
      'flutter/navigation',
      SystemChannels.navigation.codec.encodeMethodCall(const MethodCall('popRoute')),
      (_) {},
    );
    await pause(const Duration(milliseconds: 80));
  }

  LogicalKeyboardKey _arrow(Dir d) => switch (d) {
    Dir.up => LogicalKeyboardKey.arrowUp,
    Dir.down => LogicalKeyboardKey.arrowDown,
    Dir.left => LogicalKeyboardKey.arrowLeft,
    Dir.right => LogicalKeyboardKey.arrowRight,
  };

  @override
  Future<void> move(Dir dir, {int times = 1, Duration gap = Duration.zero}) async {
    for (var i = 0; i < times; i++) {
      await _key(_arrow(dir));
      if (gap > Duration.zero) await pause(gap);
    }
  }

  @override
  Future<void> select() => _key(LogicalKeyboardKey.enter);
  @override
  Future<void> back() => _key(LogicalKeyboardKey.escape);

  @override
  Future<void> intent(JourneyIntent i) async {
    _lastIntent = i.name;
    if (player != null && i.index >= JourneyIntent.playPause.index && _focusPlayerSurface()) {
      await pause(const Duration(milliseconds: 150)); // focus applies on the next frame
    }
    await _ensureLeafFocus();
    switch (i) {
      case JourneyIntent.search:
        await _mod(_primary, () => _key(LogicalKeyboardKey.keyF, character: 'f'));
      case JourneyIntent.searchSlash:
        await _key(LogicalKeyboardKey.slash, character: '/');
      case JourneyIntent.settings:
        await _mod(_primary, () => _key(LogicalKeyboardKey.comma, character: ','));
      case JourneyIntent.refresh:
        await _mod(_primary, () => _key(LogicalKeyboardKey.keyR, character: 'r'));
      case JourneyIntent.help:
        await _mod(LogicalKeyboardKey.shiftLeft, () => _key(LogicalKeyboardKey.slash, character: '?'));
      case JourneyIntent.playPause:
        await _key(LogicalKeyboardKey.space, character: ' ');
      case JourneyIntent.seekBack:
        await _key(LogicalKeyboardKey.arrowLeft);
      case JourneyIntent.seekForward:
        await _key(LogicalKeyboardKey.arrowRight);
      case JourneyIntent.volumeUp:
        await _key(LogicalKeyboardKey.arrowUp);
      case JourneyIntent.volumeDown:
        await _key(LogicalKeyboardKey.arrowDown);
      case JourneyIntent.mute:
        await _key(LogicalKeyboardKey.keyM, character: 'm');
      case JourneyIntent.fullscreen:
        await _key(LogicalKeyboardKey.keyF, character: 'f');
      case JourneyIntent.subtitles:
        await _key(LogicalKeyboardKey.keyC, character: 'c');
    }
  }

  @override
  Future<void> typeInto(Target field, String text) async {
    final f = _find(field);
    if (f.isEmpty) throw StepFail('missing $field');
    final states = _all((e) => e is StatefulElement && e.state is EditableTextState, under: f.first);
    EditableTextState? st;
    if (states.isNotEmpty) {
      st = (states.first as StatefulElement).state as EditableTextState;
    } else if (f.first is StatefulElement && (f.first as StatefulElement).state is EditableTextState) {
      st = (f.first as StatefulElement).state as EditableTextState;
    }
    if (st == null) throw StepFail('$field has no text field');
    // A person clicks into the field before typing: focus it, so Enter and
    // other keys afterwards reach the field and not the last focused control.
    st.widget.focusNode.requestFocus();
    await pause(const Duration(milliseconds: 80));
    st.updateEditingValue(TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    ));
    if (st.widget.controller.text != text) {
      // No input connection (the field was not focused with an on-screen keyboard
      // up): set the text and report the edit the way the keyboard would.
      st.widget.controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      st.widget.onChanged?.call(text);
    }
    await pause(const Duration(milliseconds: 50));
  }

  @override
  Future<void> setViewport(Size size) async {
    final set = viewportSetter;
    if (set == null) throw StepNotRun('this host cannot resize the window');
    await set(size);
    await pause(const Duration(milliseconds: 600));
  }

  @override
  Future<void> resetViewport() async {
    if (viewportSetter != null) await setViewport(const Size(1440, 900));
  }
}


// ===================================================================== TV
/// Android TV remote: only the D-pad, Select, Menu, media keys and system Back.
/// `activate` walks focus to the target with the arrow keys (geometry decides
/// the direction), then presses Select. If the walk cannot reach the target it
/// asks the focus system directly and counts it (`dpadFallbacks`), so the
/// report shows how often the real D-pad path failed.
class TvDriver extends ElementDriver {
  TvDriver({super.tick, String platformName = 'android', this.log})
    : super(platformName: platformName) {
    controlsKeepFocus = true;
  }

  /// Where walk fallbacks are reported (the app log).
  final void Function(String line)? log;

  @override
  String get name => '$platformName-tv';
  @override
  String get kind => 'tv';
  @override
  double get timeFactor => 2.5;

  int dpadPresses = 0;
  int dpadFallbacks = 0;
  final List<String> fallbackNotes = [];

  bool _focusedOn(Target t) {
    final anchors = _find(t);
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (anchors.isEmpty || ctx == null) return false;
    if (focusWithin(t)) return !_onRowControl(anchors, ctx);
    for (final a in anchors) {
      var inside = false;
      a.visitAncestorElements((e) {
        if (identical(e, ctx)) inside = true;
        return !inside;
      });
      if (inside) return true;
    }
    return false;
  }

  /// Focus sits on a control inside an AppRow (a provider row's "Log in" button), not on the row:
  /// Enter there would press the control. Nested under the row's own focus widget = not on the row.
  bool _onRowControl(List<Element> anchors, BuildContext ctx) {
    for (final a in anchors) {
      if (a.widget.runtimeType.toString() != 'AppRow') continue;
      var nested = false;
      ctx.visitAncestorElements((e) {
        if (identical(e, a)) return false;
        if (e.widget is Focus) nested = true;
        return true;
      });
      if (nested) return true;
    }
    return false;
  }

  Rect? _focusRect() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    return ctx is Element ? _rect(ctx) : null;
  }

  final List<String> _trail = [];
  String get trail => _trail.length <= 8 ? _trail.join(' > ') : _trail.sublist(_trail.length - 8).join(' > ');

  Future<void> _dpadTo(Target t) async {
    _trail.clear();
    var f = _find(t);
    if (f.isEmpty) throw StepFail('missing $t');
    _trail.add('start ${focusInfo()} items=${keysWithPrefix('menu-item-').length}');
    await _ensureVisible(f.first);
    _trail.add('visible items=${keysWithPrefix('menu-item-').length} ${focusInfo()}');
    var lastRect = _focusRect();
    var stuck = 0;
    var presses = 0;
    for (var i = 0; i < 70; i++) {
      if (_focusedOn(t)) return;
      f = _find(t);
      if (f.isEmpty) throw StepFail('$t went away while moving focus (presses: $trail)');
      // Focus on another route than the target (a dialog over the page): the
      // arrow keys cannot get there, ask the focus system at once.
      final focusContext = FocusManager.instance.primaryFocus?.context;
      if (focusContext != null) {
        final from = ModalRoute.of(focusContext);
        final to = ModalRoute.of(f.first);
        if (from != null && to != null && from != to) break;
      }
      final target = _rect(f.first);
      final cur = _focusRect();
      if (target == null) throw StepFail('no box for $t');
      if (cur == null) {
        await _key(LogicalKeyboardKey.arrowDown);
        dpadPresses++;
        continue;
      }
      final dx = target.center.dx - cur.center.dx;
      final dy = target.center.dy - cur.center.dy;
      var horizontal = dx.abs() / (target.width / 2 + cur.width / 2) >
          dy.abs() / (target.height / 2 + cur.height / 2);
      if (stuck >= 2) horizontal = !horizontal; // blocked on this axis: try the other
      final dir = horizontal
          ? (dx > 0 ? Dir.right : Dir.left)
          : (dy > 0 ? Dir.down : Dir.up);
      await move(dir);
      dpadPresses++;
      presses++;
      await pause(const Duration(milliseconds: 60));
      _trail.add('${dir.name}->${focusInfo().replaceFirst('focus=', '')}');
      final now = _focusRect();
      stuck = (now == lastRect) ? stuck + 1 : 0;
      if (stuck >= 6) break;
      lastRect = now;
    }
    final node = _nodeWithin(f.isEmpty ? _find(t) : f);
    if (node == null) throw StepFail('D-pad could not reach $t and it has no focus node (focus: ${focusInfo()}; presses: $trail)');
    dpadFallbacks++;
    fallbackNotes.add('$t from ${focusInfo()}');
    log?.call('JOURNEY focus walk to $t fell back after $presses presses (${focusInfo()})');
    node.requestFocus();
    await pause(const Duration(milliseconds: 150));
  }

  FocusNode? _nodeWithin(List<Element> anchors) {
    if (anchors.isEmpty) return null;
    for (final e in _all((e) => e.widget is Focus, under: anchors.first)) {
      final w = e.widget as Focus;
      final n = w.focusNode;
      if (n != null && n.canRequestFocus) return n;
    }
    final found = Focus.maybeOf(anchors.first, scopeOk: false);
    return found != null && found.canRequestFocus ? found : null;
  }

  @override
  Future<void> activate(Target target) async {
    if (target.kind == 'key' && target.value == 'toast-action') {
      throw StepNotRun('the toast action (Undo) is touch/pointer only by design: never focusable, so a remote cannot press it');
    }
    await _dpadTo(target);
    await select();
  }

  @override
  Future<void> activateAt(Target target, Offset fraction) =>
      throw StepNotRun('a remote cannot click a point on the screen');

  @override
  Future<void> activateTwice(Target target) =>
      throw StepNotRun('a remote has no double click');

  @override
  Future<void> contextMenu(Target target) async {
    await _dpadTo(target);
    await _holdSelect(); // a poster's menu opens on a long press of Select
  }

  Future<void> _holdSelect() async {
    _keyData(LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter, ui.KeyEventType.down, null);
    await pause(const Duration(milliseconds: 800));
    _keyData(LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter, ui.KeyEventType.up, null);
    await pause(const Duration(milliseconds: 150));
  }

  @override
  Future<void> hover(Target target) async {
    await pause(const Duration(milliseconds: 60)); // no pointer on a TV
  }

  @override
  Future<bool> wake(Target reach) async {
    // A D-pad press (Down) shows the player controls.
    if (exists(Target.key('composed-player-screen')) && !reachable(reach)) {
      await _key(LogicalKeyboardKey.arrowDown);
      await pause(const Duration(milliseconds: 500));
    }
    return exists(reach);
  }

  @override
  Future<void> scroll(Dir dir, {int ticks = 5, Target? over}) async {
    await move(dir, times: ticks, gap: const Duration(milliseconds: 80));
  }

  @override
  Future<void> dragBy(Target target, Offset fractionDelta) =>
      throw StepNotRun('a remote cannot drag');

  @override
  Future<void> select() => _key(LogicalKeyboardKey.enter);

  /// The remote's Back button reaches Flutter as the system pop request.
  @override
  Future<void> back() async {
    await _systemBack();
  }

  @override
  Future<void> intent(JourneyIntent i) async {
    _lastIntent = i.name;
    if (player != null && i.index >= JourneyIntent.playPause.index && _focusPlayerSurface()) {
      await pause(const Duration(milliseconds: 150));
    }
    switch (i) {
      case JourneyIntent.playPause:
        await _key(LogicalKeyboardKey.mediaPlayPause);
      case JourneyIntent.seekBack:
        await _key(LogicalKeyboardKey.arrowLeft);
      case JourneyIntent.seekForward:
        await _key(LogicalKeyboardKey.arrowRight);
      case JourneyIntent.refresh:
        throw StepNotRun('a remote has no refresh key');
      case JourneyIntent.search:
      case JourneyIntent.searchSlash:
      case JourneyIntent.settings:
      case JourneyIntent.help:
        throw StepNotRun('keyboard shortcut; the remote reaches this through the menu');
      case JourneyIntent.volumeUp:
      case JourneyIntent.volumeDown:
      case JourneyIntent.mute:
        throw StepNotRun('volume belongs to the TV remote and Android, not the app');
      case JourneyIntent.fullscreen:
        throw StepNotRun('a TV app is always full screen');
      case JourneyIntent.subtitles:
        throw StepNotRun('no C key on a remote; subtitles are chosen in the player panel');
    }
  }

  @override
  Future<void> setViewport(Size size) =>
      throw StepNotRun('the emulator screen cannot be resized by the app');

  @override
  Future<void> resetViewport() async {}
}

// ================================================================== PHONE
/// Phone touch: taps, long-press, swipes and the system Back gesture.
class TouchDriver extends ElementDriver {
  ScrollPosition? _scrollPosition(Target target) {
    final scope = _find(target).lastOrNull;
    if (scope == null) return null;
    final scrollables = _all((element) =>
        element is StatefulElement && element.state is ScrollableState,
        under: scope);
    final first = scrollables.firstOrNull;
    if (first is! StatefulElement) return null;
    final position = (first.state as ScrollableState).position;
    return position.hasContentDimensions ? position : null;
  }

  static const _homeList = Target.key('home-scroll');

  bool homeAtEdge(Dir direction) => scrollAtEdge(_homeList, direction);

  bool scrollAtEdge(Target target, Dir direction) {
    final position = _scrollPosition(target);
    if (position == null) return false;
    return switch (direction) {
      Dir.up => position.pixels <= position.minScrollExtent + 1,
      Dir.down => position.pixels >= position.maxScrollExtent - 1,
      _ => false,
    };
  }

  /// Recovery between steps must not trigger pull-to-refresh.
  void resetHomeScroll() {
    final position = _scrollPosition(_homeList);
    if (position != null) restoreScroll(_homeList, position.minScrollExtent);
  }

  double? scrollOffset(Target target) => _scrollPosition(target)?.pixels;

  void restoreScroll(Target target, double offset) {
    final position = _scrollPosition(target);
    if (position == null) return;
    final clamped = offset.clamp(position.minScrollExtent, position.maxScrollExtent);
    if (position.pixels != clamped) position.jumpTo(clamped.toDouble());
  }

  TouchDriver({super.tick, super.pointerSink, super.platformName = 'android'});

  @override
  String get name => '$platformName-phone';
  @override
  String get kind => 'phone';
  @override
  double get timeFactor => 2;

  static const _finger = 21;
  int _touch = 0;

  Future<void> _tap(Offset p, {int holdMs = 40, int settleMs = 80}) async {
    final id = ++_touch + 1000;
    _send(PointerAddedEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, position: p, viewId: _view.viewId));
    _send(PointerDownEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, pointer: id, position: p,
        buttons: kPrimaryButton, viewId: _view.viewId));
    await pause(Duration(milliseconds: holdMs));
    _send(PointerUpEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, pointer: id, position: p, viewId: _view.viewId));
    _send(PointerRemovedEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, position: p, viewId: _view.viewId));
    await pause(Duration(milliseconds: settleMs));
  }

  Future<void> _swipe(Offset from, Offset to, {int steps = 10, int stepMs = 16}) async {
    final id = ++_touch + 1000;
    _send(PointerAddedEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, position: from, viewId: _view.viewId));
    _send(PointerDownEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, pointer: id, position: from,
        buttons: kPrimaryButton, viewId: _view.viewId));
    for (var i = 1; i <= steps; i++) {
      final p = Offset.lerp(from, to, i / steps)!;
      _send(PointerMoveEvent(
          timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, pointer: id, position: p,
          delta: (to - from) / steps.toDouble(), buttons: kPrimaryButton, viewId: _view.viewId));
      await pause(Duration(milliseconds: stepMs));
    }
    _send(PointerUpEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, pointer: id, position: to, viewId: _view.viewId));
    _send(PointerRemovedEvent(
        timeStamp: _ts, kind: PointerDeviceKind.touch, device: _finger, position: to, viewId: _view.viewId));
    await pause(const Duration(milliseconds: 120));
  }

  Future<Offset> _prepareTap(Target target) async {
    final f = _find(target);
    if (f.isEmpty) throw StepFail('missing $target');
    // Scroll only when the target is not fully on screen: centring an item
    // that is already visible kept jumping the phone menu list (iOS 2026-11-09).
    final r = _rect(f.first);
    final bounds = _visibleBoundsFor(f.first);
    if (r == null || bounds.intersect(r) != r) await _ensureVisible(f.first);
    // The page may rebuild while it scrolls (a menu still opening): look the
    // target up again instead of reading the element found before the wait.
    final now = _find(target);
    if (now.isEmpty) throw StepFail('missing $target');
    await _waitForScrollToStop(now.first);
    await _waitForStill(target);
    return _centerOf(target);
  }

  @override
  Future<void> activate(Target target) async => _tap(await _prepareTap(target));

  /// A person taps once the target stops sliding (menu panel opening): wait
  /// (max 1 s) until its box is the same on two reads 50 ms apart.
  Future<void> _waitForStill(Target target) async {
    final sw = Stopwatch()..start();
    Rect? last;
    while (sw.elapsedMilliseconds < 1000) {
      final f = _find(target);
      final r = f.isEmpty ? null : _rect(f.first);
      if (r != null && r == last) return;
      last = r;
      await pause(const Duration(milliseconds: 50));
    }
  }

  /// A person taps a list once it has stopped moving: wait (max 1.5 s) until
  /// every scrollable above [target] is still.
  Future<void> _waitForScrollToStop(Element target) async {
    final positions = <ScrollPosition>[];
    target.visitAncestorElements((e) {
      if (e is StatefulElement && e.state is ScrollableState) {
        positions.add((e.state as ScrollableState).position);
      }
      return true;
    });
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < 1500 &&
        positions.any((p) => p.isScrollingNotifier.value)) {
      await pause(const Duration(milliseconds: 50));
    }
  }

  @override
  Future<void> activateAt(Target target, Offset fraction) => _tap(_centerOf(target, fraction));

  @override
  Future<void> activateTwice(Target target) async {
    final p = await _prepareTap(target);
    await _tap(p, holdMs: 20, settleMs: 25);
    await _tap(p, holdMs: 20);
  }

  @override
  Future<void> contextMenu(Target target) async {
    final f = _find(target);
    if (f.isEmpty) throw StepFail('missing $target');
    await _ensureVisible(f.first);
    await _tap(_centerOf(target), holdMs: 750); // long-press
  }

  @override
  Future<void> hover(Target target) async {
    await pause(const Duration(milliseconds: 60)); // no pointer to hover with
  }

  @override
  Future<bool> wake(Target reach) async {
    if (exists(Target.key('composed-player-screen')) && !reachable(reach)) {
      await _tap(Offset(viewport.width / 2, viewport.height / 2)); // a tap shows the controls
      await pause(const Duration(milliseconds: 500));
    }
    return reachable(reach);
  }

  @override
  Future<void> scroll(Dir dir, {int ticks = 5, Target? over}) async {
    final c = over != null && exists(over)
        ? _centerOf(over)
        : Offset(viewport.width * .5, viewport.height * .5);
    final span = viewport.shortestSide * .35;
    final delta = switch (dir) {
      Dir.down => Offset(0, -span),
      Dir.up => Offset(0, span),
      Dir.left => Offset(span, 0),
      Dir.right => Offset(-span, 0),
    };
    for (var i = 0; i < ticks; i++) {
      if (over != null && scrollAtEdge(over, dir)) break;
      await _swipe(c - delta / 2, c + delta / 2);
    }
  }

  @override
  Future<void> dragBy(Target target, Offset fractionDelta) async {
    final f = _find(target);
    if (f.isEmpty) throw StepFail('missing $target');
    final r = _rect(f.first)!;
    await _swipe(r.center, r.center + Offset(r.width * fractionDelta.dx, r.height * fractionDelta.dy));
  }

  /// Pull-to-refresh: a slow swipe down from the upper part of the screen.
  Future<void> pullDown() => _swipe(
      Offset(viewport.width / 2, viewport.height * .25),
      Offset(viewport.width / 2, viewport.height * .7),
      steps: 20, stepMs: 20);

  @override
  Future<void> move(Dir dir, {int times = 1, Duration gap = Duration.zero}) =>
      throw StepNotRun('a phone has no arrow keys');

  @override
  Future<void> select() => throw StepNotRun('a phone has no Select key');

  @override
  Future<void> back() async {
    await _systemBack();
  }

  Future<void> _showControls() async {
    for (var i = 0; i < 3 && !reachable(Target.key('play-pause')); i++) {
      await _tap(Offset(viewport.width / 2, viewport.height / 2)); // a tap shows hidden controls
      await pause(const Duration(milliseconds: 500));
    }
  }

  @override
  Future<void> intent(JourneyIntent i) async {
    _lastIntent = i.name;
    switch (i) {
      case JourneyIntent.playPause:
        await _showControls();
        await activate(Target.key('play-pause'));
      case JourneyIntent.seekBack:
        await _showControls();
        await activate(Target.key('skip-back'));
      case JourneyIntent.seekForward:
        await _showControls();
        await activate(Target.key('skip-forward'));
      case JourneyIntent.refresh:
        await pullDown(); // a phone refreshes with a pull-down
      case JourneyIntent.search:
      case JourneyIntent.searchSlash:
      case JourneyIntent.settings:
      case JourneyIntent.help:
        throw StepNotRun('keyboard shortcut; a phone reaches this through the menu');
      case JourneyIntent.volumeUp:
      case JourneyIntent.volumeDown:
      case JourneyIntent.mute:
        throw StepNotRun('volume is the phone\'s hardware keys, not the app');
      case JourneyIntent.fullscreen:
        throw StepNotRun('the phone player is always full screen (rotation is a separate step)');
      case JourneyIntent.subtitles:
        throw StepNotRun('no C key on a phone; subtitles are chosen in the player panel');
    }
  }

  @override
  Future<void> setViewport(Size size) =>
      throw StepNotRun('the emulator screen cannot be resized by the app');

  @override
  Future<void> resetViewport() async {}
}
