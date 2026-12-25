// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:typed_data';

import 'package:plugin_api/plugin_api.dart';

/// 指针交互模式（ADR-16 §2.5.2，与 `shun-desktop-core::control::PointerMode` 逐字节同构）。
enum DesktopPointerMode {
  /// 直点触控模式（`x`, `y` 为远端逻辑像素绝对坐标）。
  directTouch(0),

  /// 相对虚拟触控板模式（`x`, `y` 为相对位移像素增量 `dx`, `dy`）。
  trackpadRelative(1);

  const DesktopPointerMode(this.code);
  final int code;
}

/// 指针动作类型（与 `shun-desktop-core::control::PointerAction` 逐字节同构）。
enum DesktopPointerAction {
  move(0),
  down(1),
  up(2),
  wheel(3);

  const DesktopPointerAction(this.code);
  final int code;
}

/// 鼠标按键掩码常量（`u16` 小端位掩码）。
const int desktopButtonLeft = 1 << 0;
const int desktopButtonRight = 1 << 1;
const int desktopButtonMiddle = 1 << 2;

/// 单次 IME 软键盘文本提交帧负载上限（1024 UTF-8 字节）。
const int maxImeCommitBytes = 1024;

const int _keyFlagDown = 1 << 0;
const int _keyFlagExtendedE0 = 1 << 1;

/// 移动端虚拟修饰键栏与常用硬件功能键（ADR-16 §2.5.1，AT Set 1 XT Scancode）。
enum DesktopVirtualKey {
  esc(0x01, false),
  backspace(0x0e, false),
  tab(0x0f, false),
  enter(0x1c, false),
  ctrlLeft(0x1d, false),
  ctrlRight(0x1d, true),
  shiftLeft(0x2a, false),
  shiftRight(0x36, false),
  altLeft(0x38, false),
  altRight(0x38, true),
  space(0x39, false),
  f1(0x3b, false),
  f2(0x3c, false),
  f3(0x3d, false),
  f4(0x3e, false),
  f5(0x3f, false),
  f6(0x40, false),
  f7(0x41, false),
  f8(0x42, false),
  f9(0x43, false),
  f10(0x44, false),
  f11(0x57, false),
  f12(0x58, false),
  home(0x47, true),
  arrowUp(0x48, true),
  pageUp(0x49, true),
  arrowLeft(0x4b, true),
  arrowRight(0x4d, true),
  end(0x4f, true),
  arrowDown(0x50, true),
  pageDown(0x51, true),
  insert(0x52, true),
  delete(0x53, true),
  superLeft(0x5b, true),
  superRight(0x5c, true);

  const DesktopVirtualKey(this.xtScancode, this.extendedE0);
  final int xtScancode;
  final bool extendedE0;
}

/// 编码 `0x01` 指针事件控制帧（16 字节定长小端负载）。
DesktopControlFrame encodePointerFrame({
  required DesktopPointerMode mode,
  required DesktopPointerAction action,
  int buttons = 0,
  required double x,
  required double y,
  double wheelDelta = 0.0,
}) {
  if (!x.isFinite || !y.isFinite || !wheelDelta.isFinite) {
    throw ArgumentError('指针坐标或滚轮增量必须是有限数值');
  }
  final payload = Uint8List(16);
  final view = ByteData.sublistView(payload);
  view.setUint8(0, mode.code);
  view.setUint8(1, action.code);
  view.setUint16(2, buttons & 0xffff, Endian.little);
  view.setFloat32(4, x, Endian.little);
  view.setFloat32(8, y, Endian.little);
  view.setFloat32(12, wheelDelta, Endian.little);
  return DesktopControlFrame(
    type: DesktopControlFrameType.pointerEvent,
    payload: payload,
  );
}

/// 编码 `0x02` AT Set 1 XT 硬件扫描码控制帧（4 字节定长小端负载）。
DesktopControlFrame encodeKeyScancodeFrame({
  required int xtScancode,
  required bool down,
  bool extendedE0 = false,
}) {
  if (xtScancode < 0 || xtScancode > 0xffff) {
    throw ArgumentError('扫描码超出范围');
  }
  var flags = 0;
  if (down) flags |= _keyFlagDown;
  if (extendedE0) flags |= _keyFlagExtendedE0;
  final payload = Uint8List(4);
  final view = ByteData.sublistView(payload);
  view.setUint16(0, xtScancode, Endian.little);
  view.setUint8(2, flags);
  view.setUint8(3, 0);
  return DesktopControlFrame(
    type: DesktopControlFrameType.keyScancode,
    payload: payload,
  );
}

/// 编码虚拟按键按下/抬起帧。
DesktopControlFrame encodeVirtualKeyFrame(
  DesktopVirtualKey key, {
  required bool down,
}) =>
    encodeKeyScancodeFrame(
      xtScancode: key.xtScancode,
      down: down,
      extendedE0: key.extendedE0,
    );

/// 将 Flutter `PhysicalKeyboardKey.usbHidUsage`（如 `0x00070006`）或裸 HID Keyboard Page Usage ID
/// 映射为 AT Set 1 `(xtScancode, extendedE0)`（与 `shun-desktop-core::scancode` 完全对齐）。
({int xtScancode, bool extendedE0})? usbHidToXtScancode(int usbHidUsage) {
  final page = (usbHidUsage >> 16) & 0xffff;
  if (page != 0 && page != 0x0007) {
    return null;
  }
  final usage = usbHidUsage & 0xffff;
  return switch (usage) {
    0x04 => (xtScancode: 0x1e, extendedE0: false), // A
    0x05 => (xtScancode: 0x30, extendedE0: false), // B
    0x06 => (xtScancode: 0x2e, extendedE0: false), // C
    0x07 => (xtScancode: 0x20, extendedE0: false), // D
    0x08 => (xtScancode: 0x12, extendedE0: false), // E
    0x09 => (xtScancode: 0x21, extendedE0: false), // F
    0x0a => (xtScancode: 0x22, extendedE0: false), // G
    0x0b => (xtScancode: 0x23, extendedE0: false), // H
    0x0c => (xtScancode: 0x17, extendedE0: false), // I
    0x0d => (xtScancode: 0x24, extendedE0: false), // J
    0x0e => (xtScancode: 0x25, extendedE0: false), // K
    0x0f => (xtScancode: 0x26, extendedE0: false), // L
    0x10 => (xtScancode: 0x32, extendedE0: false), // M
    0x11 => (xtScancode: 0x31, extendedE0: false), // N
    0x12 => (xtScancode: 0x18, extendedE0: false), // O
    0x13 => (xtScancode: 0x19, extendedE0: false), // P
    0x14 => (xtScancode: 0x10, extendedE0: false), // Q
    0x15 => (xtScancode: 0x13, extendedE0: false), // R
    0x16 => (xtScancode: 0x1f, extendedE0: false), // S
    0x17 => (xtScancode: 0x14, extendedE0: false), // T
    0x18 => (xtScancode: 0x16, extendedE0: false), // U
    0x19 => (xtScancode: 0x2f, extendedE0: false), // V
    0x1a => (xtScancode: 0x11, extendedE0: false), // W
    0x1b => (xtScancode: 0x2d, extendedE0: false), // X
    0x1c => (xtScancode: 0x15, extendedE0: false), // Y
    0x1d => (xtScancode: 0x2c, extendedE0: false), // Z
    0x1e => (xtScancode: 0x02, extendedE0: false), // 1
    0x1f => (xtScancode: 0x03, extendedE0: false), // 2
    0x20 => (xtScancode: 0x04, extendedE0: false), // 3
    0x21 => (xtScancode: 0x05, extendedE0: false), // 4
    0x22 => (xtScancode: 0x06, extendedE0: false), // 5
    0x23 => (xtScancode: 0x07, extendedE0: false), // 6
    0x24 => (xtScancode: 0x08, extendedE0: false), // 7
    0x25 => (xtScancode: 0x09, extendedE0: false), // 8
    0x26 => (xtScancode: 0x0a, extendedE0: false), // 9
    0x27 => (xtScancode: 0x0b, extendedE0: false), // 0
    0x28 => (xtScancode: 0x1c, extendedE0: false), // Enter
    0x29 => (xtScancode: 0x01, extendedE0: false), // Esc
    0x2a => (xtScancode: 0x0e, extendedE0: false), // Backspace
    0x2b => (xtScancode: 0x0f, extendedE0: false), // Tab
    0x2c => (xtScancode: 0x39, extendedE0: false), // Space
    0x2d => (xtScancode: 0x0c, extendedE0: false), // -
    0x2e => (xtScancode: 0x0d, extendedE0: false), // =
    0x2f => (xtScancode: 0x1a, extendedE0: false), // [
    0x30 => (xtScancode: 0x1b, extendedE0: false), // ]
    0x31 => (xtScancode: 0x2b, extendedE0: false), // \
    0x33 => (xtScancode: 0x27, extendedE0: false), // ;
    0x34 => (xtScancode: 0x28, extendedE0: false), // '
    0x35 => (xtScancode: 0x29, extendedE0: false), // `
    0x36 => (xtScancode: 0x33, extendedE0: false), // ,
    0x37 => (xtScancode: 0x34, extendedE0: false), // .
    0x38 => (xtScancode: 0x35, extendedE0: false), // /
    0x39 => (xtScancode: 0x3a, extendedE0: false), // CapsLock
    >= 0x3a && <= 0x43 => (
        xtScancode: 0x3b + (usage - 0x3a),
        extendedE0: false,
      ), // F1..F10
    0x44 => (xtScancode: 0x57, extendedE0: false), // F11
    0x45 => (xtScancode: 0x58, extendedE0: false), // F12
    0x49 => (xtScancode: 0x52, extendedE0: true), // Insert
    0x4a => (xtScancode: 0x47, extendedE0: true), // Home
    0x4b => (xtScancode: 0x49, extendedE0: true), // PageUp
    0x4c => (xtScancode: 0x53, extendedE0: true), // Delete
    0x4d => (xtScancode: 0x4f, extendedE0: true), // End
    0x4e => (xtScancode: 0x51, extendedE0: true), // PageDown
    0x4f => (xtScancode: 0x4d, extendedE0: true), // Right
    0x50 => (xtScancode: 0x4b, extendedE0: true), // Left
    0x51 => (xtScancode: 0x50, extendedE0: true), // Down
    0x52 => (xtScancode: 0x48, extendedE0: true), // Up
    0xe0 => (xtScancode: 0x1d, extendedE0: false), // Left Ctrl
    0xe1 => (xtScancode: 0x2a, extendedE0: false), // Left Shift
    0xe2 => (xtScancode: 0x38, extendedE0: false), // Left Alt
    0xe3 => (xtScancode: 0x5b, extendedE0: true), // Left Super
    0xe4 => (xtScancode: 0x1d, extendedE0: true), // Right Ctrl
    0xe5 => (xtScancode: 0x36, extendedE0: false), // Right Shift
    0xe6 => (xtScancode: 0x38, extendedE0: true), // Right Alt
    0xe7 => (xtScancode: 0x5c, extendedE0: true), // Right Super
    _ => null,
  };
}

/// 将 USB HID 按键直接编码为 `0x02` XT 扫描码帧；不在键盘页上的未知键返回 `null`。
DesktopControlFrame? encodeUsbHidKeyFrame({
  required int usbHidUsage,
  required bool down,
}) {
  final mapped = usbHidToXtScancode(usbHidUsage);
  if (mapped == null) return null;
  return encodeKeyScancodeFrame(
    xtScancode: mapped.xtScancode,
    down: down,
    extendedE0: mapped.extendedE0,
  );
}

/// 生成一键 `Ctrl + Alt + Del` 原子扫描码序列（按下顺序与释放顺序严格对称）。
List<DesktopControlFrame> encodeCtrlAltDelChord() => [
      encodeVirtualKeyFrame(DesktopVirtualKey.ctrlLeft, down: true),
      encodeVirtualKeyFrame(DesktopVirtualKey.altLeft, down: true),
      encodeVirtualKeyFrame(DesktopVirtualKey.delete, down: true),
      encodeVirtualKeyFrame(DesktopVirtualKey.delete, down: false),
      encodeVirtualKeyFrame(DesktopVirtualKey.altLeft, down: false),
      encodeVirtualKeyFrame(DesktopVirtualKey.ctrlLeft, down: false),
    ];

/// 将任意 ASCII 字母/数字字符映射为单键 XT Scancode（供移动端挂载 `Ctrl`/`Alt` 修饰键栏后点击软键盘字母触发组合快捷键）。
({int xtScancode, bool extendedE0})? asciiBasicKeyToXtScancode(int rune) {
  if (rune >= 0x41 && rune <= 0x5a) {
    return usbHidToXtScancode(0x04 + (rune - 0x41));
  }
  if (rune >= 0x61 && rune <= 0x7a) {
    return usbHidToXtScancode(0x04 + (rune - 0x61));
  }
  if (rune >= 0x31 && rune <= 0x39) {
    return usbHidToXtScancode(0x1e + (rune - 0x31));
  }
  if (rune == 0x30) {
    return usbHidToXtScancode(0x27);
  }
  return null;
}

/// 移动端虚拟修饰键栏状态机（单次锁存 / 双击常驻，确保 `Ctrl+C`、`Alt+Tab` 与中文输入法互不干扰）。
enum ModifierLatchState {
  off,
  latchedOnce,
  locked,
}

class DesktopModifierLatchBar {
  final Map<DesktopVirtualKey, ModifierLatchState> _states = {
    DesktopVirtualKey.ctrlLeft: ModifierLatchState.off,
    DesktopVirtualKey.altLeft: ModifierLatchState.off,
    DesktopVirtualKey.shiftLeft: ModifierLatchState.off,
    DesktopVirtualKey.superLeft: ModifierLatchState.off,
  };

  ModifierLatchState stateOf(DesktopVirtualKey modifier) =>
      _states[modifier] ?? ModifierLatchState.off;

  bool get hasActiveChordModifier =>
      stateOf(DesktopVirtualKey.ctrlLeft) != ModifierLatchState.off ||
      stateOf(DesktopVirtualKey.altLeft) != ModifierLatchState.off ||
      stateOf(DesktopVirtualKey.superLeft) != ModifierLatchState.off;

  /// 点击一次进入 `latchedOnce`（发出修饰键按下帧），再点升级为 `locked`，第三次点击释放（发出抬起帧）。
  List<DesktopControlFrame> tapModifier(DesktopVirtualKey modifier) {
    final current = stateOf(modifier);
    switch (current) {
      case ModifierLatchState.off:
        _states[modifier] = ModifierLatchState.latchedOnce;
        return [encodeVirtualKeyFrame(modifier, down: true)];
      case ModifierLatchState.latchedOnce:
        _states[modifier] = ModifierLatchState.locked;
        return const [];
      case ModifierLatchState.locked:
        _states[modifier] = ModifierLatchState.off;
        return [encodeVirtualKeyFrame(modifier, down: false)];
    }
  }

  /// 在敲击一个虚拟键或基础键后，自动释放所有 `latchedOnce` 态的修饰键。
  List<DesktopControlFrame> triggerVirtualKeyTap(DesktopVirtualKey key) {
    final out = <DesktopControlFrame>[
      encodeVirtualKeyFrame(key, down: true),
      encodeVirtualKeyFrame(key, down: false),
      ..._drainLatchedOnce(),
    ];
    return out;
  }

  /// 路由软键盘 `TextInput` 提交：
  /// - 若当前挂载了 `Ctrl`/`Alt`/`Super` 且提交的是单个基础 ASCII 键（如 `'c'`），自动转译为硬件 XT Scancode 组合键；
  /// - 否则走 `0x03 ImeUnicodeCommit` Unicode 直输通道（完美支撑中文词组、全角标点与多语种文本）。
  List<DesktopControlFrame> routeSoftKeyboardText(String committedText) {
    if (committedText.isEmpty) return const [];
    final runes = committedText.runes.toList(growable: false);
    if (hasActiveChordModifier && runes.length == 1) {
      final mapped = asciiBasicKeyToXtScancode(runes.single);
      if (mapped != null) {
        return [
          encodeKeyScancodeFrame(
            xtScancode: mapped.xtScancode,
            down: true,
            extendedE0: mapped.extendedE0,
          ),
          encodeKeyScancodeFrame(
            xtScancode: mapped.xtScancode,
            down: false,
            extendedE0: mapped.extendedE0,
          ),
          ..._drainLatchedOnce(),
        ];
      }
    }
    return [
      ...encodeImeUnicodeCommits(committedText),
      ..._drainLatchedOnce(),
    ];
  }

  List<DesktopControlFrame> releaseAll() {
    final out = <DesktopControlFrame>[];
    for (final entry in _states.entries.toList()) {
      if (entry.value != ModifierLatchState.off) {
        _states[entry.key] = ModifierLatchState.off;
        out.add(encodeVirtualKeyFrame(entry.key, down: false));
      }
    }
    return out;
  }

  List<DesktopControlFrame> _drainLatchedOnce() {
    final out = <DesktopControlFrame>[];
    for (final entry in _states.entries.toList()) {
      if (entry.value == ModifierLatchState.latchedOnce) {
        _states[entry.key] = ModifierLatchState.off;
        out.add(encodeVirtualKeyFrame(entry.key, down: false));
      }
    }
    return out;
  }
}

/// 将任意长度的 UTF-8 文本按 Unicode 标量值（`runes`）安全切分为若干个 `<= 1024` 字节的 `0x03` IME 提交帧，
/// 绝不截断多字节汉字或 Emoji 代理对。
List<DesktopControlFrame> encodeImeUnicodeCommits(String text) {
  if (text.isEmpty) return const [];
  final fullBytes = utf8.encode(text);
  if (fullBytes.length <= maxImeCommitBytes) {
    return [
      DesktopControlFrame(
        type: DesktopControlFrameType.imeUnicodeCommit,
        payload: Uint8List.fromList(fullBytes),
      ),
    ];
  }

  final out = <DesktopControlFrame>[];
  final chunk = BytesBuilder(copy: false);
  for (final rune in text.runes) {
    final encodedRune = utf8.encode(String.fromCharCode(rune));
    if (chunk.length + encodedRune.length > maxImeCommitBytes &&
        chunk.length > 0) {
      out.add(
        DesktopControlFrame(
          type: DesktopControlFrameType.imeUnicodeCommit,
          payload: chunk.takeBytes(),
        ),
      );
    }
    chunk.add(encodedRune);
  }
  if (chunk.length > 0) {
    out.add(
      DesktopControlFrame(
        type: DesktopControlFrameType.imeUnicodeCommit,
        payload: chunk.takeBytes(),
      ),
    );
  }
  return out;
}

/// 按显式开关门控编码 `0x04` 剪贴板文本帧；当 [clipboardEnabled] 为 `false` 时返回 `null`（绝不静默同步系统剪贴板）。
DesktopControlFrame? encodeClipboardFrame(
  String text, {
  required bool clipboardEnabled,
}) {
  if (!clipboardEnabled || text.isEmpty) return null;
  final bytes = utf8.encode(text);
  if (bytes.length > DesktopControlFrame.maxPayloadBytes) {
    throw ArgumentError('剪贴板帧文本超出单帧 65535 字节上限');
  }
  return DesktopControlFrame(
    type: DesktopControlFrameType.clipboardText,
    payload: Uint8List.fromList(bytes),
  );
}

/// 解码引擎 → 宿主的 `0x81 RemoteGeometryChanged` 帧。
class DecodedRemoteGeometry {
  const DecodedRemoteGeometry({
    required this.width,
    required this.height,
    required this.cursorKind,
    required this.flags,
  });

  factory DecodedRemoteGeometry.fromFrame(DesktopControlFrame frame) {
    if (frame.type != DesktopControlFrameType.remoteGeometryChanged ||
        frame.payload.length != 8) {
      throw const FormatException('远端几何变更帧长度无效');
    }
    final view = ByteData.sublistView(frame.payload);
    return DecodedRemoteGeometry(
      width: view.getUint16(0, Endian.little),
      height: view.getUint16(2, Endian.little),
      cursorKind: view.getUint16(4, Endian.little),
      flags: view.getUint16(6, Endian.little),
    );
  }

  final int width;
  final int height;
  final int cursorKind;
  final int flags;
}

/// 解码引擎 → 宿主的 `0x82 MetricsSample` 帧。
class DecodedMetricsSample {
  const DecodedMetricsSample({
    required this.fpsX10,
    required this.rttMs,
    required this.kbps,
  });

  factory DecodedMetricsSample.fromFrame(DesktopControlFrame frame) {
    if (frame.type != DesktopControlFrameType.metricsSample ||
        frame.payload.length != 8) {
      throw const FormatException('遥测采样帧长度无效');
    }
    final view = ByteData.sublistView(frame.payload);
    return DecodedMetricsSample(
      fpsX10: view.getUint16(0, Endian.little),
      rttMs: view.getUint16(2, Endian.little),
      kbps: view.getUint32(4, Endian.little),
    );
  }

  final int fpsX10;
  final int rttMs;
  final int kbps;
}
