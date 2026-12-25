import 'package:flutter/material.dart';

import '../../application/connection/connection_switch.dart';
import '../../application/vault/host_actions.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import 'host_address_line.dart';
import 'host_type_icon.dart';

/// 主机列表里点 ⋮ 弹出来的菜单（R43）。列哪些项由 [HostMenu] 定，这里只管长什么样；
/// 点了哪一项就把它返回给调用方，由调用方去做。
class HostActionsSheet extends StatelessWidget {
  const HostActionsSheet({
    super.key,
    required this.menu,
    this.catalogOs,
    this.onTogglePin,
    this.onDuplicate,
  });

  final HostMenu menu;

  /// 见 [HostSystemIcon.catalogOs]。
  final String? catalogOs;

  /// 顶栏快捷动作：一键置顶/取消置顶、复制当前主机配置新建连接。
  final VoidCallback? onTogglePin;
  final VoidCallback? onDuplicate;

  /// R87：菜单项换成 Prism 分组卡片（和设置页一样），每项一个按钮节点；
  /// 顶上是这台主机（不能点），系统和协议角标照样念出来，行尾可跟置顶与复制配置快捷按钮。
  @override
  Widget build(BuildContext context) {
    final host = menu.host;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ShunSection(children: [
              ShunSectionItem(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    10,
                    onTogglePin != null || onDuplicate != null ? 4 : 16,
                    10,
                  ),
                  child: Row(children: [
                    HostLeadingIcon(host: host, size: 40, catalogOs: catalogOs),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                          Text(host.label),
                          HostAddressLine(host,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                        ])),
                    if (onTogglePin != null)
                      ShunBarButton(
                        key: const ValueKey('host-quick-pin'),
                        tooltip: localized(host.pinned ? '取消置顶' : '置顶显示'),
                        icon: host.pinned
                            ? Icons.push_pin
                            : Icons.push_pin_outlined,
                        onPressed: () {
                          onTogglePin!();
                          Navigator.pop(context);
                        },
                      ),
                    if (onDuplicate != null)
                      ShunBarButton(
                        key: const ValueKey('host-quick-duplicate'),
                        tooltip: localized('复制连接配置'),
                        icon: Icons.copy_all_outlined,
                        onPressed: () {
                          onDuplicate!();
                          Navigator.pop(context);
                        },
                      ),
                  ]))
            ]),
            ShunSection(
              children: [
                for (final action in menu.actions)
                  ShunListRow(
                    key: ValueKey('host-menu-${action.name}'),
                    leading: Icon(_icon(action)),
                    title: _title(action),
                    subtitle: _subtitle(action),
                    onTap: () => Navigator.pop(context, action),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  IconData _icon(HostMenuAction action) => switch (action) {
        HostMenuAction.details => Icons.info_outline,
        HostMenuAction.newTab => Icons.add,
        HostMenuAction.connectOther => menu.otherTransport == TabTransport.mosh
            ? Icons.wifi_tethering
            : Icons.lock_outline,
        HostMenuAction.remoteDesktop => Icons.desktop_windows_outlined,
        HostMenuAction.portForward => Icons.swap_horiz,
        HostMenuAction.files => Icons.folder_outlined,
        HostMenuAction.monitor => Icons.dashboard_customize_outlined,
        HostMenuAction.aiCli => Icons.terminal,
        HostMenuAction.testConnection => Icons.network_check,
        HostMenuAction.connectionLog => Icons.history,
        HostMenuAction.edit => Icons.edit_outlined,
        HostMenuAction.hide => Icons.visibility_off_outlined,
        HostMenuAction.unhide => Icons.visibility_outlined,
      };

  String _title(HostMenuAction action) => switch (action) {
        HostMenuAction.connectOther =>
          menu.otherTransport == TabTransport.mosh ? '用 Mosh 连接' : '用 SSH 连接',
        HostMenuAction.details => '查看详情',
        HostMenuAction.newTab => '新开连接标签',
        HostMenuAction.remoteDesktop => '远程桌面',
        HostMenuAction.portForward => '端口转发',
        HostMenuAction.files => '文件',
        HostMenuAction.monitor => '服务器面板',
        HostMenuAction.aiCli => 'AI 工具',
        HostMenuAction.testConnection => '测试连接',
        HostMenuAction.connectionLog => '连接日志',
        HostMenuAction.edit => '编辑',
        HostMenuAction.hide => '在列表里隐藏',
        HostMenuAction.unhide => '取消隐藏',
      };

  String? _subtitle(HostMenuAction action) => switch (action) {
        HostMenuAction.connectOther => '另开标签，不改默认方式',
        HostMenuAction.remoteDesktop when menu.host.endpoints.isNotEmpty =>
          '${menu.host.endpoints.length} 个桌面端点',
        HostMenuAction.monitor => '概览 · tmux · Docker · 服务',
        HostMenuAction.files ||
        HostMenuAction.portForward when menu.sshSession == null =>
          '先连接 SSH',
        _ => null,
      };
}
