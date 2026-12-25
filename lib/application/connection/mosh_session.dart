import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:plugin_api/plugin_api.dart';

import 'package:dartssh2/dartssh2.dart' show SSHClient;

import '../../domain/connection/connection_route.dart';
import '../../domain/models/host.dart';
import '../../domain/plugins/mosh_bootstrap.dart';
import '../../domain/plugins/mosh_route.dart';
import '../../domain/tmux/tmux_target.dart';
import '../../infrastructure/plugins/android_plugin_bridge.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/terminal/terminal_session_adapter.dart';
import '../../infrastructure/tmux/tmux_service.dart';
import '../plugins/plugin_discovery.dart';
import '../plugins/plugin_registry.dart';
import '../plugins/plugin_sessions.dart';
import '../plugins/plugin_terminal.dart';

/// 本机的 Mosh 运行时（插件）。宿主只通过它找插件、开会话；测试可以换成假的。
abstract interface class MoshRuntime {
  /// 找到能用的 Mosh 插件并确认能和它说话。只在本机做，不碰服务器；不能用抛 [MoshPluginUnavailable]。
  Future<PluginEntry> prepare();

  /// 只看不连（R42）：终端菜单开着时问一句 Mosh 插件现在能不能用，不能用就把 Mosh 项变灰并写原因。
  /// 按当下的证书和描述符核对，但不握手、不连插件、不碰服务器。能用返回 null。
  Future<String?> unavailableReason();

  /// 把这次 bootstrap 的材料交给插件开会话。无论成败，返回前宿主这边的 key 都已清零。
  Future<PluginTerminalSession> open(
    PluginEntry entry, {
    required int cols,
    required int rows,
    required MoshSessionTarget target,
  });
}

/// Mosh 插件现在用不了（没装、没批准、停用、握手不过…）。抛出时还没碰服务器。
class MoshPluginUnavailable implements Exception {
  const MoshPluginUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 真实实现：Android 上单独安装的插件 APK（`plugins/mosh`）。
class PluginMoshRuntime implements MoshRuntime {
  PluginMoshRuntime(this._ref);

  final Ref _ref;

  /// 只认这一个插件：Mosh 的临时会话 key 只交给它（还要用户批准过它的证书）。
  static const pluginId = 'shun.mosh';
  static const packageName = 'top.xdwa.shun.mosh';

  @override
  Future<PluginEntry> prepare() async {
    final entry = await _readyEntry();
    await _connect(_ref.read(androidPluginBridgeProvider), entry);
    return entry;
  }

  @override
  Future<String?> unavailableReason() async {
    try {
      await _readyEntry();
      return null;
    } on MoshPluginUnavailable catch (error) {
      return error.message;
    }
  }

  Future<PluginEntry> _readyEntry() async {
    final bridge = _ref.read(androidPluginBridgeProvider);
    if (!bridge.supported) {
      throw const MoshPluginUnavailable(
          'Mosh 只在 Android 上有：它由单独安装的 Mosh 插件提供。');
    }
    // App 启动时不自动发现插件（X04），所以每次连 Mosh 前向系统查一遍，顺带按当下的证书和描述符重新核对。
    final discovery = await _ref.read(pluginDiscoveryProvider.future);
    await discovery.start();
    final registry = _ref.read(pluginRegistryProvider.notifier);
    final entry = registry.readyEntry(pluginId);
    if (entry == null) {
      throw MoshPluginUnavailable(_whyUnavailable(registry.entries));
    }
    final descriptor = entry.descriptor!;
    if (!descriptor.capabilities.contains(Capability.terminalSession) ||
        !descriptor.permissions
            .contains(Permission.ownSessionEphemeralSecret)) {
      throw const MoshPluginUnavailable(
          '装着的 Mosh 插件没有声明终端会话能力或临时会话密钥权限，不能用它连 Mosh。');
    }
    if (checkRoute(descriptor, TransportKind.udp, RequestedRoute.systemDefault)
        is RouteUnsupported) {
      throw const MoshPluginUnavailable('装着的 Mosh 插件没有声明支持直连，不能用它连 Mosh。');
    }
    return entry;
  }

  /// 已经连着就沿用。Kotlin 桥的 connect 会先断开同一个插件的旧连接，连带关掉它正在跑的会话：
  /// 开第二个 Mosh 标签时重新 connect，第一个标签就断了。
  Future<void> _connect(AndroidPluginBridge bridge, PluginEntry entry) async {
    final package = entry.packageName!;
    final nonce = Random.secure().nextInt(1 << 31);
    try {
      if (await bridge.ping(package, nonce) == nonce) return;
      throw const MoshPluginUnavailable('Mosh 插件的应答不对，没有用它。');
    } on PluginBridgeException catch (error) {
      if (!const {'NOT_CONNECTED', 'DEAD', 'CLOSED'}.contains(error.code)) {
        throw MoshPluginUnavailable('Mosh 插件没有正常响应：${error.message}');
      }
    }
    try {
      // 握手时插件核对宿主的证书，宿主核对插件的 UID 和批准过的证书（X02）。
      await bridge.connect(
        packageName: package,
        serviceClass: entry.serviceClass!,
        pluginId: entry.pluginId!,
        sha256: entry.binding!.signingDigest,
      );
      if (await bridge.ping(package, nonce) != nonce) {
        throw const MoshPluginUnavailable('Mosh 插件的应答不对，没有用它。');
      }
    } on PluginBridgeException catch (error) {
      throw MoshPluginUnavailable('连不上 Mosh 插件：${error.message}');
    }
  }

  static String _whyUnavailable(List<PluginEntry> entries) {
    final seen = entries
        .where((e) => e.pluginId == pluginId || e.packageName == packageName)
        .firstOrNull;
    return switch (seen?.status) {
      null =>
        '没有装 Mosh 插件（top.xdwa.shun.mosh）。装好后到「设置 → 插件 → 插件（实验）」核对证书并批准，再连。',
      PluginStatus.needsApproval =>
        'Mosh 插件还没批准：到「设置 → 插件 → 插件（实验）」核对证书后批准，再连。',
      PluginStatus.disabled => 'Mosh 插件被停用了：到「设置 → 插件 → 插件（实验）」启用它，再连。',
      PluginStatus.missing => 'Mosh 插件已被卸载：装回同一证书的包会直接恢复。',
      PluginStatus.rejected => 'Mosh 插件被拒绝了，原因见「设置 → 插件 → 插件（实验）」里它的条目。',
      PluginStatus.incompatible =>
        'Mosh 插件和这个 App 不兼容，原因见「设置 → 插件 → 插件（实验）」里它的条目。',
      PluginStatus.ready => 'Mosh 插件现在不可用。',
    };
  }

  @override
  Future<PluginTerminalSession> open(
    PluginEntry entry, {
    required int cols,
    required int rows,
    required MoshSessionTarget target,
  }) =>
      _ref
          .read(pluginSessionManagerProvider)
          .open(entry, cols: cols, rows: rows, mosh: target);
}

final moshRuntimeProvider = Provider<MoshRuntime>(PluginMoshRuntime.new);

/// Mosh 连接的编排（X09，docs/16 的六步）：路线 → 插件 → SSH 引导 → 交给插件走 UDP → 接到终端。
///
/// 每一步失败都停在那一步，后面的事一件不做：
/// - 路线不是直连：一个连接都不拨，远端什么都不启动（MOS04）。
/// - 插件不能用：还没碰服务器。
/// - 指纹没过、登录失败、远端没有 mosh-server：插件不启动，也没有临时 key 可交；不安装、不 sudo（MOS02）。
/// - 交给插件失败：key 在宿主这边已清零；远端那个没人连的 mosh-server 60 秒后自己退出（mosh-server 的规矩）。
///
/// 插件只拿到这次会话的数字 IP、UDP 端口和临时 key；SSH 密码、私钥、代理口令、Tailscale 凭据都不经过它（PLG14）。
class MoshBootstrapCoordinator {
  MoshBootstrapCoordinator(
    this._ssh,
    this._runtime, {
    TmuxService tmux = const TmuxService(),
  }) : _tmux = tmux;

  final SshService _ssh;
  final MoshRuntime _runtime;
  final TmuxService _tmux;

  /// 插件会话先按这个尺寸开；终端视图一量出实际尺寸就改过去（和 SSH 的 PTY 一样）。
  static const initialCols = 80;
  static const initialRows = 24;

  /// [tmux] 给了就不开登录 shell，而是核对后附着这个 tmux 目标（R42：Mosh-tmux 标签重新连接）。
  /// 这时 SSH 一直留到 Mosh 那一侧的 tmux 客户端核对上了再关（[verifyMoshTmuxClient]）；核不上就关掉
  /// 刚开的 Mosh 会话、报错，不按名字找替身、不新建。
  Future<ActiveTerminalSession> connect({
    required String sessionId,
    required HostProfile host,
    required RoutePlan plan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required TerminalSessionAdapter terminal,
    required ConnectionAttempt attempt,
    TmuxTarget? tmux,
  }) async {
    attempt.throwIfCancelled();
    final unsupported = moshRouteProblem(plan);
    if (unsupported != null) throw unsupported;
    final options = moshServerOptionsOf(host);
    attempt.report(const ConnectionStage(ConnectionStep.plugin));
    final entry = await attempt.waitFor(_runtime.prepare());
    if (tmux != null) {
      final session = await _ssh.bootstrapMoshTmux(
        plan: plan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        attempt: attempt,
        portRange: options.portRange,
        serverPath: options.serverPath,
        locale: options.locale,
        tmux: tmux,
        then: (client, outcome) => _openTmux(
          client,
          outcome,
          entry: entry,
          tmux: tmux,
          sessionId: sessionId,
          host: host,
          plan: plan,
          verifyHostKey: verifyHostKey,
          keyboardInteractive: keyboardInteractive,
          terminal: terminal,
          attempt: attempt,
        ),
      );
      // 引导用的 SSH 已在 bootstrapMoshTmux 里关掉；之后取消这次尝试不再动已经做成的标签。
      attempt.handOver();
      return session;
    }
    String? fallbackNotice;
    final MoshBootstrapOutcome outcome;
    if (host.data['_ephemeralTerminal'] != true &&
        plan.target.host.autoEnterTmux) {
      final auto = await _ssh.bootstrapMoshAutoTmux<ActiveTerminalSession>(
        plan: plan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        attempt: attempt,
        portRange: options.portRange,
        serverPath: options.serverPath,
        locale: options.locale,
        autoSessionName: plan.target.host.autoTmuxSessionName,
        startupCommand: plan.target.host.startupCommand ?? '',
        tmuxOverride: _tmux,
        thenAttached: (client, attachedOutcome, target) => _openTmux(
          client,
          attachedOutcome,
          entry: entry,
          tmux: target,
          sessionId: sessionId,
          host: host,
          plan: plan,
          verifyHostKey: verifyHostKey,
          keyboardInteractive: keyboardInteractive,
          terminal: terminal,
          attempt: attempt,
        ),
      );
      if (auto.attachedSession case final attached?) {
        attempt.handOver();
        return attached;
      }
      outcome = auto.fallbackOutcome!;
      fallbackNotice = auto.fallbackNotice;
    } else {
      outcome = await _ssh.bootstrapMosh(
        plan: plan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        attempt: attempt,
        portRange: options.portRange,
        serverPath: options.serverPath,
        locale: options.locale,
      );
    }
    final authority = outcome.authority;
    if (attempt.isCancelled) {
      outcome.material.wipe();
      throw const ConnectionCancelledException();
    }
    attempt.report(ConnectionStage(
      ConnectionStep.moshUdp,
      label: plan.target.host.label,
      detail: authority,
    ));
    final session = await attempt.waitFor(
      _runtime.open(
        entry,
        cols: initialCols,
        rows: initialRows,
        target: MoshSessionTarget(outcome.udpHost, outcome.material),
      ),
      onCancelled: (session) => unawaited(session.close()),
    );
    attempt.handOver();
    final attached = MoshTerminalProvider.attach(
      sessionId: sessionId,
      host: host,
      plan: plan,
      terminal: terminal,
      session: session,
      udpAuthority: authority,
      verifyHostKey: verifyHostKey,
      keyboardInteractive: keyboardInteractive,
    );
    if (fallbackNotice != null) {
      terminal.showNotice('\r\n\x1b[33m[tmux] $fallbackNotice\x1b[0m\r\n');
    }
    return attached;
  }

  Future<ActiveTerminalSession> _openTmux(
    SSHClient client,
    MoshBootstrapOutcome outcome, {
    required PluginEntry entry,
    required TmuxTarget tmux,
    required String sessionId,
    required HostProfile host,
    required RoutePlan plan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    required TerminalSessionAdapter terminal,
    required ConnectionAttempt attempt,
  }) async {
    final serverPid = outcome.material.serverPid!;
    final authority = outcome.authority;
    attempt.report(ConnectionStage(
      ConnectionStep.moshTmux,
      label: tmux.displayName,
      detail: authority,
    ));
    final session = await attempt.waitFor(
      _runtime.open(
        entry,
        cols: initialCols,
        rows: initialRows,
        target: MoshSessionTarget(outcome.udpHost, outcome.material),
      ),
      onCancelled: (session) => unawaited(session.close()),
    );
    final wiring = MoshTerminalProvider.wire(
      terminal: terminal,
      session: session,
      udpAuthority: authority,
    );
    try {
      final binding = await attempt.waitFor(verifyMoshTmuxClient(
        client,
        target: tmux,
        serverPid: serverPid,
        session: session,
        tmux: _tmux,
      ));
      return wiring.toSession(
        sessionId: sessionId,
        host: host,
        plan: plan,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
        tmux: binding,
      );
    } catch (_) {
      await wiring.cancel();
      rethrow;
    }
  }
}

/// 等 Mosh 那一侧的 tmux 客户端附着上（R42），用还开着的 [client]（SSH）核对：目标会话还是原来那个
/// （R21 的完整身份），且它的客户端里有一个父进程就是这次的 mosh-server（[serverPid]）。
///
/// mosh-server 等 Mosh 客户端的第一个包到了才放子进程去附着，所以要等：每 [interval] 查一次，最多 [timeout]。
/// Mosh 会话先结束了（附着时会话已经没了、UDP 不通）、目标变了、到点还没看到，都抛错——调用方据此不切换。
/// 只读：只列客户端，不分离、不新建。
Future<TmuxClientBinding> verifyMoshTmuxClient(
  SSHClient client, {
  required TmuxTarget target,
  required int serverPid,
  required PluginTerminalSession session,
  TmuxService tmux = const TmuxService(),
  Duration timeout = const Duration(seconds: 20),
  Duration interval = const Duration(milliseconds: 300),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    if (session.phase.isTerminal) {
      throw MoshTmuxAttachException(
          'Mosh 会话在附着上 tmux 会话“${target.displayName}”（${target.sessionId}）之前就结束了：${describeMoshEnd(session)}');
    }
    final binding = await tmux.clientUnder(client, target, serverPid);
    if (binding != null) return binding;
    if (DateTime.now().isAfter(deadline)) {
      throw MoshTmuxAttachException(
          '${timeout.inSeconds} 秒内没看到 Mosh 附着到 tmux 会话“${target.displayName}”（${target.sessionId}）。'
          '最常见的是 UDP 到不了服务器（防火墙没放行 Mosh 的端口）。');
    }
    await Future<void>.delayed(interval);
  }
}

/// Mosh 没能附着到那个 tmux 会话：没有切换，刚开的 Mosh 会话已关。
class MoshTmuxAttachException implements Exception {
  const MoshTmuxAttachException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// Mosh 插件会话接到标签的终端上（X09）。接线和第三方终端插件共用 [PluginTerminalProvider]，这里只定 Mosh 的说法。
class MoshTerminalProvider extends PluginTerminalProvider {
  MoshTerminalProvider._(super.session, String detail)
      : super(protocol: 'Mosh', detail: detail, endNotice: moshEndNotice);

  static ActiveTerminalSession attach({
    required String sessionId,
    required HostProfile host,
    required RoutePlan plan,
    required TerminalSessionAdapter terminal,
    required PluginTerminalSession session,
    required String udpAuthority,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
  }) =>
      PluginTerminalProvider.attach(
        MoshTerminalProvider._(session, 'UDP $udpAuthority'),
        sessionId: sessionId,
        host: host,
        plan: plan,
        terminal: terminal,
        verifyHostKey: verifyHostKey,
        keyboardInteractive: keyboardInteractive,
      );

  /// 只接线，标签稍后再做（见 [PluginTerminalProvider.wire]）。
  static PluginTerminalWiring wire({
    required TerminalSessionAdapter terminal,
    required PluginTerminalSession session,
    required String udpAuthority,
  }) =>
      PluginTerminalProvider.wire(
        MoshTerminalProvider._(session, 'UDP $udpAuthority'),
        terminal,
      );
}

/// Mosh 会话为什么结束，给用户看的一句话（X08 留下的：插件报的 `failed:exit-<码>` 要说成人话）。
String describeMoshEnd(PluginTerminalSession session) {
  final failure = session.failure;
  // stopConfirmed 只在宿主自己发起关闭时才有值：null 说明是远端先结束的。
  return switch (session.phase) {
    SessionPhase.closed when failure != null => _describeFailure(failure),
    SessionPhase.closed when session.stopConfirmed == false =>
      'Mosh 会话已关闭，但插件没有确认 mosh-client 已退出。远端可能还有旧会话（mosh-server）。',
    SessionPhase.closed when session.stopConfirmed == true =>
      '本 App 关掉了这个 Mosh 会话（插件被停用、撤销批准或更新），插件确认 mosh-client 已退出。',
    SessionPhase.closed => '远端 shell 已退出，Mosh 会话结束。',
    SessionPhase.interrupted when failure != null => _describeFailure(failure),
    SessionPhase.interrupted => 'Mosh 插件关掉了这个会话，没说原因。远端可能还有旧会话（mosh-server）。',
    SessionPhase.providerDied =>
      'Mosh 插件进程没了（被系统或手动结束）。远端可能还有旧会话（mosh-server）。',
    SessionPhase.permissionRevoked =>
      'Mosh 插件被停用、撤销批准、更新或断开了连接，会话已关闭。远端可能还有旧会话（mosh-server）。',
    _ => 'Mosh 会话已结束。',
  };
}

/// mosh-client 的退出码（插件按 `exit-<码>` 报；被信号结束时是 128 + 信号号）。
/// 1 是它自己的「没能正常收尾」：mosh 1.4.0 `mosh-client.cc` 末尾 `return !success`。
String _describeFailure(String failure) {
  final code = failure.startsWith('exit-')
      ? int.tryParse(failure.substring('exit-'.length))
      : null;
  if (code == 1) {
    return 'mosh-client 没能正常收尾（退出码 1）。最常见的是 UDP 到不了服务器：'
        '服务器或中间的防火墙没放行 mosh-server 用的 UDP 端口；也可能是网络断得太久、服务器一直没回应。'
        '上面终端里 mosh 自己打印的说明更具体。远端可能还有旧会话（mosh-server）。';
  }
  if (code != null && code > 128) {
    final signal = code - 128;
    return signal == 9
        ? 'mosh-client 被强制结束（信号 9）：关闭时 8 秒内没退出会被插件强杀，系统内存紧张时也会这样。远端可能还有旧会话（mosh-server）。'
        : 'mosh-client 被信号 $signal 结束。远端可能还有旧会话（mosh-server）。';
  }
  if (code != null && code >= 0) {
    return 'mosh-client 异常退出（退出码 $code）。远端可能还有旧会话（mosh-server）。';
  }
  return 'Mosh 插件报告运行时失败（$failure）。远端可能还有旧会话（mosh-server）。';
}

/// [describeMoshEnd] 说了「远端可能还有旧会话」的那些结束：mosh-client 没来得及（或没确认）通知服务器。
/// 远端先结束的、插件确认 mosh-client 已退出的，服务器那边已经收尾了。
bool _mayLeaveServer(PluginTerminalSession session) => switch (session.phase) {
      SessionPhase.closed =>
        session.failure != null || session.stopConfirmed == false,
      SessionPhase.interrupted ||
      SessionPhase.providerDied ||
      SessionPhase.permissionRevoked =>
        true,
      _ => false,
    };

/// 会话结束时写进终端的提示：原因、不会自动重连、不会重发输入、怎么再连；可能留下旧会话的，再说它会怎样、怎么清。
///
/// 清理办法只写在这里一处：以前只有「插件进程没了」那句带了 pkill，段错误、强杀那几句没有（X10）。
/// 7 天跟着 [MoshBootstrap.defaultNetworkTimeout]；服务器自己设了 MOSH_SERVER_NETWORK_TMOUT 的以它为准，所以写「默认」。
/// 带 -u 是为了 root 登录时不碰别人的 Mosh 会话。
String moshEndNotice(PluginTerminalSession session) {
  final reason = describeMoshEnd(session);
  final normal = session.phase == SessionPhase.closed &&
      session.failure == null &&
      session.stopConfirmed == null;
  if (normal) return '\r\n\x1b[33m[Mosh] $reason 不会自动重连。\x1b[0m\r\n';
  final days = MoshBootstrap.defaultNetworkTimeout.inDays;
  return '\r\n\x1b[31m[Mosh] $reason\x1b[0m\r\n'
      '\x1b[33m不会自动重连，也不会重发断开前的输入；断开前最后打的字有没有到远端，App 无法确认。\r\n'
      '要再连，点上面的「重新连接」：会在服务器上新起一个 mosh-server，不是原来那个会话。\x1b[0m\r\n'
      '${_mayLeaveServer(session) ? '\x1b[33m远端留下的 mosh-server 默认 $days 天收不到客户端会自己退出，期间占一个 UDP 端口；'
          '急着腾端口就在服务器上执行 pkill -u "\$USER" mosh-server（会结束你在这台服务器上的所有 Mosh 会话）。\x1b[0m\r\n' : ''}';
}
