// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:plugin_api/plugin_api.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../../application/app/app_lock.dart';
import '../../application/connection/tunnel_supervisor.dart';
import '../../application/desktop/remote_desktop_controller.dart';
import '../../application/vault/vault_controller.dart';
import '../../domain/desktop/desktop_input_encoder.dart';
import '../../domain/models/host.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import '../ui/secret_content.dart';
import '../vault/connection_prompts.dart';
import 'desktop_gesture_layer.dart';
import 'desktop_modifier_bar.dart';
import 'desktop_terminal_drawer.dart';

/// 弹出一次性远控口令安全询问框（全程包裹 `SecretContent` 防截屏 + 禁输入法学习，消费后清零）。
Future<Uint8List?> promptEphemeralDesktopSecret(
  BuildContext context, {
  required HostProfile host,
  required HostEndpoint endpoint,
  String? username,
}) =>
    showShunDialog<Uint8List>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _EphemeralSecretDialog(
        host: host,
        endpoint: endpoint,
        username: username,
      ),
    );

class _EphemeralSecretDialog extends StatefulWidget {
  const _EphemeralSecretDialog({
    required this.host,
    required this.endpoint,
    this.username,
  });

  final HostProfile host;
  final HostEndpoint endpoint;
  final String? username;

  @override
  State<_EphemeralSecretDialog> createState() => _EphemeralSecretDialogState();
}

class _EphemeralSecretDialogState extends State<_EphemeralSecretDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.clear();
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final bytes = Uint8List.fromList(utf8.encode(_controller.text));
    _controller.clear();
    Navigator.pop(context, bytes);
  }

  @override
  Widget build(BuildContext context) => SecretContent(
        child: ShunAlertDialog(
          title: '输入远控口令',
          hasFields: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.username == null || widget.username!.isEmpty
                    ? '${widget.host.label} · ${widget.endpoint.label}'
                    : '${widget.username} @ ${widget.host.label} · ${widget.endpoint.label}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 12),
              ShunSecretField(
                key: const ValueKey('desktop-ephemeral-secret-field'),
                controller: _controller,
                autofocus: true,
                label: '口令或票据',
                onSubmitted: (_) => _submit(),
              ),
            ],
          ),
          actions: [
            ShunButton(
              key: const ValueKey('desktop-secret-cancel'),
              kind: ShunButtonKind.text,
              label: '取消',
              onPressed: () => Navigator.pop(context),
            ),
            ShunButton(
              key: const ValueKey('desktop-secret-confirm'),
              label: '连接',
              onPressed: _submit,
            ),
          ],
        ),
      );
}

/// 内嵌远程桌面同屏工作台（ADR-16 §2.3、§2.5 & §6 RDESK-4）。
///
/// 核心能力：
/// 1. GPU 零拷贝 `Texture(textureId: ...)` 画布（桌面端/测试自动无缝回退至 RGBA8888 `RawImage` 合成器）；
/// 2. 直点触控 / 相对虚拟触控板双模式手势层（含双指捏合缩放、右键长按/双指轻点、双指滚轮）；
/// 3. 悬浮虚拟修饰键栏（`Ctrl`/`Alt`/`Win`/`Shift` 单次锁存与双击常驻、`Ctrl+Alt+Del` 原子序列、扩展 `Fn` 键排）
///    + 硬件键盘 USB HID 扫描码与软键盘中文 IME Unicode 双通道输入；
/// 4. 同屏 SSH 终端抽屉（竖屏底部半屏可调抽屉，横屏/平板左右可调分屏）；
/// 5. 隧道断流 `< 1s` 告警横幅与手动一键重连（严守 RTE02/RTE04，零静默直连降级）。
class RemoteDesktopWorkspaceScreen extends ConsumerStatefulWidget {
  const RemoteDesktopWorkspaceScreen({
    super.key,
    required this.host,
    required this.endpointId,
    required this.endpoint,
    this.customOpenTunnel,
    this.customBuiltinRuntime,
    this.customAidlRuntime,
    this.customSecretPrompter,
    this.preferGpuTextureWidget,
    this.initialPointerMode = DesktopPointerMode.directTouch,
  });

  final HostProfile host;
  final String endpointId;
  final HostEndpoint endpoint;

  /// 测试或自定义宿主注入钩子（为空时默认走全局 `tunnelSupervisorProvider` 与双引擎 Provider）。
  final DesktopTunnelOpener? customOpenTunnel;
  final DesktopSurfaceRuntime? customBuiltinRuntime;
  final DesktopSurfaceRuntime? customAidlRuntime;
  final RemoteDesktopSecretPrompter? customSecretPrompter;
  final bool? preferGpuTextureWidget;
  final DesktopPointerMode initialPointerMode;

  @override
  ConsumerState<RemoteDesktopWorkspaceScreen> createState() =>
      _RemoteDesktopWorkspaceScreenState();
}

class _RemoteDesktopWorkspaceScreenState
    extends ConsumerState<RemoteDesktopWorkspaceScreen>
    with WidgetsBindingObserver {
  static const _imeSentinel = '\u200b';

  late final RemoteDesktopSessionController _controller;
  late final VoidCallback _removeControllerListener;
  late RemoteDesktopSessionState _sessionState;

  final _latchBar = DesktopModifierLatchBar();
  final _viewportController = DesktopViewportController();
  final _hardwareFocusNode = FocusNode(debugLabel: 'desktop-hardware-keys');
  final _imeFocusNode = FocusNode(debugLabel: 'desktop-ime-bridge');
  final _imeController = TextEditingController(text: _imeSentinel);

  late DesktopPointerMode _pointerMode;
  bool _immersive = false;
  bool _terminalOpen = false;
  double _terminalSplitFraction = 0.44;
  bool _handlingImeChange = false;

  ui.Image? _decodedFallbackImage;
  int _decodedFrameSeq = -1;
  bool _decodingImage = false;
  bool _initialConnectTriggered = false;

  bool get _canOpenCoScreenTerminal =>
      widget.host.protocol == HostProtocol.ssh ||
      widget.host.protocol == HostProtocol.mosh;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pointerMode = widget.initialPointerMode;

    final supervisor = ref.read(tunnelSupervisorProvider);
    _controller = RemoteDesktopSessionController(
      host: widget.host,
      endpointId: widget.endpointId,
      endpoint: widget.endpoint,
      vaultController: ref.read(vaultControllerProvider.notifier),
      verifyHostKey: hostKeyVerifier(context),
      keyboardInteractive: keyboardInteractivePrompt(context),
      openTunnel: widget.customOpenTunnel ??
          ({
            required host,
            required endpoint,
            required verifyHostKey,
            keyboardInteractive,
            attempt,
          }) =>
              supervisor.openSocketPairFd(
                host: host,
                endpoint: endpoint,
                verifyHostKey: verifyHostKey,
                keyboardInteractive: keyboardInteractive,
                attempt: attempt,
              ),
      builtinRuntime: widget.customBuiltinRuntime ??
          ref.read(builtinRustDesktopEngineProvider),
      aidlRuntime: widget.customAidlRuntime ??
          ref.read(androidAidlDesktopEngineProvider),
      promptSecret: widget.customSecretPrompter ??
          ({required host, required endpoint, username}) =>
              promptEphemeralDesktopSecret(
                context,
                host: host,
                endpoint: endpoint,
                username: username,
              ),
      preferGpuTextureWidget: widget.preferGpuTextureWidget,
    );

    _sessionState = _controller.currentState;
    _removeControllerListener = _controller.addListener((next) {
      if (!mounted) return;
      final prevSeq = _sessionState.frameSeq;
      setState(() => _sessionState = next);
      if (!next.rendersViaGpuTexture &&
          next.rgbaFramebuffer != null &&
          next.frameSeq != prevSeq) {
        _scheduleFallbackDecode(
          next.rgbaFramebuffer!,
          next.remoteWidth,
          next.remoteHeight,
          next.frameSeq,
        );
      }
      if (next.phase != RemoteDesktopPhase.active) {
        _releaseModifiersQuietly();
      }
    }, fireImmediately: false);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _initialConnectTriggered) return;
      _initialConnectTriggered = true;
      _startOrReconnect();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _removeControllerListener();
    _decodedFallbackImage?.dispose();
    _decodedFallbackImage = null;
    _viewportController.dispose();
    _imeController.dispose();
    _imeFocusNode.dispose();
    _hardwareFocusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed &&
        state != AppLifecycleState.inactive) {
      // App 切入后台时立即释放所有锁存修饰键，避免远端一直按住 Ctrl / Alt。
      _releaseModifiersAndNotify();
      _imeFocusNode.unfocus();
    }
  }

  void _startOrReconnect() {
    final mq = MediaQuery.maybeOf(context);
    final dpr = mq?.devicePixelRatio ?? 1.0;
    final size = mq?.size ?? const Size(1280, 720);
    final widthPx = (size.width * dpr).round().clamp(320, 4096);
    final heightPx = (size.height * dpr).round().clamp(240, 4096);
    final dpi = (160 * dpr).round().clamp(96, 640);
    unawaited(
      _controller.connect(
        viewportWidthPx: widthPx,
        viewportHeightPx: heightPx,
        densityDpi: dpi,
      ),
    );
  }

  void _scheduleFallbackDecode(
    Uint8List rgba,
    int width,
    int height,
    int seq,
  ) {
    if (_decodingImage || width <= 0 || height <= 0) return;
    if (rgba.length < width * height * 4) return;
    _decodingImage = true;
    ui.decodeImageFromPixels(
      rgba,
      width,
      height,
      ui.PixelFormat.rgba8888,
      (image) {
        _decodingImage = false;
        if (!mounted) {
          image.dispose();
          return;
        }
        final old = _decodedFallbackImage;
        setState(() {
          _decodedFallbackImage = image;
          _decodedFrameSeq = seq;
        });
        old?.dispose();
        final latest = _sessionState;
        if (latest.rgbaFramebuffer != null &&
            latest.frameSeq != _decodedFrameSeq) {
          _scheduleFallbackDecode(
            latest.rgbaFramebuffer!,
            latest.remoteWidth,
            latest.remoteHeight,
            latest.frameSeq,
          );
        }
      },
    );
  }

  void _releaseModifiersQuietly() {
    _latchBar.releaseAll();
  }

  void _releaseModifiersAndNotify() {
    final frames = _latchBar.releaseAll();
    if (frames.isNotEmpty) {
      _controller.sendFrames(frames);
      if (mounted) setState(() {});
    }
  }

  void _resetImeSentinel() {
    _handlingImeChange = true;
    _imeController.value = const TextEditingValue(
      text: _imeSentinel,
      selection: TextSelection.collapsed(offset: _imeSentinel.length),
    );
    _handlingImeChange = false;
  }

  void _onImeChanged(String nextText) {
    if (_handlingImeChange) return;
    final val = _imeController.value;
    // 中文拼音/日文假名尚在候选组字阶段时不提前截断，等确认上屏后再一次性提交。
    if (val.composing.isValid && !val.composing.isCollapsed) {
      return;
    }
    if (nextText.isEmpty) {
      // 删除了哨兵字符 -> 发送硬件退格键扫描码
      _controller.sendFrames(
        _latchBar.triggerVirtualKeyTap(DesktopVirtualKey.backspace),
      );
      _resetImeSentinel();
      setState(() {});
      return;
    }
    final committed = nextText.startsWith(_imeSentinel)
        ? nextText.substring(_imeSentinel.length)
        : nextText;
    if (committed.isNotEmpty) {
      final frames = _latchBar.routeSoftKeyboardText(committed);
      _controller.sendFrames(frames);
      setState(() {});
    }
    _resetImeSentinel();
  }

  void _onImeSubmitted(String _) {
    _controller.sendFrames(
      _latchBar.triggerVirtualKeyTap(DesktopVirtualKey.enter),
    );
    _resetImeSentinel();
    setState(() {});
    _imeFocusNode.requestFocus();
  }

  KeyEventResult _onHardwareKeyEvent(FocusNode node, KeyEvent event) {
    if (!_sessionState.isInteractive) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyUpEvent) {
      return KeyEventResult.ignored;
    }
    final down = event is KeyDownEvent;
    final frame = encodeUsbHidKeyFrame(
      usbHidUsage: event.physicalKey.usbHidUsage,
      down: down,
    );
    if (frame == null) return KeyEventResult.ignored;
    _controller.sendFrame(frame);
    return KeyEventResult.handled;
  }

  void _toggleSoftKeyboard() {
    if (!_sessionState.isInteractive) return;
    if (_imeFocusNode.hasFocus) {
      _imeFocusNode.unfocus();
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
    } else {
      _resetImeSentinel();
      _imeFocusNode.requestFocus();
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.show'));
    }
  }

  void _focusDesktopCanvas() {
    if (!_imeFocusNode.hasFocus && !_hardwareFocusNode.hasFocus) {
      _hardwareFocusNode.requestFocus();
    }
  }

  Future<void> _showClipboardSheet() async {
    if (!_sessionState.clipboardEnabled) return;
    await showShunFormSheet<void>(
      context: context,
      title: '远端剪贴板',
      builder: (_) => _RemoteClipboardSheet(
        remoteText: _sessionState.remoteClipboardText,
        onSendText: _controller.sendClipboardText,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 锁屏遮罩盖上时立刻释放所有按住的修饰键，阻断残留按键与焦点穿透。
    ref.listen<bool>(
      appLockControllerProvider.select((s) => s.obscured),
      (_, obscured) {
        if (obscured) {
          _releaseModifiersAndNotify();
          _imeFocusNode.unfocus();
          _hardwareFocusNode.unfocus();
        }
      },
    );

    final colors = prism.Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final sideBySide = mq.size.width >= 720;

    return PopScope(
      canPop: !_terminalOpen && !_immersive,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_terminalOpen) {
          setState(() => _terminalOpen = false);
        } else if (_immersive) {
          setState(() => _immersive = false);
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: true,
        appBar: _immersive ? null : _buildTopBar(context, colors),
        body: SafeArea(
          top: _immersive,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 零高度隐藏软键盘桥接框（关掉一切联想、纠错与个性化学习）
              SizedBox(
                width: 1,
                height: 0,
                child: Opacity(
                  opacity: 0,
                  child: ShunBareTextField(
                    key: const ValueKey('desktop-ime-input-bridge'),
                    controller: _imeController,
                    focusNode: _imeFocusNode,
                    allowImeSuggestions: false,
                    onChanged: _onImeChanged,
                    onSubmitted: _onImeSubmitted,
                  ),
                ),
              ),
              Expanded(
                child: Focus(
                  focusNode: _hardwareFocusNode,
                  autofocus: true,
                  onKeyEvent: _onHardwareKeyEvent,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final totalW = constraints.maxWidth;
                      final totalH = constraints.maxHeight;
                      final drawerW = (_terminalOpen && sideBySide)
                          ? (totalW * _terminalSplitFraction).clamp(
                              260.0,
                              totalW * 0.65,
                            )
                          : 0.0;
                      final drawerH = (_terminalOpen && !sideBySide)
                          ? (totalH * _terminalSplitFraction).clamp(
                              180.0,
                              totalH * 0.72,
                            )
                          : 0.0;
                      final canvasW = totalW - drawerW;
                      final canvasH = totalH - drawerH;

                      _notifyCanvasViewport(
                        canvasW,
                        canvasH,
                        mq.devicePixelRatio,
                      );

                      final canvasStack = _buildDesktopCanvasArea(
                        context,
                        colors,
                      );

                      if (!_terminalOpen) return canvasStack;
                      if (sideBySide) {
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(child: canvasStack),
                            SizedBox(
                              width: drawerW,
                              child: DesktopTerminalDrawer(
                                host: widget.host,
                                sideBySide: true,
                                onResizeDelta: (dx) {
                                  if (totalW <= 0) return;
                                  setState(() {
                                    _terminalSplitFraction =
                                        (_terminalSplitFraction - dx / totalW)
                                            .clamp(0.28, 0.65);
                                  });
                                },
                                onClose: () =>
                                    setState(() => _terminalOpen = false),
                              ),
                            ),
                          ],
                        );
                      }
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(child: canvasStack),
                          SizedBox(
                            height: drawerH,
                            child: DesktopTerminalDrawer(
                              host: widget.host,
                              sideBySide: false,
                              onResizeDelta: (dy) {
                                if (totalH <= 0) return;
                                setState(() {
                                  _terminalSplitFraction =
                                      (_terminalSplitFraction - dy / totalH)
                                          .clamp(0.28, 0.72);
                                });
                              },
                              onClose: () =>
                                  setState(() => _terminalOpen = false),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              DesktopModifierBar(
                latchBar: _latchBar,
                pointerMode: _pointerMode,
                interactive: _sessionState.isInteractive,
                clipboardEnabled: _sessionState.clipboardEnabled,
                terminalOpen: _terminalOpen,
                canOpenTerminal: _canOpenCoScreenTerminal,
                onModifierTap: (mod) {
                  final frames = _latchBar.tapModifier(mod);
                  _controller.sendFrames(frames);
                  setState(() {});
                },
                onVirtualKeyTap: (vkey) {
                  final frames = _latchBar.triggerVirtualKeyTap(vkey);
                  _controller.sendFrames(frames);
                  setState(() {});
                },
                onCtrlAltDel: () {
                  _releaseModifiersAndNotify();
                  _controller.sendFrames(encodeCtrlAltDelChord());
                },
                onTogglePointerMode: () {
                  setState(() {
                    _pointerMode =
                        _pointerMode == DesktopPointerMode.directTouch
                            ? DesktopPointerMode.trackpadRelative
                            : DesktopPointerMode.directTouch;
                  });
                },
                onToggleSoftKeyboard: _toggleSoftKeyboard,
                onOpenClipboardSheet: () => unawaited(_showClipboardSheet()),
                onToggleTerminal: () =>
                    setState(() => _terminalOpen = !_terminalOpen),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _notifyCanvasViewport(double logicalW, double logicalH, double dpr) {
    if (_sessionState.phase != RemoteDesktopPhase.active ||
        logicalW <= 32 ||
        logicalH <= 32) {
      return;
    }
    final widthPx = (logicalW * dpr).round();
    final heightPx = (logicalH * dpr).round();
    final dpi = (160 * dpr).round();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _controller.notifyViewportChanged(
        widthPx: widthPx,
        heightPx: heightPx,
        densityDpi: dpi,
      );
    });
  }

  PreferredSizeWidget _buildTopBar(
    BuildContext context,
    prism.ColorScheme colors,
  ) {
    final s = _sessionState;
    final geoText = '${s.remoteWidth}×${s.remoteHeight}';
    final metricsText = s.fpsX10 > 0
        ? '$geoText · ${(s.fpsX10 / 10).toStringAsFixed(1)}fps · ${s.rttMs}ms'
        : geoText;

    return ShunAppBar(
      leading: ShunBarButton(
        key: const ValueKey('desktop-close-button'),
        icon: Icons.close,
        tooltip: localizedOf(context, '断开并退出'),
        onPressed: () async {
          _releaseModifiersAndNotify();
          await _controller.disconnect();
          if (context.mounted) Navigator.of(context).maybePop();
        },
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              '${widget.host.label} · ${widget.endpoint.label}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          ShunPill(
            metricsText,
            key: const ValueKey('desktop-geometry-pill'),
            color: s.phase == RemoteDesktopPhase.active
                ? colors.primary
                : colors.onSurfaceVariant,
          ),
        ],
      ),
      actions: [
        ListenableBuilder(
          listenable: _viewportController,
          builder: (context, _) => _viewportController.isZoomed
              ? ShunBarButton(
                  key: const ValueKey('desktop-reset-zoom'),
                  icon: Icons.zoom_out_map,
                  tooltip: localizedOf(context, '重置缩放'),
                  onPressed: _viewportController.reset,
                )
              : const SizedBox.shrink(),
        ),
        ShunBarButton(
          key: const ValueKey('desktop-immersive-toggle'),
          icon: Icons.fullscreen,
          tooltip: localizedOf(context, '沉浸全屏'),
          onPressed: () => setState(() => _immersive = true),
        ),
      ],
    );
  }

  Widget _buildDesktopCanvasArea(
    BuildContext context,
    prism.ColorScheme colors,
  ) {
    final s = _sessionState;
    return Stack(
      fit: StackFit.expand,
      children: [
        DesktopGestureLayer(
          key: const ValueKey('desktop-gesture-layer'),
          mode: _pointerMode,
          remoteWidth: s.remoteWidth,
          remoteHeight: s.remoteHeight,
          interactive: s.isInteractive,
          viewportController: _viewportController,
          onCanvasTapFocus: _focusDesktopCanvas,
          onEmitFrames: _controller.sendFrames,
          child: _buildSurfaceVisual(s),
        ),
        if (_immersive)
          Positioned(
            top: 8,
            right: 8,
            child: ShunBarButton(
              key: const ValueKey('desktop-exit-immersive'),
              icon: Icons.fullscreen_exit,
              tooltip: localizedOf(context, '退出全屏'),
              onPressed: () => setState(() => _immersive = false),
            ),
          ),
        if (s.phase == RemoteDesktopPhase.interrupted)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: _buildInterruptedBanner(context, colors, s),
          ),
        if (s.phase == RemoteDesktopPhase.connecting ||
            s.phase == RemoteDesktopPhase.failed)
          _buildBlockingStateOverlay(context, colors, s),
      ],
    );
  }

  Widget _buildSurfaceVisual(RemoteDesktopSessionState s) {
    if (s.rendersViaGpuTexture && s.flutterTextureId != null) {
      return Texture(
        key: ValueKey('desktop-gpu-texture-${s.flutterTextureId}'),
        textureId: s.flutterTextureId!,
      );
    }
    if (_decodedFallbackImage != null) {
      return RawImage(
        key: const ValueKey('desktop-rgba-raw-image'),
        image: _decodedFallbackImage,
        fit: BoxFit.fill,
        filterQuality: FilterQuality.medium,
      );
    }
    if (s.flutterTextureId != null) {
      return Texture(
        key: ValueKey('desktop-gpu-texture-${s.flutterTextureId}'),
        textureId: s.flutterTextureId!,
      );
    }
    return const ColoredBox(color: Color(0xFF0B0E14));
  }

  Widget _buildInterruptedBanner(
    BuildContext context,
    prism.ColorScheme colors,
    RemoteDesktopSessionState s,
  ) =>
      Material(
        key: const ValueKey('desktop-interrupted-banner'),
        color: prism.SurfaceLevel.inset.colorOf(colors),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
          child: Row(
            children: [
              Icon(Icons.link_off, size: 18, color: colors.error),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  s.errorMessage == null || s.errorMessage!.isEmpty
                      ? localizedOf(context, '隧道已断开，未自动重连')
                      : s.errorMessage!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: prism.AppTextStyle.footnote
                      .of(context)
                      .copyWith(color: colors.onSurface),
                ),
              ),
              ShunButton(
                key: const ValueKey('desktop-reconnect-button'),
                kind: ShunButtonKind.tonal,
                icon: Icons.refresh,
                label: '重连',
                onPressed: _startOrReconnect,
              ),
            ],
          ),
        ),
      );

  Widget _buildBlockingStateOverlay(
    BuildContext context,
    prism.ColorScheme colors,
    RemoteDesktopSessionState s,
  ) {
    final failed = s.phase == RemoteDesktopPhase.failed;
    final cardColor = prism.SurfaceLevel.card.colorOf(colors);
    return ColoredBox(
      color: const Color(0xCC090C10),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: DecoratedBox(
              key: const ValueKey('desktop-status-card'),
              decoration: ShapeDecoration(
                color: cardColor,
                shape: prism.AppShape.xl,
              ),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      failed
                          ? Icons.error_outline
                          : Icons.desktop_windows_outlined,
                      size: 38,
                      color: failed ? colors.error : colors.primary,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '${widget.host.label} · ${widget.endpoint.label}',
                      textAlign: TextAlign.center,
                      style: prism.AppTextStyle.headline
                          .of(context)
                          .copyWith(color: colors.onSurface),
                    ),
                    const SizedBox(height: 12),
                    if (!failed) ...[
                      const LinearProgressIndicator(),
                      const SizedBox(height: 12),
                      const LText('正在建立隧道与桌面…'),
                    ] else ...[
                      const LText('桌面连接失败'),
                      if (s.errorMessage != null &&
                          s.errorMessage!.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          s.errorMessage!,
                          key: const ValueKey('desktop-error-detail'),
                          maxLines: 5,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: prism.AppTextStyle.footnote
                              .of(context)
                              .copyWith(color: colors.onSurfaceVariant),
                        ),
                      ],
                    ],
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        ShunButton(
                          key: const ValueKey('desktop-overlay-close'),
                          kind: ShunButtonKind.tonal,
                          label: '关闭',
                          onPressed: () async {
                            await _controller.disconnect();
                            if (context.mounted) {
                              Navigator.of(context).maybePop();
                            }
                          },
                        ),
                        if (failed)
                          ShunButton(
                            key: const ValueKey('desktop-overlay-retry'),
                            icon: Icons.refresh,
                            label: '重试',
                            onPressed: _startOrReconnect,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RemoteClipboardSheet extends StatefulWidget {
  const _RemoteClipboardSheet({
    required this.remoteText,
    required this.onSendText,
  });

  final String? remoteText;
  final ValueChanged<String> onSendText;

  @override
  State<_RemoteClipboardSheet> createState() => _RemoteClipboardSheetState();
}

class _RemoteClipboardSheetState extends State<_RemoteClipboardSheet> {
  final _sendController = TextEditingController();

  @override
  void dispose() {
    _sendController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final remoteText = widget.remoteText;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ShunTextField(
            key: const ValueKey('desktop-clipboard-send-field'),
            controller: _sendController,
            label: '发送到远端',
            hintText: '输入或粘贴文本',
            minLines: 2,
            maxLines: 5,
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              ShunButton(
                key: const ValueKey('desktop-clipboard-paste-local'),
                kind: ShunButtonKind.tonal,
                icon: Icons.content_paste,
                label: '填入本机剪贴板',
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  final text = data?.text ?? '';
                  if (text.isNotEmpty && mounted) {
                    _sendController.text = text;
                  }
                },
              ),
              const SizedBox(width: 8),
              ShunButton(
                key: const ValueKey('desktop-clipboard-send-confirm'),
                icon: Icons.send_outlined,
                label: '发送',
                onPressed: () {
                  final text = _sendController.text;
                  if (text.isNotEmpty) {
                    widget.onSendText(text);
                  }
                  Navigator.pop(context);
                },
              ),
            ],
          ),
          if (remoteText != null && remoteText.isNotEmpty) ...[
            ShunSection(
              title: '远端最新文本',
              children: [
                ShunSectionItem(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        remoteText,
                        key: const ValueKey('desktop-clipboard-remote-text'),
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerRight,
                        child: ShunButton(
                          key: const ValueKey('desktop-clipboard-copy-remote'),
                          kind: ShunButtonKind.tonal,
                          icon: Icons.copy_outlined,
                          label: '复制到本机',
                          onPressed: () async {
                            await Clipboard.setData(
                              ClipboardData(text: remoteText),
                            );
                            if (context.mounted) {
                              Navigator.pop(context);
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
