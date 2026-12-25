// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:prism_ui/prism_ui.dart' as prism;

import '../../domain/desktop/desktop_input_encoder.dart';
import '../localization/localized_widgets.dart';

/// 悬浮/贴底 Prism 远程桌面虚拟修饰键与快捷操作栏（ADR-16 §2.5.1 & §6 RDESK-4）。
///
/// 严格满足：
/// - 零原生 Material 按钮残留（采用 Prism 超椭圆表面层次键帽，与 `TerminalKeyButton` 视觉一致）；
/// - 全部键帽无障碍点击热区 `>= 48dp`（UX02）；
/// - 修饰键支持三态锁存可视化（关闭 / 单次触发 `latchedOnce` / 双击常驻 `locked`）；
/// - 一键发送 `Ctrl+Alt+Del` 原子组合键、切换直点/触控板、呼出软键盘、受控剪贴板与 Ghostty 同屏终端。
class DesktopModifierBar extends StatefulWidget {
  const DesktopModifierBar({
    super.key,
    required this.latchBar,
    required this.pointerMode,
    required this.interactive,
    required this.clipboardEnabled,
    required this.terminalOpen,
    required this.canOpenTerminal,
    required this.onModifierTap,
    required this.onVirtualKeyTap,
    required this.onCtrlAltDel,
    required this.onTogglePointerMode,
    required this.onToggleSoftKeyboard,
    required this.onOpenClipboardSheet,
    required this.onToggleTerminal,
  });

  final DesktopModifierLatchBar latchBar;
  final DesktopPointerMode pointerMode;
  final bool interactive;
  final bool clipboardEnabled;
  final bool terminalOpen;
  final bool canOpenTerminal;
  final ValueChanged<DesktopVirtualKey> onModifierTap;
  final ValueChanged<DesktopVirtualKey> onVirtualKeyTap;
  final VoidCallback onCtrlAltDel;
  final VoidCallback onTogglePointerMode;
  final VoidCallback onToggleSoftKeyboard;
  final VoidCallback onOpenClipboardSheet;
  final VoidCallback onToggleTerminal;

  @override
  State<DesktopModifierBar> createState() => _DesktopModifierBarState();
}

class _DesktopModifierBarState extends State<DesktopModifierBar> {
  bool _showExtendedRow = false;

  static const _modifiers = <(String, DesktopVirtualKey, String)>[
    ('Ctrl', DesktopVirtualKey.ctrlLeft, 'ctrl'),
    ('Alt', DesktopVirtualKey.altLeft, 'alt'),
    ('Win', DesktopVirtualKey.superLeft, 'win'),
    ('Shift', DesktopVirtualKey.shiftLeft, 'shift'),
  ];

  static const _extendedKeys = <(String, DesktopVirtualKey, String)>[
    ('←', DesktopVirtualKey.arrowLeft, '左方向键'),
    ('↓', DesktopVirtualKey.arrowDown, '下方向键'),
    ('↑', DesktopVirtualKey.arrowUp, '上方向键'),
    ('→', DesktopVirtualKey.arrowRight, '右方向键'),
    ('Home', DesktopVirtualKey.home, 'Home'),
    ('End', DesktopVirtualKey.end, 'End'),
    ('PgUp', DesktopVirtualKey.pageUp, 'Page Up'),
    ('PgDn', DesktopVirtualKey.pageDown, 'Page Down'),
    ('F1', DesktopVirtualKey.f1, 'F1'),
    ('F2', DesktopVirtualKey.f2, 'F2'),
    ('F3', DesktopVirtualKey.f3, 'F3'),
    ('F4', DesktopVirtualKey.f4, 'F4'),
    ('F5', DesktopVirtualKey.f5, 'F5'),
    ('F6', DesktopVirtualKey.f6, 'F6'),
    ('F7', DesktopVirtualKey.f7, 'F7'),
    ('F8', DesktopVirtualKey.f8, 'F8'),
    ('F9', DesktopVirtualKey.f9, 'F9'),
    ('F10', DesktopVirtualKey.f10, 'F10'),
    ('F11', DesktopVirtualKey.f11, 'F11'),
    ('F12', DesktopVirtualKey.f12, 'F12'),
  ];

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final barBg = prism.SurfaceLevel.floatingOf(colors).colorOf(colors);
    final isTrackpad =
        widget.pointerMode == DesktopPointerMode.trackpadRelative;

    return prism.Surface(
      key: const ValueKey('desktop-modifier-bar'),
      color: barBg,
      shape: prism.AppShape.top(prism.AppCorner.lg),
      child: prism.SurfaceScope(
        level: prism.SurfaceLevel.floatingOf(colors),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_showExtendedRow)
              SizedBox(
                height: 48,
                child: ListView(
                  key: const ValueKey('desktop-extended-keys-row'),
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  children: [
                    for (final (label, vkey, a11y) in _extendedKeys)
                      _DesktopKeyCap(
                        key: ValueKey('desktop-key-${vkey.name}'),
                        label: label,
                        semanticsLabel: localizedOf(context, a11y),
                        enabled: widget.interactive,
                        minWidth: 52,
                        onTap: () => widget.onVirtualKeyTap(vkey),
                      ),
                  ],
                ),
              ),
            SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                children: [
                  _DesktopKeyCap(
                    key: const ValueKey('desktop-toggle-keyboard'),
                    icon: Icons.keyboard_alt_outlined,
                    label: localizedOf(context, '键盘'),
                    semanticsLabel: localizedOf(context, '软键盘'),
                    enabled: widget.interactive,
                    minWidth: 54,
                    onTap: widget.onToggleSoftKeyboard,
                  ),
                  _DesktopKeyCap(
                    key: const ValueKey('desktop-toggle-pointer-mode'),
                    icon: isTrackpad
                        ? Icons.mouse_outlined
                        : Icons.touch_app_outlined,
                    label: localizedOf(context, isTrackpad ? '触控板' : '直点'),
                    semanticsLabel: localizedOf(
                      context,
                      isTrackpad ? '虚拟触控板模式' : '直点触控模式',
                    ),
                    selected: isTrackpad,
                    minWidth: 64,
                    onTap: widget.onTogglePointerMode,
                  ),
                  for (final (label, modKey, slug) in _modifiers)
                    _DesktopKeyCap(
                      key: ValueKey('desktop-mod-$slug'),
                      label: label,
                      semanticsLabel: label,
                      enabled: widget.interactive,
                      selected: widget.latchBar.stateOf(modKey) !=
                          ModifierLatchState.off,
                      locked: widget.latchBar.stateOf(modKey) ==
                          ModifierLatchState.locked,
                      minWidth: 54,
                      onTap: () => widget.onModifierTap(modKey),
                    ),
                  _DesktopKeyCap(
                    key: const ValueKey('desktop-key-esc'),
                    label: 'Esc',
                    semanticsLabel: 'Esc',
                    enabled: widget.interactive,
                    minWidth: 50,
                    onTap: () => widget.onVirtualKeyTap(DesktopVirtualKey.esc),
                  ),
                  _DesktopKeyCap(
                    key: const ValueKey('desktop-key-tab'),
                    label: 'Tab',
                    semanticsLabel: 'Tab',
                    enabled: widget.interactive,
                    minWidth: 50,
                    onTap: () => widget.onVirtualKeyTap(DesktopVirtualKey.tab),
                  ),
                  _DesktopKeyCap(
                    key: const ValueKey('desktop-key-del'),
                    label: 'Del',
                    semanticsLabel: 'Delete',
                    enabled: widget.interactive,
                    minWidth: 50,
                    onTap: () =>
                        widget.onVirtualKeyTap(DesktopVirtualKey.delete),
                  ),
                  _DesktopKeyCap(
                    key: const ValueKey('desktop-key-cad'),
                    label: 'C+A+Del',
                    semanticsLabel: 'Ctrl+Alt+Del',
                    enabled: widget.interactive,
                    minWidth: 74,
                    onTap: widget.onCtrlAltDel,
                  ),
                  _DesktopKeyCap(
                    key: const ValueKey('desktop-toggle-fn-row'),
                    label: 'Fn',
                    semanticsLabel: localizedOf(context, '扩展功能键'),
                    selected: _showExtendedRow,
                    minWidth: 48,
                    onTap: () =>
                        setState(() => _showExtendedRow = !_showExtendedRow),
                  ),
                  if (widget.clipboardEnabled)
                    _DesktopKeyCap(
                      key: const ValueKey('desktop-open-clipboard'),
                      icon: Icons.content_paste_outlined,
                      label: localizedOf(context, '剪贴板'),
                      semanticsLabel: localizedOf(context, '远端剪贴板'),
                      enabled: widget.interactive,
                      minWidth: 60,
                      onTap: widget.onOpenClipboardSheet,
                    ),
                  if (widget.canOpenTerminal)
                    _DesktopKeyCap(
                      key: const ValueKey('desktop-toggle-terminal-drawer'),
                      icon: Icons.terminal,
                      label: localizedOf(context, '终端'),
                      semanticsLabel: localizedOf(context, '同屏终端'),
                      selected: widget.terminalOpen,
                      minWidth: 58,
                      onTap: widget.onToggleTerminal,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DesktopKeyCap extends StatefulWidget {
  const _DesktopKeyCap({
    super.key,
    required this.label,
    required this.semanticsLabel,
    required this.onTap,
    this.icon,
    this.enabled = true,
    this.selected = false,
    this.locked = false,
    this.minWidth = 48,
  });

  final String label;
  final String semanticsLabel;
  final IconData? icon;
  final bool enabled;
  final bool selected;
  final bool locked;
  final double minWidth;
  final VoidCallback onTap;

  @override
  State<_DesktopKeyCap> createState() => _DesktopKeyCapState();
}

class _DesktopKeyCapState extends State<_DesktopKeyCap> {
  bool _pressed = false;

  void _setPressed(bool next) {
    if (_pressed == next || !mounted) return;
    setState(() => _pressed = next);
  }

  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    final capLevel = prism.SurfaceContext(context).raisedSurfaceLevel;
    final dim = widget.enabled ? 1.0 : 0.38;
    final bgColor = widget.selected
        ? (widget.locked ? colors.primary : colors.secondaryContainer)
        : (_pressed ? capLevel.next : capLevel).colorOf(colors);
    final fgColor = (widget.selected
            ? (widget.locked ? colors.onPrimary : colors.onSecondaryContainer)
            : colors.onSurface)
        .withValues(alpha: dim);

    return Semantics(
      container: true,
      excludeSemantics: true,
      button: true,
      enabled: widget.enabled,
      selected: widget.selected,
      label: widget.locked
          ? '${widget.semanticsLabel} (${localizedOf(context, "常驻")})'
          : widget.semanticsLabel,
      onTap: widget.enabled ? widget.onTap : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: widget.minWidth, minHeight: 48),
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: widget.enabled ? (_) => _setPressed(true) : null,
          onPointerUp: widget.enabled ? (_) => _setPressed(false) : null,
          onPointerCancel: widget.enabled ? (_) => _setPressed(false) : null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.enabled
                ? () {
                    unawaited(HapticFeedback.selectionClick());
                    widget.onTap();
                  }
                : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: bgColor,
                  shape: prism.AppShape.sm,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Center(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.icon != null) ...[
                          Icon(widget.icon, size: 16, color: fgColor),
                          const SizedBox(width: 4),
                        ],
                        Text(
                          widget.label,
                          maxLines: 1,
                          style: prism.AppTextStyle.caption1
                              .of(context, emphasized: true)
                              .copyWith(color: fgColor),
                        ),
                        if (widget.locked) ...[
                          const SizedBox(width: 3),
                          Icon(Icons.lock, size: 11, color: fgColor),
                        ],
                      ],
                    ),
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
