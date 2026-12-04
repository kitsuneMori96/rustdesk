import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';

import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/uu_state.dart';

import './gestures.dart';

class RawKeyFocusScope extends StatelessWidget {
  final FocusNode? focusNode;
  final ValueChanged<bool>? onFocusChange;
  final InputModel inputModel;
  final Widget child;

  RawKeyFocusScope({
    this.focusNode,
    this.onFocusChange,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // https://github.com/flutter/flutter/issues/154053
    final useRawKeyEvents = isLinux && !isWeb;
    // FIXME: On Windows, `AltGr` will generate `Alt` and `Control` key events,
    // while `Alt` and `Control` are separated key events for en-US input method.
    return FocusScope(
        autofocus: true,
        child: Focus(
            autofocus: true,
            canRequestFocus: true,
            focusNode: focusNode,
            onFocusChange: onFocusChange,
            onKey: useRawKeyEvents
                ? (FocusNode data, RawKeyEvent event) =>
                    inputModel.handleRawKeyEvent(event)
                : null,
            onKeyEvent: useRawKeyEvents
                ? null
                : (FocusNode node, KeyEvent event) =>
                    inputModel.handleKeyEvent(event),
            child: child));
  }
}

// For virtual mouse when using the mouse mode on mobile.
// Special hold-drag mode: one finger holds a button (left/right button), another finger pans.
// This flag is to override the scale gesture to a pan gesture.
bool isSpecialHoldDragActive = false;
// Cache the last focal point to calculate deltas in special hold-drag mode.
Offset _lastSpecialHoldDragFocalPoint = Offset.zero;

const double _kTwoFingerIntentScrollAngleDeg = 30;
const double _kTwoFingerIntentZoomAngleDeg = 140;
const double _kTwoFingerIntentMinSamplePx = 8;
const double _kTwoFingerIntentMinSpreadPx = 16;
const int _kTwoFingerIntentMinSamples = 4;
const int _kTwoFingerIntentWarmupUs = 30 * 1000;
const int _kTwoFingerIntentWindowUs = 100 * 1000;
const int _kTwoFingerIntentMaxWindowUs = 160 * 1000;
const int _kTwoFingerIntentSampleGapUs = 8 * 1000;
const double _kScrollSlowSpeed = 300;
const double _kScrollFastSpeed = 800;
const double _kScrollSlowPxPerNotch = 60;
const double _kScrollMidPxPerNotch = 35;
const double _kScrollFastPxPerNotch = 12;
const int _kScrollMaxNotchesPerEvent = 5;
const int _kScrollIdleResetUs = 150 * 1000;

class RawTouchGestureDetectorRegion extends StatefulWidget {
  final Widget child;
  final FFI ffi;
  final bool isCamera;
  late final InputModel inputModel = ffi.inputModel;
  late final FfiModel ffiModel = ffi.ffiModel;

  RawTouchGestureDetectorRegion({
    required this.child,
    required this.ffi,
    this.isCamera = false,
  });

  @override
  State<RawTouchGestureDetectorRegion> createState() =>
      _RawTouchGestureDetectorRegionState();
}

/// touchMode only:
///   LongPress -> right click
///   OneFingerPan -> start/end -> left down start/end
///   onDoubleTapDown -> move to
///   onLongPressDown => move to
///
/// mouseMode only:
///   DoubleFiner -> right click
///   HoldDrag -> left drag
class _RawTouchGestureDetectorRegionState
    extends State<RawTouchGestureDetectorRegion> {
  Offset _cacheLongPressPosition = Offset(0, 0);
  // Timestamp of the last long press event.
  int _cacheLongPressPositionTs = 0;
  double _mouseScrollIntegral = 0; // mouse scroll speed controller
  double _scale = 1;
  bool _twoFingerCanvasChanged = false;
  // 0 = undecided, 1 = scroll, 2 = canvas pan/zoom.
  int _twoFingerMode = 0;
  // Desktop touch: the pinch baseline is not valid until the intent locks
  // (updates before that may only be votes), so the first slop after locking
  // becomes the baseline instead of being sent as a jump.
  bool _twoFingerScalePrimed = false;
  final Map<int, Offset> _intentTouchStart = {};
  final Map<int, Offset> _intentTouchLast = {};
  List<int> _intentPointers = const [];
  int _intentStartUs = 0;
  int _intentLastSampleUs = 0;
  int _intentScrollVotes = 0;
  int _intentZoomVotes = 0;
  Offset? _intentSamplePrev1;
  Offset? _intentSamplePrev2;
  double _intentPendingScrollDy = 0;
  Timer? _intentTimer;
  double _scrollVelocity = 0;
  int _lastScrollUs = 0;

  // Workaround tap down event when two fingers are used to scale(mobile)
  TapDownDetails? _lastTapDownDetails;

  PointerDeviceKind? lastDeviceKind;

  // For touch mode, onDoubleTap
  // `onDoubleTap()` does not provide the position of the tap event.
  Offset _lastPosOfDoubleTapDown = Offset.zero;
  bool _touchModePanStarted = false;
  Offset _doubleFinerTapPosition = Offset.zero;

  // For mouse mode, we need to block the events when the cursor is in a blocked area.
  // So we need to cache the last tap down position.
  Offset? _lastTapDownPositionForMouseMode;
  // Cache global position for onTap (which lacks position info).
  Offset? _lastTapDownGlobalPosition;

  FFI get ffi => widget.ffi;
  FfiModel get ffiModel => widget.ffiModel;
  InputModel get inputModel => widget.inputModel;
  bool get handleTouch => (isDesktop || isWebDesktop) || ffiModel.touchMode;
  SessionID get sessionId => ffi.sessionId;
  bool get canvasLocked => isMobile && ffi.canvasModel.locked;
  bool get _useTwoFingerScroll =>
      !widget.isCamera &&
      !ffi.ffiModel.isPeerAndroid;
  // Desktop touch on a Windows peer: send a real touch contact so a
  // single-finger drag pans content natively instead of holding the left
  // mouse button down.
  bool get _nativeTouchPan =>
      (isDesktop || isWebDesktop) && ffiModel.isPeerWindows;
  bool _nativePanActive = false;
  int get _nowUs => DateTime.now().microsecondsSinceEpoch;

  @override
  void dispose() {
    _intentTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: _onIntentPointerDown,
      onPointerMove: _onIntentPointerMove,
      onPointerUp: _onIntentPointerUp,
      onPointerCancel: _onIntentPointerCancel,
      child: RawGestureDetector(
        child: widget.child,
        gestures: makeGestures(context),
      ),
    );
  }

  bool isNotTouchBasedDevice() {
    return !kTouchBasedDeviceKinds.contains(lastDeviceKind);
  }

  // Mobile, mouse mode.
  // Check if should block the mouse tap event (`_lastTapDownPositionForMouseMode`).
  bool shouldBlockMouseModeEvent() {
    return _lastTapDownPositionForMouseMode != null &&
        ffi.cursorModel.shouldBlock(_lastTapDownPositionForMouseMode!.dx,
            _lastTapDownPositionForMouseMode!.dy);
  }

  onTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    _lastTapDownGlobalPosition = d.globalPosition;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      // Desktop or mobile "Touch mode"
      _lastTapDownDetails = d;
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onTapUp(TapUpDetails d) async {
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    if (inputModel.shouldIgnoreTouchTap(d.globalPosition)) {
      return;
    }
    if (handleTouch) {
      final isMoved =
          await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
      if (isMoved) {
        // If pan already handled 'down', don't send it again.
        if (lastTapDownDetails != null && !_touchModePanStarted) {
          await inputModel.tapDown(MouseButtons.left);
        }
        await inputModel.tapUp(MouseButtons.left);
      }
    }
  }

  onTap() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    final lastPos = _lastTapDownGlobalPosition;
    if (lastPos != null && inputModel.shouldIgnoreTouchTap(lastPos)) {
      return;
    }
    if (!handleTouch) {
      // Cannot use `_lastTapDownDetails` because Flutter calls `onTapUp` before `onTap`, clearing the cached details.
      // Using `_lastTapDownPositionForMouseMode` instead.
      if (shouldBlockMouseModeEvent()) {
        return;
      }
      // Mobile, "Mouse mode"
      await inputModel.tap(MouseButtons.left);
    }
  }

  onDoubleTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onDoubleTap() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffiModel.touchMode && ffi.cursorModel.lastIsBlocked) {
      return;
    }
    if (handleTouch &&
        !ffi.cursorModel.isInRemoteRect(_lastPosOfDoubleTapDown)) {
      return;
    }
    // Check if the position is in a blocked area when using the mouse mode.
    if (!handleTouch) {
      if (shouldBlockMouseModeEvent()) {
        return;
      }
    }
    await inputModel.tap(MouseButtons.left);
    await inputModel.tap(MouseButtons.left);
  }

  onLongPressDown(LongPressDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      _cacheLongPressPosition = d.localPosition;
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      _cacheLongPressPositionTs = DateTime.now().millisecondsSinceEpoch;
      if (ffiModel.isPeerMobile) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        await inputModel.tapDown(MouseButtons.left);
      }
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onLongPressUp() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      await inputModel.tapUp(MouseButtons.left);
    }
  }

  // for mobiles
  onLongPress() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!ffi.ffiModel.isPeerMobile) {
      if (handleTouch) {
        final isMoved = await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        if (!isMoved) {
          return;
        }
      } else {
        if (shouldBlockMouseModeEvent()) {
          return;
        }
      }
      await inputModel.tap(MouseButtons.right);
    } else {
      // It's better to send a message to tell the controlled device that the long press event is triggered.
      // We're now using a `TimerTask` in `InputService.kt` to decide whether to trigger the long press event.
      // It's not accurate and it's better to use the same detection logic in the controlling side.
    }
  }

  onLongPressMoveUpdate(LongPressMoveUpdateDetails d) async {
    if (!ffiModel.isPeerMobile || isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    }
  }

  onDoubleFinerTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    _doubleFinerTapPosition = d.localPosition;
    // ignore for desktop and mobile
  }

  onDoubleFinerTap(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }

    // mobile mouse mode or desktop touch screen
    final isMobileMouseMode = isMobile && !ffiModel.touchMode;
    // We can't use `d.localPosition` here because it's always (0, 0) on desktop.
    final isDesktopInRemoteRect = (isDesktop || isWebDesktop) &&
        ffi.cursorModel.isInRemoteRect(_doubleFinerTapPosition);
    if (isMobileMouseMode || isDesktopInRemoteRect) {
      await inputModel.tap(MouseButtons.right);
    }
  }

  onHoldDragStart(DragStartDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await inputModel.sendMouse('down', MouseButtons.left);
    }
  }

  onHoldDragUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await ffi.cursorModel.updatePan(d.delta, d.localPosition, handleTouch);
    }
  }

  onHoldDragEnd(DragEndDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  onOneFingerPanStart(BuildContext context, DragStartDetails d) async {
    final TapDownDetails? lastTapDownDetails = _lastTapDownDetails;
    _lastTapDownDetails = null;
    lastDeviceKind = d.kind ?? lastDeviceKind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      if (lastTapDownDetails != null) {
        await ffi.cursorModel.move(lastTapDownDetails.localPosition.dx,
            lastTapDownDetails.localPosition.dy);
      }
      if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
        return;
      }
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }

      _touchModePanStarted = true;
      if (isDesktop || isWebDesktop) {
        ffi.cursorModel.trySetRemoteWindowCoords();
      }

      if (_nativeTouchPan) {
        _nativePanActive = true;
        inputModel.handlePointerEvent(
            kPointerEventKindTouch, kMouseEventTypePanStart, d.localPosition);
        return;
      }

      // Workaround for the issue that the first pan event is sent a long time after the start event.
      // If the time interval between the start event and the first pan event is less than 500ms,
      // we consider to use the long press position as the start position.
      //
      // TODO: We should find a better way to send the first pan event as soon as possible.
      if (DateTime.now().millisecondsSinceEpoch - _cacheLongPressPositionTs <
          500) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
      }
      // In relative mouse mode, skip mouse down - only send movement via sendMobileRelativeMouseMove
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('down', MouseButtons.left);
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      final offset = ffi.cursorModel.offset;
      final cursorX = offset.dx;
      final cursorY = offset.dy;
      final visible =
          ffi.cursorModel.getVisibleRect().inflate(1); // extend edges
      final size = MediaQueryData.fromView(View.of(context)).size;
      if (!visible.contains(Offset(cursorX, cursorY))) {
        await ffi.cursorModel.move(size.width / 2, size.height / 2);
      }
    }
  }

  onOneFingerPanUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
      return;
    }
    if (handleTouch && !_touchModePanStarted) {
      return;
    }
    if (_nativePanActive) {
      // PanUpdate carries a remote-space delta, so undo the canvas scale.
      final scale = ffi.canvasModel.scale;
      final k = scale > 0 ? scale : 1.0;
      inputModel.handlePointerEvent(kPointerEventKindTouch,
          kMouseEventTypePanUpdate, Offset(d.delta.dx / k, d.delta.dy / k));
      return;
    }
    // In relative mouse mode, send delta directly without position tracking.
    if (inputModel.relativeMouseMode.value) {
      await inputModel.sendMobileRelativeMouseMove(d.delta.dx, d.delta.dy);
    } else {
      await ffi.cursorModel.updatePan(d.delta, d.localPosition, handleTouch);
    }
  }

  onOneFingerPanEnd(DragEndDetails d) async {
    _touchModePanStarted = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isDesktop || isWebDesktop) {
      ffi.cursorModel.clearRemoteWindowCoords();
    }
    if (handleTouch) {
      if (_nativePanActive) {
        _nativePanActive = false;
        inputModel.handlePointerEvent(kPointerEventKindTouch,
            kMouseEventTypePanEnd, d.localPosition);
        return;
      }
      // In relative mouse mode, skip mouse up - matches the skipped mouse down in onOneFingerPanStart
      if (!inputModel.relativeMouseMode.value) {
        await inputModel.sendMouse('up', MouseButtons.left);
      }
    }
  }

  // Reset `_touchModePanStarted` if the one-finger pan gesture is cancelled
  // or rejected by the gesture arena. Without this, the flag can remain
  // stuck in the "started" state and cause issues such as the Magic Mouse
  // double-click problem on iPad with magic mouse.
  onOneFingerPanCancel() {
    _touchModePanStarted = false;
    if (_nativePanActive) {
      _nativePanActive = false;
      bind.sessionSendPointer(
          sessionId: sessionId,
          msg: json.encode(PointerEventToRust(
                  kPointerEventKindTouch, kMouseEventTypePanEnd, {'x': 0, 'y': 0})
              .toJson()));
    }
  }

  void _onIntentPointerDown(PointerDownEvent event) {
    if (!_useTwoFingerScroll ||
        !kTouchBasedDeviceKinds.contains(event.kind)) {
      return;
    }
    lastDeviceKind = event.kind;
    _intentTouchStart[event.pointer] = event.localPosition;
    _intentTouchLast[event.pointer] = event.localPosition;
    if (_intentTouchStart.length > 2) {
      _cancelTwoFingerIntent();
      return;
    }
    if (_intentTouchStart.length == 2) {
      _startTwoFingerIntent();
    }
  }

  void _onIntentPointerMove(PointerMoveEvent event) {
    if (!_intentTouchStart.containsKey(event.pointer)) return;
    _intentTouchLast[event.pointer] = event.localPosition;
    if (_twoFingerMode != 0 || _intentPointers.length != 2) return;
    _sampleTwoFingerIntent();
  }

  void _onIntentPointerUp(PointerUpEvent event) {
    _removeIntentPointer(event.pointer);
  }

  void _onIntentPointerCancel(PointerCancelEvent event) {
    _removeIntentPointer(event.pointer);
  }

  void _removeIntentPointer(int pointer) {
    if (!_intentTouchStart.containsKey(pointer)) return;
    _intentTouchStart.remove(pointer);
    _intentTouchLast.remove(pointer);
    if (_intentTouchStart.length < 2 || _intentPointers.contains(pointer)) {
      _cancelTwoFingerIntent();
    }
  }

  void _startTwoFingerIntent() {
    _intentTimer?.cancel();
    _intentPointers =
        _intentTouchStart.keys.take(2).toList(growable: false);
    _intentStartUs = _nowUs;
    _intentLastSampleUs = _intentStartUs;
    _intentScrollVotes = 0;
    _intentZoomVotes = 0;
    _intentSamplePrev1 = _intentTouchLast[_intentPointers[0]];
    _intentSamplePrev2 = _intentTouchLast[_intentPointers[1]];
    _intentPendingScrollDy = 0;
    _twoFingerMode = 0;
    _twoFingerScalePrimed = false;
    _mouseScrollIntegral = 0;
    _scrollVelocity = 0;
    _lastScrollUs = 0;
    _intentTimer = Timer(
      const Duration(microseconds: _kTwoFingerIntentWindowUs),
      _onIntentWindowEnd,
    );
  }

  void _sampleTwoFingerIntent() {
    final nowUs = _nowUs;
    final elapsedUs = nowUs - _intentStartUs;
    if (elapsedUs < _kTwoFingerIntentWarmupUs) return;
    if (elapsedUs >= _kTwoFingerIntentMaxWindowUs) {
      _finishTwoFingerIntent();
      return;
    }
    if (nowUs - _intentLastSampleUs < _kTwoFingerIntentSampleGapUs) return;
    final start1 = _intentTouchStart[_intentPointers[0]];
    final start2 = _intentTouchStart[_intentPointers[1]];
    final last1 = _intentTouchLast[_intentPointers[0]];
    final last2 = _intentTouchLast[_intentPointers[1]];
    final prev1 = _intentSamplePrev1;
    final prev2 = _intentSamplePrev2;
    if (start1 == null ||
        start2 == null ||
        last1 == null ||
        last2 == null ||
        prev1 == null ||
        prev2 == null) {
      return;
    }
    // Only advance the sample clock and the reference point when this
    // sample is actually counted. Pointer events arrive faster than the
    // fingers move between ticks (a pinch moves <8px per 8ms tick), so
    // consuming the slot on every tick would starve the vote loop and
    // never lock pinch.
    if ((last1 - prev1).distance < _kTwoFingerIntentMinSamplePx ||
        (last2 - prev2).distance < _kTwoFingerIntentMinSamplePx) {
      return;
    }
    _intentLastSampleUs = nowUs;
    _intentSamplePrev1 = last1;
    _intentSamplePrev2 = last2;
    final v1 = last1 - start1;
    final v2 = last2 - start2;
    if (v1.distance < _kTwoFingerIntentMinSamplePx ||
        v2.distance < _kTwoFingerIntentMinSamplePx) {
      return;
    }
    final dot = v1.dx * v2.dx + v1.dy * v2.dy;
    final cos = (dot / (v1.distance * v2.distance)).clamp(-1.0, 1.0);
    final angle = acos(cos) * 180 / pi;
    final spreadDelta =
        ((last1 - last2).distance - (start1 - start2).distance).abs();
    // Zoom needs BOTH diverging movement and an actual spread change; a
    // two-finger swipe keeps the fingers roughly parallel (angle stays small)
    // even when they drift apart, so requiring the AND stops it being
    // misread as a pinch. Anything near-parallel votes scroll.
    if (angle > _kTwoFingerIntentZoomAngleDeg &&
        spreadDelta >= _kTwoFingerIntentMinSpreadPx) {
      _intentZoomVotes++;
    } else if (angle < _kTwoFingerIntentScrollAngleDeg) {
      _intentScrollVotes++;
    }
    if (_intentZoomVotes >= _kTwoFingerIntentMinSamples) {
      _lockTwoFingerMode(uuState.active.pinchZoom ? 2 : 1);
    } else if (_intentScrollVotes >= _kTwoFingerIntentMinSamples) {
      _lockTwoFingerMode(1);
    }
  }

  void _onIntentWindowEnd() {
    if (_twoFingerMode != 0 || _intentPointers.length != 2) return;
    final elapsedUs = _nowUs - _intentStartUs;
    if (elapsedUs < _kTwoFingerIntentMaxWindowUs) {
      _intentTimer = Timer(
        Duration(microseconds: _kTwoFingerIntentMaxWindowUs - elapsedUs),
        _onIntentWindowEnd,
      );
      return;
    }
    _finishTwoFingerIntent();
  }

  void _finishTwoFingerIntent() {
    if (_twoFingerMode != 0) return;
    final zoom = uuState.active.pinchZoom &&
        _intentZoomVotes >= 2 &&
        _intentZoomVotes > _intentScrollVotes;
    _lockTwoFingerMode(zoom ? 2 : 1);
  }

  void _lockTwoFingerMode(int mode) {
    if (_twoFingerMode != 0) return;
    _twoFingerMode = mode;
    if (mode == 2) _intentPendingScrollDy = 0;
    _twoFingerScalePrimed = false;
    _intentTimer?.cancel();
    _intentTimer = null;
  }

  void _cancelTwoFingerIntent() {
    _intentTimer?.cancel();
    _intentTimer = null;
    _intentPointers = const [];
    _intentStartUs = 0;
    _intentLastSampleUs = 0;
    _intentScrollVotes = 0;
    _intentZoomVotes = 0;
    _intentSamplePrev1 = null;
    _intentSamplePrev2 = null;
    _intentPendingScrollDy = 0;
    _twoFingerMode = 0;
    _twoFingerScalePrimed = false;
    _mouseScrollIntegral = 0;
    _scrollVelocity = 0;
    _lastScrollUs = 0;
  }

  void _addScrollDelta(double dy, {double? speedOverride}) {
    final nowUs = _nowUs;
    if (speedOverride != null) {
      _scrollVelocity = speedOverride;
      _lastScrollUs = nowUs;
    } else if (_lastScrollUs == 0) {
      _lastScrollUs = nowUs;
    } else {
      final dtUs = nowUs - _lastScrollUs;
      _lastScrollUs = nowUs;
      if (dtUs >= _kScrollIdleResetUs) {
        _scrollVelocity = 0;
      } else if (dtUs > 0) {
        final speed = dy / (dtUs / 1000000);
        _scrollVelocity = 0.7 * _scrollVelocity + 0.3 * speed;
      }
    }
    final speed = _scrollVelocity.abs();
    final double pxPerNotch;
    if (speed < _kScrollSlowSpeed) {
      pxPerNotch = _kScrollSlowPxPerNotch;
    } else if (speed > _kScrollFastSpeed) {
      pxPerNotch = _kScrollFastPxPerNotch;
    } else {
      final t = (speed - _kScrollSlowSpeed) /
          (_kScrollFastSpeed - _kScrollSlowSpeed);
      pxPerNotch = _kScrollSlowPxPerNotch +
          t * (_kScrollMidPxPerNotch - _kScrollSlowPxPerNotch);
    }
    final sensitivity =
        uuState.active.scrollSensitivity.clamp(0.5, 3.0).toDouble();
    _mouseScrollIntegral += dy * sensitivity / pxPerNotch;
    final notches = _mouseScrollIntegral.truncate();
    if (notches == 0) return;
    final clamped = notches.clamp(-_kScrollMaxNotchesPerEvent, _kScrollMaxNotchesPerEvent).toInt();
    final step = clamped.sign;
    for (var i = 0; i < clamped.abs(); i++) {
      inputModel.scroll(step);
    }
    _mouseScrollIntegral -= clamped;
  }

  // scale + pan event
  onTwoFingerScaleStart(ScaleStartDetails d) {
    _lastTapDownDetails = null;
    _twoFingerCanvasChanged = false;
    _twoFingerScalePrimed = false;
    _mouseScrollIntegral = 0;
    _scrollVelocity = 0;
    _lastScrollUs = 0;
    _intentPendingScrollDy = 0;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isSpecialHoldDragActive) {
      // Initialize the last focal point to calculate deltas manually.
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
    }
  }

  onTwoFingerScaleUpdate(ScaleUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }

    // If in special drag mode, perform a pan instead of a scale.
    if (isSpecialHoldDragActive) {
      // Calculate delta manually to avoid the jumpy behavior.
      final delta = d.focalPoint - _lastSpecialHoldDragFocalPoint;
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
      await ffi.cursorModel.updatePan(delta * 2.0, d.focalPoint, handleTouch);
      return;
    }

    // Two-finger vertical swipe scrolls the remote side; pinch zooms and
    // horizontal moves pan the canvas. Three fingers are left to the OS.
    if (_useTwoFingerScroll) {
      // The pointer listener locks the intent before any canvas movement.
      if (_twoFingerMode == 0) {
        _intentPendingScrollDy += d.focalPointDelta.dy;
        return;
      }
      if (_twoFingerMode == 1) {
        final pending = _intentPendingScrollDy;
        _intentPendingScrollDy = 0;
        final dy = pending + d.focalPointDelta.dy;
        final dtUs = _nowUs - _intentStartUs;
        final speed =
            pending != 0 && dtUs > 0 ? dy / (dtUs / 1000000) : null;
        _addScrollDelta(dy, speedOverride: speed);
        return;
      }
      _intentPendingScrollDy = 0;
      if (!uuState.active.pinchZoom) return;
    }

    if (canvasLocked) return;

    if ((isDesktop || isWebDesktop)) {
      if (!_twoFingerScalePrimed) {
        _twoFingerScalePrimed = true;
        _scale = d.scale;
        return;
      }
      final scale = ((d.scale - _scale) * 1000).toInt();
      _scale = d.scale;

      if (scale != 0) {
        if (widget.isCamera) return;
        await bind.sessionSendPointer(
            sessionId: sessionId,
            msg: json.encode(
                PointerEventToRust(kPointerEventKindTouch, 'scale', scale)
                    .toJson()));
      }
    } else {
      // mobile
      ffi.canvasModel.updateScale(d.scale / _scale, d.focalPoint);
      _scale = d.scale;
      if (d.focalPointDelta.dx.abs() > d.focalPointDelta.dy.abs()) {
        ffi.canvasModel.panX(d.focalPointDelta.dx);
      } else {
        ffi.canvasModel.panY(d.focalPointDelta.dy);
      }
      _twoFingerCanvasChanged = true;
    }
  }

  onTwoFingerScaleEnd(ScaleEndDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if ((isDesktop || isWebDesktop)) {
      if (widget.isCamera) return;
      if (_useTwoFingerScroll && _twoFingerMode != 2) {
        // Scroll gesture (or one that ended before locking): it never sent a
        // touch-scale start, so there is no scale to end on the remote.
        if (_twoFingerMode == 1 && _intentPendingScrollDy != 0) {
          _addScrollDelta(_intentPendingScrollDy);
          _intentPendingScrollDy = 0;
        }
        return;
      }
      await bind.sessionSendPointer(
          sessionId: sessionId,
          msg: json.encode(
              PointerEventToRust(kPointerEventKindTouch, 'scale', 0).toJson()));
    } else {
      // mobile
      _scale = 1;
      if (_twoFingerMode == 1 && _intentPendingScrollDy != 0) {
        final dtUs = _nowUs - _intentStartUs;
        final speed = dtUs > 0
            ? _intentPendingScrollDy / (dtUs / 1000000)
            : null;
        _addScrollDelta(_intentPendingScrollDy, speedOverride: speed);
      }
      _cancelTwoFingerIntent();
      if (_twoFingerCanvasChanged) {
        _twoFingerCanvasChanged = false;
        if (uuState.active.snapZoom) ffi.canvasModel.snapCanvas();
      }
      // No idea why we need to set the view style to "" here.
      // bind.sessionSetViewStyle(sessionId: sessionId, value: "");
    }
    if (!isSpecialHoldDragActive) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  get onHoldDragCancel => null;

  makeGestures(BuildContext context) {
    return <Type, GestureRecognizerFactory>{
      // Official
      TapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(), (instance) {
        instance
          ..onTapDown = onTapDown
          ..onTapUp = onTapUp
          ..onTap = onTap;
      }),
      DoubleTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleTapGestureRecognizer>(
              () => DoubleTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleTapDown = onDoubleTapDown
          ..onDoubleTap = onDoubleTap;
      }),
      LongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(), (instance) {
        instance
          ..onLongPressDown = onLongPressDown
          ..onLongPressUp = onLongPressUp
          ..onLongPress = onLongPress
          ..onLongPressMoveUpdate = onLongPressMoveUpdate;
      }),
      // Customized
      HoldTapMoveGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<HoldTapMoveGestureRecognizer>(
              () => HoldTapMoveGestureRecognizer(),
              (instance) => instance
                ..onHoldDragStart = onHoldDragStart
                ..onHoldDragUpdate = onHoldDragUpdate
                ..onHoldDragCancel = onHoldDragCancel
                ..onHoldDragEnd = onHoldDragEnd),
      DoubleFinerTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleFinerTapGestureRecognizer>(
              () => DoubleFinerTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleFinerTap = onDoubleFinerTap
          ..onDoubleFinerTapDown = onDoubleFinerTapDown;
      }),
      CustomTouchGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<CustomTouchGestureRecognizer>(
              () => CustomTouchGestureRecognizer(), (instance) {
        instance.onOneFingerPanStart =
            (DragStartDetails d) => onOneFingerPanStart(context, d);
        instance
          ..onOneFingerPanUpdate = onOneFingerPanUpdate
          ..onOneFingerPanEnd = onOneFingerPanEnd
          ..onOneFingerPanCancel = onOneFingerPanCancel
          ..onTwoFingerScaleStart = onTwoFingerScaleStart
          ..onTwoFingerScaleUpdate = onTwoFingerScaleUpdate
          ..onTwoFingerScaleEnd = onTwoFingerScaleEnd;
      }),
    };
  }
}

class RawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final MouseCursor? cursor;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  RawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.cursor,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: inputModel.onPointHoverImage,
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
        inputModel.onPointDownImage(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
        inputModel.onPointUpImage(evt);
      },
      onPointerMove: inputModel.onPointMoveImage,
      onPointerSignal: inputModel.onPointerSignalImage,
      onPointerPanZoomStart: inputModel.onPointerPanZoomStart,
      onPointerPanZoomUpdate: inputModel.onPointerPanZoomUpdate,
      onPointerPanZoomEnd: inputModel.onPointerPanZoomEnd,
      child: MouseRegion(
        cursor: inputModel.isViewOnly
            ? MouseCursor.defer
            : (cursor ?? MouseCursor.defer),
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}

class CameraRawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  CameraRawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (evt) {
        final offset = evt.position;
        double x = offset.dx;
        double y = max(0.0, offset.dy);
        inputModel.handlePointerDevicePos(
            kPointerEventKindMouse, x, y, true, kMouseEventTypeDefault);
      },
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
      },
      child: MouseRegion(
        cursor: MouseCursor.defer,
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}
