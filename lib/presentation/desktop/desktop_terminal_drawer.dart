// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../../application/app/settings_controller.dart';
import '../../application/connection/session_controller.dart';
import '../../application/vault/host_actions.dart';
import '../../domain/models/host.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../localization/localized_widgets.dart';
import '../terminal/terminal_view.dart';
import '../ui/components.dart';
import '../vault/connection_prompts.dart';

/// 远程桌面同屏协同终端抽屉 / 分屏面板（ADR-16 §2.5.2 & §6 RDESK-4）。
///
/// 关键架构不变量：
/// - 严格通过 `terminalViewFor` 渲染终端，不直接引用具体终端引擎适配器或视图
///   （100% 遵守 `test/terminal/terminal_layering_test.dart` 隔离门禁）；
/// - 自动优先复用同一台主机已连上的 SSH 会话（`connectedSshSessionOf`），无现成会话时一键连接；
/// - 竖屏紧凑视口下支持上下拖拽调节半屏高度，横屏/平板视口下支持左右拖拽调节分屏宽度。
class DesktopTerminalDrawer extends ConsumerStatefulWidget {
  const DesktopTerminalDrawer({
    super.key,
    required this.host,
    required this.sideBySide,
    required this.onResizeDelta,
    required this.onClose,
  });

  final HostProfile host;
  final bool sideBySide;
  final ValueChanged<double> onResizeDelta;
  final VoidCallback onClose;

  @override
  ConsumerState<DesktopTerminalDrawer> createState() =>
      _DesktopTerminalDrawerState();
}

class _DesktopTerminalDrawerState extends ConsumerState<DesktopTerminalDrawer> {
  bool _connecting = false;
  String? _connectError;
  int _keyboardRequest = 0;

  Future<void> _connectSshForHost() async {
    if (_connecting) return;
    setState(() {
      _connecting = true;
      _connectError = null;
    });
    final verify = hostKeyVerifier(context);
    final ask = keyboardInteractivePrompt(context);
    try {
      await ref
          .read(sessionControllerProvider.notifier)
          .connect(widget.host, verify, keyboardInteractive: ask);
    } catch (error) {
      if (mounted) {
        setState(() => _connectError = '$error');
      }
    } finally {
      if (mounted) {
        setState(() => _connecting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final sessions = ref.watch(sessionControllerProvider);
    final settings = ref.watch(settingsControllerProvider);
    final activeSession = connectedSshSessionOf(
      widget.host,
      sessions.sessions,
      active: sessions.active,
    );

    final headerSurface = prism.SurfaceLevel.inset.colorOf(colors);
    final bodySurface = prism.SurfaceLevel.page.colorOf(colors);

    return DecoratedBox(
      key: const ValueKey('desktop-terminal-drawer'),
      decoration: BoxDecoration(
        color: bodySurface,
        border: widget.sideBySide
            ? Border(left: BorderSide(color: colors.outlineVariant, width: 1))
            : Border(top: BorderSide(color: colors.outlineVariant, width: 1)),
      ),
      child: Row(
        children: [
          if (widget.sideBySide)
            GestureDetector(
              key: const ValueKey('desktop-terminal-resize-handle'),
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: (d) =>
                  widget.onResizeDelta(d.primaryDelta ?? 0),
              child: SizedBox(
                width: 14,
                child: Center(
                  child: Container(
                    width: 4,
                    height: 36,
                    decoration: ShapeDecoration(
                      color: colors.outlineVariant,
                      shape: prism.AppShape.full,
                    ),
                  ),
                ),
              ),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GestureDetector(
                  key: widget.sideBySide
                      ? null
                      : const ValueKey('desktop-terminal-resize-handle'),
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: widget.sideBySide
                      ? null
                      : (d) => widget.onResizeDelta(d.primaryDelta ?? 0),
                  child: ColoredBox(
                    color: headerSurface,
                    child: SizedBox(
                      height: 44,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Row(
                          children: [
                            if (!widget.sideBySide) ...[
                              Container(
                                width: 28,
                                height: 4,
                                margin: const EdgeInsets.only(right: 10),
                                decoration: ShapeDecoration(
                                  color: colors.outlineVariant,
                                  shape: prism.AppShape.full,
                                ),
                              ),
                            ],
                            Icon(
                              Icons.terminal,
                              size: 16,
                              color: activeSession != null
                                  ? colors.primary
                                  : colors.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                '${localizedOf(context, "同屏终端")} · ${widget.host.label}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: prism.AppTextStyle.footnote
                                    .of(context, emphasized: true)
                                    .copyWith(color: colors.onSurface),
                              ),
                            ),
                            if (activeSession != null)
                              ShunBarButton(
                                key: const ValueKey(
                                  'desktop-terminal-keyboard',
                                ),
                                icon: Icons.keyboard_outlined,
                                tooltip: localizedOf(context, '终端键盘'),
                                onPressed: () =>
                                    setState(() => _keyboardRequest++),
                              ),
                            ShunBarButton(
                              key: const ValueKey('desktop-terminal-close'),
                              icon: Icons.close,
                              tooltip: localizedOf(context, '收起终端'),
                              onPressed: widget.onClose,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: activeSession != null
                      ? _buildActiveTerminal(activeSession, settings)
                      : _buildDisconnectedPrompt(context),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveTerminal(
    ActiveTerminalSession session,
    dynamic settings,
  ) =>
      Semantics(
        label: '${localizedOf(context, "同屏终端")}：${session.host.label}',
        child: terminalViewFor(
          session.terminal,
          TerminalViewOptions(
            fontSize: settings.terminalFontSize as double,
            secureKeyboard: settings.secureKeyboard as bool,
            interactive: true,
            transparentBackground: false,
            fullscreenSwipe: settings.fullscreenSwipe as bool,
            softKeyboard: true,
            keyboardRequest: _keyboardRequest,
          ),
        ),
      );

  Widget _buildDisconnectedPrompt(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const LText('当前没有活跃 SSH 终端'),
            if (_connectError != null) ...[
              const SizedBox(height: 8),
              Text(
                _connectError!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: prism.AppTextStyle.footnote
                    .of(context)
                    .copyWith(color: colors.error),
              ),
            ],
            const SizedBox(height: 12),
            ShunButton(
              key: const ValueKey('desktop-terminal-connect'),
              icon: Icons.play_arrow_outlined,
              busy: _connecting,
              label: '连接终端',
              onPressed: widget.host.protocol == HostProtocol.ssh
                  ? () => unawaited(_connectSshForHost())
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}
