// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:ffi';
import 'dart:io' as io;

import 'package:flutter/services.dart';
import 'package:plugin_api/plugin_api.dart';

import '../../domain/models/host_endpoint.dart';
import '../transport/posix_socketpair.dart';
import 'shun_desktop_ffi.dart';

/// 单帧 RGBA8888 脏矩形采样（供桌面端、无头测试以及非 Android 纹理渲染层直接消费）。
class DesktopRgbaFrame {
  const DesktopRgbaFrame({
    required this.seq,
    required this.width,
    required this.height,
    required this.cursorKind,
    required this.dirtyX,
    required this.dirtyY,
    required this.dirtyW,
    required this.dirtyH,
    required this.rgbaBytes,
  });

  final int seq;
  final int width;
  final int height;
  final int cursorKind;
  final int dirtyX;
  final int dirtyY;
  final int dirtyW;
  final int dirtyH;
  final Uint8List rgbaBytes;
}

/// 不属于通用 [DesktopSurfaceOpenSpec] 的协议附加公开元数据（不含任何敏感凭据）。
class BuiltinDesktopEndpointOptions {
  const BuiltinDesktopEndpointOptions({
    this.vncColorDepth = VncColorDepth.trueColor24,
    this.proxmoxNode,
    this.proxmoxGuestKind,
    this.proxmoxVmid,
  });

  factory BuiltinDesktopEndpointOptions.fromEndpoint(HostEndpoint endpoint) =>
      switch (endpoint.protocol) {
        VncEndpointConfig(:final colorDepth) =>
          BuiltinDesktopEndpointOptions(vncColorDepth: colorDepth),
        ProxmoxVncEndpointConfig(:final node, :final guestKind, :final vmid) =>
          BuiltinDesktopEndpointOptions(
            proxmoxNode: node,
            proxmoxGuestKind: guestKind,
            proxmoxVmid: vmid,
          ),
        _ => const BuiltinDesktopEndpointOptions(),
      };

  final VncColorDepth vncColorDepth;
  final String? proxmoxNode;
  final ProxmoxGuestKind? proxmoxGuestKind;
  final int? proxmoxVmid;
}

/// GPU 表面纹理分配抽象（Android 默认对接 `top.xdwa.shun/desktop_surface` `SurfaceProducer`）。
abstract interface class DesktopGpuSurfaceAllocator {
  Future<int> createAndAttachSurface({
    required int nativeSessionId,
    required int widthPx,
    required int heightPx,
  });

  Future<void> resizeSurface({
    required int nativeSessionId,
    required int widthPx,
    required int heightPx,
  });

  Future<void> releaseSurface({required int nativeSessionId});
}

/// Android 平台 `TextureRegistry.SurfaceProducer` -> JNI `ANativeWindow` 分配器。
final class AndroidSurfaceProducerAllocator
    implements DesktopGpuSurfaceAllocator {
  const AndroidSurfaceProducerAllocator([
    this._channel = const MethodChannel('top.xdwa.shun/desktop_surface'),
  ]);

  final MethodChannel _channel;

  @override
  Future<int> createAndAttachSurface({
    required int nativeSessionId,
    required int widthPx,
    required int heightPx,
  }) async {
    final res = await _channel.invokeMapMethod<String, Object?>(
      'createSurface',
      <String, Object?>{
        'sessionId': nativeSessionId,
        'widthPx': widthPx,
        'heightPx': heightPx,
      },
    );
    final textureId = res?['textureId'];
    if (textureId is! int) {
      throw StateError('创建 Android GPU 渲染表面失败');
    }
    return textureId;
  }

  @override
  Future<void> resizeSurface({
    required int nativeSessionId,
    required int widthPx,
    required int heightPx,
  }) =>
      _channel.invokeMethod<void>(
        'resizeSurface',
        <String, Object?>{
          'sessionId': nativeSessionId,
          'widthPx': widthPx,
          'heightPx': heightPx,
        },
      );

  @override
  Future<void> releaseSurface({required int nativeSessionId}) =>
      _channel.invokeMethod<void>(
        'releaseSurface',
        <String, Object?>{'sessionId': nativeSessionId},
      );
}

/// 基于 `crates/shun-desktop-core` FFI 的内置跨平台远程桌面运行时（ADR-16 §2.1 & §5.1）。
/// 可选 RGBA8888 脏矩形帧流接口（桌面端与无头回退渲染器订阅此流实时合成 `RawImage`）。
abstract interface class DesktopRgbaFrameSource {
  Stream<DesktopRgbaFrame>? frameStreamOf(String sessionHandle);
}

final class BuiltinRustDesktopEngine
    implements DesktopSurfaceRuntime, DesktopRgbaFrameSource {
  BuiltinRustDesktopEngine({
    ShunDesktopCoreBindings? bindings,
    String? libraryPath,
    DesktopGpuSurfaceAllocator? gpuSurfaceAllocator,
    this.framePollInterval = const Duration(milliseconds: 12),
  })  : _injectedBindings = bindings,
        _libraryPath = libraryPath,
        _gpuAllocator = gpuSurfaceAllocator ??
            (io.Platform.isAndroid
                ? const AndroidSurfaceProducerAllocator()
                : null);

  final ShunDesktopCoreBindings? _injectedBindings;
  final String? _libraryPath;
  ShunDesktopCoreBindings? _loadedBindings;
  final DesktopGpuSurfaceAllocator? _gpuAllocator;

  ShunDesktopCoreBindings get _bindings =>
      _injectedBindings ??
      (_loadedBindings ??=
          ShunDesktopCoreBindings.load(libraryPath: _libraryPath));
  final Duration framePollInterval;

  final Map<(String, int), BuiltinDesktopEndpointOptions> _pendingOptions = {};
  final Map<String, _ActiveBuiltinDesktopSession> _sessions = {};
  int _nextFallbackTextureId = 10000;

  /// 为即将调用的 [open] 预登记 VNC 色深或 Proxmox 节点/VMID 等非敏感端点参数。
  void registerEndpointOptions({
    required String sessionHandle,
    required int generation,
    required BuiltinDesktopEndpointOptions options,
  }) {
    _pendingOptions[(sessionHandle, generation)] = options;
  }

  /// 读取会话当前 RGBA8888 脏矩形帧流（供桌面端/测试直接订阅实时渲染像素）。
  @override
  Stream<DesktopRgbaFrame>? frameStreamOf(String sessionHandle) =>
      _sessions[sessionHandle]?.frameController.stream;

  /// 读取会话最近一次底层协议诊断错误（若会话处于失败态）。
  String? lastErrorOf(String sessionHandle) =>
      _sessions[sessionHandle]?.lastError;

  bool isSessionActive(String sessionHandle) =>
      _sessions.containsKey(sessionHandle);

  @override
  Future<DesktopSurfaceHandle> open({
    required String sessionHandle,
    required int generation,
    required DesktopSurfaceOpenSpec spec,
    required TunneledStreamEndpoint tunnel,
  }) async {
    final extra = _pendingOptions.remove((sessionHandle, generation)) ??
        const BuiltinDesktopEndpointOptions();

    PosixSocketPairBridge? ownedTunnelBridge;
    int tunnelFd = -1;
    bool tunnelFdHandedToRust = false;
    PosixDetachedFdClient? controlHostClient;
    int controlPeerFd = -1;
    bool controlFdHandedToRust = false;
    int nativeSessionId = 0;

    try {
      if (!PosixSocketPairBridge.isSupported) {
        throw UnsupportedError('当前平台不支持内置远程桌面引擎');
      }
      if (_sessions.containsKey(sessionHandle)) {
        throw StateError('画面会话句柄已被占用');
      }

      final (protocolCode, flags, pveNode, pveVmid) = _resolveFfiProtocol(
        spec,
        extra,
      );

      switch (tunnel) {
        case SocketPairFdEndpoint(:final detachedFd):
          tunnelFd = detachedFd;
        case InMemoryStreamEndpoint(:final inbound, :final outbound):
          ownedTunnelBridge = await PosixSocketPairBridge.connect(
            inboundFromRemote: inbound,
            sendToRemote: outbound.add,
            closeRemote: () async => outbound.close(),
            onBroken: (_) {},
          );
          tunnelFd = ownedTunnelBridge.takePeerFd();
      }

      final controlPair = await PosixDetachedFdClient.createDetachedPair();
      controlHostClient = controlPair.hostClient;
      controlPeerFd = controlPair.peerFd;

      // 调用一旦进入 `shun_desktop_open_fd`，`tunnelFd` 与 `controlPeerFd` 的关闭所有权即移交 Rust。
      tunnelFdHandedToRust = true;
      controlFdHandedToRust = true;
      final opened = _bindings.openSessionFd(
        protocolCode: protocolCode,
        tunnelFd: tunnelFd,
        controlFd: controlPeerFd,
        widthPx: spec.initialWidthPx,
        heightPx: spec.initialWidthPx > 0 ? spec.initialHeightPx : 1,
        densityDpi: spec.densityDpi,
        flags: flags,
        username: spec.username,
        domain: spec.domain,
        proxmoxNode: pveNode,
        proxmoxVmid: pveVmid,
        secret: spec.ephemeralSecret,
      );
      if (opened.sessionId <= 0) {
        final detail = opened.errorMessage;
        throw StateError(
          (detail == null || detail.isEmpty) ? '启动内置远程桌面会话失败' : detail,
        );
      }
      nativeSessionId = opened.sessionId;

      final allocator = _gpuAllocator;
      final int textureId;
      final bool hasGpuSurface;
      if (allocator != null) {
        textureId = await allocator.createAndAttachSurface(
          nativeSessionId: nativeSessionId,
          widthPx: spec.initialWidthPx,
          heightPx: spec.initialHeightPx,
        );
        hasGpuSurface = true;
      } else {
        textureId = _nextFallbackTextureId++;
        hasGpuSurface = false;
      }

      final active = _ActiveBuiltinDesktopSession(
        sessionHandle: sessionHandle,
        generation: generation,
        nativeSessionId: nativeSessionId,
        textureId: textureId,
        hasGpuSurface: hasGpuSurface,
        bindings: _bindings,
        gpuAllocator: allocator,
        controlClient: controlHostClient,
        tunnelBridge: ownedTunnelBridge,
        pollInterval: framePollInterval,
        onAutoTerminated: () {
          final current = _sessions[sessionHandle];
          if (current != null && current.nativeSessionId == nativeSessionId) {
            _sessions.remove(sessionHandle);
          }
        },
      );
      _sessions[sessionHandle] = active;
      active.start();

      return DesktopSurfaceHandle(
        sessionHandle: sessionHandle,
        generation: generation,
        flutterTextureId: textureId,
        incomingFrames: active.incomingFramesController.stream,
      );
    } catch (_) {
      if (nativeSessionId > 0) {
        (_injectedBindings ?? _loadedBindings)?.close(nativeSessionId);
      }
      if (!controlFdHandedToRust && controlPeerFd >= 0) {
        PosixDetachedFdClient.closeRawFd(controlPeerFd);
      }
      if (!tunnelFdHandedToRust && tunnelFd >= 0) {
        PosixDetachedFdClient.closeRawFd(tunnelFd);
      }
      if (controlHostClient != null) {
        await controlHostClient.close();
      }
      if (ownedTunnelBridge != null) {
        await ownedTunnelBridge.close();
      }
      rethrow;
    } finally {
      // 红线 6：无论打开成败，Dart 侧临时口令缓冲一律在返回前原地清零。
      spec.wipeSecret();
    }
  }

  @override
  Future<void> resize({
    required String sessionHandle,
    required int generation,
    required int widthPx,
    required int heightPx,
    required int densityDpi,
  }) async {
    final active = _requireSession(sessionHandle, generation);
    if (active.hasGpuSurface && active.gpuAllocator != null) {
      await active.gpuAllocator!.resizeSurface(
        nativeSessionId: active.nativeSessionId,
        widthPx: widthPx,
        heightPx: heightPx,
      );
    }
    final rc = _bindings.resize(
      active.nativeSessionId,
      widthPx,
      heightPx,
      densityDpi,
    );
    if (rc != 0) {
      throw StateError('调整桌面画面分辨率失败');
    }
  }

  @override
  void sendControlFrame({
    required String sessionHandle,
    required int generation,
    required DesktopControlFrame frame,
  }) {
    final active = _sessions[sessionHandle];
    if (active == null || active.generation != generation || active.isClosed) {
      return;
    }
    active.enqueueControlBytes(frame.encode());
  }

  @override
  Future<void> close({
    required String sessionHandle,
    required int generation,
  }) async {
    final active = _sessions[sessionHandle];
    if (active == null || active.generation != generation) {
      return;
    }
    _sessions.remove(sessionHandle);
    await active.dispose();
  }

  Future<void> disposeAll() async {
    _pendingOptions.clear();
    final entries = _sessions.values.toList(growable: false);
    _sessions.clear();
    for (final entry in entries) {
      await entry.dispose();
    }
  }

  _ActiveBuiltinDesktopSession _requireSession(
    String sessionHandle,
    int generation,
  ) {
    final active = _sessions[sessionHandle];
    if (active == null || active.generation != generation || active.isClosed) {
      throw StateError('桌面画面会话不存在或代次已失效');
    }
    return active;
  }

  (int, int, String?, int) _resolveFfiProtocol(
    DesktopSurfaceOpenSpec spec,
    BuiltinDesktopEndpointOptions extra,
  ) {
    var flags = 0;
    if (spec.nlaRequired) flags |= ffiFlagNlaRequired;
    if (spec.viewOnly) flags |= ffiFlagViewOnly;
    if (spec.clipboardEnabled) flags |= ffiFlagClipboardEnabled;
    if (spec.audioPlaybackEnabled) flags |= ffiFlagAudioEnabled;
    switch (extra.vncColorDepth) {
      case VncColorDepth.trueColor24:
        break;
      case VncColorDepth.highColor16:
        flags |= ffiFlagVncHighColor16;
      case VncColorDepth.lowColor8:
        flags |= ffiFlagVncLowColor8;
    }

    switch (spec.protocol) {
      case DesktopProtocolKind.rdp:
        return (ffiProtocolRdp, flags, null, 0);
      case DesktopProtocolKind.vnc:
        return (ffiProtocolVnc, flags, null, 0);
      case DesktopProtocolKind.proxmoxVnc:
        final node = extra.proxmoxNode;
        final vmid = extra.proxmoxVmid;
        final kind = extra.proxmoxGuestKind ?? ProxmoxGuestKind.qemu;
        if (node == null || node.trim().isEmpty || vmid == null || vmid <= 0) {
          throw ArgumentError('Proxmox VNC 端点缺少节点名或 VMID 参数');
        }
        final code = kind == ProxmoxGuestKind.lxc
            ? ffiProtocolProxmoxVncLxc
            : ffiProtocolProxmoxVncQemu;
        return (code, flags, node, vmid);
      case DesktopProtocolKind.rustdeskDirect:
        throw UnsupportedError(
          'RustDesk 端点受 AGPL-3.0 隔离边界约束，不在内置远程桌面引擎内运行',
        );
    }
  }
}

final class _ActiveBuiltinDesktopSession {
  _ActiveBuiltinDesktopSession({
    required this.sessionHandle,
    required this.generation,
    required this.nativeSessionId,
    required this.textureId,
    required this.hasGpuSurface,
    required this.bindings,
    required this.gpuAllocator,
    required this.controlClient,
    required this.tunnelBridge,
    required this.pollInterval,
    required this.onAutoTerminated,
  });

  final String sessionHandle;
  final int generation;
  final int nativeSessionId;
  final int textureId;
  final bool hasGpuSurface;
  final ShunDesktopCoreBindings bindings;
  final DesktopGpuSurfaceAllocator? gpuAllocator;
  final PosixDetachedFdClient controlClient;
  final PosixSocketPairBridge? tunnelBridge;
  final Duration pollInterval;
  final void Function() onAutoTerminated;

  final incomingFramesController =
      StreamController<DesktopControlFrame>.broadcast();
  final frameController = StreamController<DesktopRgbaFrame>.broadcast();
  final _decoder = DesktopControlFrameDecoder();

  StreamSubscription<Uint8List>? _controlSub;
  Timer? _pollTimer;
  Pointer<ShunFrameMeta>? _metaPtr;
  Pointer<Uint8>? _rgbaPtr;
  int _rgbaCap = 0;
  int _lastSeenSeq = 0;
  String? lastError;
  bool _closed = false;
  Future<void>? _disposeFuture;
  Future<void> _writeChain = Future<void>.value();

  bool get isClosed => _closed;

  void start() {
    _metaPtr = bindings.allocateMeta();
    _controlSub = controlClient.stream.listen(
      (chunk) {
        if (_closed) return;
        try {
          final frames = _decoder.addChunk(chunk);
          for (final frame in frames) {
            if (!incomingFramesController.isClosed) {
              incomingFramesController.add(frame);
            }
          }
        } on FormatException catch (error, stackTrace) {
          if (!incomingFramesController.isClosed) {
            incomingFramesController.addError(error, stackTrace);
          }
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!incomingFramesController.isClosed) {
          incomingFramesController.addError(error, stackTrace);
        }
      },
      onDone: () {
        if (!_closed) {
          lastError ??= bindings.lastError(nativeSessionId);
          onAutoTerminated();
          unawaited(dispose());
        }
      },
    );

    _pollTimer = Timer.periodic(pollInterval, (_) => _pollOnce());
  }

  void enqueueControlBytes(Uint8List encoded) {
    if (_closed) return;
    _writeChain = _writeChain.then((_) async {
      if (_closed) return;
      try {
        await controlClient.write(encoded);
      } catch (_) {
        // 会话关闭期间忽略尾部控制流写入失败。
      }
    });
  }

  void _pollOnce() {
    if (_closed) return;
    final metaPtr = _metaPtr;
    if (metaPtr == null) return;

    var rc = bindings.pollFrame(
      nativeSessionId,
      _lastSeenSeq,
      metaPtr,
      _rgbaPtr ?? nullptr.cast<Uint8>(),
      _rgbaCap,
    );

    if (rc == ffiPollBufferTooSmall) {
      final needed = metaPtr.ref.requiredBytes;
      if (needed > 0) {
        if (_rgbaPtr != null) {
          bindings.freePointer(_rgbaPtr!);
          _rgbaPtr = null;
          _rgbaCap = 0;
        }
        _rgbaPtr = bindings.allocateBytes(needed);
        _rgbaCap = needed;
        rc = bindings.pollFrame(
          nativeSessionId,
          _lastSeenSeq,
          metaPtr,
          _rgbaPtr!,
          _rgbaCap,
        );
      }
    }

    if (rc == ffiPollCopied && _rgbaPtr != null) {
      final meta = metaPtr.ref;
      _lastSeenSeq = meta.seq;
      final byteLen = meta.requiredBytes;
      final copy = Uint8List.fromList(_rgbaPtr!.asTypedList(byteLen));
      if (!frameController.isClosed) {
        frameController.add(
          DesktopRgbaFrame(
            seq: meta.seq,
            width: meta.width,
            height: meta.height,
            cursorKind: meta.cursorKind,
            dirtyX: meta.dirtyX,
            dirtyY: meta.dirtyY,
            dirtyW: meta.dirtyW,
            dirtyH: meta.dirtyH,
            rgbaBytes: copy,
          ),
        );
      }
    }

    final status = metaPtr.ref.statusCode;
    if (rc == ffiPollErrNotFound ||
        status == ffiStatusClosed ||
        status == ffiStatusFailed) {
      if (status == ffiStatusFailed) {
        lastError = bindings.lastError(nativeSessionId);
      }
      onAutoTerminated();
      unawaited(dispose());
    }
  }

  Future<void> dispose() => _disposeFuture ??= _doDispose();

  Future<void> _doDispose() async {
    _closed = true;
    _pollTimer?.cancel();
    _pollTimer = null;

    if (hasGpuSurface && gpuAllocator != null) {
      try {
        await gpuAllocator!.releaseSurface(nativeSessionId: nativeSessionId);
      } catch (_) {}
    }

    bindings.close(nativeSessionId);

    final sub = _controlSub;
    _controlSub = null;
    if (sub != null) {
      await sub.cancel();
    }
    await controlClient.close();
    if (tunnelBridge != null) {
      await tunnelBridge!.close();
    }

    if (_rgbaPtr != null) {
      bindings.freePointer(_rgbaPtr!);
      _rgbaPtr = null;
      _rgbaCap = 0;
    }
    if (_metaPtr != null) {
      bindings.freePointer(_metaPtr!);
      _metaPtr = null;
    }

    if (!incomingFramesController.isClosed) {
      await incomingFramesController.close();
    }
    if (!frameController.isClosed) {
      await frameController.close();
    }
  }
}
