// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

import 'dart:typed_data';

/// 内嵌远程桌面协议族标识（ADR-16 §4.2）。
enum DesktopProtocolKind {
  rdp('rdp'),
  vnc('vnc'),
  proxmoxVnc('proxmox-vnc'),
  rustdeskDirect('rustdesk-direct');

  const DesktopProtocolKind(this.wire);
  final String wire;
}

/// 打开画面会话时传给引擎（内置 Rust FFI 或 AIDL v1.1 插件）的不可变配置快照。
///
/// 凭据（[ephemeralSecret]）仅存在于本次打开调用的内存参数中：
/// Dart 与原生/Binder 两侧在握手消费后必须立即执行 [wipeSecret] 清零。
class DesktopSurfaceOpenSpec {
  DesktopSurfaceOpenSpec({
    required this.protocol,
    required this.initialWidthPx,
    required this.initialHeightPx,
    required this.densityDpi,
    this.username,
    this.domain,
    this.ephemeralSecret,
    this.nlaRequired = true,
    this.viewOnly = false,
    this.clipboardEnabled = false,
    this.audioPlaybackEnabled = true,
  }) {
    if (initialWidthPx < 1 ||
        initialWidthPx > maxSurfaceDimensionPx ||
        initialHeightPx < 1 ||
        initialHeightPx > maxSurfaceDimensionPx) {
      throw ArgumentError('Surface 初始分辨率越界：${initialWidthPx}x$initialHeightPx');
    }
    if (densityDpi < 60 || densityDpi > 1200) {
      throw ArgumentError.value(densityDpi, 'densityDpi', 'DPI 必须在 60–1200 之间');
    }
    _checkOptionalText(username, 'username', max: 256);
    _checkOptionalText(domain, 'domain', max: 256);
  }

  static const maxSurfaceDimensionPx = 16384;
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  final DesktopProtocolKind protocol;
  final int initialWidthPx;
  final int initialHeightPx;
  final int densityDpi;
  final String? username;
  final String? domain;

  /// 当次会话口令或一次性票据的 UTF-8 字节，调用完成后立即由发送方擦除。
  final Uint8List? ephemeralSecret;
  final bool nlaRequired;
  final bool viewOnly;
  final bool clipboardEnabled;
  final bool audioPlaybackEnabled;

  static void _checkOptionalText(
    String? value,
    String name, {
    required int max,
  }) {
    if (value == null) return;
    if (value.trim().isEmpty ||
        value.length > max ||
        _control.hasMatch(value)) {
      throw ArgumentError.value(value, name, '$name 不能为空、超长或含控制字符');
    }
  }

  /// 原地清零当次会话秘密材料，防止残留在 Dart 堆上。
  void wipeSecret() {
    final secret = ephemeralSecret;
    if (secret != null) {
      secret.fillRange(0, secret.length, 0);
    }
  }

  /// 调试输出绝不携带 [ephemeralSecret] 内容或长度。
  @override
  String toString() =>
      'DesktopSurfaceOpenSpec(protocol: ${protocol.wire}, '
      '${initialWidthPx}x$initialHeightPx@${densityDpi}dpi, '
      'secret: ${ephemeralSecret == null ? 'none' : '<redacted>'})';
}

/// `controlStream` 上的二进制帧类型（4 字节小端帧头：`[u8 frameType, u8 flags, u16 payloadLenLE]`）。
///
/// 高频触控、扫描码与用户显式触发的文本收发全部走 `controlStream` socketpair，
/// 避免逐事件穿越 Android Binder 造成抖动或线程饥饿。
enum DesktopControlFrameType {
  /// 宿主 → 引擎：指针移动 / 按键 / 滚轮（16 字节定长负载）。
  pointerEvent(0x01),

  /// 宿主 → 引擎：硬件按键与修饰键栏 XT Set 1 扫描码（4 字节定长负载）。
  keyScancode(0x02),

  /// 宿主 → 引擎：软键盘 IME 提交的 UTF-8 文本（最大 1024 字节，支撑中文/多语种输入）。
  imeUnicodeCommit(0x03),

  /// 双向（仅当 `own-session-input-output` 获批且端点 `clipboardEnabled == true` 时由用户触发）：UTF-8 文本传输。
  clipboardText(0x04),

  /// 引擎 → 宿主：远端桌面真实分辨率或鼠标光标形态变更通知（8 字节负载）。
  remoteGeometryChanged(0x81),

  /// 引擎 → 宿主：帧率与延迟遥测采样（8 字节负载）。
  metricsSample(0x82);

  const DesktopControlFrameType(this.code);
  final int code;

  static DesktopControlFrameType? fromCode(int code) {
    for (final value in values) {
      if (value.code == code) return value;
    }
    return null;
  }
}

/// `controlStream` 上的一帧二进制消息。
class DesktopControlFrame {
  DesktopControlFrame({
    required this.type,
    required this.payload,
    this.flags = 0,
  }) {
    if (flags < 0 || flags > 0xff) {
      throw RangeError.range(flags, 0, 0xff, 'flags');
    }
    if (payload.length > maxPayloadBytes) {
      throw RangeError.range(
        payload.length,
        0,
        maxPayloadBytes,
        'payload.length',
      );
    }
  }

  static const headerBytes = 4;

  /// 单帧最大负载严格限制为 64 KiB（`u16` 上限为 65535，取 65535 以内对齐上限 64 KiB - 1 或 65535；
  /// 这里固定 65535 字节以完整利用 u16 帧长字段且杜绝无界缓冲分配）。
  static const maxPayloadBytes = 0xffff;

  final DesktopControlFrameType type;
  final int flags;
  final Uint8List payload;

  /// 编码为 `[u8 type, u8 flags, u16 lenLE, ...payload]`。
  Uint8List encode() {
    final out = Uint8List(headerBytes + payload.length);
    final header = ByteData.sublistView(out, 0, headerBytes);
    header.setUint8(0, type.code);
    header.setUint8(1, flags);
    header.setUint16(2, payload.length, Endian.little);
    out.setRange(headerBytes, out.length, payload);
    return out;
  }
}

/// 流式解析 `controlStream` 字节块的有界解码器。
///
/// 支持任意粘包/半包切分；遇到未知 `frameType` 立即抛 [FormatException]，不静默吞帧。
class DesktopControlFrameDecoder {
  final _buffer = BytesBuilder(copy: false);

  int get bufferedBytes => _buffer.length;

  List<DesktopControlFrame> addChunk(Uint8List chunk) {
    if (chunk.isEmpty) return const [];
    _buffer.add(chunk);
    final all = _buffer.takeBytes();
    final frames = <DesktopControlFrame>[];
    var offset = 0;

    while (all.length - offset >= DesktopControlFrame.headerBytes) {
      final header = ByteData.sublistView(
        all,
        offset,
        offset + DesktopControlFrame.headerBytes,
      );
      final typeCode = header.getUint8(0);
      final type = DesktopControlFrameType.fromCode(typeCode);
      if (type == null) {
        throw FormatException(
          'Unknown DesktopControlFrameType: 0x${typeCode.toRadixString(16)}',
        );
      }
      final flags = header.getUint8(1);
      final len = header.getUint16(2, Endian.little);
      final frameEnd = offset + DesktopControlFrame.headerBytes + len;
      if (all.length < frameEnd) {
        break;
      }
      final payload = Uint8List.fromList(
        Uint8List.sublistView(
          all,
          offset + DesktopControlFrame.headerBytes,
          frameEnd,
        ),
      );
      frames.add(
        DesktopControlFrame(type: type, flags: flags, payload: payload),
      );
      offset = frameEnd;
    }

    if (offset < all.length) {
      _buffer.add(Uint8List.sublistView(all, offset));
    }
    return frames;
  }
}

/// 统一内嵌桌面运行时抽象（内置 `shun-desktop-core` FFI 与 Android AIDL v1.1 插件共用）。
abstract interface class DesktopSurfaceRuntime {
  Future<DesktopSurfaceHandle> open({
    required String sessionHandle,
    required int generation,
    required DesktopSurfaceOpenSpec spec,
    required TunneledStreamEndpoint tunnel,
  });

  Future<void> resize({
    required String sessionHandle,
    required int generation,
    required int widthPx,
    required int heightPx,
    required int densityDpi,
  });

  void sendControlFrame({
    required String sessionHandle,
    required int generation,
    required DesktopControlFrame frame,
  });

  Future<void> close({required String sessionHandle, required int generation});
}

class DesktopSurfaceHandle {
  const DesktopSurfaceHandle({
    required this.sessionHandle,
    required this.generation,
    required this.flutterTextureId,
    required this.incomingFrames,
  });

  final String sessionHandle;
  final int generation;

  /// Flutter `Texture(textureId: flutterTextureId)` 直接挂载渲染，零 PlatformView 嵌套。
  final int flutterTextureId;

  /// 来自引擎的控制/遥测帧流。
  final Stream<DesktopControlFrame> incomingFrames;
}

/// 由宿主 `TunnelSupervisor` 拨通的受控连接端点（零本地 TCP 监听端口）。
sealed class TunneledStreamEndpoint {
  const TunneledStreamEndpoint();
}

/// Android / Linux / macOS 原生匿名 `socketpair` 的一端文件描述符。
final class SocketPairFdEndpoint extends TunneledStreamEndpoint {
  const SocketPairFdEndpoint(this.detachedFd);
  final int detachedFd;
}

/// 纯 Dart / 跨平台内存双向字节流。
final class InMemoryStreamEndpoint extends TunneledStreamEndpoint {
  const InMemoryStreamEndpoint({required this.inbound, required this.outbound});
  final Stream<Uint8List> inbound;
  final Sink<Uint8List> outbound;
}
