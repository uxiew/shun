// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:plugin_api/plugin_api.dart';
import 'package:uuid/uuid.dart';

import '../../domain/desktop/desktop_input_encoder.dart';
import '../../domain/models/host.dart';
import '../../domain/models/vault.dart';
import '../../domain/vault/credential_identity.dart';
import '../../domain/vault/vault_secrets.dart';
import '../../infrastructure/desktop/android_aidl_desktop_engine.dart';
import '../../infrastructure/desktop/builtin_rust_desktop_engine.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../connection/tunnel_supervisor.dart';
import '../plugins/plugin_discovery.dart';
import '../plugins/plugin_registry.dart';
import '../vault/credential_availability.dart';
import '../vault/vault_controller.dart';

/// 内嵌远程桌面工作台会话阶段（ADR-16 §2.4 & §6 RDESK-4）。
enum RemoteDesktopPhase {
  connecting,
  active,
  interrupted,
  failed,
  closed,
}

/// 交互式一次性远控口令询问器（返回 UTF-8 字节，消费后立即原地清零；取消时返回 `null`）。
typedef RemoteDesktopSecretPrompter = Future<Uint8List?> Function({
  required HostProfile host,
  required HostEndpoint endpoint,
  String? username,
});

/// 隧道拨号与画面引擎注入钩子（默认由 `TunnelSupervisor` + `BuiltinRustDesktopEngine` / `AndroidAidlDesktopEngine` 提供）。
typedef DesktopTunnelOpener
    = Future<ManagedTunnelSession<TunneledStreamEndpoint>> Function({
  required HostProfile host,
  required HostEndpoint endpoint,
  required HostKeyVerifier verifyHostKey,
  KeyboardInteractiveHandler? keyboardInteractive,
  ConnectionAttempt? attempt,
});

/// 内嵌远程桌面工作台不可变状态快照。
class RemoteDesktopSessionState {
  const RemoteDesktopSessionState({
    required this.phase,
    required this.generation,
    required this.remoteWidth,
    required this.remoteHeight,
    required this.viewOnly,
    required this.clipboardEnabled,
    this.sessionHandle,
    this.flutterTextureId,
    this.rendersViaGpuTexture = true,
    this.rgbaFramebuffer,
    this.frameSeq = 0,
    this.cursorKind = 0,
    this.fpsX10 = 0,
    this.rttMs = 0,
    this.kbps = 0,
    this.reusedTunnel = false,
    this.errorMessage,
    this.remoteClipboardText,
  });

  final RemoteDesktopPhase phase;
  final int generation;
  final String? sessionHandle;
  final int? flutterTextureId;

  /// 为 `true` 时画布直接挂载 `Texture(textureId: flutterTextureId)`（Android `SurfaceProducer` / AIDL `Surface` 零拷贝渲染）；
  /// 为 `false` 时（桌面端 / 无头 Widget 测试回退路径）同时提供 [rgbaFramebuffer] 实时像素帧合成。
  final bool rendersViaGpuTexture;
  final Uint8List? rgbaFramebuffer;
  final int frameSeq;

  final int remoteWidth;
  final int remoteHeight;
  final int cursorKind;
  final int fpsX10;
  final int rttMs;
  final int kbps;
  final bool reusedTunnel;
  final bool viewOnly;
  final bool clipboardEnabled;
  final String? errorMessage;
  final String? remoteClipboardText;

  bool get isInteractive => phase == RemoteDesktopPhase.active && !viewOnly;

  RemoteDesktopSessionState copyWith({
    RemoteDesktopPhase? phase,
    int? generation,
    String? sessionHandle,
    int? flutterTextureId,
    bool clearTexture = false,
    bool? rendersViaGpuTexture,
    Uint8List? rgbaFramebuffer,
    bool clearFramebuffer = false,
    int? frameSeq,
    int? remoteWidth,
    int? remoteHeight,
    int? cursorKind,
    int? fpsX10,
    int? rttMs,
    int? kbps,
    bool? reusedTunnel,
    bool? viewOnly,
    bool? clipboardEnabled,
    String? errorMessage,
    bool clearError = false,
    String? remoteClipboardText,
  }) =>
      RemoteDesktopSessionState(
        phase: phase ?? this.phase,
        generation: generation ?? this.generation,
        sessionHandle: sessionHandle ?? this.sessionHandle,
        flutterTextureId:
            clearTexture ? null : (flutterTextureId ?? this.flutterTextureId),
        rendersViaGpuTexture: rendersViaGpuTexture ?? this.rendersViaGpuTexture,
        rgbaFramebuffer:
            clearFramebuffer ? null : (rgbaFramebuffer ?? this.rgbaFramebuffer),
        frameSeq: frameSeq ?? this.frameSeq,
        remoteWidth: remoteWidth ?? this.remoteWidth,
        remoteHeight: remoteHeight ?? this.remoteHeight,
        cursorKind: cursorKind ?? this.cursorKind,
        fpsX10: fpsX10 ?? this.fpsX10,
        rttMs: rttMs ?? this.rttMs,
        kbps: kbps ?? this.kbps,
        reusedTunnel: reusedTunnel ?? this.reusedTunnel,
        viewOnly: viewOnly ?? this.viewOnly,
        clipboardEnabled: clipboardEnabled ?? this.clipboardEnabled,
        errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
        remoteClipboardText: remoteClipboardText ?? this.remoteClipboardText,
      );
}

final builtinRustDesktopEngineProvider = Provider<BuiltinRustDesktopEngine>((
  ref,
) {
  final engine = BuiltinRustDesktopEngine();
  ref.onDispose(() {
    unawaited(engine.disposeAll());
  });
  return engine;
});

final androidAidlDesktopEngineProvider = Provider<AndroidAidlDesktopEngine>((
  ref,
) {
  final engine = AndroidAidlDesktopEngine(
    bridge: ref.watch(androidPluginBridgeProvider),
    registry: ref.read(pluginRegistryProvider.notifier),
    loadDiscovery: () => ref.read(pluginDiscoveryProvider.future),
  );
  ref.onDispose(() {
    unawaited(engine.disposeAll());
  });
  return engine;
});

/// 解析端点有效用户名与已保存口令（严守 SEC06：需要用到的已保存凭据若无法解密立即失败，绝不降级为空密码）。
({String? username, String? savedSecret, bool alwaysPrompt})
    resolveEndpointStoredCredential({
  required HostProfile host,
  required HostEndpoint endpoint,
  required VaultData vault,
  required Set<String> unreadableSecrets,
}) {
  final tunnelProblem = unreadableEndpointTunnelCredentialProblem(
    host,
    endpoint,
    vault,
    unreadableSecrets,
  );
  if (tunnelProblem != null) {
    throw CredentialUnavailableException(tunnelProblem);
  }

  final identities = vaultIdentityMaps(vault);
  final effectiveHost = HostProfile(Map<String, dynamic>.from(host.data));
  applyHostIdentity(effectiveHost.data, identities);
  final hostIdentityProfile = hostIdentity(host, identities);

  final overrideUser = endpoint.protocol.usernameOverride?.trim();
  String? pickUsername(String? candidate) {
    if (overrideUser != null && overrideUser.isNotEmpty) return overrideUser;
    final trimmed = candidate?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  switch (endpoint.credential.mode) {
    case EndpointCredentialMode.prompt:
      return (
        username: pickUsername(effectiveHost.username),
        savedSecret: null,
        alwaysPrompt: true,
      );

    case EndpointCredentialMode.inheritHost:
      if (hostIdentityProfile != null &&
          unreadableSecrets.contains(
            'identity.${hostIdentityProfile.id}.password',
          )) {
        throw CredentialUnavailableException(
          '凭据“${hostIdentityProfile.label}”的密码无法解密，请重新填写后再连接。',
        );
      }
      if (hostIdentityProfile?.password == null &&
          unreadableSecrets.contains('host.${host.id}.password')) {
        throw CredentialUnavailableException(
          '目标“${host.label}”的登录密码无法解密，请重新填写后再连接。',
        );
      }
      final saved = effectiveHost.password;
      return (
        username: pickUsername(effectiveHost.username),
        savedSecret: (saved == null || saved.isEmpty) ? null : saved,
        alwaysPrompt: false,
      );

    case EndpointCredentialMode.direct:
    case EndpointCredentialMode.alias:
      final refId = endpoint.credential.refId ?? '';
      if (unreadableSecrets.contains('identity.$refId.password')) {
        throw const CredentialUnavailableException(
          '端点绑定的凭据密码无法解密，请重新填写后再连接。',
        );
      }
      final matched = vaultIdentities(vault)
          .where((item) => item.id == refId || item.label == refId)
          .firstOrNull;
      final saved = matched?.password;
      return (
        username: pickUsername(matched?.username ?? effectiveHost.username),
        savedSecret: (saved == null || saved.isEmpty) ? null : saved,
        alwaysPrompt: saved == null || saved.isEmpty,
      );
  }
}

/// 单个内嵌远程桌面会话控制器（驱动 `RemoteDesktopWorkspaceScreen`）。
///
/// 核心红线保证：
/// - **零静默直连 / 零静默重拨（RTE02 / RTE04）**：底层 `ManagedTunnelSession` 断流时，
///   在 `< 1s` 内单向切换为 [RemoteDesktopPhase.interrupted]，等待用户点击「重连」；
/// - **零秘密残留**：当次口令放入 `Uint8List` 传入 `DesktopSurfaceOpenSpec` 后立即 `wipeSecret()`；
/// - **双引擎零分支复用**：内置 `BuiltinRustDesktopEngine` 与伴生 `AndroidAidlDesktopEngine`
///   统一走 `DesktopSurfaceRuntime` 接口。
class RemoteDesktopSessionController
    extends StateNotifier<RemoteDesktopSessionState> {
  RemoteDesktopSessionController({
    required this.host,
    required this.endpointId,
    required this.endpoint,
    required this.vaultController,
    required this.verifyHostKey,
    this.keyboardInteractive,
    required DesktopTunnelOpener openTunnel,
    required DesktopSurfaceRuntime builtinRuntime,
    required DesktopSurfaceRuntime aidlRuntime,
    this.promptSecret,
    bool? preferGpuTextureWidget,
    this.resizeDebounceDuration = const Duration(milliseconds: 120),
  })  : _openTunnel = openTunnel,
        _builtinRuntime = builtinRuntime,
        _aidlRuntime = aidlRuntime,
        _preferGpuTextureWidget =
            preferGpuTextureWidget ?? io.Platform.isAndroid,
        super(
          RemoteDesktopSessionState(
            phase: RemoteDesktopPhase.connecting,
            generation: 0,
            remoteWidth: _initialSize(endpoint).$1,
            remoteHeight: _initialSize(endpoint).$2,
            viewOnly: _isViewOnly(endpoint.protocol),
            clipboardEnabled: _isClipboardEnabled(endpoint.protocol),
          ),
        );

  final HostProfile host;
  final String endpointId;
  final HostEndpoint endpoint;
  final VaultController vaultController;
  final HostKeyVerifier verifyHostKey;
  final KeyboardInteractiveHandler? keyboardInteractive;
  final RemoteDesktopSecretPrompter? promptSecret;
  final Duration resizeDebounceDuration;

  final DesktopTunnelOpener _openTunnel;
  final DesktopSurfaceRuntime _builtinRuntime;
  final DesktopSurfaceRuntime _aidlRuntime;
  final bool _preferGpuTextureWidget;

  int _generationCounter = 0;
  int _activeGeneration = 0;
  ConnectionAttempt? _activeAttempt;
  ManagedTunnelSession<TunneledStreamEndpoint>? _activeTunnel;
  DesktopSurfaceRuntime? _activeRuntime;
  String? _activeHandle;
  StreamSubscription<TunnelSessionPhase>? _tunnelPhaseSub;
  StreamSubscription<DesktopControlFrame>? _incomingCtrlSub;
  StreamSubscription<DesktopRgbaFrame>? _rgbaFrameSub;
  Timer? _resizeDebounce;
  (int, int, int)? _lastAppliedViewport;
  Uint8List? _compositeBuffer;
  int _compositeW = 0;
  int _compositeH = 0;
  bool _disposed = false;

  /// 供 UI 组件读取当前不可变会话快照（无需触发 `StateNotifier.state` 受保护成员告警）。
  RemoteDesktopSessionState get currentState => state;

  static (int, int) _initialSize(HostEndpoint ep) => switch (ep.resolution) {
        FixedResolution(:final width, :final height) => (width, height),
        DynamicFitResolution() => (1280, 720),
      };

  static bool _isViewOnly(EndpointProtocolConfig p) => switch (p) {
        VncEndpointConfig(:final viewOnly) => viewOnly,
        ProxmoxVncEndpointConfig(:final viewOnly) => viewOnly,
        _ => false,
      };

  static bool _isClipboardEnabled(EndpointProtocolConfig p) => switch (p) {
        RdpEndpointConfig(:final clipboardSharing) => clipboardSharing,
        VncEndpointConfig(:final clipboardSharing) => clipboardSharing,
        _ => false,
      };

  /// 启动或手动重连当前桌面会话。
  Future<void> connect({
    int? viewportWidthPx,
    int? viewportHeightPx,
    int densityDpi = 160,
  }) async {
    if (_disposed) return;
    final gen = ++_generationCounter;
    _activeAttempt?.cancel();
    _activeAttempt = null;
    // 同步摘除旧代次句柄并在后台非阻塞回收残余死套接字，确保用户点击「重连」首帧即进入 connecting 态。
    final tearDownOld = _detachAndClosePreviousGeneration();

    final (initW, initH) = switch (endpoint.resolution) {
      FixedResolution(:final width, :final height) => (width, height),
      DynamicFitResolution() => (
          _clampSurfacePx(viewportWidthPx ?? state.remoteWidth),
          _clampSurfacePx(viewportHeightPx ?? state.remoteHeight),
        ),
    };
    final clampedDpi = densityDpi.clamp(60, 1200);

    state = state.copyWith(
      phase: RemoteDesktopPhase.connecting,
      generation: gen,
      remoteWidth: initW,
      remoteHeight: initH,
      clearTexture: true,
      clearFramebuffer: true,
      clearError: true,
    );

    unawaited(tearDownOld);

    final attempt = ConnectionAttempt();
    _activeAttempt = attempt;
    Uint8List? secretBytes;
    ManagedTunnelSession<TunneledStreamEndpoint>? tunnelSession;

    try {
      final vault = await vaultController.ready();
      if (_disposed || gen != _generationCounter) return;
      final latestHost = vault.hosts.firstWhere(
        (h) => h.id == host.id,
        orElse: () => host,
      );

      final cred = resolveEndpointStoredCredential(
        host: latestHost,
        endpoint: endpoint,
        vault: vault,
        unreadableSecrets: vaultController.repository.unreadableSecrets,
      );

      if (cred.savedSecret != null && !cred.alwaysPrompt) {
        secretBytes = Uint8List.fromList(utf8.encode(cred.savedSecret!));
      } else if (cred.alwaysPrompt && promptSecret != null) {
        final prompted = await promptSecret!(
          host: latestHost,
          endpoint: endpoint,
          username: cred.username,
        );
        if (_disposed || gen != _generationCounter) {
          if (prompted != null) prompted.fillRange(0, prompted.length, 0);
          return;
        }
        if (prompted == null) {
          state = state.copyWith(
            phase: RemoteDesktopPhase.failed,
            errorMessage: '已取消输入远控口令',
          );
          return;
        }
        secretBytes = prompted;
      }

      final (protocolKind, runtime, domain, nlaRequired, audioEnabled) =
          _selectProtocolAndRuntime();

      tunnelSession = await _openTunnel(
        host: latestHost,
        endpoint: _normalizeTunnelEndpoint(endpoint),
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        attempt: attempt,
      );
      if (_disposed || gen != _generationCounter) {
        await tunnelSession.close();
        return;
      }

      final handleId = 'rdesk-${const Uuid().v4()}';
      final builtin = runtime is BuiltinRustDesktopEngine ? runtime : null;
      builtin?.registerEndpointOptions(
        sessionHandle: handleId,
        generation: gen,
        options: BuiltinDesktopEndpointOptions.fromEndpoint(endpoint),
      );

      final TunneledStreamEndpoint runtimeTunnel =
          switch (tunnelSession.endpoint) {
        SocketPairFdEndpoint() => SocketPairFdEndpoint(
            tunnelSession.adoptDetachedFd(),
          ),
        final InMemoryStreamEndpoint mem => mem,
      };

      final spec = DesktopSurfaceOpenSpec(
        protocol: protocolKind,
        initialWidthPx: initW,
        initialHeightPx: initH,
        densityDpi: clampedDpi,
        username: cred.username,
        domain: domain,
        ephemeralSecret: secretBytes,
        nlaRequired: nlaRequired,
        viewOnly: state.viewOnly,
        clipboardEnabled: state.clipboardEnabled,
        audioPlaybackEnabled: audioEnabled,
      );

      final surfaceHandle = await runtime.open(
        sessionHandle: handleId,
        generation: gen,
        spec: spec,
        tunnel: runtimeTunnel,
      );
      if (_disposed || gen != _generationCounter) {
        await runtime.close(sessionHandle: handleId, generation: gen);
        await tunnelSession.close();
        return;
      }

      _activeTunnel = tunnelSession;
      _activeRuntime = runtime;
      _activeHandle = handleId;
      _activeGeneration = gen;
      _lastAppliedViewport = (initW, initH, clampedDpi);

      final rawFrameStream = runtime is DesktopRgbaFrameSource
          ? (runtime as DesktopRgbaFrameSource).frameStreamOf(handleId)
          : null;
      final useGpuTexture =
          _preferGpuTextureWidget || identical(runtime, _aidlRuntime);

      state = state.copyWith(
        phase: RemoteDesktopPhase.active,
        sessionHandle: handleId,
        flutterTextureId: surfaceHandle.flutterTextureId,
        rendersViaGpuTexture: useGpuTexture,
        reusedTunnel: tunnelSession.reusedExistingSession,
        clearError: true,
      );

      _watchSessionStreams(
        gen: gen,
        handleId: handleId,
        runtime: runtime,
        builtin: builtin,
        tunnelSession: tunnelSession,
        surfaceHandle: surfaceHandle,
        rawFrameStream: rawFrameStream,
      );
    } on ConnectionCancelledException {
      if (tunnelSession != null) {
        await tunnelSession.close();
      }
      if (!_disposed && gen == _generationCounter) {
        state = state.copyWith(
          phase: RemoteDesktopPhase.closed,
          clearTexture: true,
        );
      }
    } catch (error) {
      if (tunnelSession != null) {
        await tunnelSession.close();
      }
      if (!_disposed && gen == _generationCounter) {
        state = state.copyWith(
          phase: RemoteDesktopPhase.failed,
          clearTexture: true,
          errorMessage: '$error',
        );
      }
    } finally {
      if (secretBytes != null) {
        secretBytes.fillRange(0, secretBytes.length, 0);
      }
      if (identical(_activeAttempt, attempt)) {
        _activeAttempt = null;
      }
    }
  }

  /// 视口尺寸或横竖屏变化时动态调整远端桌面分辨率（`DynamicFit` 模式下防抖触发 RDP DISP / VNC ExtendedDesktopSize）。
  void notifyViewportChanged({
    required int widthPx,
    required int heightPx,
    required int densityDpi,
  }) {
    if (_disposed ||
        state.phase != RemoteDesktopPhase.active ||
        endpoint.resolution is! DynamicFitResolution) {
      return;
    }
    final nextW = _clampSurfacePx(widthPx);
    final nextH = _clampSurfacePx(heightPx);
    final nextDpi = densityDpi.clamp(60, 1200);
    if (_lastAppliedViewport == (nextW, nextH, nextDpi)) return;

    _resizeDebounce?.cancel();
    _resizeDebounce = Timer(resizeDebounceDuration, () {
      unawaited(_applyResize(nextW, nextH, nextDpi));
    });
  }

  Future<void> _applyResize(int widthPx, int heightPx, int densityDpi) async {
    final runtime = _activeRuntime;
    final handle = _activeHandle;
    final gen = state.generation;
    if (_disposed ||
        runtime == null ||
        handle == null ||
        state.phase != RemoteDesktopPhase.active) {
      return;
    }
    if (_lastAppliedViewport == (widthPx, heightPx, densityDpi)) return;
    _lastAppliedViewport = (widthPx, heightPx, densityDpi);
    try {
      await runtime.resize(
        sessionHandle: handle,
        generation: gen,
        widthPx: widthPx,
        heightPx: heightPx,
        densityDpi: densityDpi,
      );
    } catch (_) {
      // 某些远端 VNC 服务端未启用 ExtendedDesktopSize 时保持原几何继续渲染。
    }
  }

  /// 向当前活跃桌面会话发送控制帧（`viewOnly` 模式下自动丢弃输入帧）。
  void sendFrame(DesktopControlFrame frame) {
    if (_disposed || state.phase != RemoteDesktopPhase.active) return;
    if (state.viewOnly &&
        (frame.type == DesktopControlFrameType.pointerEvent ||
            frame.type == DesktopControlFrameType.keyScancode ||
            frame.type == DesktopControlFrameType.imeUnicodeCommit ||
            frame.type == DesktopControlFrameType.clipboardText)) {
      return;
    }
    final runtime = _activeRuntime;
    final handle = _activeHandle;
    if (runtime == null || handle == null) return;
    runtime.sendControlFrame(
      sessionHandle: handle,
      generation: state.generation,
      frame: frame,
    );
  }

  void sendFrames(Iterable<DesktopControlFrame> frames) {
    for (final frame in frames) {
      sendFrame(frame);
    }
  }

  /// 用户在工具栏显式触发文本发送至远端剪贴板（仅当端点 `clipboardSharing == true` 时放行）。
  bool sendClipboardText(String text) {
    final frame = encodeClipboardFrame(
      text,
      clipboardEnabled: state.clipboardEnabled,
    );
    if (frame == null) return false;
    sendFrame(frame);
    return true;
  }

  /// 主动断开当前桌面会话。
  Future<void> disconnect() async {
    _generationCounter++;
    _activeAttempt?.cancel();
    _activeAttempt = null;
    if (!_disposed) {
      state = state.copyWith(
        phase: RemoteDesktopPhase.closed,
        clearTexture: true,
        clearFramebuffer: true,
      );
    }
    await _detachAndClosePreviousGeneration();
  }

  @override
  void dispose() {
    _disposed = true;
    _generationCounter++;
    _activeAttempt?.cancel();
    _activeAttempt = null;
    _resizeDebounce?.cancel();
    unawaited(_detachAndClosePreviousGeneration());
    super.dispose();
  }

  (DesktopProtocolKind, DesktopSurfaceRuntime, String?, bool, bool)
      _selectProtocolAndRuntime() => switch (endpoint.protocol) {
            RdpEndpointConfig(
              :final domain,
              :final nlaRequired,
              :final audioPlayback,
            ) =>
              (
                DesktopProtocolKind.rdp,
                _builtinRuntime,
                domain,
                nlaRequired,
                audioPlayback,
              ),
            VncEndpointConfig() => (
                DesktopProtocolKind.vnc,
                _builtinRuntime,
                null,
                false,
                false,
              ),
            ProxmoxVncEndpointConfig() => (
                DesktopProtocolKind.proxmoxVnc,
                _builtinRuntime,
                null,
                false,
                false,
              ),
            RustDeskEndpointConfig() => (
                DesktopProtocolKind.rustdeskDirect,
                _aidlRuntime,
                null,
                false,
                true,
              ),
          };

  /// RustDesk 内嵌直连默认走 `21118` 端口（若用户未显式填写 `directPort`）。
  static HostEndpoint _normalizeTunnelEndpoint(HostEndpoint ep) {
    final proto = ep.protocol;
    if (proto is RustDeskEndpointConfig && proto.directPort == null) {
      return HostEndpoint(
        label: ep.label,
        tunnel: ep.tunnel,
        remoteBindHost: ep.remoteBindHost,
        credential: ep.credential,
        resolution: ep.resolution,
        protocol: EndpointProtocolConfig.rustdesk(
          peerId: proto.peerId,
          directPort: 21118,
          preferEmbedded: proto.preferEmbedded,
        ),
      );
    }
    return ep;
  }

  void _watchSessionStreams({
    required int gen,
    required String handleId,
    required DesktopSurfaceRuntime runtime,
    required BuiltinRustDesktopEngine? builtin,
    required ManagedTunnelSession<TunneledStreamEndpoint> tunnelSession,
    required DesktopSurfaceHandle surfaceHandle,
    required Stream<DesktopRgbaFrame>? rawFrameStream,
  }) {
    _tunnelPhaseSub = tunnelSession.phaseChanges.listen((nextPhase) {
      if (_disposed || gen != _generationCounter) return;
      if (nextPhase == TunnelSessionPhase.interrupted &&
          state.phase == RemoteDesktopPhase.active) {
        final msg = tunnelSession.interruption?.message ?? '底层隧道已断开，未自动重连';
        state = state.copyWith(
          phase: RemoteDesktopPhase.interrupted,
          errorMessage: msg,
        );
        unawaited(runtime.close(sessionHandle: handleId, generation: gen));
      }
    });

    _incomingCtrlSub = surfaceHandle.incomingFrames.listen(
      (frame) {
        if (_disposed || gen != _generationCounter) return;
        switch (frame.type) {
          case DesktopControlFrameType.remoteGeometryChanged:
            try {
              final geo = DecodedRemoteGeometry.fromFrame(frame);
              if (geo.width > 0 && geo.height > 0) {
                state = state.copyWith(
                  remoteWidth: geo.width,
                  remoteHeight: geo.height,
                  cursorKind: geo.cursorKind,
                );
              }
            } on FormatException {
              // 忽略畸形几何帧。
            }
          case DesktopControlFrameType.metricsSample:
            try {
              final m = DecodedMetricsSample.fromFrame(frame);
              state = state.copyWith(
                fpsX10: m.fpsX10,
                rttMs: m.rttMs,
                kbps: m.kbps,
              );
            } on FormatException {
              // 忽略畸形遥测帧。
            }
          case DesktopControlFrameType.clipboardText:
            if (state.clipboardEnabled) {
              final text = utf8.decode(frame.payload, allowMalformed: true);
              if (text.isNotEmpty) {
                state = state.copyWith(remoteClipboardText: text);
              }
            }
          default:
            break;
        }
      },
      onDone: () {
        if (_disposed || gen != _generationCounter) return;
        if (state.phase == RemoteDesktopPhase.active) {
          final engineErr = builtin?.lastErrorOf(handleId) ??
              (runtime is AndroidAidlDesktopEngine
                  ? runtime.lastErrorOf(handleId)
                  : null);
          state = state.copyWith(
            phase: RemoteDesktopPhase.interrupted,
            errorMessage: (engineErr == null || engineErr.isEmpty)
                ? '远端桌面会话已断开，未自动重连'
                : engineErr,
          );
          unawaited(tunnelSession.close());
        }
      },
    );

    if (rawFrameStream != null) {
      _rgbaFrameSub = rawFrameStream.listen((rgbaFrame) {
        if (_disposed || gen != _generationCounter) return;
        _applyDirtyRgbaFrame(rgbaFrame);
      });
    }
  }

  void _applyDirtyRgbaFrame(DesktopRgbaFrame frame) {
    if (frame.width <= 0 || frame.height <= 0) return;
    final totalBytes = frame.width * frame.height * 4;
    if (_compositeBuffer == null ||
        _compositeW != frame.width ||
        _compositeH != frame.height ||
        _compositeBuffer!.length != totalBytes) {
      _compositeW = frame.width;
      _compositeH = frame.height;
      _compositeBuffer = Uint8List(totalBytes);
    }
    final buf = _compositeBuffer!;
    if (frame.rgbaBytes.length == totalBytes) {
      buf.setRange(0, totalBytes, frame.rgbaBytes);
    } else if (frame.dirtyW > 0 &&
        frame.dirtyH > 0 &&
        frame.dirtyX >= 0 &&
        frame.dirtyY >= 0 &&
        frame.dirtyX + frame.dirtyW <= frame.width &&
        frame.dirtyY + frame.dirtyH <= frame.height) {
      final rowBytes = frame.dirtyW * 4;
      if (frame.rgbaBytes.length >= rowBytes * frame.dirtyH) {
        for (var row = 0; row < frame.dirtyH; row++) {
          final dstOff =
              ((frame.dirtyY + row) * frame.width + frame.dirtyX) * 4;
          final srcOff = row * rowBytes;
          buf.setRange(dstOff, dstOff + rowBytes, frame.rgbaBytes, srcOff);
        }
      }
    }
    state = state.copyWith(
      remoteWidth: frame.width,
      remoteHeight: frame.height,
      cursorKind: frame.cursorKind,
      rgbaFramebuffer: Uint8List.fromList(buf),
      frameSeq: frame.seq,
    );
  }

  /// 同步摘除所有活跃订阅与会话句柄引用（`cancel()` 调用内部立即同步解绑监听器），再异步关闭底层资源。
  Future<void> _detachAndClosePreviousGeneration() async {
    _resizeDebounce?.cancel();
    _resizeDebounce = null;
    _lastAppliedViewport = null;

    final tunnelSub = _tunnelPhaseSub;
    _tunnelPhaseSub = null;
    if (tunnelSub != null) unawaited(tunnelSub.cancel());

    final ctrlSub = _incomingCtrlSub;
    _incomingCtrlSub = null;
    if (ctrlSub != null) unawaited(ctrlSub.cancel());

    final rgbaSub = _rgbaFrameSub;
    _rgbaFrameSub = null;
    if (rgbaSub != null) unawaited(rgbaSub.cancel());

    final runtime = _activeRuntime;
    final handle = _activeHandle;
    final gen = _activeGeneration;
    _activeRuntime = null;
    _activeHandle = null;
    _activeGeneration = 0;

    final tunnel = _activeTunnel;
    _activeTunnel = null;

    if (runtime != null && handle != null) {
      try {
        await runtime.close(sessionHandle: handle, generation: gen);
      } catch (_) {}
    }
    if (tunnel != null) {
      try {
        await tunnel.close();
      } catch (_) {}
    }
  }

  static int _clampSurfacePx(int v) =>
      v.clamp(64, DesktopSurfaceOpenSpec.maxSurfaceDimensionPx);
}
