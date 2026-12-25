import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:plugin_api/plugin_api.dart';
import 'package:uuid/uuid.dart';

import '../../domain/connection/connection_route.dart';
import '../../domain/models/host.dart';
import '../../domain/vault/vault_secrets.dart';
import '../../infrastructure/ssh/ssh_client_defaults.dart';
import '../../infrastructure/ssh/ssh_lease.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/transport/posix_socketpair.dart';
import '../vault/credential_availability.dart';
import '../vault/vault_controller.dart';
import 'session_controller.dart';

/// 受控远控隧道会话生命周期状态（RDESK-2 / ADR-16 §2.4）。
///
/// 底层 SSH 租约、跳板或代理一旦断开，会话在 `< 1s` 内单向转入 [interrupted]，
/// 绝不静默重拨或绕过既定路线回退直连（RTE02 / RTE04）。
enum TunnelSessionPhase {
  active,
  interrupted,
  closed,
}

/// 隧道被动中断的诊断摘要。
class TunnelInterruption {
  const TunnelInterruption({required this.message, this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// `TunnelSupervisor` 当前无头 SSH 租约池与活动流会话统计快照。
class TunnelLeaseStats {
  const TunnelLeaseStats({
    required this.headlessLeaseCount,
    required this.activeHeadlessConsumers,
    required this.idleHeadlessLeases,
    required this.activeTunnelSessions,
  });

  final int headlessLeaseCount;
  final int activeHeadlessConsumers;
  final int idleHeadlessLeases;
  final int activeTunnelSessions;
}

final tunnelSupervisorProvider = Provider<TunnelSupervisor>((ref) {
  final supervisor = TunnelSupervisor(
    sshService: ref.watch(sshServiceProvider),
    vaultController: ref.watch(vaultControllerProvider.notifier),
    activeSessions: () => ref.read(sessionControllerProvider).sessions,
  );
  ref.onDispose(() {
    unawaited(supervisor.dispose());
  });
  return supervisor;
});

/// 宿主受控隧道会话句柄（零本地 `127.0.0.1` TCP 监听端口）。
class ManagedTunnelSession<E extends TunneledStreamEndpoint> {
  ManagedTunnelSession._({
    required this.id,
    required this.routePlan,
    required this.endpoint,
    required this.reusedExistingSession,
    required Future<void> Function() onTearDown,
    int Function()? adoptFd,
  })  : _onTearDown = onTearDown,
        _adoptFd = adoptFd;

  final String id;
  final EndpointRoutePlan routePlan;
  final E endpoint;

  /// 本次隧道是否复用了已打开的终端 SSH 会话或池中温热的无头 SSH 租约。
  final bool reusedExistingSession;

  final Future<void> Function() _onTearDown;
  final int Function()? _adoptFd;

  final _phaseController = StreamController<TunnelSessionPhase>.broadcast();
  final _done = Completer<void>();

  TunnelSessionPhase _phase = TunnelSessionPhase.active;
  TunnelInterruption? _interruption;
  bool _closingByCaller = false;
  Future<void>? _tearDownFuture;

  TunnelSessionPhase get phase => _phase;
  TunnelInterruption? get interruption => _interruption;
  bool get isActive => _phase == TunnelSessionPhase.active;
  Stream<TunnelSessionPhase> get phaseChanges => _phaseController.stream;
  Future<void> get done => _done.future;

  /// 将 [SocketPairFdEndpoint.detachedFd] 的关闭所有权正式移交给原生引擎或 Android Binder。
  int adoptDetachedFd() {
    final adopter = _adoptFd;
    if (adopter == null) {
      throw StateError('该隧道会话不是 socketpair 文件描述符端点');
    }
    return adopter();
  }

  void _markInterrupted(TunnelInterruption reason) {
    if (_phase != TunnelSessionPhase.active || _closingByCaller) return;
    _phase = TunnelSessionPhase.interrupted;
    _interruption = reason;
    if (!_phaseController.isClosed) {
      _phaseController.add(TunnelSessionPhase.interrupted);
    }
    if (!_done.isCompleted) {
      _done.complete();
    }
    unawaited(_runTearDown());
  }

  /// 主动关闭当前隧道流并释放租约引用（借用的终端 SSH 标签保持原样不断开）。
  Future<void> close() async {
    if (_phase == TunnelSessionPhase.active) {
      _closingByCaller = true;
      _phase = TunnelSessionPhase.closed;
      if (!_phaseController.isClosed) {
        _phaseController.add(TunnelSessionPhase.closed);
      }
      if (!_done.isCompleted) {
        _done.complete();
      }
    }
    await _runTearDown();
  }

  Future<void> _runTearDown() => _tearDownFuture ??= () async {
        try {
          await _onTearDown();
        } finally {
          if (!_phaseController.isClosed) {
            await _phaseController.close();
          }
        }
      }();
}

/// 仅供外部 App 兼容模式使用的一次性单连接回环监听器（`127.0.0.1:0`，ADR-16 §2.2.3）。
///
/// 严格遵循单次 `accept` 即刻销毁监听 `ServerSocket` 纪律：
/// 第一个客户端连入（或超时、底层隧道中断、主动 `close()`）后立刻关闭监听端口，
/// 杜绝在本机长期暴露可被其他进程探测或抢连的本地转发端口。
class ManagedOneShotLoopback {
  ManagedOneShotLoopback._({
    required ServerSocket server,
    required ManagedTunnelSession<InMemoryStreamEndpoint> inner,
    required Duration acceptTimeout,
  })  : _server = server,
        _inner = inner,
        port = server.port {
    _start(acceptTimeout);
  }

  final ServerSocket _server;
  final ManagedTunnelSession<InMemoryStreamEndpoint> _inner;

  /// 实际绑定的 `127.0.0.1` 随机临时端口。
  final int port;

  InternetAddress get address => InternetAddress.loopbackIPv4;
  String get authority => '127.0.0.1:$port';
  EndpointRoutePlan get routePlan => _inner.routePlan;
  bool get reusedExistingSession => _inner.reusedExistingSession;
  TunnelSessionPhase get phase => _inner.phase;
  TunnelInterruption? get interruption => _inner.interruption;
  Stream<TunnelSessionPhase> get phaseChanges => _inner.phaseChanges;
  Future<void> get done => _inner.done;

  final _accepted = Completer<void>();
  Future<void> get accepted => _accepted.future;

  bool _listenerClosed = false;
  bool get isListenerClosed => _listenerClosed;

  Timer? _acceptTimer;
  StreamSubscription<Socket>? _serverSub;
  StreamSubscription<TunnelSessionPhase>? _phaseSub;
  StreamSubscription<Uint8List>? _inboundSub;
  StreamSubscription<Uint8List>? _clientSub;
  Socket? _client;
  Future<void>? _closeFuture;

  void _start(Duration acceptTimeout) {
    _phaseSub = _inner.phaseChanges.listen((nextPhase) {
      if (nextPhase != TunnelSessionPhase.active) {
        unawaited(_closeListener());
        _client?.destroy();
        if (!_accepted.isCompleted) {
          _accepted.complete();
        }
      }
    });

    _acceptTimer = Timer(acceptTimeout, () {
      if (_client != null || _listenerClosed) return;
      _inner._markInterrupted(
        const TunnelInterruption(
          message: '一次性本地回环端口等待连接超时，已自动关闭',
        ),
      );
      unawaited(close());
    });

    _serverSub = _server.listen(
      (socket) {
        if (_client != null || !_inner.isActive) {
          socket.destroy();
          return;
        }
        _acceptTimer?.cancel();
        _acceptTimer = null;
        _client = socket;
        // 接纳首个且唯一一个连接后，立即关闭 ServerSocket，后续任何连入直接由内核拒绝。
        unawaited(_closeListener());
        if (!_accepted.isCompleted) {
          _accepted.complete();
        }
        try {
          socket.setOption(SocketOption.tcpNoDelay, true);
        } on Object {
          // 某些测试替身 socket 不支持 setOption 时忽略。
        }
        _inboundSub = _inner.endpoint.inbound.listen(
          socket.add,
          onError: (Object _) => socket.destroy(),
          onDone: () => socket.destroy(),
        );
        _clientSub = socket.listen(
          (chunk) {
            if (!_inner.isActive) return;
            try {
              _inner.endpoint.outbound.add(chunk);
            } on Object {
              socket.destroy();
            }
          },
          onError: (Object _) => unawaited(close()),
          onDone: () => unawaited(close()),
          cancelOnError: true,
        );
      },
      onError: (Object _) => unawaited(close()),
    );
  }

  Future<void> _closeListener() async {
    if (_listenerClosed) return;
    _listenerClosed = true;
    final sub = _serverSub;
    _serverSub = null;
    await sub?.cancel();
    try {
      await _server.close();
    } on Object {
      // 已关闭时忽略。
    }
  }

  Future<void> close() => _closeFuture ??= () async {
        _acceptTimer?.cancel();
        _acceptTimer = null;
        await _closeListener();
        final clientSub = _clientSub;
        _clientSub = null;
        await clientSub?.cancel();
        final inboundSub = _inboundSub;
        _inboundSub = null;
        await inboundSub?.cancel();
        _client?.destroy();
        _client = null;
        final phaseSub = _phaseSub;
        _phaseSub = null;
        await phaseSub?.cancel();
        if (!_accepted.isCompleted) {
          _accepted.complete();
        }
        await _inner.close();
      }();
}

/// 统一托管远控端点 SSH / ProxyJump / SOCKS5 / HTTP 隧道与引用计数租约的监督器（RDESK-2 / ADR-16 §2.4）。
///
/// 核心保证：
/// 1. **三种路由语义**：
///    - [DesktopTunnelMode.inheritRoute]：复用主机配置的代理或 `ProxyJump` 链路（目标机自身无需开启 `sshd`）。
///    - [DesktopTunnelMode.viaSelfSsh]：经完整路线认证到目标机自身的 `sshd`，再向 `remoteBindHost:port` 打开 `direct-tcpip`。
///    - [DesktopTunnelMode.direct]：仅在显式配置为直连时才直拨目标机端口。
/// 2. **零本地监听端口**：默认通过 [openInMemoryStream] 或 [openSocketPairFd] 交付受控字节流；
///    外部 App 兼容路径提供 [openOneShotLoopback] 单次接纳即销毁监听。
/// 3. **Fail-Closed 与零静默重拨（RTE02 / RTE04 / REG02 / SEC06）**：任何路由、凭据、代理、指纹、认证或转发失败立即报错，
///    绝不降级直连；底层链路断开 `< 1s` 内进入 [TunnelSessionPhase.interrupted] 且不自动重拨；无头租约零 PTY、零启动命令。
class TunnelSupervisor {
  TunnelSupervisor({
    required this.sshService,
    required this.vaultController,
    List<ActiveTerminalSession> Function()? activeSessions,
    this.idleGrace = const Duration(seconds: 15),
  }) : _activeSessions = activeSessions ?? (() => const []);

  final SshService sshService;
  final VaultController vaultController;
  final List<ActiveTerminalSession> Function() _activeSessions;

  /// 无头 SSH 租约归零后的温热保留时长（默认 15 秒，超时后按逆序销毁各跳连接）。
  final Duration idleGrace;

  final _headlessLeases = <String, _HeadlessSshLease>{};
  final _connectingLeases = <String, _SingleflightHeadlessDial>{};
  final _activeTunnelSessions =
      <String, ManagedTunnelSession<TunneledStreamEndpoint>>{};
  bool _disposed = false;

  TunnelLeaseStats get stats {
    var activeConsumers = 0;
    var idleLeases = 0;
    for (final lease in _headlessLeases.values) {
      activeConsumers += lease.activeConsumers;
      if (lease.activeConsumers == 0) {
        idleLeases++;
      }
    }
    return TunnelLeaseStats(
      headlessLeaseCount: _headlessLeases.length,
      activeHeadlessConsumers: activeConsumers,
      idleHeadlessLeases: idleLeases,
      activeTunnelSessions: _activeTunnelSessions.length,
    );
  }

  /// 打开纯内存双向字节流隧道（0 个 `127.0.0.1` 监听端口）。
  Future<ManagedTunnelSession<InMemoryStreamEndpoint>> openInMemoryStream({
    required HostProfile host,
    required HostEndpoint endpoint,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    EndpointRoutePlan? frozenRoutePlan,
    ConnectionAttempt? attempt,
  }) async {
    final opened = await _openRawTunnel(
      host: host,
      endpoint: endpoint,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
      frozenRoutePlan: frozenRoutePlan,
      attempt: attempt,
    );

    final sessionId = const Uuid().v4();
    late final ManagedTunnelSession<InMemoryStreamEndpoint> session;
    StreamSubscription<Uint8List>? rawSub;
    var rawCleaned = false;

    Future<void> cleanRaw() async {
      if (rawCleaned) return;
      rawCleaned = true;
      opened.cancelLossWatch();
      try {
        opened.stream.destroy();
      } on Object {
        // 忽略底层已断开的异常。
      }
      final sub = rawSub;
      rawSub = null;
      await sub?.cancel();
      await opened.releaseLease();
      _activeTunnelSessions.remove(sessionId);
    }

    final inboundController = StreamController<Uint8List>(
      onPause: () => rawSub?.pause(),
      onResume: () => rawSub?.resume(),
      onCancel: () {
        if (session.isActive) {
          unawaited(session.close());
        }
      },
    );

    final outboundSink = _TunnelOutboundSink(
      onAdd: (chunk) {
        if (!session.isActive) {
          throw SocketException(
            session.interruption?.message ?? '隧道文件描述符已关闭',
          );
        }
        opened.stream.sink.add(chunk);
      },
      onClose: () => unawaited(session.close()),
    );

    session = ManagedTunnelSession<InMemoryStreamEndpoint>._(
      id: sessionId,
      routePlan: opened.plan,
      endpoint: InMemoryStreamEndpoint(
        inbound: inboundController.stream,
        outbound: outboundSink,
      ),
      reusedExistingSession: opened.reusedExisting,
      onTearDown: () async {
        await cleanRaw();
        if (!inboundController.isClosed) {
          if (inboundController.hasListener) {
            await inboundController.close();
          } else {
            unawaited(inboundController.close());
          }
        }
      },
    );

    _activeTunnelSessions[sessionId] = session;

    opened.onTransportLost((cause) {
      session._markInterrupted(
        TunnelInterruption(
          message: '底层隧道连接已中断，未自动重连',
          cause: cause,
        ),
      );
    });

    rawSub = opened.stream.stream.listen(
      (chunk) {
        if (!inboundController.isClosed) {
          inboundController.add(chunk);
        }
      },
      onError: (Object error) {
        session._markInterrupted(
          TunnelInterruption(
            message: '底层隧道连接已中断，未自动重连',
            cause: error,
          ),
        );
      },
      onDone: () {
        if (session.isActive && !session._closingByCaller) {
          session._markInterrupted(
            const TunnelInterruption(
              message: '底层隧道连接已中断，未自动重连',
            ),
          );
        } else if (!inboundController.isClosed) {
          unawaited(inboundController.close());
        }
      },
      cancelOnError: true,
    );

    return session;
  }

  /// 打开匿名 POSIX `AF_UNIX, SOCK_STREAM` `socketpair` 文件描述符隧道（0 个 `127.0.0.1` 监听端口）。
  Future<ManagedTunnelSession<SocketPairFdEndpoint>> openSocketPairFd({
    required HostProfile host,
    required HostEndpoint endpoint,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    EndpointRoutePlan? frozenRoutePlan,
    ConnectionAttempt? attempt,
  }) async {
    final opened = await _openRawTunnel(
      host: host,
      endpoint: endpoint,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
      frozenRoutePlan: frozenRoutePlan,
      attempt: attempt,
    );

    final sessionId = const Uuid().v4();
    late final ManagedTunnelSession<SocketPairFdEndpoint> session;
    late final PosixSocketPairBridge bridge;
    var rawCleaned = false;

    Future<void> closeRemote() async {
      if (rawCleaned) return;
      rawCleaned = true;
      opened.cancelLossWatch();
      try {
        opened.stream.destroy();
      } on Object {
        // 忽略已销毁异常。
      }
      await opened.releaseLease();
      _activeTunnelSessions.remove(sessionId);
    }

    try {
      bridge = await PosixSocketPairBridge.connect(
        inboundFromRemote: opened.stream.stream,
        sendToRemote: (chunk) => opened.stream.sink.add(chunk),
        closeRemote: closeRemote,
        onBroken: (error) {
          session._markInterrupted(
            TunnelInterruption(
              message: '底层隧道连接已中断，未自动重连',
              cause: error,
            ),
          );
        },
      );
    } catch (_) {
      await closeRemote();
      rethrow;
    }

    session = ManagedTunnelSession<SocketPairFdEndpoint>._(
      id: sessionId,
      routePlan: opened.plan,
      endpoint: SocketPairFdEndpoint(bridge.peerFd),
      reusedExistingSession: opened.reusedExisting,
      adoptFd: bridge.takePeerFd,
      onTearDown: () async {
        await bridge.close();
        await closeRemote();
      },
    );

    _activeTunnelSessions[sessionId] = session;

    opened.onTransportLost((cause) {
      session._markInterrupted(
        TunnelInterruption(
          message: '底层隧道连接已中断，未自动重连',
          cause: cause,
        ),
      );
    });

    return session;
  }

  /// 打开一次性单连接本地回环隧道（`127.0.0.1:0`，首个客户端连入即刻关闭 `ServerSocket`）。
  Future<ManagedOneShotLoopback> openOneShotLoopback({
    required HostProfile host,
    required HostEndpoint endpoint,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    EndpointRoutePlan? frozenRoutePlan,
    ConnectionAttempt? attempt,
    Duration acceptTimeout = const Duration(seconds: 15),
  }) async {
    final inner = await openInMemoryStream(
      host: host,
      endpoint: endpoint,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
      frozenRoutePlan: frozenRoutePlan,
      attempt: attempt,
    );
    final ServerSocket server;
    try {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    } catch (_) {
      await inner.close();
      rethrow;
    }
    return ManagedOneShotLoopback._(
      server: server,
      inner: inner,
      acceptTimeout: acceptTimeout,
    );
  }

  /// 立即终止所有活动隧道会话并逆序释放全部无头 SSH 租约。
  Future<void> shutdownAll() async {
    for (final dial in _connectingLeases.values.toList()) {
      dial.cancelAll();
    }
    _connectingLeases.clear();

    final sessions = _activeTunnelSessions.values.toList();
    _activeTunnelSessions.clear();
    for (final session in sessions) {
      await session.close();
    }

    final leases = _headlessLeases.values.toList();
    _headlessLeases.clear();
    for (final lease in leases) {
      lease.disposeReverseOrder();
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await shutdownAll();
  }

  Future<_OpenedRawTunnel> _openRawTunnel({
    required HostProfile host,
    required HostEndpoint endpoint,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    EndpointRoutePlan? frozenRoutePlan,
    ConnectionAttempt? attempt,
  }) async {
    if (_disposed) {
      throw StateError('隧道管理器已关闭');
    }
    final pending = attempt ?? ConnectionAttempt();
    pending.throwIfCancelled();

    final EndpointRoutePlan plan;
    if (frozenRoutePlan != null) {
      if (frozenRoutePlan.secretsForgotten) {
        throw StateError('远控隧道路线中的凭据已清除，请重新发起连接');
      }
      plan = frozenRoutePlan;
    } else {
      final vault = await vaultController.ready();
      pending.throwIfCancelled();
      final connectionHost = vault.hosts.firstWhere(
        (value) => value.id == host.id,
        orElse: () => host,
      );
      plan = resolveEndpointRoutePlan(
        connectionHost,
        endpoint,
        hosts: vault.hosts,
        proxyProfiles: vault.proxyProfiles,
        keys: vault.keys,
        identities: vaultIdentityMaps(vault),
      );
      final credProblem = unreadableEndpointTunnelCredentialProblem(
        connectionHost,
        endpoint,
        vault,
        vaultController.repository.unreadableSecrets,
      );
      if (credProblem != null) {
        throw CredentialUnavailableException(credProblem);
      }
    }

    final sshPlan = plan.sshPlan;
    if (sshPlan == null) {
      final rawSocket = await sshService.openRawEndpointStream(
        entry: plan.entry,
        target: plan.dialEndpoint,
        targetLabel: plan.targetLabel,
        attempt: pending,
      );
      return _OpenedRawTunnel(
        plan: plan,
        stream: rawSocket,
        reusedExisting: false,
        releaseLease: () async {},
      );
    }

    // 1. 优先复用已打开且路线+身份完全一致的终端 SSH 会话（不重拨、零额外握手，NET10）。
    final borrowed = await _tryOpenFromActiveTerminalSession(
      plan: plan,
      sshPlan: sshPlan,
      pending: pending,
    );
    if (borrowed != null) {
      return borrowed;
    }

    // 2. 复用或单飞建立引用计数无头 SSH 租约（0 PTY、0 shell、0 startupCommand，REG02）。
    final (:lease, :reused) = await _acquireHeadlessLease(
      sshPlan: sshPlan,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
      callerAttempt: pending,
    );

    final SSHForwardChannel channel;
    try {
      channel = await pending.waitFor<SSHForwardChannel>(
        _raceFutureWithLoss(
          lease.terminalClient.forwardLocal(
            plan.dialEndpoint.host,
            plan.dialEndpoint.port,
          ),
          lease.lost,
          () => ConnectionGone(sshPlan.hops.last.host.label),
        ),
        onCancelled: (c) => c.destroy(),
      );
    } on ConnectionCancelledException {
      _releaseHeadlessConsumer(lease);
      rethrow;
    } catch (error) {
      _releaseHeadlessConsumer(lease);
      throw _wrapForwardError(plan.mode, sshPlan, plan.dialEndpoint, error);
    }

    var released = false;
    void Function()? stopLossWatch;
    return _OpenedRawTunnel(
      plan: plan,
      stream: channel,
      reusedExisting: reused,
      registerLossWatch: (notify) {
        stopLossWatch = lease.watchLoss(() => notify(null));
      },
      cancelLossWatchCallback: () {
        stopLossWatch?.call();
        stopLossWatch = null;
      },
      releaseLease: () async {
        if (released) return;
        released = true;
        stopLossWatch?.call();
        stopLossWatch = null;
        _releaseHeadlessConsumer(lease);
      },
    );
  }

  Future<_OpenedRawTunnel?> _tryOpenFromActiveTerminalSession({
    required EndpointRoutePlan plan,
    required RoutePlan sshPlan,
    required ConnectionAttempt pending,
  }) async {
    for (final session in _activeSessions()) {
      if (!session.connected ||
          session.closedByUser ||
          !session.isSsh ||
          session.routePlan == null) {
        continue;
      }
      final tabRoute = session.routePlan!;

      // 2a. 完整 SSH 路线命中（ViaSelfSsh，或目标与末跳跳板完全一致）：直接走 SshLease。
      if (tabRoute.shape == sshPlan.shape &&
          session.sshClient != null &&
          !session.sshClient!.isClosed) {
        final SshLease lease;
        try {
          lease = SshLease.of(session);
        } on ConnectionGone {
          continue;
        }
        final SSHForwardChannel channel;
        try {
          channel = await pending.waitFor<SSHForwardChannel>(
            lease.read(
              (client) => client.forwardLocal(
                plan.dialEndpoint.host,
                plan.dialEndpoint.port,
              ),
            ),
            onCancelled: (c) => c.destroy(),
          );
        } on ConnectionCancelledException {
          lease.release();
          rethrow;
        } on ConnectionGone {
          lease.release();
          continue;
        } catch (error) {
          lease.release();
          throw _wrapForwardError(plan.mode, sshPlan, plan.dialEndpoint, error);
        }

        var released = false;
        var watchingLoss = true;
        void Function(Object? cause)? lossListener;
        unawaited(
          lease.lost.then((_) {
            if (watchingLoss) {
              watchingLoss = false;
              lossListener?.call(ConnectionGone(lease.hostLabel));
            }
          }),
        );
        return _OpenedRawTunnel(
          plan: plan,
          stream: channel,
          reusedExisting: true,
          registerLossWatch: (notify) {
            if (!lease.alive) {
              notify(ConnectionGone(lease.hostLabel));
              return;
            }
            lossListener = notify;
          },
          cancelLossWatchCallback: () {
            watchingLoss = false;
            lossListener = null;
          },
          releaseLease: () async {
            if (released) return;
            released = true;
            watchingLoss = false;
            lossListener = null;
            lease.release();
          },
        );
      }

      // 2b. 前缀跳板命中（InheritRoute 借用已打开终端标签的前 k 跳跳板客户端）。
      if (tabRoute.matchesSshPrefix(sshPlan) &&
          session.sshClients.length >= sshPlan.hops.length) {
        final hopIndex = sshPlan.hops.length - 1;
        final hopClient = session.sshClients[hopIndex];
        if (hopClient.isClosed) continue;

        final lost = Completer<void>();
        void markLost() {
          if (!lost.isCompleted) lost.complete();
        }

        final unhook = session.onRelease(markLost);
        for (var i = 0; i <= hopIndex; i++) {
          unawaited(
            session.sshClients[i].done.then(
              (_) => markLost(),
              onError: (Object _) => markLost(),
            ),
          );
        }
        if (lost.isCompleted) {
          unhook();
          continue;
        }

        final SSHForwardChannel channel;
        try {
          channel = await pending.waitFor<SSHForwardChannel>(
            _raceFutureWithLoss(
              hopClient.forwardLocal(
                plan.dialEndpoint.host,
                plan.dialEndpoint.port,
              ),
              lost.future,
              () => ConnectionGone(sshPlan.hops[hopIndex].host.label),
            ),
            onCancelled: (c) => c.destroy(),
          );
        } on ConnectionCancelledException {
          unhook();
          rethrow;
        } on ConnectionGone {
          unhook();
          continue;
        } catch (error) {
          unhook();
          throw _wrapForwardError(plan.mode, sshPlan, plan.dialEndpoint, error);
        }

        var released = false;
        var watchingLoss = true;
        void Function(Object? cause)? lossListener;
        unawaited(
          lost.future.then((_) {
            if (watchingLoss) {
              watchingLoss = false;
              lossListener?.call(
                ConnectionGone(sshPlan.hops[hopIndex].host.label),
              );
            }
          }),
        );
        return _OpenedRawTunnel(
          plan: plan,
          stream: channel,
          reusedExisting: true,
          registerLossWatch: (notify) {
            if (lost.isCompleted) {
              notify(ConnectionGone(sshPlan.hops[hopIndex].host.label));
              return;
            }
            lossListener = notify;
          },
          cancelLossWatchCallback: () {
            watchingLoss = false;
            lossListener = null;
          },
          releaseLease: () async {
            if (released) return;
            released = true;
            watchingLoss = false;
            lossListener = null;
            unhook();
          },
        );
      }
    }
    return null;
  }

  Future<({_HeadlessSshLease lease, bool reused})> _acquireHeadlessLease({
    required RoutePlan sshPlan,
    required HostKeyVerifier verifyHostKey,
    required KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt callerAttempt,
  }) async {
    final shape = sshPlan.shape;
    final existing = _headlessLeases[shape];
    if (existing != null && existing.isAlive) {
      existing.acquire();
      return (lease: existing, reused: true);
    }
    if (existing != null) {
      _headlessLeases.remove(shape);
      existing.disposeReverseOrder();
    }

    final inflight = _connectingLeases[shape];
    if (inflight != null) {
      final lease = await inflight.join(callerAttempt);
      return (lease: lease, reused: true);
    }

    final dial = _SingleflightHeadlessDial(
      onRun: (sharedAttempt) => sshService.connectHeadless(
        routePlan: sshPlan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        attempt: sharedAttempt,
      ),
      onCreateLease: (clients) {
        late final _HeadlessSshLease created;
        created = _HeadlessSshLease(
          shape: shape,
          clients: clients,
          onUnexpectedDrop: () {
            if (identical(_headlessLeases[shape], created)) {
              _headlessLeases.remove(shape);
            }
            created.disposeReverseOrder();
          },
        );
        if (_disposed) {
          created.disposeReverseOrder();
          throw StateError('隧道管理器已关闭');
        }
        _headlessLeases[shape] = created;
        return created;
      },
      onOrphanedLease: (lease) {
        if (identical(_headlessLeases[lease.shape], lease)) {
          _headlessLeases.remove(lease.shape);
        }
        lease.disposeReverseOrder();
      },
      onFinished: (self) {
        if (identical(_connectingLeases[shape], self)) {
          _connectingLeases.remove(shape);
        }
      },
    );
    _connectingLeases[shape] = dial;
    final lease = await dial.join(callerAttempt);
    return (lease: lease, reused: false);
  }

  void _releaseHeadlessConsumer(_HeadlessSshLease lease) {
    lease.releaseConsumer();
    if (lease.activeConsumers > 0) return;
    if (!lease.isAlive || _disposed || idleGrace <= Duration.zero) {
      if (identical(_headlessLeases[lease.shape], lease)) {
        _headlessLeases.remove(lease.shape);
      }
      lease.disposeReverseOrder();
      return;
    }
    lease.scheduleIdleEviction(idleGrace, () {
      if (lease.activeConsumers > 0) return;
      if (identical(_headlessLeases[lease.shape], lease)) {
        _headlessLeases.remove(lease.shape);
      }
      lease.disposeReverseOrder();
    });
  }

  static Object _wrapForwardError(
    DesktopTunnelMode mode,
    RoutePlan sshPlan,
    Endpoint dialEndpoint,
    Object error,
  ) {
    if (error is RouteHopException || error is ConnectionCancelledException) {
      return error;
    }
    final hopIndex = sshPlan.hops.length - 1;
    final hop = sshPlan.hops[hopIndex];
    final who = mode == DesktopTunnelMode.inheritRoute
        ? '跳板机“${hop.host.label}”'
        : '目标“${hop.host.label}”';
    final reason = switch (error) {
      SSHChannelOpenError(:final description) => '对方拒绝打开转发通道（$description）',
      _ => '$error',
    };
    return RouteHopException(
      hopIndex,
      '$who（${hop.endpoint.authority}）转发失败（到 ${dialEndpoint.authority}）：$reason',
      error,
      relayed: hopIndex > 0 || sshPlan.entry is ProxyEntry,
    );
  }

  static Future<T> _raceFutureWithLoss<T>(
    Future<T> work,
    Future<void> lost,
    Object Function() buildLostError,
  ) {
    final completer = Completer<T>();
    lost.then((_) {
      if (!completer.isCompleted) {
        completer.completeError(buildLostError());
      }
    });
    work.then(
      (value) {
        if (!completer.isCompleted) {
          completer.complete(value);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) {
          completer.completeError(error, stack);
        }
      },
    );
    return completer.future;
  }
}

final class _OpenedRawTunnel {
  _OpenedRawTunnel({
    required this.plan,
    required this.stream,
    required this.reusedExisting,
    required this.releaseLease,
    void Function(void Function(Object? cause))? registerLossWatch,
    void Function()? cancelLossWatchCallback,
  })  : _registerLossWatch = registerLossWatch,
        _cancelLossWatchCallback = cancelLossWatchCallback;

  final EndpointRoutePlan plan;
  final SSHSocket stream;
  final bool reusedExisting;
  final Future<void> Function() releaseLease;
  final void Function(void Function(Object? cause))? _registerLossWatch;
  final void Function()? _cancelLossWatchCallback;

  void onTransportLost(void Function(Object? cause) notify) {
    _registerLossWatch?.call(notify);
  }

  void cancelLossWatch() {
    _cancelLossWatchCallback?.call();
  }
}

final class _TunnelOutboundSink implements Sink<Uint8List> {
  _TunnelOutboundSink({
    required void Function(Uint8List data) onAdd,
    required void Function() onClose,
  })  : _onAdd = onAdd,
        _onClose = onClose;

  final void Function(Uint8List data) _onAdd;
  final void Function() _onClose;

  @override
  void add(Uint8List data) => _onAdd(data);

  @override
  void close() => _onClose();
}

/// 单飞并发去重的无头 SSH 握手任务：多个并发端点请求同一 `RoutePlan.shape` 时只拨一次号，
/// 单个调用方取消不影响其他仍在等待的调用方；所有等待方均取消时立即中止底层连接。
final class _SingleflightHeadlessDial {
  _SingleflightHeadlessDial({
    required Future<List<SSHClient>> Function(ConnectionAttempt sharedAttempt)
        onRun,
    required _HeadlessSshLease Function(List<SSHClient> clients) onCreateLease,
    required void Function(_HeadlessSshLease lease) onOrphanedLease,
    required void Function(_SingleflightHeadlessDial self) onFinished,
  })  : _onRun = onRun,
        _onCreateLease = onCreateLease,
        _onOrphanedLease = onOrphanedLease,
        _onFinished = onFinished;

  final Future<List<SSHClient>> Function(ConnectionAttempt sharedAttempt)
      _onRun;
  final _HeadlessSshLease Function(List<SSHClient> clients) _onCreateLease;
  final void Function(_HeadlessSshLease lease) _onOrphanedLease;
  final void Function(_SingleflightHeadlessDial self) _onFinished;

  late final ConnectionAttempt _sharedAttempt = ConnectionAttempt(
    onStage: (stage) {
      for (final waiter in _waiters.toList()) {
        waiter.report(stage);
      }
    },
    onCheckPrompt: (prompt) {
      for (final waiter in _waiters.toList()) {
        waiter.reportCheck(prompt);
      }
    },
  );

  final _waiters = <ConnectionAttempt>{};
  Future<_HeadlessSshLease>? _leaseFuture;
  _HeadlessSshLease? _createdLease;
  int _acquiredCount = 0;
  bool _completed = false;

  Future<_HeadlessSshLease> join(ConnectionAttempt caller) async {
    caller.throwIfCancelled();
    _waiters.add(caller);
    unawaited(
      caller.cancelled.future.then((_) {
        _waiters.remove(caller);
        if (_waiters.isEmpty && !_completed) {
          _sharedAttempt.cancel();
        }
      }),
    );

    final future = _leaseFuture ??= _execute();
    try {
      final lease = await caller.waitFor<_HeadlessSshLease>(future);
      if (!lease.isAlive) {
        throw const ConnectionGone('headless-ssh');
      }
      lease.acquire();
      _acquiredCount++;
      return lease;
    } finally {
      _waiters.remove(caller);
      final created = _createdLease;
      if (created != null && _waiters.isEmpty && _acquiredCount == 0) {
        _onOrphanedLease(created);
      }
    }
  }

  void cancelAll() {
    _waiters.clear();
    if (!_completed) {
      _sharedAttempt.cancel();
    }
  }

  Future<_HeadlessSshLease> _execute() async {
    try {
      final clients = await _onRun(_sharedAttempt);
      _completed = true;
      if (_waiters.isEmpty) {
        for (final client in clients.reversed) {
          client.closeQuietly();
        }
        throw const ConnectionCancelledException();
      }
      final created = _onCreateLease(clients);
      _createdLease = created;
      return created;
    } finally {
      _completed = true;
      _onFinished(this);
    }
  }
}

/// 池中单条引用计数的无头 SSH 链路（可含多跳跳板 `[J1, ..., Jk]`）。
///
/// 监听链路上**任意一跳**的 `done` 事件：即使首跳 `J1` 拔网线，也能在毫秒级触发断流通知，
/// 无需傻等末跳 `Jk` 的保活超时。
final class _HeadlessSshLease {
  _HeadlessSshLease({
    required this.shape,
    required this.clients,
    required void Function() onUnexpectedDrop,
  }) : _onUnexpectedDrop = onUnexpectedDrop {
    for (final client in clients) {
      unawaited(
        client.done.then(
          (_) => _handleDrop(),
          onError: (Object _) => _handleDrop(),
        ),
      );
    }
  }

  final String shape;
  final List<SSHClient> clients;
  final void Function() _onUnexpectedDrop;

  final _lost = Completer<void>();
  final _lossWatchers = <void Function()>{};
  Timer? _idleTimer;
  int _activeConsumers = 0;
  bool _disposed = false;

  SSHClient get terminalClient => clients.last;
  int get activeConsumers => _activeConsumers;
  Future<void> get lost => _lost.future;

  bool get isAlive =>
      !_disposed &&
      !_lost.isCompleted &&
      clients.isNotEmpty &&
      clients.every((c) => !c.isClosed);

  void acquire() {
    _idleTimer?.cancel();
    _idleTimer = null;
    _activeConsumers++;
  }

  void releaseConsumer() {
    if (_activeConsumers > 0) {
      _activeConsumers--;
    }
  }

  void scheduleIdleEviction(Duration grace, void Function() onExpire) {
    _idleTimer?.cancel();
    _idleTimer = Timer(grace, () {
      _idleTimer = null;
      onExpire();
    });
  }

  void Function() watchLoss(void Function() listener) {
    if (!isAlive) {
      listener();
      return () {};
    }
    _lossWatchers.add(listener);
    return () => _lossWatchers.remove(listener);
  }

  void _handleDrop() {
    if (_disposed || _lost.isCompleted) return;
    _idleTimer?.cancel();
    _idleTimer = null;
    _lost.complete();
    final watchers = List.of(_lossWatchers);
    _lossWatchers.clear();
    for (final watcher in watchers) {
      try {
        watcher();
      } on Object {
        // 单个监听异常不影响其余会话立即进入 interrupted。
      }
    }
    _onUnexpectedDrop();
  }

  void disposeReverseOrder() {
    if (_disposed) return;
    _disposed = true;
    _idleTimer?.cancel();
    _idleTimer = null;
    if (!_lost.isCompleted) {
      _lost.complete();
    }
    final watchers = List.of(_lossWatchers);
    _lossWatchers.clear();
    for (final watcher in watchers) {
      try {
        watcher();
      } on Object {
        // 见上。
      }
    }
    for (final client in clients.reversed) {
      client.closeQuietly();
    }
  }
}
