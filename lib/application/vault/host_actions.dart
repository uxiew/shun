/// 主机列表里每台主机的 ⋮ 菜单（R43）：只列这台主机此刻真能做的动作。
///
/// 用不了的动作不出现（不是变灰）：
/// - 换一种方式连：SSH 主机能不能用 Mosh，和终端菜单是同一套判断（只许直连、选项合法、插件能用）；
///   按保险库现在的配置另开一个标签，不改这台主机保存的默认方式。
/// - 普通 SSH 没有可借的标签时，文件、转发和服务器面板先走列表的完整登录流程。
/// - 测试连接：和编辑器一样只有普通 SSH 有，路线算不出来也不出现（编辑器里会写原因）。
/// - AI 工具（R25 接 R57）：和测试连接同一个条件——只有普通 SSH、路线算得出来。以前只在点主机弹出的详情里有。
/// - 连接记录（R25）：这台有记录才出现。没连过的主机点进去只会是一页空的。
/// - 编辑、隐藏 / 取消隐藏：每台都有。
library;

import '../../domain/connection/connection_route.dart';
import '../../domain/vault/host_identity.dart';
import '../../domain/models/host.dart';
import '../../domain/models/vault.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../connection/connection_switch.dart';
import '../../domain/vault/vault_secrets.dart';

enum HostMenuAction {
  details,
  newTab,
  connectOther,
  remoteDesktop,
  portForward,
  files,
  monitor,
  aiCli,
  testConnection,
  connectionLog,
  edit,
  hide,
  unhide,
}

class HostMenu {
  const HostMenu({
    required this.host,
    this.otherTransport,
    this.sshSession,
    this.probePlan,
    this.hasConnectionLog = false,
  });

  final HostProfile host;

  /// 能换成的另一种方式；null 表示换不了。
  final TabTransport? otherTransport;

  /// 这台主机连着的一条 SSH，端口转发、文件、监控用它；null 表示没有。
  final ActiveTerminalSession? sshSession;

  /// 测试连接要走的路线；null 表示这台测不了。
  final RoutePlan? probePlan;

  /// 本机有没有这台的连接记录。
  final bool hasConnectionLog;

  List<HostMenuAction> get actions => [
        HostMenuAction.details,
        if (host.protocol != HostProtocol.unknown) HostMenuAction.newTab,
        if (otherTransport != null) HostMenuAction.connectOther,
        if ((host.protocol != HostProtocol.unknown &&
                host.protocol != HostProtocol.plugin) ||
            host.endpoints.isNotEmpty)
          HostMenuAction.remoteDesktop,
        if (host.protocol == HostProtocol.ssh || sshSession != null) ...[
          HostMenuAction.portForward,
          HostMenuAction.files,
          HostMenuAction.monitor,
        ],
        if (probePlan != null) ...[
          HostMenuAction.aiCli,
          HostMenuAction.testConnection,
        ],
        if (hasConnectionLog) HostMenuAction.connectionLog,
        HostMenuAction.edit,
        host.hidden ? HostMenuAction.unhide : HostMenuAction.hide,
      ];
}

/// 这台主机连着的 SSH 标签，优先 [active]（用户正看着的那个）。
/// 认的是来源主机：切换方式、AI 工具开出来的临时副本也算这台的。断开的、Mosh 的不算。
ActiveTerminalSession? connectedSshSessionOf(
  HostProfile host,
  List<ActiveTerminalSession> sessions, {
  ActiveTerminalSession? active,
}) {
  bool usable(ActiveTerminalSession s) =>
      s.isSsh && s.connected && sourceHostIdOf(s.host) == host.id;
  if (active != null && usable(active)) return active;
  return sessions.where(usable).firstOrNull;
}

/// 测试连接要走的路线：只有普通 SSH 主机、路线算得出来时才有。
RoutePlan? probePlanOf(HostProfile host, VaultData vault) {
  if (host.protocol != HostProtocol.ssh) return null;
  try {
    return resolveRoutePlan(
      host,
      hosts: vault.hosts,
      proxyProfiles: vault.proxyProfiles,
      keys: vault.keys,
      identities: vaultIdentityMaps(vault),
    );
  } on RouteConfigException {
    return null;
  }
}

/// 隐藏 / 取消隐藏只改这一个字段，主机别的设置原样留着。
HostProfile withHidden(HostProfile host, bool hidden) {
  final data = {...host.data};
  if (hidden) {
    data[hiddenHostKey] = true;
  } else {
    data.remove(hiddenHostKey);
  }
  return HostProfile(data);
}
