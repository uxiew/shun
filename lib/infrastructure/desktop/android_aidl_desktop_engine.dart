// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:typed_data';

import 'package:plugin_api/plugin_api.dart';

import '../../application/plugins/plugin_discovery.dart';
import '../../application/plugins/plugin_registry.dart';
import '../plugins/android_plugin_bridge.dart';
import '../transport/posix_socketpair.dart';

/// 基于 Android `IShunProvider` v1.1 的跨进程隔离内嵌桌面引擎（ADR-16 §2.1 & §4.2）。
///
/// 用于驱动独立签名/独立 APK 发布的伴生插件（如隔离 AGPL-3.0 的 `shun.rustdesk.surface`
/// 或重型外设插件）：
/// - 宿主通过 `TextureRegistry.SurfaceProducer` 创建 GPU 纹理并将 `android.view.Surface` 传给插件；
/// - 宿主通过 `TunnelSupervisor` 建立 `socketpair` 受控流（零 `127.0.0.1` TCP 监听端口）；
/// - 高频触控、扫描码与显式剪贴板帧全部走二进制 `controlStream` socketpair，不打爆 Binder；
/// - 严守准入与权限边界：`apiMinor >= 1`、`Capability.remoteDesktopSurface`、
///   `RouteSupport.hostTunnel`，以及传临时口令时必须具备已批准的 `Permission.ownSessionEphemeralSecret`。
final class AndroidAidlDesktopEngine implements DesktopSurfaceRuntime {
  AndroidAidlDesktopEngine({
    required AndroidPluginBridge bridge,
    required PluginRegistry registry,
    required Future<PluginDiscovery> Function() loadDiscovery,
    this.defaultPluginId = rustDeskSurfacePluginId,
  })  : _bridge = bridge,
        _registry = registry,
        _loadDiscovery = loadDiscovery {
    _subscriptions
      ..add(_bridge.sessionData.listen(_onSessionData))
      ..add(_bridge.sessionEvents.listen(_onSessionEvent));
  }

  /// 默认的 RustDesk 直连画面伴生插件 ID（独立 APK，与宿主 AGPL-3.0 进程级物理隔离）。
  static const rustDeskSurfacePluginId = 'shun.rustdesk.surface';

  final AndroidPluginBridge _bridge;
  final PluginRegistry _registry;
  final Future<PluginDiscovery> Function() _loadDiscovery;
  final String defaultPluginId;

  final _subscriptions = <StreamSubscription<Object?>>[];
  final _pendingPluginIds = <(String, int), String>{};
  final _sessions = <String, _ActiveAidlSurfaceSession>{};

  /// 为即将调用的 [open] 指定目标伴生插件 `pluginId`（未指定时默认使用 [defaultPluginId]）。
  void registerTargetPlugin({
    required String sessionHandle,
    required int generation,
    required String pluginId,
  }) {
    _pendingPluginIds[(sessionHandle, generation)] = pluginId;
  }

  bool isSessionActive(String sessionHandle) =>
      _sessions.containsKey(sessionHandle);

  String? lastErrorOf(String sessionHandle) =>
      _sessions[sessionHandle]?.lastError;

  SessionPhase? phaseOf(String sessionHandle) =>
      _sessions[sessionHandle]?.phase;

  @override
  Future<DesktopSurfaceHandle> open({
    required String sessionHandle,
    required int generation,
    required DesktopSurfaceOpenSpec spec,
    required TunneledStreamEndpoint tunnel,
  }) async {
    final pluginId = _pendingPluginIds.remove((sessionHandle, generation)) ??
        defaultPluginId;
    PosixSocketPairBridge? ownedTunnelBridge;
    int tunnelFd = -1;
    bool tunnelFdHandedToPlatform = false;

    try {
      if (_sessions.containsKey(sessionHandle)) {
        throw StateError('画面会话句柄已被占用');
      }

      final discovery = await _loadDiscovery();
      await discovery.refresh();

      final binding =
          _registry.require(pluginId, Capability.remoteDesktopSurface);
      final entry = _registry.readyEntry(pluginId);
      final descriptor = entry?.descriptor;
      final packageName = entry?.packageName;
      if (entry == null || descriptor == null || packageName == null) {
        throw PluginUnavailable(pluginId, null, '未安装或未就绪的内嵌桌面插件');
      }
      if (descriptor.apiMinor < 1) {
        throw PluginUnavailable(
          pluginId,
          entry.status,
          '插件 API 次版本过低，不支持内嵌远程桌面画面',
        );
      }
      final routeDecision = checkRoute(
        descriptor,
        TransportKind.hostTunneledStream,
        RequestedRoute.systemDefault,
      );
      if (routeDecision is RouteUnsupported) {
        throw PluginUnavailable(pluginId, entry.status, routeDecision.reason);
      }
      if (spec.ephemeralSecret != null &&
          !(binding.permissions
                  .contains(Permission.ownSessionEphemeralSecret) &&
              descriptor.permissions
                  .contains(Permission.ownSessionEphemeralSecret))) {
        throw PluginUnavailable(
          pluginId,
          entry.status,
          '插件未获批临时会话密钥权限，拒绝移交远控口令',
        );
      }
      if (spec.clipboardEnabled &&
          !(binding.permissions.contains(Permission.ownSessionInputOutput) &&
              descriptor.permissions
                  .contains(Permission.ownSessionInputOutput))) {
        throw PluginUnavailable(
          pluginId,
          entry.status,
          '插件未获批会话输入输出权限，无法启用剪贴板同步',
        );
      }

      final checked = await discovery.check(entry);
      if (!checked.ok) {
        throw PluginUnavailable(pluginId, entry.status, checked.message);
      }

      switch (tunnel) {
        case SocketPairFdEndpoint(:final detachedFd):
          tunnelFd = detachedFd;
        case InMemoryStreamEndpoint(:final inbound, :final outbound):
          if (!PosixSocketPairBridge.isSupported) {
            throw UnsupportedError('当前平台不支持 socketpair 伴生桌面通道');
          }
          ownedTunnelBridge = await PosixSocketPairBridge.connect(
            inboundFromRemote: inbound,
            sendToRemote: outbound.add,
            closeRemote: () async => outbound.close(),
            onBroken: (_) {},
          );
          tunnelFd = ownedTunnelBridge.takePeerFd();
      }

      final active = _ActiveAidlSurfaceSession(
        engine: this,
        packageName: packageName,
        providerId: pluginId,
        sessionHandle: sessionHandle,
        generation: generation,
        tunnelBridge: ownedTunnelBridge,
      );
      _sessions[sessionHandle] = active;

      tunnelFdHandedToPlatform = true;
      final textureId = await _bridge.openSurfaceSession(
        packageName: packageName,
        handle: sessionHandle,
        generation: generation,
        tunnelFd: tunnelFd,
        spec: spec,
      );
      _registry.attachSession(active);

      return DesktopSurfaceHandle(
        sessionHandle: sessionHandle,
        generation: generation,
        flutterTextureId: textureId,
        incomingFrames: active.incomingFramesController.stream,
      );
    } catch (_) {
      final removed = _sessions.remove(sessionHandle);
      if (removed != null) {
        await removed.disposeLocalOnly();
      } else {
        if (!tunnelFdHandedToPlatform && tunnelFd >= 0) {
          PosixDetachedFdClient.closeRawFd(tunnelFd);
        }
        if (ownedTunnelBridge != null) {
          await ownedTunnelBridge.close();
        }
      }
      rethrow;
    } finally {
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
    final active = _sessions[sessionHandle];
    if (active == null ||
        active.generation != generation ||
        active.phase.isTerminal) {
      throw StateError('桌面画面会话不存在或代次已失效');
    }
    await _bridge.resizeSurfaceSession(
      active.packageName,
      sessionHandle,
      generation,
      widthPx: widthPx,
      heightPx: heightPx,
      densityDpi: densityDpi,
    );
  }

  @override
  void sendControlFrame({
    required String sessionHandle,
    required int generation,
    required DesktopControlFrame frame,
  }) {
    final active = _sessions[sessionHandle];
    if (active == null ||
        active.generation != generation ||
        active.phase.isTerminal ||
        active.phase == SessionPhase.closing) {
      return;
    }
    active.enqueueWrite(frame.encode());
  }

  @override
  Future<void> close({
    required String sessionHandle,
    required int generation,
  }) async {
    final active = _sessions[sessionHandle];
    if (active == null || active.generation != generation) return;
    await active.close();
  }

  Future<void> disposeAll() async {
    _pendingPluginIds.clear();
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    final current = _sessions.values.toList(growable: false);
    _sessions.clear();
    for (final s in current) {
      await s.close();
    }
  }

  void _forget(_ActiveAidlSurfaceSession session) {
    if (identical(_sessions[session.sessionHandle], session)) {
      _sessions.remove(session.sessionHandle);
    }
    _registry.detachSession(session);
  }

  _ActiveAidlSurfaceSession? _match(
    String packageName,
    String? handle,
    int? generation,
  ) {
    if (handle == null) return null;
    final session = _sessions[handle];
    if (session == null ||
        session.packageName != packageName ||
        session.generation != generation) {
      return null;
    }
    return session;
  }

  void _onSessionData(SessionDataEvent event) {
    final session = _match(event.packageName, event.handle, event.generation);
    if (session == null) return;
    session.handleIncomingBytes(event.bytes);
  }

  void _onSessionEvent(SessionBridgeEvent event) {
    final session = _match(event.packageName, event.handle, event.generation);
    if (session == null) return;
    switch (event.type) {
      case 'sessionEvent':
        session.handlePluginState(event.sequence ?? 0, event.state ?? '');
      case 'sessionEof':
        session.handleEof(providerAlive: event.providerAlive);
      case 'sessionClosed':
        session.handleConnectionClosed(event.cause);
    }
  }
}

final class _ActiveAidlSurfaceSession implements PluginSessionHandle {
  _ActiveAidlSurfaceSession({
    required this.engine,
    required this.packageName,
    required this.providerId,
    required this.sessionHandle,
    required this.generation,
    required this.tunnelBridge,
  }) : _state = SessionState<SessionPhase>(
          generation,
          0,
          SessionPhase.opening,
        );

  static const _closeConfirmWindow = Duration(seconds: 2);

  final AndroidAidlDesktopEngine engine;
  final String packageName;
  final String providerId;
  final String sessionHandle;
  final int generation;
  final PosixSocketPairBridge? tunnelBridge;

  final incomingFramesController =
      StreamController<DesktopControlFrame>.broadcast();
  final _phases = StreamController<SessionPhase>.broadcast(sync: true);
  final _decoder = DesktopControlFrameDecoder();

  SessionState<SessionPhase> _state;
  Future<void> _writeChain = Future<void>.value();
  Completer<void>? _closing;
  String? lastError;

  SessionPhase get phase => _state.phase;

  @override
  SessionKind get ref =>
      RemoteDesktopSessionRef(sessionHandle, providerId, _state);

  void enqueueWrite(Uint8List encoded) {
    _writeChain = _writeChain.then((_) async {
      if (phase.isTerminal || phase == SessionPhase.closing) return;
      try {
        await engine._bridge.writeSession(
          packageName,
          sessionHandle,
          generation,
          encoded,
        );
      } catch (_) {
        // 关闭竞态期间忽略尾部写入异常。
      }
    });
  }

  void handleIncomingBytes(Uint8List chunk) {
    if (phase.isTerminal) return;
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
    } finally {
      unawaited(
        engine._bridge
            .ackSession(packageName, sessionHandle, generation)
            .catchError((Object _) {}),
      );
    }
  }

  void handlePluginState(int sequence, String state) {
    final before = _state;
    if (state == 'closed') {
      if (phase.isTerminal) return;
      _state = _state.apply(generation, sequence, _state.phase);
      if (identical(before, _state)) return;
      unawaited(_finish(SessionPhase.closed));
      return;
    }
    if (state.startsWith('failed:') || state.startsWith('auth_failed:')) {
      if (phase.isTerminal) return;
      _state = _state.apply(generation, sequence, _state.phase);
      if (identical(before, _state)) return;
      final colon = state.indexOf(':');
      lastError = colon >= 0 ? state.substring(colon + 1) : state;
      unawaited(
        _finish(
          phase == SessionPhase.closing
              ? SessionPhase.closed
              : SessionPhase.interrupted,
        ),
      );
      return;
    }
    if (phase.isTerminal || phase == SessionPhase.closing) return;
    final next = state == 'active' ? SessionPhase.active : phase;
    _state = _state.apply(generation, sequence, next);
    if (identical(before, _state)) return;
    if (next != before.phase && !_phases.isClosed) {
      _phases.add(next);
    }
  }

  void handleEof({bool? providerAlive}) {
    if (phase == SessionPhase.closing || phase.isTerminal) return;
    unawaited(
      _finish(
        providerAlive == false
            ? SessionPhase.providerDied
            : SessionPhase.interrupted,
      ),
    );
  }

  void handleConnectionClosed(String? cause) {
    if (phase.isTerminal) return;
    if (phase == SessionPhase.closing) {
      unawaited(_finish(SessionPhase.closed));
      return;
    }
    unawaited(
      _finish(
        cause == 'providerDied'
            ? SessionPhase.providerDied
            : SessionPhase.permissionRevoked,
      ),
    );
  }

  @override
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing.future;
    final done = _closing = Completer<void>();
    if (phase.isTerminal) {
      done.complete();
      return done.future;
    }
    _move(SessionPhase.closing);
    unawaited(() async {
      try {
        await engine._bridge.closeSurfaceSession(
          packageName,
          sessionHandle,
          generation,
        );
      } on PluginBridgeException {
        // 连接已断，按本地收尾。
      }
      if (!phase.isTerminal) {
        await Future.any([
          _phases.stream.firstWhere((p) => p.isTerminal),
          Future<void>.delayed(_closeConfirmWindow),
        ]);
      }
      if (!phase.isTerminal) {
        await _finish(SessionPhase.closed);
      }
      if (!done.isCompleted) done.complete();
    }());
    return done.future;
  }

  Future<void> disposeLocalOnly() async {
    _state = SessionState<SessionPhase>(
      generation,
      _state.sequence,
      SessionPhase.closed,
    );
    if (tunnelBridge != null) {
      await tunnelBridge!.close();
    }
    if (!incomingFramesController.isClosed) {
      await incomingFramesController.close();
    }
    if (!_phases.isClosed) {
      await _phases.close();
    }
  }

  void _move(SessionPhase next) {
    _state = SessionState<SessionPhase>(generation, _state.sequence, next);
    if (!_phases.isClosed) {
      _phases.add(next);
    }
  }

  Future<void> _finish(SessionPhase terminalPhase) async {
    if (phase.isTerminal) return;
    _move(terminalPhase);
    engine._forget(this);
    if (tunnelBridge != null) {
      await tunnelBridge!.close();
    }
    if (!incomingFramesController.isClosed) {
      await incomingFramesController.close();
    }
    if (!_phases.isClosed) {
      await _phases.close();
    }
  }
}
