import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/localization/localized_widgets.dart';

import '../../application/connection/session_controller.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/tmux/tmux_protocol.dart';
import '../ui/components.dart';
import 'connection_transport_sheet.dart';

/// 终端附着在已核实 tmux 会话上时显示的快捷操作行（R80，对标 TermRover）。
///
/// - 所有窗口、窗格和鼠标操作都通过已登录 SSH 通道经 [TmuxService] 执行受控脚本（先核对 uid 与目标身份），
///   不向 PTY 盲注前缀键字节（用户改了 prefix 键也能正常工作），不在挂载时偷发后台 SSH 查询，也绝不暗建或暗杀 tmux 会话。
/// - Mosh-tmux 标签会自动借用同主机上已连接的 SSH 标签执行控制操作；无可用 SSH 标签时灰置并提示。
class TmuxQuickBar extends ConsumerStatefulWidget {
  const TmuxQuickBar({
    super.key,
    required this.session,
    this.transparentBackground = false,
  });

  final ActiveTerminalSession session;
  final bool transparentBackground;

  @override
  ConsumerState<TmuxQuickBar> createState() => _TmuxQuickBarState();
}

class _TmuxQuickBarState extends ConsumerState<TmuxQuickBar> {
  final _mouseStates = <String, bool>{};
  bool _busy = false;

  Future<void> _toggleMouse(ActiveTerminalSession? via) async {
    final binding = widget.session.tmux;
    final client = via?.sshClient;
    if (_busy || binding == null) return;
    final messenger = ScaffoldMessenger.of(context);
    if (via == null || !via.connected || client == null) {
      messenger.showSnackBar(
        const SnackBar(content: LText('需要先有一个连着的同主机 SSH 标签才能切换鼠标模式')),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final service = ref.read(tmuxServiceProvider);
      final guard = binding.target.guard;
      final current = _mouseStates[guard] ??
          await service
              .queryMouse(client, binding.target)
              .catchError((Object _) => false);
      final enable = !current;
      await service.setMouse(client, binding.target, enable: enable);
      if (!mounted) return;
      setState(() => _mouseStates[guard] = enable);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: LText(
            enable
                ? '已开启会话 ${binding.target.displayName} 的鼠标（不改 tmux.conf）'
                : '已恢复会话 ${binding.target.displayName} 的全局鼠标设置',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: LText('$error')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runAction(
    ActiveTerminalSession? via,
    TmuxQuickAction action,
  ) async {
    final binding = widget.session.tmux;
    final client = via?.sshClient;
    if (_busy || binding == null) return;
    final messenger = ScaffoldMessenger.of(context);
    if (via == null || !via.connected || client == null) {
      messenger.showSnackBar(
        const SnackBar(content: LText('需要先有一个连着的同主机 SSH 标签才能发 tmux 控制命令')),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await ref
          .read(tmuxServiceProvider)
          .quickAction(client, binding.target, action);
    } catch (error) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: LText('$error')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _detach(ActiveTerminalSession? via) async {
    final binding = widget.session.tmux;
    final client = via?.sshClient;
    if (_busy || binding == null) return;
    final messenger = ScaffoldMessenger.of(context);
    if (via == null || !via.connected || client == null) {
      messenger.showSnackBar(
        const SnackBar(content: LText('需要先有一个连着的同主机 SSH 标签才能分离客户端')),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await ref.read(tmuxServiceProvider).detach(client, binding);
      if (!mounted) return;
      messenger.showSnackBar(
        const SnackBar(content: LText('已分离本标签；tmux 会话还在远端')),
      );
    } catch (error) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: LText('$error')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final binding = widget.session.tmux;
    if (binding == null) return const SizedBox.shrink();
    final state = ref.watch(sessionControllerProvider);
    final via = sshTabOnSameHost(state, widget.session);
    final operable = via != null && via.connected && !_busy;
    final colors = prism.Theme.of(context).colorScheme;
    final mouseState = _mouseStates[binding.target.guard];
    final mouseActive = mouseState == true;
    final mouseLabel = switch (mouseState) {
      true => '鼠标开',
      false => '鼠标关',
      null => '鼠标',
    };
    final mouseTooltip = switch (mouseState) {
      true => '取消此会话鼠标覆盖',
      false => '一键开启此会话鼠标',
      null => '切换此会话鼠标模式',
    };

    return Material(
      key: const ValueKey('tmux-quick-bar'),
      color: widget.transparentBackground
          ? Colors.transparent
          : prism.SurfaceLevel.page.colorOf(colors),
      child: SizedBox(
        height: kMinInteractiveDimension,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-sessions'),
              icon: Icons.view_quilt_outlined,
              label: binding.target.displayName,
              localizeLabel: false,
              tooltip: localized('切换或收藏 tmux 会话'),
              enabled: operable,
              highlighted: true,
              onTap: via == null
                  ? null
                  : () => showShunSheet<void>(
                        context: context,
                        builder: (_) => TmuxPickerSheet(session: via),
                      ),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-mouse'),
              icon: Icons.mouse_outlined,
              label: mouseLabel,
              tooltip: localized(mouseTooltip),
              enabled: operable,
              selected: mouseActive,
              onTap: () => unawaited(_toggleMouse(via)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-new-window'),
              icon: Icons.add,
              label: '新窗口',
              tooltip: localized('新建 tmux 窗口'),
              enabled: operable,
              onTap: () => unawaited(_runAction(via, TmuxQuickAction.newWindow)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-split-h'),
              icon: Icons.vertical_split_outlined,
              label: '左右分屏',
              tooltip: localized('左右切分窗格'),
              enabled: operable,
              onTap: () =>
                  unawaited(_runAction(via, TmuxQuickAction.splitHorizontal)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-split-v'),
              icon: Icons.horizontal_split_outlined,
              label: '上下分屏',
              tooltip: localized('上下切分窗格'),
              enabled: operable,
              onTap: () =>
                  unawaited(_runAction(via, TmuxQuickAction.splitVertical)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-next-pane'),
              icon: Icons.swap_horiz,
              label: '切窗格',
              tooltip: localized('切换到下一窗格'),
              enabled: operable,
              onTap: () => unawaited(_runAction(via, TmuxQuickAction.nextPane)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-prev-window'),
              icon: Icons.chevron_left,
              label: '上一窗',
              tooltip: localized('切换到上一窗口'),
              enabled: operable,
              onTap: () =>
                  unawaited(_runAction(via, TmuxQuickAction.previousWindow)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-next-window'),
              icon: Icons.chevron_right,
              label: '下一窗',
              tooltip: localized('切换到下一窗口'),
              enabled: operable,
              onTap: () =>
                  unawaited(_runAction(via, TmuxQuickAction.nextWindow)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-zoom'),
              icon: Icons.open_in_full,
              label: '缩放',
              tooltip: localized('最大化或还原当前窗格'),
              enabled: operable,
              onTap: () =>
                  unawaited(_runAction(via, TmuxQuickAction.toggleZoom)),
            ),
            _QuickChip(
              chipKey: const ValueKey('tmux-quick-detach'),
              icon: Icons.link_off,
              label: '分离',
              tooltip: localized('分离本标签客户端'),
              enabled: operable,
              onTap: () => unawaited(_detach(via)),
            ),
          ],
          ),
        ),
      ),
    );
  }
}

class _QuickChip extends StatelessWidget {
  const _QuickChip({
    required this.chipKey,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.enabled,
    required this.onTap,
    this.localizeLabel = true,
    this.selected = false,
    this.highlighted = false,
  });

  final Key chipKey;
  final IconData icon;
  final String label;
  final String tooltip;
  final bool enabled;
  final VoidCallback? onTap;
  final bool localizeLabel;
  final bool selected;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final card =
        prism.SurfaceContext(context).raisedSurfaceLevel.colorOf(colors);
    final bg = selected
        ? colors.primary
        : highlighted
            ? Color.alphaBlend(colors.primary.withValues(alpha: 0.14), card)
            : card;
    final fg = selected
        ? colors.onPrimary
        : highlighted
            ? colors.primary
            : colors.onSurface;
    final effectiveFg = enabled ? fg : fg.withValues(alpha: 0.38);

    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: enabled,
        selected: selected,
        child: GestureDetector(
          key: chipKey,
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onTap : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: kMinInteractiveDimension,
              minHeight: kMinInteractiveDimension,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 6),
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: bg,
                  shape: prism.AppShape.md,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 16, color: effectiveFg),
                      const SizedBox(width: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 112),
                        child: localizeLabel
                            ? LText(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: prism.AppTextStyle.caption1
                                    .of(
                                      context,
                                      emphasized: selected || highlighted,
                                    )
                                    .copyWith(color: effectiveFg),
                              )
                            : Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: prism.AppTextStyle.caption1
                                    .of(
                                      context,
                                      emphasized: selected || highlighted,
                                    )
                                    .copyWith(color: effectiveFg),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
