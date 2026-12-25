// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:plugin_api/plugin_api.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../../domain/desktop/desktop_input_encoder.dart';

/// 画布视口缩放与平移控制器（支持双指缩放与一键复位）。
class DesktopViewportController extends ChangeNotifier {
  double _scale = 1.0;
  Offset _pan = Offset.zero;

  double get scale => _scale;
  Offset get pan => _pan;
  bool get isZoomed => (_scale - 1.0).abs() > 0.01 || _pan.distance > 0.5;

  void updateTransform({required double scale, required Offset pan}) {
    final nextScale = scale.clamp(1.0, 4.0);
    final nextPan = nextScale <= 1.001 ? Offset.zero : pan;
    if ((_scale - nextScale).abs() < 0.0005 &&
        (_pan - nextPan).distance < 0.2) {
      return;
    }
    _scale = nextScale;
    _pan = nextPan;
    notifyListeners();
  }

  void reset() {
    if (!isZoomed) return;
    _scale = 1.0;
    _pan = Offset.zero;
    notifyListeners();
  }
}

/// 计算远端桌面 `(remoteWidth × remoteHeight)` 在本地画布 `viewportSize` 内等比居中的承载矩形。
Rect computeAspectFitRect({
  required Size viewportSize,
  required int remoteWidth,
  required int remoteHeight,
}) {
  if (viewportSize.width <= 0 ||
      viewportSize.height <= 0 ||
      remoteWidth <= 0 ||
      remoteHeight <= 0) {
    return Offset.zero & viewportSize;
  }
  final scale = math.min(
    viewportSize.width / remoteWidth,
    viewportSize.height / remoteHeight,
  );
  final fitW = remoteWidth * scale;
  final fitH = remoteHeight * scale;
  final left = (viewportSize.width - fitW) / 2.0;
  final top = (viewportSize.height - fitH) / 2.0;
  return Rect.fromLTWH(left, top, fitW, fitH);
}

/// 直点触控 / 虚拟触控板双模式手势交互层（ADR-16 §2.5.2 & §6 RDESK-4）。
///
/// - [DesktopPointerMode.directTouch]：
///   - 单指轻点：映射至远端绝对坐标并发出左键按下+抬起；
///   - 单指长按静止：在当前坐标发出右键按下+抬起；
///   - 单指拖拽：发出左键按下 -> 连续移动 -> 左键抬起；
///   - 双指捏合/拖拽：本地画布缩放与平移（`1.0x..4.0x`），绝不误触发远端点击；
/// - [DesktopPointerMode.trackpadRelative]：
///   - 在画布上叠加渲染高对比度本地虚拟光标；
///   - 单指滑动：按灵敏度发送相对位移 `trackpadRelative` 并同步本地光标位置；
///   - 单指轻点：左键点击；双指轻点：右键点击；双指纵向滑动：滚轮滚动；
///   - 单指长按后滑动：左键拖拽移动。
class DesktopGestureLayer extends StatefulWidget {
  const DesktopGestureLayer({
    super.key,
    required this.mode,
    required this.remoteWidth,
    required this.remoteHeight,
    required this.interactive,
    required this.viewportController,
    required this.onEmitFrames,
    required this.onCanvasTapFocus,
    required this.child,
    this.trackpadSensitivity = 1.45,
  });

  final DesktopPointerMode mode;
  final int remoteWidth;
  final int remoteHeight;
  final bool interactive;
  final DesktopViewportController viewportController;
  final void Function(List<DesktopControlFrame> frames) onEmitFrames;
  final VoidCallback onCanvasTapFocus;
  final Widget child;
  final double trackpadSensitivity;

  @override
  State<DesktopGestureLayer> createState() => _DesktopGestureLayerState();
}

class _DesktopGestureLayerState extends State<DesktopGestureLayer> {
  static const _tapMaxDuration = Duration(milliseconds: 260);
  static const _longPressDuration = Duration(milliseconds: 460);
  static const _twoFingerTapMaxDuration = Duration(milliseconds: 300);

  late double _cursorX;
  late double _cursorY;
  bool _cursorPressed = false;

  final Map<int, Offset> _activePointers = <int, Offset>{};
  int? _primaryPointer;
  Offset? _primaryOrigin;
  Offset? _primaryLast;
  DateTime? _primaryDownAt;
  bool _primaryMoved = false;
  bool _draggingLeftButton = false;
  bool _longPressFired = false;
  Timer? _longPressTimer;

  // 双指手势状态（直点模式下为捏合缩放；触控板模式下为双指轻点右键 / 双指滚轮）
  bool _multiTouchSession = false;
  int _maxConcurrentPointers = 0;
  DateTime? _twoFingerStartAt;
  bool _twoFingerMoved = false;
  double? _pinchBaseScale;
  Offset? _pinchBasePan;
  Offset? _pinchStartFocal;
  double? _pinchStartSpan;
  double? _lastTwoFingerAvgY;

  @override
  void initState() {
    super.initState();
    _cursorX = (widget.remoteWidth / 2.0).clamp(0.0, _maxRemoteX);
    _cursorY = (widget.remoteHeight / 2.0).clamp(0.0, _maxRemoteY);
    widget.viewportController.addListener(_onViewportChanged);
  }

  @override
  void didUpdateWidget(covariant DesktopGestureLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(
      oldWidget.viewportController,
      widget.viewportController,
    )) {
      oldWidget.viewportController.removeListener(_onViewportChanged);
      widget.viewportController.addListener(_onViewportChanged);
    }
    if (oldWidget.remoteWidth != widget.remoteWidth ||
        oldWidget.remoteHeight != widget.remoteHeight) {
      _cursorX = _cursorX.clamp(0.0, _maxRemoteX);
      _cursorY = _cursorY.clamp(0.0, _maxRemoteY);
    }
    if (oldWidget.mode != widget.mode || !widget.interactive) {
      _cancelActiveGesture(releaseRemoteButtons: oldWidget.interactive);
    }
  }

  @override
  void dispose() {
    _longPressTimer?.cancel();
    widget.viewportController.removeListener(_onViewportChanged);
    super.dispose();
  }

  double get _maxRemoteX => math.max(0.0, widget.remoteWidth - 1.0);
  double get _maxRemoteY => math.max(0.0, widget.remoteHeight - 1.0);

  void _onViewportChanged() {
    if (mounted) setState(() {});
  }

  Offset _clampPan(Offset rawPan, Size viewportSize, double scale) {
    if (scale <= 1.001) return Offset.zero;
    final maxDx = (viewportSize.width * (scale - 1.0)) / 2.0;
    final maxDy = (viewportSize.height * (scale - 1.0)) / 2.0;
    return Offset(
      rawPan.dx.clamp(-maxDx, maxDx),
      rawPan.dy.clamp(-maxDy, maxDy),
    );
  }

  /// 将控件本地触控点反变换为远端桌面逻辑像素绝对坐标 `(0..remoteW-1, 0..remoteH-1)`。
  Offset _localToRemote(Offset localPos, Size viewportSize) {
    final center = Offset(viewportSize.width / 2.0, viewportSize.height / 2.0);
    final scale = widget.viewportController.scale;
    final pan = widget.viewportController.pan;
    final unscaled = (localPos - center - pan) / scale + center;
    final fit = computeAspectFitRect(
      viewportSize: viewportSize,
      remoteWidth: widget.remoteWidth,
      remoteHeight: widget.remoteHeight,
    );
    if (fit.width <= 0 || fit.height <= 0) return Offset.zero;
    final rx =
        ((unscaled.dx - fit.left) / fit.width) * widget.remoteWidth.toDouble();
    final ry =
        ((unscaled.dy - fit.top) / fit.height) * widget.remoteHeight.toDouble();
    return Offset(rx.clamp(0.0, _maxRemoteX), ry.clamp(0.0, _maxRemoteY));
  }

  /// 将远端桌面逻辑像素坐标正变换为当前缩放画布上的本地绘制坐标（供虚拟光标浮层使用）。
  Offset _remoteToLocal(double remoteX, double remoteY, Size viewportSize) {
    final fit = computeAspectFitRect(
      viewportSize: viewportSize,
      remoteWidth: widget.remoteWidth,
      remoteHeight: widget.remoteHeight,
    );
    final base = Offset(
      fit.left +
          (widget.remoteWidth <= 0
              ? 0
              : (remoteX / widget.remoteWidth) * fit.width),
      fit.top +
          (widget.remoteHeight <= 0
              ? 0
              : (remoteY / widget.remoteHeight) * fit.height),
    );
    final center = Offset(viewportSize.width / 2.0, viewportSize.height / 2.0);
    final scale = widget.viewportController.scale;
    final pan = widget.viewportController.pan;
    return (base - center) * scale + center + pan;
  }

  void _handlePointerDown(PointerDownEvent event, Size viewportSize) {
    widget.onCanvasTapFocus();
    if (!widget.interactive) return;

    // 物理鼠标直接按按键掩码精确透传
    if (event.kind == PointerDeviceKind.mouse) {
      final remote = _localToRemote(event.localPosition, viewportSize);
      setState(() {
        _cursorX = remote.dx;
        _cursorY = remote.dy;
      });
      final btn = _mouseButtonsToDesktopMask(event.buttons);
      widget.onEmitFrames([
        encodePointerFrame(
          mode: DesktopPointerMode.directTouch,
          action: DesktopPointerAction.down,
          buttons: btn == 0 ? desktopButtonLeft : btn,
          x: remote.dx,
          y: remote.dy,
        ),
      ]);
      return;
    }

    _activePointers[event.pointer] = event.localPosition;
    if (_activePointers.length > _maxConcurrentPointers) {
      _maxConcurrentPointers = _activePointers.length;
    }

    if (_activePointers.length == 1) {
      _multiTouchSession = false;
      _primaryPointer = event.pointer;
      _primaryOrigin = event.localPosition;
      _primaryLast = event.localPosition;
      _primaryDownAt = DateTime.now();
      _primaryMoved = false;
      _draggingLeftButton = false;
      _longPressFired = false;
      _scheduleLongPress(viewportSize);
      return;
    }

    // 第二根手指落下：立即取消单指长按与未决点击，转入双指手势
    _longPressTimer?.cancel();
    _longPressTimer = null;
    if (_draggingLeftButton) {
      _releaseLeftDrag(viewportSize);
    }
    _multiTouchSession = true;
    if (_activePointers.length == 2) {
      _twoFingerStartAt = DateTime.now();
      _twoFingerMoved = false;
      final pts = _activePointers.values.toList(growable: false);
      _pinchBaseScale = widget.viewportController.scale;
      _pinchBasePan = widget.viewportController.pan;
      _pinchStartFocal = (pts[0] + pts[1]) / 2.0;
      _pinchStartSpan = (pts[0] - pts[1]).distance;
      _lastTwoFingerAvgY = _pinchStartFocal!.dy;
    }
  }

  void _handlePointerMove(PointerMoveEvent event, Size viewportSize) {
    if (!widget.interactive) return;

    if (event.kind == PointerDeviceKind.mouse) {
      final remote = _localToRemote(event.localPosition, viewportSize);
      setState(() {
        _cursorX = remote.dx;
        _cursorY = remote.dy;
      });
      widget.onEmitFrames([
        encodePointerFrame(
          mode: DesktopPointerMode.directTouch,
          action: DesktopPointerAction.move,
          buttons: _mouseButtonsToDesktopMask(event.buttons),
          x: remote.dx,
          y: remote.dy,
        ),
      ]);
      return;
    }

    if (!_activePointers.containsKey(event.pointer)) return;
    _activePointers[event.pointer] = event.localPosition;

    if (_activePointers.length >= 2) {
      final pts = _activePointers.values.toList(growable: false);
      final focal = (pts[0] + pts[1]) / 2.0;
      final span = (pts[0] - pts[1]).distance;
      final startFocal = _pinchStartFocal ?? focal;
      if ((focal - startFocal).distance > kTouchSlop ||
          ((_pinchStartSpan ?? span) - span).abs() > kTouchSlop) {
        _twoFingerMoved = true;
      }

      if (widget.mode == DesktopPointerMode.directTouch) {
        // 直点模式双指：缩放与平移本地画布视口
        final baseScale = _pinchBaseScale ?? 1.0;
        final startSpan = _pinchStartSpan ?? 0.0;
        final ratio = startSpan > 12.0 ? (span / startSpan) : 1.0;
        final nextScale = (baseScale * ratio).clamp(1.0, 4.0);
        final rawPan = (_pinchBasePan ?? Offset.zero) + (focal - startFocal);
        widget.viewportController.updateTransform(
          scale: nextScale,
          pan: _clampPan(rawPan, viewportSize, nextScale),
        );
      } else {
        // 虚拟触控板模式双指纵向滑动：发送鼠标滚轮帧
        final prevY = _lastTwoFingerAvgY ?? focal.dy;
        final dy = focal.dy - prevY;
        if (dy.abs() >= 2.0) {
          _lastTwoFingerAvgY = focal.dy;
          widget.onEmitFrames([
            encodePointerFrame(
              mode: DesktopPointerMode.trackpadRelative,
              action: DesktopPointerAction.wheel,
              x: _cursorX,
              y: _cursorY,
              wheelDelta: dy * 3.0,
            ),
          ]);
        }
      }
      return;
    }

    if (_multiTouchSession || event.pointer != _primaryPointer) return;
    final origin = _primaryOrigin;
    final last = _primaryLast;
    if (origin == null || last == null) return;

    final deltaFromOrigin = (event.localPosition - origin).distance;
    if (!_primaryMoved && deltaFromOrigin > kTouchSlop) {
      _primaryMoved = true;
      _longPressTimer?.cancel();
      _longPressTimer = null;
      if (widget.mode == DesktopPointerMode.directTouch && !_longPressFired) {
        // 直点模式开始单指拖动 -> 在起点按下左键开启拖拽
        final startRemote = _localToRemote(origin, viewportSize);
        _draggingLeftButton = true;
        widget.onEmitFrames([
          encodePointerFrame(
            mode: DesktopPointerMode.directTouch,
            action: DesktopPointerAction.down,
            buttons: desktopButtonLeft,
            x: startRemote.dx,
            y: startRemote.dy,
          ),
        ]);
      }
    }

    if (!_primaryMoved) return;
    final stepDelta = event.localPosition - last;
    _primaryLast = event.localPosition;

    if (widget.mode == DesktopPointerMode.directTouch) {
      if (_draggingLeftButton) {
        final remote = _localToRemote(event.localPosition, viewportSize);
        widget.onEmitFrames([
          encodePointerFrame(
            mode: DesktopPointerMode.directTouch,
            action: DesktopPointerAction.move,
            buttons: desktopButtonLeft,
            x: remote.dx,
            y: remote.dy,
          ),
        ]);
      }
    } else {
      // 相对触控板模式：按远端与视口比例和灵敏度换算相对像素增量
      final fit = computeAspectFitRect(
        viewportSize: viewportSize,
        remoteWidth: widget.remoteWidth,
        remoteHeight: widget.remoteHeight,
      );
      final ratioX = fit.width > 0 ? widget.remoteWidth / fit.width : 1.0;
      final ratioY = fit.height > 0 ? widget.remoteHeight / fit.height : 1.0;
      final zoom = widget.viewportController.scale;
      final dx = (stepDelta.dx * ratioX / zoom) * widget.trackpadSensitivity;
      final dy = (stepDelta.dy * ratioY / zoom) * widget.trackpadSensitivity;
      if (dx.abs() < 0.05 && dy.abs() < 0.05) return;

      setState(() {
        _cursorX = (_cursorX + dx).clamp(0.0, _maxRemoteX);
        _cursorY = (_cursorY + dy).clamp(0.0, _maxRemoteY);
      });
      final activeButtons = _draggingLeftButton ? desktopButtonLeft : 0;
      widget.onEmitFrames([
        encodePointerFrame(
          mode: DesktopPointerMode.trackpadRelative,
          action: DesktopPointerAction.move,
          buttons: activeButtons,
          x: dx,
          y: dy,
        ),
      ]);
    }
  }

  void _handlePointerUp(PointerUpEvent event, Size viewportSize) {
    if (!widget.interactive) {
      _activePointers.remove(event.pointer);
      return;
    }

    if (event.kind == PointerDeviceKind.mouse) {
      final remote = _localToRemote(event.localPosition, viewportSize);
      widget.onEmitFrames([
        encodePointerFrame(
          mode: DesktopPointerMode.directTouch,
          action: DesktopPointerAction.up,
          buttons: 0,
          x: remote.dx,
          y: remote.dy,
        ),
      ]);
      return;
    }

    _activePointers.remove(event.pointer);
    _longPressTimer?.cancel();
    _longPressTimer = null;

    if (_multiTouchSession) {
      if (_activePointers.isEmpty) {
        // 触控板模式下双指轻点 -> 右键点击
        final start = _twoFingerStartAt;
        if (widget.mode == DesktopPointerMode.trackpadRelative &&
            _maxConcurrentPointers == 2 &&
            !_twoFingerMoved &&
            start != null &&
            DateTime.now().difference(start) <= _twoFingerTapMaxDuration) {
          _emitTrackpadClick(desktopButtonRight);
        }
        _resetTouchTracking();
      }
      return;
    }

    if (event.pointer == _primaryPointer) {
      if (_draggingLeftButton) {
        _releaseLeftDrag(viewportSize, finalLocalPos: event.localPosition);
      } else if (!_primaryMoved && !_longPressFired) {
        final downAt = _primaryDownAt;
        if (downAt != null &&
            DateTime.now().difference(downAt) <= _tapMaxDuration) {
          if (widget.mode == DesktopPointerMode.directTouch) {
            final remote = _localToRemote(event.localPosition, viewportSize);
            setState(() {
              _cursorX = remote.dx;
              _cursorY = remote.dy;
            });
            widget.onEmitFrames([
              encodePointerFrame(
                mode: DesktopPointerMode.directTouch,
                action: DesktopPointerAction.move,
                x: remote.dx,
                y: remote.dy,
              ),
              encodePointerFrame(
                mode: DesktopPointerMode.directTouch,
                action: DesktopPointerAction.down,
                buttons: desktopButtonLeft,
                x: remote.dx,
                y: remote.dy,
              ),
              encodePointerFrame(
                mode: DesktopPointerMode.directTouch,
                action: DesktopPointerAction.up,
                buttons: 0,
                x: remote.dx,
                y: remote.dy,
              ),
            ]);
          } else {
            _emitTrackpadClick(desktopButtonLeft);
          }
        }
      }
      if (_activePointers.isEmpty) {
        _resetTouchTracking();
      }
    }
  }

  void _handlePointerCancel(PointerCancelEvent event, Size viewportSize) {
    _activePointers.remove(event.pointer);
    if (_activePointers.isEmpty) {
      _cancelActiveGesture(
        releaseRemoteButtons: widget.interactive,
        viewportSize: viewportSize,
      );
    }
  }

  void _handlePointerHover(PointerHoverEvent event, Size viewportSize) {
    if (!widget.interactive) return;
    final remote = _localToRemote(event.localPosition, viewportSize);
    setState(() {
      _cursorX = remote.dx;
      _cursorY = remote.dy;
    });
    widget.onEmitFrames([
      encodePointerFrame(
        mode: DesktopPointerMode.directTouch,
        action: DesktopPointerAction.move,
        x: remote.dx,
        y: remote.dy,
      ),
    ]);
  }

  void _handlePointerSignal(PointerSignalEvent event, Size viewportSize) {
    if (!widget.interactive || event is! PointerScrollEvent) return;
    final remote = _localToRemote(event.localPosition, viewportSize);
    widget.onEmitFrames([
      encodePointerFrame(
        mode: DesktopPointerMode.directTouch,
        action: DesktopPointerAction.wheel,
        x: remote.dx,
        y: remote.dy,
        wheelDelta: -event.scrollDelta.dy,
      ),
    ]);
  }

  void _scheduleLongPress(Size viewportSize) {
    _longPressTimer?.cancel();
    _longPressTimer = Timer(_longPressDuration, () {
      if (!mounted ||
          !widget.interactive ||
          _multiTouchSession ||
          _primaryMoved ||
          _primaryOrigin == null) {
        return;
      }
      _longPressFired = true;
      unawaited(HapticFeedback.mediumImpact());
      if (widget.mode == DesktopPointerMode.directTouch) {
        // 直点模式长按静止：触发右键单击
        final remote = _localToRemote(_primaryOrigin!, viewportSize);
        setState(() {
          _cursorX = remote.dx;
          _cursorY = remote.dy;
        });
        widget.onEmitFrames([
          encodePointerFrame(
            mode: DesktopPointerMode.directTouch,
            action: DesktopPointerAction.move,
            x: remote.dx,
            y: remote.dy,
          ),
          encodePointerFrame(
            mode: DesktopPointerMode.directTouch,
            action: DesktopPointerAction.down,
            buttons: desktopButtonRight,
            x: remote.dx,
            y: remote.dy,
          ),
          encodePointerFrame(
            mode: DesktopPointerMode.directTouch,
            action: DesktopPointerAction.up,
            buttons: 0,
            x: remote.dx,
            y: remote.dy,
          ),
        ]);
      } else {
        // 触控板模式长按：进入左键按下拖拽态，后续移动即拖拽窗口/选区
        _draggingLeftButton = true;
        setState(() => _cursorPressed = true);
        widget.onEmitFrames([
          encodePointerFrame(
            mode: DesktopPointerMode.trackpadRelative,
            action: DesktopPointerAction.down,
            buttons: desktopButtonLeft,
            x: 0,
            y: 0,
          ),
        ]);
      }
    });
  }

  void _emitTrackpadClick(int buttonMask) {
    widget.onEmitFrames([
      encodePointerFrame(
        mode: DesktopPointerMode.trackpadRelative,
        action: DesktopPointerAction.down,
        buttons: buttonMask,
        x: 0,
        y: 0,
      ),
      encodePointerFrame(
        mode: DesktopPointerMode.trackpadRelative,
        action: DesktopPointerAction.up,
        buttons: 0,
        x: 0,
        y: 0,
      ),
    ]);
  }

  void _releaseLeftDrag(Size viewportSize, {Offset? finalLocalPos}) {
    if (!_draggingLeftButton) return;
    _draggingLeftButton = false;
    if (_cursorPressed && mounted) {
      setState(() => _cursorPressed = false);
    }
    if (widget.mode == DesktopPointerMode.directTouch) {
      final pos = finalLocalPos ?? _primaryLast ?? Offset.zero;
      final remote = _localToRemote(pos, viewportSize);
      widget.onEmitFrames([
        encodePointerFrame(
          mode: DesktopPointerMode.directTouch,
          action: DesktopPointerAction.up,
          buttons: 0,
          x: remote.dx,
          y: remote.dy,
        ),
      ]);
    } else {
      widget.onEmitFrames([
        encodePointerFrame(
          mode: DesktopPointerMode.trackpadRelative,
          action: DesktopPointerAction.up,
          buttons: 0,
          x: 0,
          y: 0,
        ),
      ]);
    }
  }

  void _cancelActiveGesture({
    required bool releaseRemoteButtons,
    Size viewportSize = const Size(1, 1),
  }) {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    if (releaseRemoteButtons && _draggingLeftButton) {
      _releaseLeftDrag(viewportSize);
    } else {
      _draggingLeftButton = false;
      if (_cursorPressed && mounted) {
        setState(() => _cursorPressed = false);
      }
    }
    _resetTouchTracking();
  }

  void _resetTouchTracking() {
    _activePointers.clear();
    _primaryPointer = null;
    _primaryOrigin = null;
    _primaryLast = null;
    _primaryDownAt = null;
    _primaryMoved = false;
    _longPressFired = false;
    _multiTouchSession = false;
    _maxConcurrentPointers = 0;
    _twoFingerStartAt = null;
    _twoFingerMoved = false;
    _pinchBaseScale = null;
    _pinchBasePan = null;
    _pinchStartFocal = null;
    _pinchStartSpan = null;
    _lastTwoFingerAvgY = null;
  }

  static int _mouseButtonsToDesktopMask(int flutterButtons) {
    var mask = 0;
    if ((flutterButtons & kPrimaryMouseButton) != 0) mask |= desktopButtonLeft;
    if ((flutterButtons & kSecondaryMouseButton) != 0) {
      mask |= desktopButtonRight;
    }
    if ((flutterButtons & kMiddleMouseButton) != 0) mask |= desktopButtonMiddle;
    return mask;
  }

  @override
  Widget build(BuildContext context) {
    final accentColor = prism.Theme.of(context).colorScheme.primary;
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportSize = Size(constraints.maxWidth, constraints.maxHeight);
        final fitRect = computeAspectFitRect(
          viewportSize: viewportSize,
          remoteWidth: widget.remoteWidth,
          remoteHeight: widget.remoteHeight,
        );
        final scale = widget.viewportController.scale;
        final pan = widget.viewportController.pan;
        final cursorLocal = _remoteToLocal(_cursorX, _cursorY, viewportSize);

        return Listener(
          key: const ValueKey('desktop-gesture-surface'),
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) => _handlePointerDown(e, viewportSize),
          onPointerMove: (e) => _handlePointerMove(e, viewportSize),
          onPointerUp: (e) => _handlePointerUp(e, viewportSize),
          onPointerCancel: (e) => _handlePointerCancel(e, viewportSize),
          onPointerHover: (e) => _handlePointerHover(e, viewportSize),
          onPointerSignal: (e) => _handlePointerSignal(e, viewportSize),
          child: ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Transform(
                  alignment: Alignment.center,
                  transform: Matrix4.identity()
                    ..translateByDouble(pan.dx, pan.dy, 0, 1)
                    ..scaleByDouble(scale, scale, 1, 1),
                  child: Stack(
                    children: [
                      Positioned.fromRect(rect: fitRect, child: widget.child),
                    ],
                  ),
                ),
                if (widget.mode == DesktopPointerMode.trackpadRelative)
                  Positioned(
                    left: cursorLocal.dx,
                    top: cursorLocal.dy,
                    child: IgnorePointer(
                      child: CustomPaint(
                        key: const ValueKey('desktop-virtual-cursor'),
                        size: const Size(24, 24),
                        painter: _VirtualCursorPainter(
                          accentColor: accentColor,
                          pressed: _cursorPressed,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _VirtualCursorPainter extends CustomPainter {
  const _VirtualCursorPainter({
    required this.accentColor,
    required this.pressed,
  });

  final Color accentColor;
  final bool pressed;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(0, 18.5)
      ..lineTo(4.8, 14.2)
      ..lineTo(8.4, 21.5)
      ..lineTo(11.3, 20.1)
      ..lineTo(7.7, 12.8)
      ..lineTo(13.6, 12.8)
      ..close();

    final fill = Paint()
      ..style = PaintingStyle.fill
      ..color = pressed ? accentColor : Colors.white;
    final border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6
      ..strokeJoin = StrokeJoin.round
      ..color = const Color(0xEB0E1117);

    if (pressed) {
      canvas.drawCircle(
        const Offset(2, 2),
        10,
        Paint()..color = accentColor.withValues(alpha: 0.28),
      );
    }
    canvas.drawPath(path, fill);
    canvas.drawPath(path, border);
  }

  @override
  bool shouldRepaint(covariant _VirtualCursorPainter oldDelegate) =>
      oldDelegate.accentColor != accentColor || oldDelegate.pressed != pressed;
}
