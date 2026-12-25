import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../../domain/connection/connection_route.dart';
import '../../domain/ai/ai_cli_launch.dart';
import '../../domain/tmux/ai_cli_tmux_run.dart';
import '../../domain/models/host.dart';
import '../../domain/models/server_stats.dart';
import '../../domain/plugins/mosh_bootstrap.dart';
import '../../domain/plugins/mosh_install_hint.dart';
import '../../domain/connection/restore_hold.dart';
import '../../domain/vault/security_key.dart';
import '../../domain/connection/tailscale_ssh.dart';
import '../../domain/tmux/tmux_target.dart';
import '../terminal/terminal_input_controller.dart';
import '../terminal/terminal_session_adapter.dart';
import '../tmux/tmux_protocol.dart';
import '../tmux/tmux_service.dart';
import '../transport/proxy_transport.dart';
import 'ai_cli_launch_handshake.dart';
import 'server_monitor_service.dart';
import 'ssh_client_defaults.dart';
import 'ssh_identity.dart';
import 'ssh_login_watch.dart';

typedef HostKeyVerifier = Future<bool> Function(
  HostProfile host,
  String algorithm,
  String fingerprint,
);

typedef KeyboardInteractiveHandler = Future<List<String>?> Function(
  String name,
  String instruction,
  List<({String text, bool echo})> prompts,
);

class ConnectionCancelledException implements Exception {
  const ConnectionCancelledException();

  @override
  String toString() => '连接已由用户终止';
}

/// 路线上某一跳、某个阶段失败：哪台机器、卡在哪一步、什么原因（JMP02 / JMP04）。
class RouteHopException implements IOException {
  const RouteHopException(this.hop, this.message, this.cause,
      {this.relayed = false});

  /// 从 0 数的跳序号；等于跳板数时就是目标。
  final int hop;
  final String message;

  /// 原始错误，给测试和日志用；界面只显示 [message]。
  final Object cause;

  /// 这一跳不是手机直接连的：第一跳经代理，或者后面的跳经上一跳转发。
  /// 这时「连上后在登录前被关」也可能是代理、跳板机之后那一段断了，App 看不到（见 connectionHint）。
  final bool relayed;

  @override
  String toString() => message;
}

/// 这次连接是用户新开的，还是断线后的恢复。
///
/// 只有 [fresh] 会执行主机的 startupCommand。恢复时重跑它等于替用户再执行一遍命令——
/// 对托管终端（startupCommand 就是那条管理命令）尤其危险（A04 / REG02）。
enum ConnectionPurpose { fresh, restore, probe }

/// 测试连接的结果。[tty] 是远端分配的终端设备名（如 /dev/pts/3），Telnet 没有这一项。
///
/// [tmux] 是顺带的只读 tmux 查询（R41）：让用户在保存前就知道这台机器能不能用 tmux。
/// 查不出来时 [tmux] 为 null、原因在 [tmuxProblem]，但不算测试连接失败——SSH 和 PTY 已经通了。
class ProbeOutcome {
  const ProbeOutcome({required this.tty, this.tmux, this.tmuxProblem});
  final String? tty;
  final TmuxProbe? tmux;
  final String? tmuxProblem;
}

enum ConnectionStep {
  dial,
  proxy,
  handshake,
  check,
  forward,
  shell,
  pty,

  /// Mosh：核对本机的 Mosh 插件（批准、证书、握手），还没碰服务器。
  plugin,

  /// Mosh 第一段：已经登录，经 SSH 在远端启动 mosh-server。
  moshServer,

  /// Mosh 第二段：SSH 已断开，材料交给插件，由它经 UDP 直连。
  moshUdp,

  /// Mosh 附着 tmux 的第二段（R42）：插件在连 UDP，SSH 先留着，核对 Mosh 那一侧附着的是这个 tmux 会话再断开。
  moshTmux,

  /// 插件主机（X12）：核对本机的插件装着、批准了、可用。还没打开会话。
  pluginHost,

  /// 插件主机：插件正在打开会话。它自己联网，本 App 不知道它连去哪。
  pluginSession,
}

/// 连接进行到了哪一步，给等待界面显示用。
///
/// 同一次尝试的阶段严格按代码顺序上报；尝试被取消后不再上报，所以界面上不会出现
/// 「已经取消了，进度还在往前走」或者旧尝试的进度盖掉新尝试的情况（NET09）。
class ConnectionStage {
  const ConnectionStage(
    this.step, {
    this.hop = 0,
    this.hopCount = 1,
    this.label = '',
    this.detail = '',
  });

  final ConnectionStep step;

  /// 从 0 数的跳序号，[hopCount] 是跳板数 + 1（目标）。
  final int hop;
  final int hopCount;

  /// 这一跳主机的名称。
  final String label;

  /// 地址之类的补充，比如代理端点、下一跳地址。
  final String detail;

  String describe() {
    final prefix = hopCount > 1 ? '第 ${hop + 1}/$hopCount 跳，' : '';
    return switch (step) {
      ConnectionStep.dial => '$prefix正在连接“$label”（$detail）',
      ConnectionStep.proxy => '$prefix正在经代理连接“$label”（代理 $detail）',
      ConnectionStep.handshake => '$prefix“$label”：SSH 握手、核对指纹、登录',
      ConnectionStep.check => '$prefix“$label”：等你完成 Tailscale check',
      ConnectionStep.forward => '$prefix“$label”：转发到下一跳（$detail）',
      ConnectionStep.shell => '正在打开终端',
      ConnectionStep.pty => '正在检查远端终端（PTY）',
      ConnectionStep.plugin => '正在核对本机的 Mosh 插件（还没连服务器）',
      ConnectionStep.moshServer =>
        '第 1 段 SSH：“$label”（$detail）已登录，正在启动 mosh-server',
      ConnectionStep.moshUdp => '第 2 段 UDP：SSH 已断开，Mosh 插件正在直连 $detail',
      ConnectionStep.moshTmux =>
        '第 2 段 UDP：Mosh 插件正在直连 $detail；SSH 先留着，核对 tmux 会话“$label”附着上了再断开',
      ConnectionStep.pluginHost => '正在核对本机的插件“$label”（还没打开会话）',
      ConnectionStep.pluginSession => '插件“$label”正在打开会话：它自己联网，不经过本 App 的代理和跳板',
    };
  }

  @override
  String toString() => describe();
}

/// App 发起 TCP 连接的唯一入口，测试可替换成记录端点的实现。
typedef TcpDialer = Future<Socket> Function(
  String host,
  int port, {
  Duration? timeout,
});

Future<Socket> _systemDial(String host, int port, {Duration? timeout}) =>
    Socket.connect(host, port, timeout: timeout);

/// 不经 SSH 通道、由插件会话承载的终端（X09 的 Mosh）。连接层只通过它等结束、关会话，不认识插件的细节。
abstract interface class PluginTerminalLink {
  /// 给界面看的协议名，例如 Mosh。
  String get protocol;

  /// 数据实际走哪，例如「UDP 10.0.2.2:60101」。
  String get detail;

  bool get active;

  /// 会话结束（任何原因）时完成，从不出错。
  Future<void> get ended;

  /// 结束后给用户看的说明（为什么结束、远端可能留下什么、接下来怎么办）；还没结束时为 null。
  String? get endNotice;

  /// 已经结束，而且是远端自己正常结束的（Mosh：远端 shell 退出了，比如输入了 exit）。
  /// 插件报了失败、插件进程没了、本 App 关的，都不算。
  bool get remoteExited;

  /// 幂等。
  Future<void> close();
}

/// Mosh 的 SSH 引导结果：UDP 去哪、带什么 key。
class MoshBootstrapOutcome {
  const MoshBootstrapOutcome(this.udpHost, this.material);

  /// 这次 SSH 实际连上的那个 IP（数字形式）。
  final String udpHost;
  final MoshBootstrapResult material;

  String get authority => udpHost.contains(':')
      ? '[$udpHost]:${material.port}'
      : '$udpHost:${material.port}';
}

class ActiveTerminalSession {
  ActiveTerminalSession({
    required this.id,
    required this.host,
    required this.terminal,
    required this.verifyHostKey,
    required this.keyboardInteractive,
    List<SSHClient> sshClients = const [],
    this.sshSession,
    this.telnetSocket,
    RoutePlan? routePlan,
    this.tmux,
    this.aiLaunch,
    this.aiTmuxRun,
    this.plugin,
    this.resumeTmux,
    this.restored = false,
    this.directPeer,
    TerminalBinding? binding,
    bool Function()? outboundInputOccurred,
    void Function()? activateInput,
    List<StreamSubscription<Object?>> outputSubscriptions = const [],
  })  : _sshClients = sshClients,
        _routePlan = routePlan,
        _binding = binding,
        _outboundInputOccurred = outboundInputOccurred,
        _activateInput = activateInput,
        _outputSubscriptions = outputSubscriptions,
        aiTerminalOriginal = aiLaunch != null;

  /// App 上次被系统结束（或强行停止）前开着的标签，这次启动时放回来（R22，LIFE05）。
  ///
  /// 只有主机和 tmux 目标（[resumeTmux]），没有连接、没有冻结的路线、没有上次的画面；一直是断开的，
  /// [restoreHold] 写明原因，用户点「重新连接」才按保险库现在的配置连（不跑启动命令）。
  factory ActiveTerminalSession.restored({
    required String id,
    required HostProfile host,
    required TerminalSessionAdapter terminal,
    required RestoreHold hold,
    TmuxTarget? tmux,
  }) =>
      ActiveTerminalSession(
        id: id,
        host: host,
        terminal: terminal,
        // 放回来的标签没有当时的指纹核对界面；重新连接时由界面另给。这里给一个一律拒绝的，
        // 万一被拿去用也只会在发送任何登录信息前断开。
        verifyHostKey: (_, __, ___) async => false,
        keyboardInteractive: null,
        resumeTmux: tmux,
        restored: true,
      )
        ..connected = false
        ..restoreHold = hold;

  final String id;
  final HostProfile host;

  /// 这个标签的终端。断线恢复时新旧连接共用它；它归标签（会话控制器）管，
  /// 关连接不销毁它，页面重建也不碰它（GST02）。
  final TerminalSessionAdapter terminal;
  final HostKeyVerifier verifyHostKey;
  final KeyboardInteractiveHandler? keyboardInteractive;
  TerminalInputController get input => terminal.input;

  /// 终端输入交给这条连接的绑定。恢复时新连接一绑定，这条就失效，旧代次再发不出字节。
  final TerminalBinding? _binding;
  final bool Function()? _outboundInputOccurred;
  final void Function()? _activateInput;

  /// A transport write does not prove remote execution. Keep the warning on
  /// this tab until the user has checked the remote state and dismissed it.
  bool inputResultUnknown = false;
  bool get sentInputOnThisConnection => _outboundInputOccurred?.call() ?? false;

  /// Restore input stays closed until SessionController commits this session
  /// as the tab's current generation. Bytes typed during reconnection are
  /// dropped, never queued for the new shell.
  void activateInput() => _activateInput?.call();

  /// 目标和各跳板的 SSH 客户端。连接断了、凭据副本清掉时（[forgetSecrets]）清空：
  /// dartssh2 的客户端对象一直拿着解析好的私钥和密码回调，断了的连接留着它们没有用处。
  List<SSHClient> get sshClients => _sshClients;
  List<SSHClient> _sshClients;
  final SSHSession? sshSession;
  final Socket? telnetSocket;

  /// 建这条连接时冻结的路线（含每一跳的主机配置和私钥副本）。断线恢复沿用它：
  /// 自动恢复只能走同一条路线，不能因为用户期间改了配置就悄悄换代理、换身份（NET10，docs/07）。
  /// 手工构造的会话（测试）和放回来的标签没有，恢复时再按保险库现算。
  ///
  /// App 在后台待久了，凭据副本会被清掉（[forgetSecrets]），只留路线形状（R22，SEC07）。
  RoutePlan? get routePlan => _routePlan;
  RoutePlan? _routePlan;

  /// 清掉这个标签自己拿着的凭据副本：冻结路线里的密码、私钥、代理口令；连接已经断了的，
  /// 连同 SSH 客户端对象一起放掉。还连着的不动客户端——dartssh2 的客户端在连接存续期间
  /// 一直引用着登录用过的私钥，App 拿不走（使用手册写明）。
  void forgetSecrets() {
    final plan = _routePlan;
    if (plan != null && !plan.secretsForgotten) {
      _routePlan = plan.withoutSecrets();
    }
    if (_released) _sshClients = const [];
  }

  /// 这个标签附着的 tmux 客户端（R21）；普通 shell 标签为 null。
  ///
  /// 断线恢复按其中的目标重新附着：远端先核对 uid、socket、server 代次、session ID 和创建时间，
  /// 对不上就停下，不按名字找替身、不新建（TMX04/TMX05）。
  final TmuxClientBinding? tmux;
  final AiCliLaunchSpec? aiLaunch;
  final AiCliTmuxRun? aiTmuxRun;

  /// False as soon as this exec transport ends. Reconnecting the tab opens a
  /// plain shell and must never be presented as the original AI process.
  bool aiTerminalOriginal;

  /// 放回来的标签（[ActiveTerminalSession.restored]）上次附着的 tmux 目标；重新连接时照它附着、照样先核对。
  final TmuxTarget? resumeTmux;

  /// 这是上次 App 被结束前的标签放回来的，没有连过（见 [ActiveTerminalSession.restored]）。
  final bool restored;

  /// 由插件承载的终端（Mosh）；SSH、Telnet 标签为 null。
  ///
  /// 有它时 [sshClients] 是空的：Mosh 只在引导时用了一下 SSH，随即关掉，所以这种标签没有 SFTP、监控、端口转发。
  final PluginTerminalLink? plugin;

  /// 直连时这条 SSH 实际连上的 IP（主机名由系统解析过的那一个）；经代理、经跳板、或不是 SSH 时为 null。
  /// 在已登录的 SSH 标签上切到 Mosh 时（R42），UDP 就发往它：和新开 Mosh 一样，SSH 和 UDP 去的是同一台机器。
  final InternetAddress? directPeer;

  /// 远端输出送进 [terminal] 的订阅。恢复时新旧连接共用同一个 terminal，
  /// 旧连接释放时必须先断开这里，旧通道迟到的字节才不会混进新 shell 的画面。
  final List<StreamSubscription<Object?>> _outputSubscriptions;
  bool connected = true;
  bool closedByUser = false;

  /// 自动恢复停了、为什么停（R22）；没停时为 null。
  RestoreHold? restoreHold;

  /// 自动恢复遇到了只能由用户处理的事（指纹、凭据、Tailscale check、tmux 目标不在了……），
  /// 不再自动重试这个标签，等用户点「重新连接」。
  bool get autoRestoreBlocked => restoreHold?.kind == RestoreHoldKind.untilUser;
  bool _released = false;
  bool _outputDetached = false;
  ServerSystemInfo? systemInfo;
  SessionMonitor? monitor;

  /// 借这条连接的东西（SFTP 通道、端口转发的监听口……）要在关 PTY 和 SSH client 之前放掉，见 [onRelease]。
  final _releaseHooks = <void Function()>[];

  /// 这条连接释放（[abort]）时先调 [hook]，再关 PTY、目标 client、逆序关跳板（docs/03 的顺序：
  /// PTY/借用通道 → 目标 client → 跳板）。已经释放过的，马上调。
  ///
  /// 返回撤销登记的函数：借用者自己先结束时调它，这条连接不会一直攥着已经没用的借用者。
  void Function() onRelease(void Function() hook) {
    if (_released) {
      hook();
      return () {};
    }
    _releaseHooks.add(hook);
    return () => _releaseHooks.remove(hook);
  }

  SSHClient? get sshClient => sshClients.isEmpty ? null : sshClients.last;
  bool get isSsh => sshClient != null;
  Future<void> get done =>
      sshSession?.done ?? telnetSocket?.done ?? plugin?.ended ?? Future.value();

  /// 远端的 shell 自己退出了：服务器先发了退出状态或信号再关的通道（`exit`、Ctrl-D、shell 被结束）。
  /// 这是会话结束，不是断线；断线时通道是跟着传输层一起没的，收不到这两样。插件会话见 [PluginTerminalLink.remoteExited]。
  bool get remoteExited => sshSession != null
      ? sshSession!.exitCode != null || sshSession!.exitSignal != null
      : plugin?.remoteExited ?? false;

  Future<void> ping({Duration timeout = const Duration(seconds: 8)}) async {
    if (!connected) throw StateError('SSH session is disconnected');
    // Mosh 自己管 UDP 上的保活和重传，宿主这边只能看插件会话还在不在。
    if (plugin case final link? when !link.active) {
      throw StateError('Mosh 会话已结束');
    }
    if (sshClients.isNotEmpty) {
      await Future.wait(sshClients.map((client) => client.ping()))
          .timeout(timeout);
      return;
    }
    await telnetSocket?.flush().timeout(timeout);
  }

  /// 释放这条连接的全部网络资源，可以重复调用（LIFE06）。
  ///
  /// 顺序按 docs/03：先放借用者（[onRelease]），再关 PTY 通道，再关目标 client，最后逆序关跳板；
  /// 每个 client 关闭时会关掉自己脚下的 socket（第一跳的就是到代理或第一跳的 TCP）。
  /// 外部 SOCKS 服务不归 App 管，这里只关 App 自己开的那条到代理的连接。
  ///
  /// 不断开输出订阅：shell 刚结束时最后几块输出可能还在路上（dartssh2 的 `done` 先于 stdout 结束），
  /// 断线时立刻断订阅会吞掉断线前的最后一屏。换上新连接或关标签时再调 [detachOutput]。
  void abort() {
    monitor?.stop();
    connected = false;
    if (_released) return;
    _released = true;
    // 终端的输入和尺寸不再交给这条连接：通道马上要关，之后转屏、回到前台引起的尺寸变化、
    // 用户在断开的标签里敲的字，再往这里写都会抛 SSHStateError（R22 回前台时撞上，抛进了布局）。
    // 输出订阅留着，见上。
    _binding?.release();
    final hooks = List.of(_releaseHooks);
    _releaseHooks.clear();
    for (final hook in hooks) {
      try {
        hook();
      } catch (_) {
        // 一个借用者放不掉，不能挡住后面关连接。
      }
    }
    // 传输层已经断了时，PTY 通道什么也发不出去；2.22.5 的 SSHSession.close() 会在一个它自己丢掉的
    // Future 里抛 SSHStateError（没人接得住）。4.1.0 接住了，这里继续先判断：直接交给下面关 client 更省事。
    if (sshClient?.isClosed != true) sshSession?.close();
    for (final client in sshClients.reversed) {
      client.closeQuietly();
    }
    telnetSocket?.destroy();
    // Mosh：插件给 mosh-client 发 SIGHUP，它按协议通知服务器关闭；会话已经结束时什么都不做。
    if (plugin != null) unawaited(plugin!.close());
  }

  /// 不再把这条连接的远端输出送进 [terminal]，也不再把终端输入交给它。可以重复调用。
  ///
  /// 恢复时新旧连接共用同一个 terminal：换上新连接前必须先调它，
  /// 旧通道迟到的字节才不会混进新 shell 的画面（NET09）。
  /// 输入绑定只解除自己这一代：新连接已经绑上时什么都不动。
  void detachOutput() {
    if (_outputDetached) return;
    _outputDetached = true;
    _binding?.release();
    for (final subscription in _outputSubscriptions) {
      unawaited(subscription.cancel());
    }
  }

  /// 用户关标签：断开输出和输入、释放网络资源。重复调用无副作用。
  ///
  /// 不销毁 [terminal]：恢复中途被放弃的新连接和标签共用同一个终端，
  /// 终端由会话控制器在标签真正关掉时销毁。
  Future<void> close() async {
    closedByUser = true;
    detachOutput();
    abort();
  }
}

class SshService {
  SshService({
    TcpDialer? dialer,
    this.tailscaleCheckWait = const Duration(minutes: 10),
    this.tmuxService = const TmuxService(),
  }) : _dial = dialer ?? _systemDial;

  final TcpDialer _dial;
  final TmuxService tmuxService;

  /// 让钥匙签名：弹框、等人碰钥匙都在这里面（界面启动时装上，见 app.dart）。测试里换成软件认证器。
  /// 为 null 时用不了安全密钥，登录到签名那一步报 [SecurityKeyNeedsUser]。
  SecurityKeySigner? securityKeySigner;

  /// 收到 Tailscale check 链接后最多等多久。Tailscale 自己最多挂 30 分钟（tailssh v1.104.0），
  /// 这里取 10 分钟：够开浏览器、登录、确认，又不让一个忘了的连接一直占着。
  final Duration tailscaleCheckWait;
  final _pendingConnections = <String, ConnectionAttempt>{};

  void cancelConnection(String sessionId) {
    _pendingConnections[sessionId]?.cancel();
  }

  /// 建一条终端连接。
  ///
  /// 新开连接传保险库里的 [hosts]、[keys]、[proxyProfiles]，由这里现算路线；
  /// 恢复连接传原来的 [routePlan]，沿用同一条路线，不重新读配置（NET10）。
  ///
  /// [terminal] 由调用方创建并持有（恢复时传标签原来的那个），这里只绑定、送字节，从不创建或销毁它：
  /// 连接层不知道用的是哪个终端引擎（R16）。
  ///
  /// [attempt] 由调用方创建并持有，调用方在这里开始之前就能取消它（比如还在等保险库解锁时）。
  /// 不传就内部新建一个，仍可用 [cancelConnection] 按 [sessionId] 取消。
  /// 失败或取消时，这次尝试已经建好的 socket、每一跳 client、转发通道全部关掉；
  /// 成功时资源所有权移交给返回的会话，之后再取消这个 attempt 不会关掉它，由调用方决定是否关闭。
  Future<ActiveTerminalSession> connect({
    required String sessionId,
    required HostProfile host,
    List<HostProfile> hosts = const [],
    List<SshKeyProfile> keys = const [],
    List<Map<String, dynamic>> identities = const [],
    List<ProxyProfile> proxyProfiles = const [],
    RoutePlan? routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required TerminalSessionAdapter terminal,
    ConnectionPurpose purpose = ConnectionPurpose.fresh,
    ConnectionAttempt? attempt,
    TmuxTarget? tmuxAttach,
  }) =>
      _connect(
        sessionId: sessionId,
        host: host,
        hosts: hosts,
        keys: keys,
        identities: identities,
        proxyProfiles: proxyProfiles,
        routePlan: routePlan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        terminal: terminal,
        purpose: purpose,
        attempt: attempt,
        tmuxAttach: tmuxAttach,
      );

  /// Explicit, typed AI CLI launch. A frozen SSH route is mandatory, and no
  /// host startup command is used. This method does not expose arbitrary exec
  /// to plugins or the ordinary reconnect path.
  Future<ActiveTerminalSession> connectAiCli({
    required String sessionId,
    required HostProfile host,
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required TerminalSessionAdapter terminal,
    required ConnectionAttempt attempt,
    required AiCliLaunchSpec launch,
    void Function()? onExecAttempted,
  }) =>
      _connect(
        sessionId: sessionId,
        host: host,
        routePlan: routePlan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        terminal: terminal,
        attempt: attempt,
        aiLaunch: launch,
        onExecAttempted: onExecAttempted,
      );

  /// Attach only while the dedicated AI session's exact window/pane still
  /// match. This is an explicit user action, never a transport restore.
  Future<ActiveTerminalSession> connectAiTmux({
    required String sessionId,
    required HostProfile host,
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required TerminalSessionAdapter terminal,
    required ConnectionAttempt attempt,
    required AiCliTmuxRun run,
  }) =>
      _connect(
        sessionId: sessionId,
        host: host,
        routePlan: routePlan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        terminal: terminal,
        attempt: attempt,
        tmuxAttach: run.target,
        aiTmuxRun: run,
      );

  Future<ActiveTerminalSession> _connect({
    required String sessionId,
    required HostProfile host,
    List<HostProfile> hosts = const [],
    List<SshKeyProfile> keys = const [],
    List<Map<String, dynamic>> identities = const [],
    List<ProxyProfile> proxyProfiles = const [],
    RoutePlan? routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required TerminalSessionAdapter terminal,
    ConnectionPurpose purpose = ConnectionPurpose.fresh,
    ConnectionAttempt? attempt,
    TmuxTarget? tmuxAttach,
    AiCliLaunchSpec? aiLaunch,
    AiCliTmuxRun? aiTmuxRun,
    void Function()? onExecAttempted,
  }) async {
    final pending = attempt ?? ConnectionAttempt();
    final previous = _pendingConnections[sessionId];
    if (!identical(previous, pending)) previous?.cancel();
    _pendingConnections[sessionId] = pending;
    try {
      pending.throwIfCancelled();
      if (aiLaunch != null &&
          (purpose != ConnectionPurpose.fresh || tmuxAttach != null)) {
        throw const FormatException('AI 工具只能在用户新建的专用终端启动');
      }
      if (aiLaunch != null &&
          (routePlan == null ||
              routePlan.protocol != HostProtocol.ssh ||
              routePlan.target.host.id !=
                  (host.data['_sourceHostId']?.toString() ?? host.id))) {
        throw const FormatException('工具和路线不属于同一台 SSH 主机');
      }
      if (aiTmuxRun != null &&
          (purpose != ConnectionPurpose.fresh ||
              aiLaunch != null ||
              tmuxAttach != aiTmuxRun.target ||
              routePlan == null ||
              routePlan.protocol != HostProtocol.ssh ||
              aiTmuxRun.target.hostKey != routePlan.target.endpoint.authority ||
              routePlan.target.host.id !=
                  (host.data['_sourceHostId']?.toString() ?? host.id))) {
        throw const FormatException('AI tmux 目标与连接路线不匹配');
      }
      if (host.protocol == HostProtocol.mosh) {
        // Mosh 主机走 MoshBootstrapCoordinator（SSH 只用来启动 mosh-server）。走到这里说明调用方漏判了协议：
        // 宁可失败，也不能悄悄给它开一个普通 SSH shell。
        throw UnsupportedError('Mosh 主机要经 Mosh 插件连接，不能按普通 SSH 终端打开。');
      }
      if (host.protocol == HostProtocol.plugin) {
        // 同上：插件主机由 PluginHostConnector 打开，没有 SSH 可连。
        throw UnsupportedError('插件主机要经插件连接，不能按普通 SSH 终端打开。');
      }
      // 路线在任何拨号之前一次算好：配置有问题此时就抛 RouteConfigException，一个连接都没开。
      // 之后全程只用 plan 里的快照，连接中途用户改了主机、跳板或代理，只影响下一次连接（RTE03）。
      final plan = routePlan ??
          resolveRoutePlan(
            host,
            hosts: hosts,
            proxyProfiles: proxyProfiles,
            keys: keys,
            identities: identities,
          );
      final session = plan.protocol == HostProtocol.telnet
          ? await _connectTelnet(
              sessionId,
              host,
              plan,
              verifyHostKey,
              keyboardInteractive,
              terminal,
              pending,
              purpose,
            )
          : await _connectSsh(
              sessionId,
              host,
              plan,
              verifyHostKey,
              keyboardInteractive,
              terminal,
              purpose,
              pending,
              tmuxAttach,
              aiLaunch,
              aiTmuxRun,
              onExecAttempted,
            );
      pending.handOver();
      return session;
    } catch (_) {
      // 半成品一律关掉：不只是取消，任何一步失败（包括同步抛出的私钥解析错误）
      // 都不能留下一条没人管的 TCP 或 SSH 连接（R08）。
      pending.releasePartial();
      rethrow;
    } finally {
      if (identical(_pendingConnections[sessionId], pending)) {
        _pendingConnections.remove(sessionId);
      }
    }
  }

  /// 测试连接：按和正式连接完全相同的路线、同样的指纹核对逐跳建到目标并登录，
  /// 然后只做一件只读的事——带 PTY 执行 `tty`，拿到远端分配的终端设备名作为「真的有 PTY」的证据，随即全部关掉。
  ///
  /// 不开交互式 shell：那会触发用户 .bashrc 里的自动 tmux 之类（docs/04：测试不得创建 tmux）；
  /// 也从不执行主机配置的启动命令。Telnet 只测到 TCP 连上。
  /// 阶段按 [attempt] 上报；失败时抛出和正式连接相同的错误（RouteHopException 等），取消抛 ConnectionCancelledException。
  Future<ProbeOutcome> probe({
    required HostProfile host,
    List<HostProfile> hosts = const [],
    List<SshKeyProfile> keys = const [],
    List<Map<String, dynamic>> identities = const [],
    List<ProxyProfile> proxyProfiles = const [],
    RoutePlan? routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
  }) async {
    try {
      attempt.throwIfCancelled();
      if (host.protocol == HostProtocol.mosh) {
        throw UnsupportedError('Mosh 主机要经 Mosh 插件连接，不能按普通 SSH 终端打开。');
      }
      if (host.protocol == HostProtocol.plugin) {
        throw UnsupportedError('插件主机要经插件连接，不能按普通 SSH 终端打开。');
      }
      final plan = routePlan ??
          resolveRoutePlan(
            host,
            hosts: hosts,
            proxyProfiles: proxyProfiles,
            keys: keys,
            identities: identities,
          );
      if (plan.protocol == HostProtocol.telnet) {
        final endpoint = plan.target.endpoint;
        attempt.report(ConnectionStage(
          ConnectionStep.dial,
          label: plan.target.host.label,
          detail: endpoint.authority,
        ));
        final socket = await attempt.waitFor<Socket>(
          _dialWithin(endpoint, const Duration(seconds: 15)),
          onCancelled: (value) => value.destroy(),
        );
        attempt.telnetSocket = socket;
        return const ProbeOutcome(tty: null);
      }
      final clients = await _establishSsh(
        plan,
        verifyHostKey,
        keyboardInteractive,
        attempt,
        ConnectionPurpose.probe,
      );
      attempt.report(const ConnectionStage(ConnectionStep.pty));
      final tty = await _atHop(
        plan,
        plan.hops.length - 1,
        '检查终端（PTY）失败',
        () => attempt.waitFor(_remoteTty(clients.last)),
      );
      // R21 的只读查询：socket 不在就不调 tmux，不起 server、不建也不附着会话。
      // 查失败只记原因：没有 tmux 的机器照样能用普通 shell，不该把测试连接算成失败。
      try {
        final tmux = await attempt.waitFor(const TmuxService()
            .probe(clients.last, const TmuxSocketSpec.standard()));
        return ProbeOutcome(tty: tty, tmux: tmux);
      } on ConnectionCancelledException {
        rethrow;
      } catch (error) {
        return ProbeOutcome(tty: tty, tmuxProblem: '$error');
      }
    } finally {
      // 测试连接不交出任何资源：成功、失败、取消都在这里全部关掉。
      attempt.releasePartial();
    }
  }

  /// A user-selected read-only tool query without opening a shell/PTY or running
  /// startup. All hops use the same route/trust/auth path as connection tests.
  /// The callback borrows the final verified client; this method owns cleanup.
  Future<T> withVerifiedClient<T>({
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
    required Future<T> Function(SSHClient client) query,
  }) async {
    try {
      attempt.throwIfCancelled();
      if (routePlan.protocol != HostProtocol.ssh ||
          routePlan.secretsForgotten) {
        throw const FormatException('工具检测需要有效的 SSH 路线');
      }
      final clients = await _establishSsh(routePlan, verifyHostKey,
          keyboardInteractive, attempt, ConnectionPurpose.probe);
      attempt.throwIfCancelled();
      return await attempt.waitFor(query(clients.last));
    } finally {
      attempt.releasePartial();
    }
  }

  /// Explicit user action that may create a dedicated AI tmux session. The
  /// caller consumes a request ID before calling this; a timeout is uncertain
  /// and this method never retries the action.
  Future<T> withVerifiedClientForAiTmux<T>({
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
    required Future<T> Function(SSHClient client) action,
  }) async {
    try {
      attempt.throwIfCancelled();
      if (routePlan.protocol != HostProtocol.ssh ||
          routePlan.secretsForgotten) {
        throw const FormatException('工具检测需要有效的 SSH 路线');
      }
      final clients = await _establishSsh(routePlan, verifyHostKey,
          keyboardInteractive, attempt, ConnectionPurpose.fresh);
      attempt.throwIfCancelled();
      return await attempt.waitFor(action(clients.last));
    } finally {
      attempt.releasePartial();
    }
  }

  /// 建立无 PTY、无交互式 shell、零启动命令的纯转发 SSH 链路（RDESK-2 / ADR-16 §2.4，REG02）。
  ///
  /// 逐跳拨号、代理握手、主机指纹校验、Tailscale check 与安全密钥签名完全走 [_establishSsh]；
  /// 失败或取消时立即逆序释放已建半成品且绝不回退直连（RTE02 / RTE04），成功时把各跳 [SSHClient]
  /// 所有权移交给 `TunnelSupervisor` 托管池。
  Future<List<SSHClient>> connectHeadless({
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    ConnectionAttempt? attempt,
  }) async {
    final pending = attempt ?? ConnectionAttempt();
    try {
      pending.throwIfCancelled();
      if (routePlan.protocol != HostProtocol.ssh ||
          routePlan.secretsForgotten) {
        throw const FormatException('远控隧道需要有效的 SSH 路线');
      }
      final clients = await _establishSsh(
        routePlan,
        verifyHostKey,
        keyboardInteractive,
        pending,
        ConnectionPurpose.fresh,
      );
      pending.handOver();
      return clients;
    } catch (_) {
      pending.releasePartial();
      rethrow;
    }
  }

  /// 在无 SSH 跳板的路线上直接（或经目标配置的 SOCKS5 / HTTP 代理）拨通远控端点字节流（RDESK-2）。
  ///
  /// 统一经由 [_dialWithin] 与 [proxyHandshake]，保证测试拨号器拦截、硬超时期限与代理防降级（A02 / NET03）
  /// 与 SSH 第一跳入口完全一致；失败或取消立即销毁底层 socket，绝不回退直连（RTE02）。
  Future<SSHSocket> openRawEndpointStream({
    required RouteEntry entry,
    required Endpoint target,
    required String targetLabel,
    Duration timeout = const Duration(seconds: 15),
    ConnectionAttempt? attempt,
  }) async {
    final pending = attempt ?? ConnectionAttempt();
    try {
      pending.throwIfCancelled();
      final SSHSocket stream = switch (entry) {
        DirectEntry() => await () async {
            pending.report(ConnectionStage(
              ConnectionStep.dial,
              label: targetLabel,
              detail: target.authority,
            ));
            final socket = await pending.waitFor<Socket>(
              _dialWithin(target, timeout),
              onCancelled: (s) => s.destroy(),
            );
            return DirectSshSocket(socket);
          }(),
        final ProxyEntry proxy => await () async {
            pending.report(ConnectionStage(
              ConnectionStep.proxy,
              label: targetLabel,
              detail: proxy.endpoint.authority,
            ));
            final socket = await pending.waitFor<Socket>(
              _dialWithin(proxy.endpoint, timeout, proxy: true),
              onCancelled: (s) => s.destroy(),
            );
            if (pending.isCancelled) {
              socket.destroy();
              throw const ConnectionCancelledException();
            }
            pending.handshakeSocket = socket;
            try {
              return await pending.waitFor<SSHSocket>(
                proxyHandshake(socket, proxy, target, deadline: timeout),
                onCancelled: (s) => s.destroy(),
              );
            } finally {
              if (identical(pending.handshakeSocket, socket)) {
                pending.handshakeSocket = null;
              }
            }
          }(),
      };
      pending.transport = stream;
      pending.handOver();
      return stream;
    } on ConnectionCancelledException {
      pending.releasePartial();
      rethrow;
    } catch (error) {
      pending.releasePartial();
      final stage = entry is ProxyEntry ? '经代理连接失败' : '直连失败';
      final reason = _describeSshError(error, target.authority);
      throw RouteHopException(
        0,
        '目标“$targetLabel”（${target.authority}）$stage：$reason',
        error,
        relayed: entry is ProxyEntry,
      );
    }
  }

  /// 带 PTY 执行 `tty`，返回远端终端设备名（如 /dev/pts/3）。没拿到 PTY 时 dartssh2 会抛错。
  Future<String> _remoteTty(SSHClient client) async {
    final session = await client.execute(
      'tty',
      pty: const SSHPtyConfig(type: 'xterm-256color', width: 80, height: 24),
    );
    try {
      final output = await session.stdout
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 10));
      return output.trim();
    } finally {
      session.close();
    }
  }

  /// Mosh 的 SSH 引导（X09，docs/16 第 2、3 步）：直连目标，先核对主机指纹、再登录，然后只执行一条固定命令
  /// （[MoshBootstrap.command]）拉起 mosh-server，按字节解析出 UDP 端口和会话 key，最后关掉这条 SSH。
  ///
  /// - 只接受直连、没有跳板的路线。别的路线调用方在拨号之前就该拒绝（`moshRouteProblem`），这里再挡一次。
  /// - UDP 目标就是这次 SSH 实际连上的那个 IP（[MoshBootstrapOutcome.udpHost]）：主机名只由系统解析一次，
  ///   SSH 和 UDP 去的是同一台机器（官方 mosh 默认也这样）；命令里的 `-s` 让 mosh-server 也只在这个地址上收 UDP。
  /// - 不装软件、不用 sudo、不重试：远端没有 mosh-server 就照实失败。
  /// - 输出有上限、有期限。原始输出里有 key：解析完就清零，不进日志和报错。
  /// - 成功、失败、取消都不交出 SSH 资源，返回前全部关掉；mosh-server 自己已经脱离了这条 SSH。
  Future<MoshBootstrapOutcome> bootstrapMosh({
    required RoutePlan plan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
    (int, int) portRange = MoshBootstrap.defaultPortRange,
    String? serverPath,
    String? locale,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    try {
      attempt.throwIfCancelled();
      if (plan.entry is! DirectEntry || plan.jumps.isNotEmpty) {
        throw StateError('Mosh 只能直连，不能经代理或跳板机引导');
      }
      final command = MoshBootstrap.command(
        portRange: portRange,
        serverPath: serverPath,
        locale: locale,
      );
      final clients = await _establishSsh(
        plan,
        verifyHostKey,
        keyboardInteractive,
        attempt,
        ConnectionPurpose.fresh,
      );
      final peer = attempt.directPeer;
      if (peer == null) {
        throw StateError('拿不到这次 SSH 连上的 IP 地址，不知道 Mosh 的 UDP 该发往哪里');
      }
      final target = plan.target;
      attempt.report(ConnectionStage(
        ConnectionStep.moshServer,
        label: target.host.label,
        detail: target.endpoint.authority,
      ));
      return await _atHop(
        plan,
        0,
        '启动 mosh-server 失败',
        () => attempt.waitFor(_startMoshServer(
            clients.last, peer, command, portRange, timeout,
            tmux: false)),
        passThrough: _isBootstrapVerdict,
      );
    } finally {
      attempt.releasePartial();
    }
  }

  /// R42：在一条**已经登录好、不归这里管**的 SSH 上起 mosh-server（终端里从 SSH 标签切到 Mosh）。
  ///
  /// 和 [bootstrapMosh] 同一条固定命令、同样的上限和解析，只是不再拨号、不再登录，用完也不关这条 SSH。
  /// [peer] 是这条 SSH 实际连上的 IP（[ActiveTerminalSession.directPeer]），UDP 发往它。
  /// [tmux] 给了就先核对这个目标、让 mosh-server 附着它（见 [MoshBootstrap.command]）。
  Future<MoshBootstrapOutcome> startMoshServer(
    SSHClient client, {
    required InternetAddress peer,
    (int, int) portRange = MoshBootstrap.defaultPortRange,
    String? serverPath,
    String? locale,
    TmuxTarget? tmux,
    Duration timeout = const Duration(seconds: 20),
  }) =>
      _startMoshServer(
        client,
        peer,
        MoshBootstrap.command(
          portRange: portRange,
          serverPath: serverPath,
          locale: locale,
          tmux: tmux,
        ),
        portRange,
        timeout,
        tmux: tmux != null,
      );

  /// R42：Mosh 附着 tmux 的引导（Mosh-tmux 标签重新连接时用）。和 [bootstrapMosh] 一样直连、先核指纹再登录，
  /// 不同的是 SSH **一直开着到 [then] 返回**：mosh-server 要等 Mosh 客户端连上才放子进程去附着，
  /// 调用方在 [then] 里打开插件会话、用这条 SSH 核对 Mosh 那一侧的 tmux 客户端确实附着在目标上。
  /// 成功、失败、取消都不交出 SSH，返回前全部关掉。
  Future<T> bootstrapMoshTmux<T>({
    required RoutePlan plan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
    (int, int) portRange = MoshBootstrap.defaultPortRange,
    String? serverPath,
    String? locale,
    required TmuxTarget tmux,
    required Future<T> Function(SSHClient client, MoshBootstrapOutcome outcome)
        then,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    try {
      attempt.throwIfCancelled();
      if (plan.entry is! DirectEntry || plan.jumps.isNotEmpty) {
        throw StateError('Mosh 只能直连，不能经代理或跳板机引导');
      }
      final command = MoshBootstrap.command(
        portRange: portRange,
        serverPath: serverPath,
        locale: locale,
        tmux: tmux,
      );
      final clients = await _establishSsh(
        plan,
        verifyHostKey,
        keyboardInteractive,
        attempt,
        ConnectionPurpose.fresh,
      );
      final peer = attempt.directPeer;
      if (peer == null) {
        throw StateError('拿不到这次 SSH 连上的 IP 地址，不知道 Mosh 的 UDP 该发往哪里');
      }
      attempt.report(ConnectionStage(
        ConnectionStep.moshServer,
        label: plan.target.host.label,
        detail: plan.target.endpoint.authority,
      ));
      final outcome = await _atHop(
        plan,
        0,
        '启动 mosh-server 失败',
        () => attempt.waitFor(_startMoshServer(
            clients.last, peer, command, portRange, timeout,
            tmux: true)),
        passThrough: _isBootstrapVerdict,
      );
      return await then(clients.last, outcome);
    } finally {
      attempt.releasePartial();
    }
  }

  /// R71：Mosh 主机开启「连接时自动进 tmux」时的单次 SSH 引导：
  /// 同一条已认证 SSH 先解析或创建同名 [TmuxTarget]；成功则让 mosh-server 附着该目标并完成客户端核对，
  /// 远端未安装 tmux 或无法操作则平滑回退到普通 mosh-server 并附带提示语，全程只拨一次 SSH。
  Future<({MoshBootstrapOutcome? fallbackOutcome, String? fallbackNotice, T? attachedSession})>
      bootstrapMoshAutoTmux<T>({
    required RoutePlan plan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required ConnectionAttempt attempt,
    (int, int) portRange = MoshBootstrap.defaultPortRange,
    String? serverPath,
    String? locale,
    required String autoSessionName,
    String startupCommand = '',
    TmuxService? tmuxOverride,
    required Future<T> Function(
      SSHClient client,
      MoshBootstrapOutcome outcome,
      TmuxTarget target,
    ) thenAttached,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    try {
      attempt.throwIfCancelled();
      if (plan.entry is! DirectEntry || plan.jumps.isNotEmpty) {
        throw StateError('Mosh 只能直连，不能经代理或跳板机引导');
      }
      final clients = await _establishSsh(
        plan,
        verifyHostKey,
        keyboardInteractive,
        attempt,
        ConnectionPurpose.fresh,
      );
      final peer = attempt.directPeer;
      if (peer == null) {
        throw StateError('拿不到这次 SSH 连上的 IP 地址，不知道 Mosh 的 UDP 该发往哪里');
      }
      final resolved = await attempt.waitFor(
        (tmuxOverride ?? tmuxService).resolveAutoTarget(
          clients.last,
          hostKey: plan.target.endpoint.authority,
          sessionName: autoSessionName,
          startupCommand: startupCommand,
        ),
      );
      attempt.report(ConnectionStage(
        ConnectionStep.moshServer,
        label: plan.target.host.label,
        detail: plan.target.endpoint.authority,
      ));
      switch (resolved) {
        case AutoTmuxAttached(:final target):
          final command = MoshBootstrap.command(
            portRange: portRange,
            serverPath: serverPath,
            locale: locale,
            tmux: target,
          );
          final outcome = await _atHop(
            plan,
            0,
            '启动 mosh-server 失败',
            () => attempt.waitFor(_startMoshServer(
                clients.last, peer, command, portRange, timeout,
                tmux: true)),
            passThrough: _isBootstrapVerdict,
          );
          final session = await thenAttached(clients.last, outcome, target);
          return (
            fallbackOutcome: null,
            fallbackNotice: null,
            attachedSession: session,
          );
        case AutoTmuxFallback(:final notice):
          final command = MoshBootstrap.command(
            portRange: portRange,
            serverPath: serverPath,
            locale: locale,
          );
          final outcome = await _atHop(
            plan,
            0,
            '启动 mosh-server 失败',
            () => attempt.waitFor(_startMoshServer(
                clients.last, peer, command, portRange, timeout,
                tmux: false)),
            passThrough: _isBootstrapVerdict,
          );
          return (
            fallbackOutcome: outcome,
            fallbackNotice: notice,
            attachedSession: null,
          );
      }
    } finally {
      attempt.releasePartial();
    }
  }

  /// 远端给出的明确结论（没装、路径不对、tmux 目标不在了……）原样抛给调用方，不包成「哪一跳哪一步」的报错：
  /// 失败页、恢复策略都按类型认它们。
  static bool _isBootstrapVerdict(Object error) =>
      error is MoshBootstrapException || error is TmuxCommandException;

  Future<MoshBootstrapOutcome> _startMoshServer(
    SSHClient client,
    InternetAddress peer,
    String command,
    (int, int) portRange,
    Duration timeout, {
    required bool tmux,
  }) async {
    final output = await _runBounded(client, command, timeout);
    try {
      final result =
          _parseMoshBootstrap(output.bytes, output.exitCode, portRange, tmux);
      if (tmux && result.serverPid == null) {
        result.wipe();
        throw const MoshBootstrapException(MoshBootstrapFailure.noServerPid);
      }
      return MoshBootstrapOutcome(peer.address, result);
    } on MoshBootstrapException catch (error) {
      if (error.failure != MoshBootstrapFailure.serverMissing) rethrow;
      // 只读 os-release 认发行版，给对应的安装命令；读不到也照样说「没装」，只是没有现成的命令。
      throw MoshServerMissing(moshInstallHint(await _readOsRelease(client)));
    } finally {
      output.bytes.fillRange(0, output.bytes.length, 0);
    }
  }

  /// 只读的一条固定命令，5 秒、最多 4 KiB。任何失败都当「不知道」。
  Future<OsRelease?> _readOsRelease(SSHClient client) async {
    try {
      final output = await _runBounded(
          client, osReleaseCommand, const Duration(seconds: 5));
      if (output.exitCode != 0) return null;
      return parseOsRelease(utf8.decode(output.bytes, allowMalformed: true));
    } on Object {
      return null;
    }
  }

  static MoshBootstrapResult _parseMoshBootstrap(
    Uint8List output,
    int? exitCode,
    (int, int) portRange, [
    bool tmux = false,
  ]) {
    try {
      return MoshBootstrap.parse(output, portRange: portRange);
    } on MoshBootstrapException catch (error) {
      // 有的 shell 找不到命令时什么都不打印，只返回 127（POSIX 约定的「命令不存在」）。
      if (error.failure == MoshBootstrapFailure.noConnectLine &&
          exitCode == 127) {
        throw const MoshBootstrapException(MoshBootstrapFailure.serverMissing);
      }
      // tmux 变体的核对没过（没有 tmux、换了用户、目标不在了）：mosh-server 根本没起。
      if (tmux &&
          error.failure == MoshBootstrapFailure.noConnectLine &&
          const {TmuxExit.missing, TmuxExit.wrongUser, TmuxExit.targetGone}
              .contains(exitCode)) {
        throw tmuxExitError(exitCode, '')!;
      }
      rethrow;
    }
  }

  /// 不带 PTY 执行 [command]，stdout、stderr 合在一起收，最多收 [MoshBootstrap.maxOutputBytes] + 1 字节
  /// （多出的那 1 字节让解析认出「超长」），收满就关通道不再读。[timeout] 内远端没收尾就放弃。
  ///
  /// 不用 PTY：不触发登录脚本里只在交互式终端才跑的东西（自动 tmux 之类），输出里也没有 PTY 加的回车。
  /// 收到的每一块在拼好之后清零；dartssh2 自己解密用的缓冲清不到。
  Future<({Uint8List bytes, int? exitCode})> _runBounded(
    SSHClient client,
    String command,
    Duration timeout,
  ) async {
    const limit = MoshBootstrap.maxOutputBytes + 1;
    final session = await client.execute(command);
    final chunks = <Uint8List>[];
    var received = 0;
    var open = 2;
    final finished = Completer<void>();
    void finish() {
      if (!finished.isCompleted) finished.complete();
    }

    void add(Uint8List chunk) {
      if (received >= limit) return;
      final take = chunk.length <= limit - received
          ? chunk
          : Uint8List.sublistView(chunk, 0, limit - received);
      chunks.add(take);
      received += take.length;
      if (received >= limit) {
        session.close();
        finish();
      }
    }

    void streamDone() {
      if (--open == 0) finish();
    }

    final subscriptions = [
      session.stdout
          .listen(add, onDone: streamDone, onError: (_) => streamDone()),
      session.stderr
          .listen(add, onDone: streamDone, onError: (_) => streamDone()),
    ];
    try {
      await finished.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          '远端 ${timeout.inSeconds} 秒内没有完成 mosh-server 的启动',
        ),
      );
      // 退出码在通道关闭时才到；流已经结束，最多再等一小会儿。
      await session.done.timeout(const Duration(seconds: 2), onTimeout: () {});
      final bytes = Uint8List(received);
      var at = 0;
      for (final chunk in chunks) {
        bytes.setRange(at, at + chunk.length, chunk);
        at += chunk.length;
      }
      return (bytes: bytes, exitCode: session.exitCode);
    } finally {
      for (final chunk in chunks) {
        chunk.fillRange(0, chunk.length, 0);
      }
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
      session.close();
    }
  }

  Future<ActiveTerminalSession> _connectSsh(
    String sessionId,
    HostProfile host,
    RoutePlan plan,
    HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    TerminalSessionAdapter terminal,
    ConnectionPurpose purpose,
    ConnectionAttempt pending,
    TmuxTarget? tmuxAttach,
    AiCliLaunchSpec? aiLaunch,
    AiCliTmuxRun? aiTmuxRun,
    void Function()? onExecAttempted,
  ) async {
    final clients = await _establishSsh(
      plan,
      verifyHostKey,
      keyboardInteractive,
      pending,
      purpose,
    );
    if (tmuxAttach != null) {
      return _openTmuxAttach(
        sessionId,
        host,
        plan,
        clients,
        verifyHostKey,
        keyboardInteractive,
        terminal,
        pending,
        tmuxAttach,
        purpose,
        aiTmuxRun,
      );
    }
    String? autoTmuxFallbackNotice;
    if (aiLaunch == null &&
        aiTmuxRun == null &&
        purpose == ConnectionPurpose.fresh &&
        host.data['_ephemeralTerminal'] != true &&
        plan.target.host.autoEnterTmux) {
      final resolved = await pending.waitFor(
        tmuxService.resolveAutoTarget(
          clients.last,
          hostKey: plan.target.endpoint.authority,
          sessionName: plan.target.host.autoTmuxSessionName,
          startupCommand: plan.target.host.startupCommand ?? '',
        ),
      );
      switch (resolved) {
        case AutoTmuxAttached(:final target):
          return _openTmuxAttach(
            sessionId,
            host,
            plan,
            clients,
            verifyHostKey,
            keyboardInteractive,
            terminal,
            pending,
            target,
            purpose,
            null,
          );
        case AutoTmuxFallback(:final notice):
          autoTmuxFallbackNotice = notice;
      }
    }
    final session = await _openShell(
      sessionId,
      host,
      plan,
      clients,
      verifyHostKey,
      keyboardInteractive,
      terminal,
      purpose,
      pending,
      aiLaunch,
      onExecAttempted,
    );
    if (autoTmuxFallbackNotice != null) {
      terminal.showNotice('\r\n\x1b[33m[tmux] $autoTmuxFallbackNotice\x1b[0m\r\n');
    }
    return session;
  }

  /// 按路线逐跳建到目标，每一跳都验完指纹、登录成功。返回各跳 client，最后一个是目标。
  /// 终端连接和测试连接共用这一段，所以两者走的路线、验指纹的方式完全一样。
  Future<List<SSHClient>> _establishSsh(
    RoutePlan plan,
    HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    ConnectionAttempt pending,
    ConnectionPurpose purpose,
  ) async {
    final hops = plan.hops;
    final clients = <SSHClient>[];
    SSHSocket? transport;
    ConnectionStage stageAt(int index, ConnectionStep step, [String? detail]) =>
        ConnectionStage(
          step,
          hop: index,
          hopCount: hops.length,
          label: hops[index].host.label,
          detail: detail ?? hops[index].endpoint.authority,
        );
    // 每一跳的登录私钥在任何拨号之前解析好（SEC06）：口令不对、私钥被删、内容坏了，
    // 此时一个连接都还没开，报错也指明是哪一跳，不用先连上服务器再被拒。
    final identities = <List<SSHIdentity>?>[];
    final signer = _securityKeySignerFor(purpose, pending);
    for (var index = 0; index < hops.length; index++) {
      identities.add(await _atHop(
        plan,
        index,
        '读取登录私钥失败',
        () async => loadHopIdentities(hops[index], securityKeySigner: signer),
      ));
    }
    for (var index = 0; index < hops.length; index++) {
      final hop = hops[index];
      final timeout = _connectTimeout(hop.host);
      // 只有第一跳由手机拨出（直连或经代理，入口只拨这一次）；后面每一跳都经上一跳的 SSH 转发到达。
      final SSHSocket reached = transport ??
          await _atHop<SSHSocket>(
            plan,
            index,
            plan.entry is ProxyEntry ? '经代理连接失败' : '直连失败',
            () => pending.waitFor<SSHSocket>(
              _openTransport(plan.entry, hop, hops.length, timeout, pending),
              onCancelled: (socket) => socket.destroy(),
            ),
          );
      // 版本行攒齐再交给 dartssh2，且这一段有期限（见 SshBannerDeadlineSocket）。
      final guard = SshBannerDeadlineSocket(reached, timeout);
      transport = guard;
      pending.transport = guard;
      pending.throwIfCancelled();
      pending.report(stageAt(index, ConnectionStep.handshake));
      final watch = SshLoginWatch(
        mode: sshLoginModeOf(hop.host),
        // 自动恢复不替用户做 check（docs/07）；新开连接和测试连接时用户就在跟前。
        allowCheck: purpose != ConnectionPurpose.restore,
        authWait: _authTimeout(hop),
        checkWait: tailscaleCheckWait,
        describePrompt: (banner, deadline) => TailscaleCheckPrompt(
          hop: index,
          hopCount: hops.length,
          hostLabel: hop.host.label,
          endpoint: hop.endpoint.authority,
          sourceNode: tailscaleSourceNode(plan, index),
          banner: banner,
          deadline: deadline,
        ),
        onPrompt: (prompt) {
          if (prompt != null) {
            pending.report(stageAt(index, ConnectionStep.check));
          }
          pending.reportCheck(prompt);
        },
      );
      final client = _createClient(
        guard,
        hop,
        identities[index],
        verifyHostKey,
        keyboardInteractive,
        watch,
        pending,
      );
      clients.add(client);
      pending.clients.add(client);
      // 先等这一跳握手、验指纹、登录全部完成，失败时才分得清是这一跳本身，
      // 还是它往下一跳的转发（JMP02 / JMP04）。指纹没通过时 dartssh2 在认证前就断开。
      await _atHop(
        plan,
        index,
        'SSH 握手或登录失败',
        () => pending.waitFor<void>(watch.authenticated(client)),
        guard: guard,
      );
      if (index < hops.length - 1) {
        final next = hops[index + 1].endpoint;
        pending.report(stageAt(index, ConnectionStep.forward, next.authority));
        transport = await _atHop<SSHForwardChannel>(
          plan,
          index,
          '转发失败（到 ${next.authority}）',
          () => pending.waitFor<SSHForwardChannel>(
            client.forwardLocal(next.host, next.port),
            onCancelled: (socket) => socket.destroy(),
          ),
        );
        pending.transport = transport;
      }
    }
    return clients;
  }

  Future<ActiveTerminalSession> _openShell(
    String sessionId,
    HostProfile host,
    RoutePlan plan,
    List<SSHClient> clients,
    HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    TerminalSessionAdapter terminal,
    ConnectionPurpose purpose,
    ConnectionAttempt pending,
    AiCliLaunchSpec? aiLaunch,
    void Function()? onExecAttempted,
  ) async {
    final hops = plan.hops;
    final target = plan.target.host;
    final client = clients.last;
    pending.report(const ConnectionStage(ConnectionStep.shell));
    final session = await _atHop(
      plan,
      hops.length - 1,
      '打开终端失败',
      () => pending.waitFor(
        aiLaunch == null
            ? client.shell(
                pty: const SSHPtyConfig(
                    type: 'xterm-256color', width: 80, height: 24),
                environment: _environment(target),
              )
            : (() {
                // After issuing exec, even a timeout cannot prove that the
                // remote process did not start. Consume the request now.
                onExecAttempted?.call();
                return client.execute(
                  aiLaunch.sshCommandWithReadyMarker,
                  pty: const SSHPtyConfig(
                      type: 'xterm-256color', width: 80, height: 24),
                  environment: _environment(target),
                );
              })(),
        onCancelled: (value) => value.close(),
      ),
    );
    pending.shell = session;
    if (purpose == ConnectionPurpose.restore) {
      terminal.resetForNewConnection();
    }
    // 先绑定再收输出：标签在恢复途中被关、终端已释放时，绑定直接失败，一个订阅都不留。
    var sentInput = false;
    var inputEnabled = purpose != ConnectionPurpose.restore && aiLaunch == null;
    final binding = terminal.bind(
      (bytes) {
        if (!inputEnabled) return;
        if (bytes.isNotEmpty) sentInput = true;
        session.write(bytes);
      },
      resize: session.resizeTerminal,
    );
    // 远端字节原样送进终端，不在网络分包处转成字符串（TER01）。
    // 带 PTY 的会话里远端已把 stderr 并进 stdout，stderr 通道基本是空的；两路共用终端的同一条字节流，
    // 和真实终端只有一条输入流一样。
    final handshake = aiLaunch == null
        ? null
        : AiCliLaunchHandshake(
            onConfirmed: () => inputEnabled = true, onOutput: terminal.feed);
    final subscriptions = handshake == null
        ? [
            session.stdout.listen(terminal.feed),
            session.stderr.listen(terminal.feed)
          ]
        : [
            session.stdout
                .listen(handshake.add, onError: (Object _) => handshake.fail()),
            session.stderr
                .listen(handshake.add, onError: (Object _) => handshake.fail()),
          ];
    if (handshake != null) {
      unawaited(session.done.then((_) => handshake.finish(session.exitCode),
          onError: (Object _) => handshake.fail()));
      try {
        await pending
            .waitFor(handshake.ready.timeout(const Duration(seconds: 15)));
      } catch (_) {
        handshake.fail();
        binding.release();
        for (final subscription in subscriptions) {
          await subscription.cancel();
        }
        rethrow;
      }
    }
    final startup = target.startupCommand;
    if (startup != null &&
        startup.isNotEmpty &&
        purpose == ConnectionPurpose.fresh &&
        aiLaunch == null) {
      session.write(Uint8List.fromList(utf8.encode('$startup\n')));
    }
    return ActiveTerminalSession(
      id: sessionId,
      host: host,
      terminal: terminal,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
      sshClients: clients,
      sshSession: session,
      routePlan: plan,
      aiLaunch: aiLaunch,
      directPeer: pending.directPeer,
      binding: binding,
      outboundInputOccurred: () => sentInput,
      activateInput: () => inputEnabled = true,
      outputSubscriptions: subscriptions,
    );
  }

  /// 附着一个 tmux 目标：带 PTY 的 exec 通道直接跑附着脚本（[tmuxAttachScript]），不开交互式 shell、
  /// 不往 shell 里打字，也就不受用户 .bashrc 里自动 tmux 的影响、不进 shell 历史。新开和恢复走同一条路：
  /// 恢复时远端照样先核对目标身份，对不上就以 [TmuxTargetGoneException] 失败，不新建、不按名字附着。
  ///
  /// 握手：脚本核对通过后报一行本客户端的终端设备和 pid，再关回显等 App 回一个换行。
  /// 那一行之前的字节（比如登录脚本的输出）不进终端；App 收到后先绑定终端（把当前尺寸发过去），
  /// 再回换行，tmux 一附着就是正确的大小。
  Future<ActiveTerminalSession> _openTmuxAttach(
    String sessionId,
    HostProfile host,
    RoutePlan plan,
    List<SSHClient> clients,
    HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    TerminalSessionAdapter terminal,
    ConnectionAttempt pending,
    TmuxTarget target,
    ConnectionPurpose purpose,
    AiCliTmuxRun? aiTmuxRun,
  ) async {
    final client = clients.last;
    pending.report(const ConnectionStage(ConnectionStep.shell));
    final session = await _atHop(
      plan,
      plan.hops.length - 1,
      '附着 tmux 失败',
      () => pending.waitFor(
        client.execute(
          aiTmuxRun == null
              ? tmuxAttachCommand(target)
              : tmuxAiAttachCommand(aiTmuxRun),
          pty:
              const SSHPtyConfig(type: 'xterm-256color', width: 80, height: 24),
          environment: _environment(plan.target.host),
        ),
        onCancelled: (value) => value.close(),
      ),
    );
    pending.shell = session;

    final greeting = BytesBuilder(copy: false);
    final ready = Completer<({String tty, int pid, Uint8List rest})>();
    void Function(Uint8List chunk)? forward;
    final stdout = session.stdout.listen(
      (chunk) {
        final deliver = forward;
        if (deliver != null) {
          deliver(chunk);
          return;
        }
        if (ready.isCompleted) return;
        greeting.add(chunk);
        final bytes = greeting.toBytes();
        final text = latin1.decode(bytes);
        final at = text.indexOf(tmuxAttachMarker);
        final end = at < 0 ? -1 : text.indexOf(RegExp(r'[\r\n]'), at);
        if (end >= 0) {
          final marker = parseAttachMarker(text.substring(at, end));
          if (marker == null) {
            ready.completeError(
              const TmuxCommandException('远端报回的 tmux 客户端信息无法识别，没有附着'),
            );
            return;
          }
          var restAt = end;
          while (restAt < bytes.length &&
              (bytes[restAt] == 0x0d || bytes[restAt] == 0x0a)) {
            restAt++;
          }
          ready.complete((
            tty: marker.tty,
            pid: marker.pid,
            rest: Uint8List.sublistView(bytes, restAt),
          ));
        } else if (bytes.length > 16 * 1024) {
          ready.completeError(
            const TmuxCommandException('附着前远端输出了太多内容，没有附着'),
          );
        }
      },
      onDone: () {
        if (!ready.isCompleted) {
          ready.completeError(const _AttachEndedEarly());
        }
      },
      onError: (Object error) {
        if (!ready.isCompleted) ready.completeError(error);
      },
    );
    final ({String tty, int pid, Uint8List rest}) marker;
    try {
      marker = await pending.waitFor(
        ready.future.timeout(const Duration(seconds: 15)),
      );
    } on _AttachEndedEarly {
      await stdout.cancel();
      // 脚本在核对时就退出了：按约定的退出码说清楚（不在了 / 换了用户 / 没有 tmux）。
      await session.done.timeout(const Duration(seconds: 2), onTimeout: () {});
      throw tmuxExitError(session.exitCode, '') ??
          const TmuxCommandException('tmux 附着脚本意外结束');
    } on TimeoutException {
      await stdout.cancel();
      throw const TmuxCommandException('远端 15 秒内没有完成 tmux 附着前的核对，已放弃');
    } catch (_) {
      await stdout.cancel();
      rethrow;
    }
    if (purpose == ConnectionPurpose.restore) {
      terminal.resetForNewConnection();
    }
    // 先绑定（新代次一绑定就把终端当前尺寸发过去），再放行 tmux。
    var sentInput = false;
    var inputEnabled = purpose != ConnectionPurpose.restore;
    final binding = terminal.bind((bytes) {
      if (!inputEnabled) return;
      if (bytes.isNotEmpty) sentInput = true;
      session.write(bytes);
    }, resize: session.resizeTerminal);
    forward = terminal.feed;
    if (marker.rest.isNotEmpty) terminal.feed(marker.rest);
    final subscriptions = [stdout, session.stderr.listen(terminal.feed)];
    session.write(Uint8List.fromList(const [0x0a]));
    return ActiveTerminalSession(
      id: sessionId,
      host: host,
      terminal: terminal,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
      sshClients: clients,
      sshSession: session,
      routePlan: plan,
      tmux: TmuxClientBinding(
        target: target,
        clientTty: marker.tty,
        clientPid: marker.pid,
      ),
      aiTmuxRun: aiTmuxRun,
      directPeer: pending.directPeer,
      binding: binding,
      outboundInputOccurred: () => sentInput,
      activateInput: () => inputEnabled = true,
      outputSubscriptions: subscriptions,
    );
  }

  /// 执行路线上第 [index] 跳的一个阶段。失败时换成指明哪台机器、哪一步、什么原因的报错
  /// （[RouteHopException]），不只给一句 dartssh2 的「认证前连接已关闭」。取消原样抛出。
  Future<T> _atHop<T>(
    RoutePlan plan,
    int index,
    String stage,
    Future<T> Function() step, {
    SshBannerDeadlineSocket? guard,
    bool Function(Object error)? passThrough,
  }) async {
    try {
      return await step();
    } on ConnectionCancelledException {
      rethrow;
    } catch (error) {
      if (passThrough?.call(error) ?? false) rethrow;
      final hop = plan.hops[index];
      final who = index == plan.jumps.length
          ? '目标“${hop.host.label}”'
          : '跳板机“${hop.host.label}”';
      final reason = guard?.expired == true
          ? '${_connectTimeout(hop.host).inSeconds} 秒内没有收到 SSH 版本信息，端口上可能不是 SSH 服务或服务卡住了'
          : _describeSshError(error, hop.endpoint.authority);
      throw RouteHopException(
        index,
        '$who（${hop.endpoint.authority}）$stage：$reason',
        error,
        relayed: index > 0 || plan.entry is ProxyEntry,
      );
    }
  }

  /// 拨不通的原因，写清连的是哪个地址。认不出的原因照抄系统的话，但不带 SocketException 里的 port。
  static String describeDialFailure(Endpoint endpoint, SocketException error,
      {bool proxy = false}) {
    // 单独一行：本地化覆盖测试按行找引号里的中文，引号套引号会把它绕糊涂。
    final what = proxy ? '连不上代理' : '连不上地址';
    return '$what ${endpoint.authority}：${_dialReason(error)}';
  }

  /// 拨不通的原因本身，不带地址。
  static String _dialReason(SocketException error) {
    final os = error.osError?.message ?? '';
    final text = '${error.message} $os'.toLowerCase();
    final why = text.contains('refused')
        ? '对方拒绝连接：这个端口上没有程序在听，或者被防火墙拒了'
        : text.contains('timed out')
            ? '连接超时'
            : text.contains('host lookup') ||
                    text.contains('nodename') ||
                    text.contains('name or service')
                ? '域名解析失败'
                : text.contains('no route')
                    ? '没有到这个地址的路由'
                    : text.contains('unreachable')
                        ? '网络不通'
                        : (os.isNotEmpty ? os : error.message);
    return why;
  }

  /// [authority] 是报错前面已经写出来的这一跳的地址：拨的就是它时不再写一遍。
  /// 以前是「目标“demo”（127.0.0.1:1）直连失败：连不上地址 127.0.0.1:1：…」。
  /// 经代理时拨的是代理，地址不同，照样写出来。
  static String _describeSshError(Object error, String authority) =>
      switch (error) {
        ConnectStageException(:final address, :final brief?)
            when address == authority =>
          brief,
        SSHHostkeyError() ||
        SSHAuthAbortError(reason: SSHHostkeyError()) =>
          '主机指纹没有通过校验，已在发送任何登录信息之前断开',
        SSHAuthFailError() => '登录被拒绝：用户名、密码或私钥不对',
        _ when isAlgorithmMismatch(error) => '这台服务器只支持已淘汰的加密算法，连不上',
        _ when securityKeyCauseOf(error) != null =>
          '${securityKeyCauseOf(error)}',
        SSHAuthAbortError(reason: SSHDisconnectError(:final message)) =>
          '登录完成前服务器断开了连接：$message',
        SSHAuthAbortError() => '登录完成前连接被对方关闭：对方可能不是 SSH 服务，或者中途断开了',
        SSHChannelOpenError(:final description) => '对方拒绝打开转发通道（$description）',
        SshIdentityException(:final message) => message,
        _ => '$error',
      };

  SSHClient _createClient(
    SSHSocket socket,
    RouteHop hop,
    List<SSHIdentity>? identities,
    HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    SshLoginWatch watch,
    ConnectionAttempt pending,
  ) {
    // 登录身份只取这一跳自己的（用户名、密码、私钥），和代理账号无关。
    final host = hop.host;
    Future<bool> verify(String type, Uint8List fingerprint) async {
      // 第一次连接时这里会弹框等人看指纹：那几秒记成「等你」，不算进握手用时（R25）。
      final accepted = await pending.waitingForUser(
          () => verifyHostKey(host, type, utf8.decode(fingerprint)));
      if (accepted) watch.hostKeyAccepted();
      return accepted;
    }

    if (watch.mode == SshLoginMode.tailscale) {
      // Tailscale SSH：不给 dartssh2 任何私钥、密码、键盘交互回调，它就只剩 none 一种方法可发
      // （dartssh2 `_startAuthentication`）。密码和私钥哪怕存着也不发：
      // tailssh 收到密码或公钥时根本不看内容，照样按 tailnet 策略放行（tailssh.go ServerConfig）。
      return SSHClient(
        socket,
        username: host.username,
        algorithms: shunSshAlgorithms,
        printDebug: watch.debug,
        onUserauthBanner: watch.banner,
        keepAliveInterval: Duration(
          seconds: (host.data['keepaliveInterval'] as num?)?.toInt() ?? 10,
        ),
        onVerifyHostKey: verify,
      );
    }
    var passwordAnswered = false;
    return SSHClient(
      socket,
      username: host.username,
      algorithms: shunSshAlgorithms,
      identities: identities,
      onPasswordRequest: host.authMethod == HostAuthMethod.key
          ? null
          : host.password != null
              ? () => host.password
              : keyboardInteractive == null
                  ? null
                  // 没存密码：像 ssh 命令一样当场问一次，取消就接着试别的方式。以前服务器只收密码时
                  // 直接报「登录被拒绝」，Tailscale 导入的主机没法在连接时自己填（R26）。
                  // dartssh2 按公钥 → 密码 → keyboard-interactive 的顺序试，第一步还不知道服务器开了哪几种：
                  // 私钥先登上就不会问；私钥被拒后按服务器回的列表走，它没开密码也不会问。
                  // 没有私钥时第一步就是密码，所以只开 keyboard-interactive 的服务器仍会先问这一次。
                  : () async {
                      final answers = await pending.waitingForUser(
                        () => keyboardInteractive(
                          '输入密码',
                          '${host.username}@${host.hostname}',
                          const [(text: '密码', echo: false)],
                        ),
                      );
                      final password = answers?.firstOrNull;
                      return password == null || password.isEmpty
                          ? null
                          : password;
                    },
      onUserInfoRequest: (request) async {
        if (keyboardInteractive != null) {
          return pending.waitingForUser(
            () => keyboardInteractive(
              request.name,
              request.instruction,
              request.prompts
                  .map((prompt) => (text: prompt.promptText, echo: prompt.echo))
                  .toList(),
            ),
          );
        }
        // 没有界面可问（测试、以后的后台探测）：只在明确问密码时填一次保存的密码，
        // 验证码、PIN、新密码之类一律不答（见 savedPasswordAnswer）。
        final answer = savedPasswordAnswer(
          request.prompts
              .map((prompt) => (text: prompt.promptText, echo: prompt.echo))
              .toList(),
          host.password,
          alreadyAnswered: passwordAnswered,
        );
        if (answer != null && answer.isNotEmpty) passwordAnswered = true;
        return answer;
      },
      printDebug: watch.debug,
      onUserauthBanner: watch.banner,
      keepAliveInterval: Duration(
        seconds: (host.data['keepaliveInterval'] as num?)?.toInt() ?? 10,
      ),
      authTimeout: _authTimeout(hop),
      onVerifyHostKey: verify,
    );
  }

  /// 等登录结果最多多久。这个计时不能暂停，用安全密钥时要把等人碰钥匙、输 PIN 的时间算进去：
  /// 不加的话，默认 30 秒一到连接就断，而钥匙弹框最多要等 60 秒，用户还没碰就报登录超时。
  Duration _authTimeout(RouteHop hop) =>
      Duration(
        seconds:
            (hop.host.data['sshAuthReadyTimeoutSeconds'] as num?)?.toInt() ??
                30,
      ) +
      (SecurityKeyStub.isStubPem(hop.key?.privateKey ?? '')
          ? _securityKeyAuthGrace
          : Duration.zero);

  static const _securityKeyAuthGrace = Duration(minutes: 3);

  /// 自动恢复不替用户碰钥匙（SKY05）：没有人在跟前，弹框也不该出现在锁屏上。给 null，签名那一步就报要人来。
  /// 等钥匙的时间记成「等你」，不算进握手用时（R25）。
  SecurityKeySigner? _securityKeySignerFor(
    ConnectionPurpose purpose,
    ConnectionAttempt pending,
  ) {
    final signer = securityKeySigner;
    if (signer == null || purpose == ConnectionPurpose.restore) return null;
    return (request) => pending.waitingForUser(
          () => signer(
            SecurityKeySignRequest(
              key: request.key,
              data: request.data,
              hostLabel: request.hostLabel,
              username: request.username,
              cancelled: pending.cancelled.future,
            ),
          ),
        );
  }

  Duration _connectTimeout(HostProfile host) => Duration(
        seconds:
            (host.data['sshTcpConnectTimeoutSeconds'] as num?)?.toInt() ?? 15,
      );

  Map<String, String> _environment(HostProfile host) {
    final result = <String, String>{};
    for (final value
        in host.data['environmentVariables'] as List? ?? const []) {
      if (value is Map && value['name'] != null) {
        result[value['name'].toString()] = value['value']?.toString() ?? '';
      }
    }
    return result;
  }

  /// 建手机上的第一条连接：直连 [first]，或者先连代理再让代理 CONNECT 到 [first]。
  /// 路线已经校验过，这里不再判断配置是否有效；握手细节见 transport/proxy_transport.dart。
  Future<SSHSocket> _openTransport(
    RouteEntry entry,
    RouteHop firstHop,
    int hopCount,
    Duration timeout,
    ConnectionAttempt pending,
  ) async {
    final first = firstHop.endpoint;
    final proxy = switch (entry) {
      DirectEntry() => null,
      ProxyEntry value => value,
    };
    if (proxy == null) {
      pending.report(ConnectionStage(
        ConnectionStep.dial,
        hopCount: hopCount,
        label: firstHop.host.label,
        detail: first.authority,
      ));
      final socket = await _dialWithin(first, timeout);
      pending.directPeer = _peerOf(socket);
      return DirectSshSocket(socket);
    }
    // 只显示代理端点，不显示代理账号。
    pending.report(ConnectionStage(
      ConnectionStep.proxy,
      hopCount: hopCount,
      label: firstHop.host.label,
      detail: proxy.endpoint.authority,
    ));
    final socket = await _dialWithin(proxy.endpoint, timeout, proxy: true);
    if (pending.isCancelled) {
      socket.destroy();
      throw const ConnectionCancelledException();
    }
    // 握手期间登记这条 socket：用户取消时立刻关掉它（SOX03），不用等握手期限走完。
    pending.handshakeSocket = socket;
    try {
      return await proxyHandshake(socket, proxy, first, deadline: timeout);
    } finally {
      if (identical(pending.handshakeSocket, socket)) {
        pending.handshakeSocket = null;
      }
    }
  }

  /// 已连上的 socket 的对端 IP。测试替身可能不支持，拿不到就是 null。
  static InternetAddress? _peerOf(Socket socket) {
    try {
      return socket.remoteAddress;
    } on Object {
      return null;
    }
  }

  /// TCP 拨号加一层硬期限：拨号器自己的 timeout 之外再兜底，注入的拨号器不守时也不会无限等（NET07）。
  /// 期限到了之后才连上的 socket 会被立刻关掉，不会漏成一条没人管的连接。
  ///
  /// 拨不通时换成一句人话（R25 / UX04）：以前失败页上是 `SocketException` 原文，里面的 `port = 41432`
  /// 是手机自己这头的随机端口，不是用户填的代理、SSH 端口，看了反而会去查错地方。
  /// 异常类型跟着换成 [ConnectStageException]：失败归类、断线重试里它和 SocketException 本来就是一类。
  Future<Socket> _dialWithin(Endpoint endpoint, Duration timeout,
      {bool proxy = false}) {
    final attempt = _dial(endpoint.host, endpoint.port, timeout: timeout);
    return attempt.timeout(
      timeout,
      onTimeout: () {
        unawaited(
          attempt.then((late) => late.destroy(), onError: (Object _) {}),
        );
        throw ConnectStageException(
          'TCP 连接超时（${endpoint.authority}，${timeout.inSeconds} 秒）',
          // 拨代理时报错前面写的是目标的地址，这里的代理地址不能省。
          address: proxy ? null : endpoint.authority,
          brief: 'TCP 连接超时（${timeout.inSeconds} 秒）',
        );
      },
    ).onError<SocketException>(
      (error, _) => throw ConnectStageException(
        describeDialFailure(endpoint, error, proxy: proxy),
        address: proxy ? null : endpoint.authority,
        brief: _dialReason(error),
      ),
    );
  }

  Future<ActiveTerminalSession> _connectTelnet(
    String sessionId,
    HostProfile host,
    RoutePlan plan,
    HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    TerminalSessionAdapter terminal,
    ConnectionAttempt pending,
    ConnectionPurpose purpose,
  ) async {
    final endpoint = plan.target.endpoint;
    pending.report(ConnectionStage(
      ConnectionStep.dial,
      label: plan.target.host.label,
      detail: endpoint.authority,
    ));
    final socket = await pending.waitFor(
      _dialWithin(endpoint, const Duration(seconds: 15)),
      onCancelled: (value) => value.destroy(),
    );
    pending.telnetSocket = socket;
    pending.throwIfCancelled();
    if (purpose == ConnectionPurpose.restore) {
      terminal.resetForNewConnection();
    }
    var sentInput = false;
    var inputEnabled = purpose != ConnectionPurpose.restore;
    final binding = terminal.bind((bytes) {
      if (!inputEnabled) return;
      if (bytes.isNotEmpty) sentInput = true;
      socket.add(bytes);
    });
    final output = socket.listen(
      (bytes) {
        final visible = <int>[];
        for (var i = 0; i < bytes.length; i++) {
          if (bytes[i] == 255 && i + 2 < bytes.length) {
            final command = bytes[i + 1];
            final option = bytes[i + 2];
            socket.add([255, command == 253 ? 252 : 254, option]);
            i += 2;
          } else {
            visible.add(bytes[i]);
          }
        }
        terminal.feed(Uint8List.fromList(visible));
      },
      onError: (Object _) {},
    );
    return ActiveTerminalSession(
      id: sessionId,
      host: host,
      terminal: terminal,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
      telnetSocket: socket,
      routePlan: plan,
      binding: binding,
      outboundInputOccurred: () => sentInput,
      activateInput: () => inputEnabled = true,
      outputSubscriptions: [output],
    );
  }
}

const _connectionCancelledMarker = Object();

class _PendingConnectionResult<T> {
  const _PendingConnectionResult(this.value);
  final T value;
}

/// 一次连接尝试（新开或恢复）的取消令牌和半成品清单。
///
/// 由调用方创建：这样调用方在 [SshService.connect] 真正开始拨号之前（比如还在等保险库解锁）
/// 就能取消它，取消后 connect 一开头就放弃，不会先连上再关（R08）。
///
/// [generation] 是调用方分配的代次号，单调递增。调用方拿它判断一个结果是不是「当前这一次」的；
/// 不是的一律关掉——迟到的结果不能复活已经取消、关闭或被替换的连接（NET09）。
class ConnectionAttempt {
  ConnectionAttempt({this.generation = 0, this.onStage, this.onCheckPrompt});

  final int generation;

  /// 阶段回调。只在尝试还有效时调用，按发生顺序；取消后、移交后都不再调用。
  void Function(ConnectionStage stage)? onStage;

  /// Tailscale check 要用户处理时回调；处理完（成功、失败、超时）回调 null。
  /// 和 [onStage] 一样，取消后、移交后都不再调用。
  void Function(TailscaleCheckPrompt? prompt)? onCheckPrompt;

  final cancelled = Completer<void>();
  final clients = <SSHClient>[];
  SSHSocket? transport;

  /// 直连时手机这条 TCP 实际连上的 IP（主机名由系统解析后的结果）。经代理时没有：手机只连了代理。
  /// Mosh 的 UDP 就发往它（[SshService.bootstrapMosh]）。
  InternetAddress? directPeer;
  Socket? telnetSocket;
  SSHSession? shell;

  /// 正在和代理握手的 socket。握手还没完成时它还不是 [transport]，不单独登记的话，
  /// 取消后它要等握手期限走完才会被关。
  Socket? handshakeSocket;

  /// 资源已经交给返回的会话。之后取消只标记失效，不再关这些资源——它们归会话所有。
  bool _handedOver = false;
  ConnectionStage? _stage;
  TailscaleCheckPrompt? _checkPrompt;

  /// 从这次尝试创建起走的单调时钟（R25 连接记录）。阶段用时都按它算，不按墙上时钟：
  /// 中途手机对时、用户改系统时间，算出来的用时也不会变成负数或几个小时。
  final _clock = Stopwatch()..start();
  final _timeline = <StageTiming>[];

  bool get isCancelled => cancelled.isCompleted;
  ConnectionStage? get stage => _stage;
  TailscaleCheckPrompt? get checkPrompt => _checkPrompt;

  /// 从创建到现在。调用方在结果出来的那一刻读，就是这次尝试的总用时。
  Duration get elapsed => _clock.elapsed;

  /// 按发生顺序记下的阶段和开始时刻（R25）。和 [onStage] 同一个口子：取消后、移交后不再记。
  List<StageTiming> get timeline => List.unmodifiable(_timeline);

  void report(ConnectionStage stage) {
    if (isCancelled || _handedOver) return;
    _stage = stage;
    _timeline.add(StageTiming(stage, _clock.elapsed));
    onStage?.call(stage);
  }

  /// 等人的那段（确认指纹、回答键盘交互）单独记在当前阶段上：不然第一次连接时
  /// 「握手 8 秒」其实是人看指纹看了 8 秒，拿去判断网络慢不慢就错了。
  Future<T> waitingForUser<T>(Future<T> Function() ask) async {
    final started = _clock.elapsed;
    try {
      return await ask();
    } finally {
      if (_timeline.isNotEmpty && !isCancelled && !_handedOver) {
        final last = _timeline.removeLast();
        _timeline.add(last.waited(_clock.elapsed - started));
      }
    }
  }

  void reportCheck(TailscaleCheckPrompt? prompt) {
    if (isCancelled || _handedOver) return;
    _checkPrompt = prompt;
    onCheckPrompt?.call(prompt);
  }

  /// 使这次尝试失效，并立刻关掉它已经建好的一切。可以重复调用。
  void cancel() {
    if (cancelled.isCompleted) return;
    cancelled.complete();
    releasePartial();
  }

  void handOver() => _handedOver = true;

  /// 关掉这次尝试已建好、还没交出去的资源：从 PTY 往外，目标 client 到第一跳逆序关，
  /// 再关还没被 client 接管的 socket。外部代理服务本身不动。可以重复调用。
  void releasePartial() {
    if (_handedOver) return;
    shell?.close();
    for (final client in clients.reversed) {
      client.closeQuietly();
    }
    transport?.destroy();
    handshakeSocket?.destroy();
    telnetSocket?.destroy();
  }

  void throwIfCancelled() {
    if (isCancelled) throw const ConnectionCancelledException();
  }

  Future<T> waitFor<T>(
    Future<T> operation, {
    void Function(T value)? onCancelled,
  }) async {
    throwIfCancelled();
    final Object winner;
    try {
      winner = await Future.any<Object>([
        operation.then<Object>(_PendingConnectionResult<T>.new),
        cancelled.future.then<Object>((_) => _connectionCancelledMarker),
      ]);
    } catch (_) {
      // cancel() 会顺手关掉正在用的 socket，由此引发的「连接被关闭」可能比取消信号先到。
      // 用户点的是取消，就报取消，不报这个副作用。
      if (isCancelled) throw const ConnectionCancelledException();
      rethrow;
    }
    if (identical(winner, _connectionCancelledMarker)) {
      unawaited(
        operation.then<void>((value) {
          onCancelled?.call(value);
        }).catchError((Object _) {}),
      );
      throw const ConnectionCancelledException();
    }
    return (winner as _PendingConnectionResult<T>).value;
  }
}

/// 一次尝试里的一个阶段从什么时候开始（从尝试创建算起，单调时钟），以及其中等人的时间。
class StageTiming {
  const StageTiming(this.stage, this.start, {this.userWait = Duration.zero});

  final ConnectionStage stage;
  final Duration start;

  /// 这个阶段里等用户确认指纹、输入验证码之类的时间。
  final Duration userWait;

  StageTiming waited(Duration more) =>
      StageTiming(stage, start, userWait: userWait + more);
}

/// 附着脚本在报出客户端信息之前就结束了（核对没通过）。只在 [SshService] 内部用来换成具体的说法。
class _AttachEndedEarly implements Exception {
  const _AttachEndedEarly();
}
