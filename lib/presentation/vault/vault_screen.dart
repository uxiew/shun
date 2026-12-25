import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/localization/localized_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/ai/ai_cli_return.dart';
import '../../application/tailscale/catalog_overview.dart';
import '../../application/tailscale/tailscale_catalog_provider.dart';
import '../../application/app/fork_features.dart';
import '../../application/connection/connection_events.dart';
import '../../application/connection/connection_switch.dart';
import '../../application/vault/host_actions.dart';
import '../../application/connection/port_forward_controller.dart';
import '../../domain/vault/host_identity.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import 'keychain_sheet.dart';
import 'proxy_profiles_page.dart';
import '../../application/connection/session_controller.dart';
import '../../application/app/settings_controller.dart';
import '../../application/tailscale/tailscale_catalog_import.dart';
import '../../application/tailscale/tailscale_catalog_refresh.dart';
import '../../application/vault/vault_controller.dart';
import '../../domain/ai/ai_cli_identity.dart';
import '../../domain/connection/connection_route.dart';
import '../../domain/vault/host_summary.dart';
import '../../domain/models/host.dart';
import '../../domain/ai/ai_cli_work.dart';
import '../../domain/plugins/plugin_host.dart';
import '../../application/app/home_navigation.dart';
import '../ui/components.dart';
import 'connection_type_sheet.dart';
import '../ui/empty_state.dart';
import '../ui/hint.dart';
import 'host_editor.dart';
import '../ai/ai_cli_tools_sheet.dart';
import '../../infrastructure/storage/ai_cli_recent_work.dart';
import '../../infrastructure/tailscale/catalog_cache.dart';
import '../tailscale/catalog_host_sections.dart';
import 'connect_host.dart';
import '../tailscale/catalog_text.dart';
import '../desktop/host_endpoints_sheet.dart';
import 'connection_probe_sheet.dart';
import 'connection_prompts.dart';
import 'host_actions_sheet.dart';
import 'host_system_icon.dart';
import '../sftp/port_forward_sheet.dart';
import 'route_legs_view.dart';
import '../server/server_panel_sheet.dart';
import '../web/host_services_sheet.dart';
import 'vault_host_items.dart';
import '../plugins/rustdesk_screen.dart';
import '../settings/app_log_screen.dart';
import 'hidden_hosts_screen.dart';
import '../tailscale/tailscale_catalog_screen.dart';
import '../tailscale/tailscale_settings_screen.dart';
import '../../application/plugins/rustdesk.dart';
import '../../application/plugins/uuremote.dart';
import '../plugins/remote_connections.dart';
import '../plugins/uuremote_screen.dart';
import '../../domain/vault/vault_secrets.dart';
import '../../domain/vault/credential_identity.dart';

class VaultScreen extends ConsumerStatefulWidget {
  const VaultScreen(
      {super.key, this.recentWork = const SecureAiCliRecentWork()});
  final AiCliRecentWorkStore recentWork;

  @override
  ConsumerState<VaultScreen> createState() => _VaultScreenState();
}

class _VaultScreenState extends ConsumerState<VaultScreen> {
  final _search = TextEditingController();
  String? _group;
  AiCliWorkItem? _recentAi;
  HostProfile? _recentAiHost;
  String? _recentSignature;
  bool _recentLoading = false;
  final _lastTab = <String, String>{};

  Future<void> _loadRecentAi(List<HostProfile> hosts,
      {bool force = false}) async {
    final eligible =
        hosts.where((h) => h.protocol == HostProtocol.ssh).toList();
    final signature = eligible.map(aiCliHostScope).join('|');
    if (_recentLoading || (!force && signature == _recentSignature)) return;
    _recentLoading = true;
    final found = await Future.wait([
      for (final host in eligible)
        widget.recentWork
            .load(aiCliHostScope(host))
            .then((items) => (host: host, item: items.firstOrNull))
            .catchError((Object _) => (host: host, item: null)),
    ]);
    _recentLoading = false;
    if (!mounted) return;
    final latest = found.where((entry) => entry.item != null).toList()
      ..sort((a, b) => b.item!.openedAt.compareTo(a.item!.openedAt));
    setState(() {
      _recentSignature = signature;
      _recentAi = latest.firstOrNull?.item;
      _recentAiHost = latest.firstOrNull?.host;
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(vaultControllerProvider);
    final settings = ref.watch(settingsControllerProvider);
    final viewMode = settings.serverViewMode;
    final tabs = ref.watch(sessionControllerProvider);
    ref.listen(sessionControllerProvider, (previous, next) {
      final active = previous?.active;
      if (active != null && active != next.active) {
        _lastTab[sourceHostIdOf(active.host)] = active.id;
      }
    });
    final counts = <String, int>{};
    for (final session in tabs.sessions) {
      final id = sourceHostIdOf(session.host);
      counts[id] = (counts[id] ?? 0) + (session.connected ? 1 : 0);
    }
    final forwards = ref.watch(portForwardControllerProvider);
    final running = forwards.where((f) => f.running);
    final count = running.length;
    final targets = tabs.sessions.where(PortForwardSheet.canStartOn);
    final forwardTarget = forwards.isEmpty
        ? null
        : targets
                .where((s) => running.any((f) => f.sessionId == s.id))
                .firstOrNull ??
            targets.where((s) => s == tabs.active).firstOrNull ??
            targets.firstOrNull;
    final vault = state.data;
    final recent = _recentAi;
    final recentHost = _recentAiHost;
    // 原普通终端还连着时卡片直接说、点了直接回去。判断不碰网络，和工具列表里的是同一个
    // matchesAiWorkTerminal；tmux 的要先在服务器上核对窗格，不在这里说它还在。
    final recentLive = recent != null &&
        recentHost != null &&
        recent.tmuxRun == null &&
        tabs.sessions.any(
            (session) => matchesAiWorkTerminal(session, recent, recentHost));
    if (vault != null) {
      unawaited(_loadRecentAi(vault.hosts));
    }
    ref.listen(homeTabProvider, (_, tab) {
      if (tab == 0) {
        final hosts = ref.read(vaultControllerProvider).data?.hosts;
        if (hosts != null) unawaited(_loadRecentAi(hosts, force: true));
        // 在设置里的目录页增删过来源、读过列表：回到首页重读本机缓存。向 Tailscale 读新列表的节奏归 catalogOverviewProvider。
        unawaited(ref.read(catalogOverviewProvider.notifier).reload());
      }
    });
    final groups = vault?.customGroups ?? const <String>[];
    final selectedGroup = groups.contains(_group) ? _group : null;
    if (_group != null && selectedGroup == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _group != null && !groups.contains(_group)) {
          setState(() => _group = null);
        }
      });
    }
    final matching = (vault?.hosts ?? const <HostProfile>[]).where((host) {
      final query = _search.text.toLowerCase();
      return hostMatchesQuery(host, query) &&
          (selectedGroup == null || host.group == selectedGroup);
    }).toList();
    final hiddenCount = matching.where((host) => host.hidden).length;
    final visible = matching.where((host) => !host.hidden).toList()
      ..sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        return a.label.toLowerCase().compareTo(b.label.toLowerCase());
      });
    // 绑定到本机目录来源的主机放进 Tailscale 那一节，不在普通列表里重复。来源不在本机的（被移除过、
    // 从别的手机同步来的）没有组可放，留在普通列表。选了自定义分组时不分节：那一组的主机都在普通列表。
    final catalogSources = ref.watch(catalogOverviewProvider);
    final sectionIds = selectedGroup == null
        ? {for (final source in catalogSources) source.catalogId}
        : const <String>{};
    bool inSection(HostProfile host) =>
        sectionIds.contains(CatalogBinding.of(host)?.catalogId);
    final hosts = visible.where((host) => !inSection(host)).toList();
    final sectionHosts = visible.where(inSection).toList();
    // Tailscale 分节这次有没有行：搜索时一个来源都没命中，分节整个不画，下面要说「没有匹配的主机」，
    // 不能因为「有来源」就什么都不显示（R87 出图时发现：以前搜不到是一片空白）。
    final catalogShown = sectionIds.isNotEmpty &&
        catalogSectionGroups(
          sources: catalogSources,
          allHosts: vault?.hosts ?? const [],
          hosts: sectionHosts,
          query: _search.text,
        ).isNotEmpty;

    return SafeArea(
      child: Column(
        children: [
          ShunPageHeader(
            // 页名和底栏那一项同字；App 名照旧不写（R26 所有者），乌鸦图标留着。
            title: ShunLocalizations.isEnglish ? 'Hosts' : '连接',
            leading: Image.asset(
                Theme.of(context).brightness == Brightness.dark
                    ? 'assets/brand/header_icon.png'
                    : 'assets/brand/header_icon_light.png',
                width: 28,
                height: 28),
            actions: [
              ShunPopupMenuButton(
                targetBuilder: (open) => ShunBarButton(
                  key: const ValueKey('vault-credentials'),
                  tooltip: localizedOf(context, '凭据与代理'),
                  icon: Icons.vpn_key_outlined,
                  onPressed: open,
                ),
                items: [
                  prism.PopupMenuItem(
                      label: localizedOf(context, '凭据'),
                      onPressed: () => showShunSheet<void>(
                          context: context,
                          builder: (_) => const KeychainSheet())),
                  prism.PopupMenuItem(
                      label: localizedOf(context, '代理管理'),
                      onPressed: () => pushShunPage<void>(
                          context, (_) => const ProxyProfilesPage())),
                ],
              ),
              // Prism 的弹出菜单（FlClash 同款），当前视图打勾；按钮图标跟着当前视图换。
              ShunPopupMenuButton(
                targetBuilder: (open) => ShunBarButton(
                  key: const ValueKey('vault-view-mode'),
                  tooltip: localizedOf(context, '服务器视图'),
                  onPressed: open,
                  icon: switch (viewMode) {
                    'list' => Icons.view_list_outlined,
                    'tree' => Icons.account_tree_outlined,
                    _ => Icons.grid_view_outlined,
                  },
                ),
                items: [
                  for (final (value, label) in const [
                    ('grid', '网格视图'),
                    ('list', '列表视图'),
                    ('tree', '树形视图'),
                  ])
                    prism.PopupMenuItem(
                      label: localizedOf(context, label),
                      checked: viewMode == value,
                      onPressed: () => ref
                          .read(settingsControllerProvider.notifier)
                          .update(settings.copyWith(serverViewMode: value)),
                    ),
                ],
              ),
              ShunBarButton(
                tooltip: localized('添加连接'),
                onPressed: () => _editHost(),
                icon: Icons.add,
              ),
            ],
          ),
          if (recent != null && recentHost != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: prism.ItemPositionProvider(
                position: prism.ItemPosition.startAndEnd,
                child: ShunListRow(
                  key: const ValueKey('vault-recent-ai-work'),
                  leading: const Icon(Icons.terminal),
                  title: '最近 AI 工作',
                  details: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LText(
                          '${recentHost.label} · ${recent.name} · ${recent.projectDirectory}'),
                      LText(
                        recentLive ? '原终端仍连接' : '会话状态待核对',
                        key: const ValueKey('vault-recent-ai-state'),
                      ),
                    ],
                  ),
                  chevron: true,
                  onTap: () => _openRecentAi(recent, recentHost),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            // Prism 的搜索框（FlClash 同款胶囊），底色用卡片那一层，和下面的分组卡片一样。
            child: prism.SearchField(
              key: const ValueKey('vault-search'),
              controller: _search,
              onChanged: (_) => setState(() {}),
              hintText: localizedOf(context, '搜索主机、地址、分组或标签'),
              fill: prism.SurfaceContext(context)
                  .raisedSurfaceLevel
                  .colorOf(prism.Theme.of(context).colorScheme),
            ),
          ),
          if (count > 0 || forwardTarget != null)
            ShunButton(
                key: const ValueKey('vault-forwards'),
                kind: ShunButtonKind.text,
                icon: Icons.swap_horiz,
                label: count > 0
                    ? '$count 条端口转发运行中'
                    : '${forwards.length} 条端口转发已停止',
                onPressed: forwardTarget == null
                    ? null
                    : () => _forward(forwardTarget)),
          if (state.unreadableSecrets.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: ShunSectionItem(
                  key: const ValueKey('vault-unreadable-secrets'),
                  child: Row(children: [
                    Icon(Icons.key_off_outlined,
                        color: Theme.of(context).colorScheme.error),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                          HintTitle(
                              '保存的凭据中有 ${state.unreadableSecrets.length} 条无法解密',
                              hint: '设备密钥可能已失效，或数据被改动过。主机配置都还在；用到这些凭据的连接会被拒绝。'),
                          const LText('到编辑器里重填密码或私钥'),
                        ])),
                  ])),
            ),
          if (groups.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                scrollDirection: Axis.horizontal,
                children: [
                  _VaultGroupChip(
                    key: const ValueKey('vault-group-chip-all'),
                    label: '全部',
                    selected: selectedGroup == null,
                    onSelected: () => setState(() => _group = null),
                  ),
                  const SizedBox(width: 8),
                  for (final group in groups) ...[
                    _VaultGroupChip(
                      key: ValueKey('vault-group-chip-$group'),
                      label: group,
                      selected: selectedGroup == group,
                      onSelected: () => setState(() => _group = group),
                    ),
                    const SizedBox(width: 8),
                  ],
                ],
              ),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () async {
                await ref.read(vaultControllerProvider.notifier).load();
                // 只重读目录的本机缓存；向 Tailscale 读新列表是前台自动的，也可以点那一组的刷新。
                await ref.read(catalogOverviewProvider.notifier).reload();
                await ref.read(rustDeskProvider.notifier).retryLoad();
                await ref.read(uuRemoteProvider.notifier).retryLoad();
              },
              child: CustomScrollView(
                slivers: [
                  if (state.loading && vault == null)
                    const SliverToBoxAdapter(
                      key: ValueKey('vault-loading'),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (hosts.isEmpty &&
                      !catalogShown &&
                      hiddenCount > 0 &&
                      _search.text.trim().isEmpty)
                    // 全藏了别说「还没有」：看着像主机全丢了。
                    SliverToBoxAdapter(
                      child: EmptyState(
                        icon: Icons.visibility_off_outlined,
                        title: '主机都隐藏了',
                        action: ShunButton(
                          key: const ValueKey('vault-open-hidden'),
                          label: '查看隐藏的主机',
                          kind: ShunButtonKind.text,
                          onPressed: () => pushShunPage<void>(
                              context, (_) => const HiddenHostsScreen()),
                        ),
                      ),
                    )
                  else if (hosts.isEmpty && !catalogShown)
                    SliverToBoxAdapter(
                      // 搜不到不是没有：这时说「还没有」、摆新建按钮，看着像主机全丢了。
                      child: _search.text.trim().isNotEmpty
                          ? const EmptyState(
                              icon: Icons.search_off,
                              title: '没有匹配的主机',
                            )
                          : EmptyState(
                              icon: Icons.dns_outlined,
                              title: '还没有终端连接',
                              // 两条路都摆出来（F39、R78）：用 Tailscale 的人不会想到去「添加连接」里找。
                              action: Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                alignment: WrapAlignment.center,
                                children: [
                                  ShunButton(
                                    key: const ValueKey('vault-empty-add-host'),
                                    label: '添加主机',
                                    icon: Icons.add,
                                    onPressed: () => _editHost(),
                                  ),
                                  ShunButton(
                                    key:
                                        const ValueKey('vault-empty-tailscale'),
                                    label: '连接 Tailscale',
                                    icon: Icons.hub_outlined,
                                    kind: ShunButtonKind.outlined,
                                    onPressed: () => _openTailscaleSettings(),
                                  ),
                                ],
                              ),
                            ),
                    )
                  else if (viewMode == 'grid')
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                      sliver: _hostCardRows(hosts, counts),
                    )
                  else if (viewMode == 'tree')
                    SliverToBoxAdapter(
                      child: VaultHostTree(
                        hosts: hosts,
                        counts: counts,
                        onConnect: _openHost,
                        onMenu: _showHostMenu,
                        catalogOsOf: _catalogOs,
                      ),
                    )
                  else
                    // 一组连在一起的分组卡片（FlClash 设置页同款），只建看得见的行：主机可能有几百台。
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      sliver: prism.generateSliverSection<HostProfile>(
                        items: hosts,
                        itemBuilder: (host) => VaultHostTile(
                          host: host,
                          count: counts[host.id],
                          showGroup: selectedGroup == null,
                          onConnect: () => _openHost(host),
                          onMenu: () => _showHostMenu(host),
                          catalogOs: _catalogOs(host),
                        ),
                      ),
                    ),
                  if (catalogShown)
                    SliverToBoxAdapter(
                      child: CatalogHostSections(
                        sources: catalogSources,
                        allHosts: vault?.hosts ?? const [],
                        hosts: sectionHosts,
                        query: _search.text,
                        counts: counts,
                        onConnect: _openHost,
                        onMenu: _showHostMenu,
                        onImport: _importDevice,
                        onDeviceHide: _hideDevice,
                        onRefresh: _refreshSource,
                        onSettings: _openTailscaleSettings,
                      ),
                    ),
                  SliverToBoxAdapter(
                      child: RemoteConnections(
                          query: _search.text, visible: selectedGroup == null)),
                  // 浮动底栏时列表从底栏底下滚过去，末尾留出它的高度；默认底栏下是 0。
                  SliverToBoxAdapter(
                    child: SizedBox(
                      height: prism.BottomInsetScope.of(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openHost(HostProfile host) async {
    if (host.isStandaloneRemoteDesktop) {
      final entries = host.endpoints.entries.toList(growable: false);
      if (entries.length == 1) {
        final single = entries.single;
        await launchHostEndpoint(
          context,
          ref,
          host: host,
          endpointId: single.key,
          endpoint: single.value,
        );
      } else {
        await showHostEndpointsSheet(context, hostId: host.id);
      }
      return;
    }
    if (host.protocol == HostProtocol.unknown) return _showHostDetails(host);
    final tabs = ref.read(sessionControllerProvider);
    final matches =
        tabs.sessions.where((s) => sourceHostIdOf(s.host) == host.id);
    final session = matches.where((s) => s == tabs.active).firstOrNull ??
        matches.where((s) => s.id == _lastTab[host.id]).firstOrNull ??
        matches.lastOrNull;
    final pending = tabs.pendingConnections.lastIndexWhere((p) =>
        sourceHostIdOf(p.host) == host.id &&
        p.phase == PendingConnectionPhase.connecting);
    if (session == null && pending < 0) return _connect(host);
    ref.read(sessionControllerProvider.notifier).activate(session == null
        ? tabs.sessions.length + pending
        : tabs.sessions.indexOf(session));
    ref.read(homeTabProvider.notifier).state = 1;
  }

  Future<void> _connect(HostProfile host) async {
    await connectHostFromList(context, host);
  }

  Future<void> _forward(ActiveTerminalSession session) => showShunSheet<void>(
        context: context,
        builder: (_) => PortForwardSheet(session: session),
      );

  /// 网格视图：一行几张卡片和以前的 SliverGrid 算法一样（每张最宽 230，间距 10），但行高跟着这一行里最高的
  /// 卡片走，最少 148。以前写死 148：系统字体 2 倍时地址那行超出 13 px（R25 模拟器）。卡片内容的高度和
  /// 字体倍数不成正比（1、1.3、2 倍时是 99、115、184），按公式算一换字体就对不上，所以按内容量。
  Widget _hostCardRows(List<HostProfile> hosts, Map<String, int> counts) =>
      SliverLayoutBuilder(
        builder: (context, constraints) {
          const maxWidth = 230.0;
          const spacing = 10.0;
          final columns = math.max(
            1,
            (constraints.crossAxisExtent / (maxWidth + spacing)).ceil(),
          );
          final rows = (hosts.length / columns).ceil();
          return SliverList.builder(
            itemCount: rows,
            itemBuilder: (_, row) => Padding(
              padding: EdgeInsets.only(bottom: row == rows - 1 ? 0 : spacing),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var column = 0; column < columns; column++) ...[
                      if (column > 0) const SizedBox(width: spacing),
                      Expanded(
                        child: row * columns + column < hosts.length
                            ? ConstrainedBox(
                                constraints:
                                    const BoxConstraints(minHeight: 140),
                                child: VaultHostCard(
                                  host: hosts[row * columns + column],
                                  count:
                                      counts[hosts[row * columns + column].id],
                                  onConnect: () =>
                                      _openHost(hosts[row * columns + column]),
                                  onMenu: () => _showHostMenu(
                                      hosts[row * columns + column]),
                                  catalogOs:
                                      _catalogOs(hosts[row * columns + column]),
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        },
      );

  Future<void> _showHostDetails(HostProfile host) async {
    final vault = await ref.read(vaultControllerProvider.notifier).ready();
    host = vault.hosts.firstWhere(
      (value) => value.id == host.id,
      orElse: () => host,
    );
    if (!mounted) return;
    if (host.isStandaloneRemoteDesktop) {
      await showHostEndpointsSheet(context, hostId: host.id);
      return;
    }
    if (host.protocol == HostProtocol.unknown) {
      await _editHost(host);
      return;
    }
    // 引用了「凭据」里的身份：用户名、登录方式、私钥按身份展开后再描述（R26 F25）。
    final identities = vaultIdentityMaps(vault);
    final effective = HostProfile(Map<String, dynamic>.from(host.data));
    applyHostIdentity(effective.data, identities);
    final key = vault.keys.cast<SshKeyProfile?>().firstWhere(
          (value) => value?.id == effective.identityFileId,
          orElse: () => null,
        );
    final login =
        describeLogin(effective, key, identity: hostIdentity(host, identities));
    final route = host.protocol == HostProtocol.plugin
        ? null
        : hostRouteStatus(host,
            hosts: vault.hosts,
            proxyProfiles: vault.proxyProfiles,
            keys: vault.keys,
            identities: vaultIdentityMaps(vault));
    final action = await showShunDialog<_HostAction>(
      context: context,
      builder: (context) => ShunAlertDialog(
        title: host.label,
        content: SizedBox(
          width: double.infinity,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              HostSystemIcon(host: host, size: 40),
              _DetailRow(
                icon: Icons.link,
                label: '连接地址',
                value: switch (host.protocol) {
                  HostProtocol.plugin => pluginHostEndpoint(host),
                  // Telnet 不填用户名，拼上去就成了「@host」。
                  HostProtocol.telnet =>
                    'TELNET  ${host.hostname}:${host.port}',
                  _ =>
                    '${host.protocol.name.toUpperCase()}  ${effective.username}@${host.hostname}:${host.port}',
                },
              ),
              if (host.systemInfo != null)
                _DetailRow(
                  icon: Icons.memory_outlined,
                  label: '系统',
                  value: [
                    host.systemInfo!.prettyName,
                    if (host.systemInfo!.kernel.isNotEmpty)
                      host.systemInfo!.kernel,
                    if (host.systemInfo!.cores > 0)
                      '${host.systemInfo!.cores} 核',
                  ].join(' · '),
                ),
              if (login != null)
                _DetailRow(
                  key: const ValueKey('host-detail-login'),
                  icon: Icons.key_outlined,
                  label: '认证',
                  value: login,
                ),
              // 和编辑器预览、测试连接、失败页是同一份路线；算不出来就显示连接时会报的那句，
              // 不写「直连」：引用的代理、跳板被删了，连接不会退回直连。
              if (route != null)
                _DetailRow(
                  key: const ValueKey('host-detail-route'),
                  icon: Icons.alt_route,
                  label: '路线',
                  value: route.error ?? (_isDirect(route.plan!) ? '直连' : ''),
                  error: route.error != null,
                  child: route.error == null && !_isDirect(route.plan!)
                      ? RouteLegsView(plan: route.plan!, dense: true)
                      : null,
                ),
              if (host.group?.isNotEmpty == true)
                _DetailRow(
                  icon: Icons.folder_outlined,
                  label: '分组',
                  value: host.group!,
                ),
              if (host.endpoints.isNotEmpty)
                _DetailRow(
                  key: const ValueKey('host-detail-endpoints'),
                  icon: Icons.desktop_windows_outlined,
                  label: '远控',
                  value: [
                    for (final ep in host.endpoints.values)
                      '${ep.label} (${endpointProtocolBadge(ep.protocol)})',
                  ].join(' · '),
                ),
              if (host.tags.isNotEmpty)
                _DetailRow(
                  icon: Icons.sell_outlined,
                  label: '标签',
                  value: host.tags.join('、'),
                ),
            ],
          ),
        ),
        actions: [
          if (host.endpoints.isNotEmpty)
            ShunButton(
              kind: ShunButtonKind.text,
              key: const ValueKey('host-detail-open-desktop'),
              onPressed: () =>
                  Navigator.pop(context, _HostAction.remoteDesktop),
              icon: Icons.desktop_windows_outlined,
              label: '远程桌面',
            ),
          // 和 ⋮ 菜单同一个条件：路线算不出来时工具列表只会报同一句错。
          if (host.protocol == HostProtocol.ssh && route?.error == null) ...[
            ShunButton(
              kind: ShunButtonKind.text,
              key: const ValueKey('host-service-bookmarks'),
              onPressed: () =>
                  Navigator.pop(context, _HostAction.serviceBookmarks),
              icon: Icons.bookmarks_outlined,
              label: '内网服务',
            ),
            ShunButton(
              kind: ShunButtonKind.text,
              key: const ValueKey('host-ai-cli'),
              onPressed: () => Navigator.pop(context, _HostAction.aiCli),
              icon: Icons.terminal,
              label: 'AI 工具',
            ),
          ],
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context, _HostAction.edit),
            icon: Icons.edit_outlined,
            label: '编辑',
          ),
          ShunButton(
            kind: ShunButtonKind.text,
            onPressed: () => Navigator.pop(context, _HostAction.connect),
            icon: Icons.terminal,
            label: '连接',
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == _HostAction.edit) {
      await _editHost(host);
    } else if (action == _HostAction.connect) {
      await _connect(host);
    } else if (action == _HostAction.aiCli) {
      await _showAiCli(host);
    } else if (action == _HostAction.serviceBookmarks) {
      await showHostServicesSheet(
        context,
        host: host,
        onConnectSession: (target) => connectHostFromList(context, target),
      );
    } else if (action == _HostAction.remoteDesktop) {
      await showHostEndpointsSheet(context, hostId: host.id);
    }
  }

  /// ⋮ 菜单（R43）。菜单里列什么在打开的这一刻算：保险库现在的配置、开着的标签、Mosh 插件能不能用。
  /// 主机关联的 Tailscale 设备报的系统，给图标用（见 [hostIconDistro]）。build 里已经 watch 了目录，这里 read 就够。
  String? _catalogOs(HostProfile host) =>
      catalogOsOf(host, ref.read(catalogOverviewProvider));

  Future<void> _showHostMenu(HostProfile host) async {
    final vault = await ref.read(vaultControllerProvider.notifier).ready();
    host = vault.hosts.firstWhere((h) => h.id == host.id, orElse: () => host);
    final other = await ref
        .read(sessionControllerProvider.notifier)
        .otherTransportFor(host);
    if (!mounted) return;
    final sessions = ref.read(sessionControllerProvider);
    final menu = HostMenu(
      host: host,
      otherTransport: other,
      sshSession: connectedSshSessionOf(host, sessions.sessions,
          active: sessions.active),
      probePlan: probePlanOf(host, vault),
      hasConnectionLog: ref
          .read(connectionEventLogProvider)
          .any((event) => event.hostId == host.id),
    );
    var quickPin = false;
    var quickDuplicate = false;
    final action = await showShunSheet<HostMenuAction>(
      context: context,
      expanded: true,
      builder: (_) => HostActionsSheet(
        menu: menu,
        catalogOs: _catalogOs(host),
        onTogglePin: () => quickPin = true,
        onDuplicate: host.protocol == HostProtocol.unknown
            ? null
            : () => quickDuplicate = true,
      ),
    );
    if (!mounted) return;
    if (quickPin) {
      await _togglePinned(host);
      return;
    }
    if (quickDuplicate) {
      await _duplicateHost(host);
      return;
    }
    if (action == null) return;
    var session = menu.sshSession;
    if (const {
      HostMenuAction.portForward,
      HostMenuAction.files,
      HostMenuAction.monitor
    }.contains(action)) {
      session ??= await connectHostFromList(context, host);
      if (!mounted || session == null) return;
      if (!session.connected ||
          !session.isSsh ||
          !ref.read(sessionControllerProvider).sessions.contains(session)) {
        _message('这台主机的 SSH 标签刚刚断开了，先重新连接。');
        return;
      }
    }
    switch (action) {
      case HostMenuAction.details:
        await _showHostDetails(host);
      case HostMenuAction.newTab:
        await _connect(host);
      case HostMenuAction.connectOther:
        await _connectWith(host, menu.otherTransport!);
      case HostMenuAction.remoteDesktop:
        await showHostEndpointsSheet(context, hostId: host.id);
      case HostMenuAction.portForward:
        await _forward(session!);
      case HostMenuAction.files:
        ref.read(sftpNavigationRequestProvider.notifier).state =
            SftpNavigationRequest(sessionId: session!.id);
        ref.read(homeTabProvider.notifier).state = 2;
      case HostMenuAction.monitor:
        await showServerPanel(context, ref, session!);
      case HostMenuAction.testConnection:
        await showShunSheet<void>(
          context: context,
          builder: (_) => ConnectionProbeSheet(
            host: host,
            plan: menu.probePlan!,
            verifyHostKey: _verifyHostKey,
            keyboardInteractive: _promptKeyboardInteractive,
          ),
        );
      case HostMenuAction.aiCli:
        await _showAiCli(host);
      case HostMenuAction.connectionLog:
        await pushShunPage<void>(context, (_) => AppLogScreen(hostId: host.id));
      case HostMenuAction.edit:
        await _editHost(host);
      case HostMenuAction.hide:
        await _setHidden(host, true);
      case HostMenuAction.unhide:
        await _setHidden(host, false);
    }
  }

  /// 没导入的目录设备：按来源的默认设置导入并连接（R26）。
  Future<void> _importDevice(CatalogCache cache, String deviceId) =>
      importAndConnect(context, cache.catalogId, deviceId);

  Future<void> _hideDevice(
    CatalogCache cache,
    CatalogDeviceRecord record,
  ) async {
    Future<void> set(bool hidden) async {
      await ref
          .read(tailscaleCatalogProvider)
          .setDeviceHidden(cache.catalogId, record.id, hidden: hidden);
      await ref.read(catalogOverviewProvider.notifier).reload();
    }

    try {
      await set(true);
      _hiddenNotice(catalogDeviceName(record), () => unawaited(set(false)));
    } on Object catch (error) {
      _message('$error');
    }
  }

  /// 组头的刷新。本机没存 key 就读不了，打开 Tailscale 设置让用户填。
  Future<void> _refreshSource(CatalogSourceView source) async {
    if (!source.hasSavedCredentials) {
      await _openTailscaleSettings(source.catalogId);
      return;
    }
    try {
      final outcome = await ref
          .read(catalogOverviewProvider.notifier)
          .refresh(source.catalogId);
      if (outcome != null) _plainMessage(catalogRefreshReport(outcome));
    } on Object catch (error) {
      _message('$error');
    }
  }

  /// Tailscale 设置。[catalogId] 为 null 时看本机有几个来源，见 [openTailscale]。
  Future<void> _openTailscaleSettings([String? catalogId]) async {
    if (catalogId == null) return openTailscale(context, ref);
    await openTailscaleSettings(context, catalogId: catalogId);
    // 设置页里可能建了来源、读过列表、删了 key、移除了来源。
    if (mounted) await ref.read(catalogOverviewProvider.notifier).reload();
  }

  Future<void> _connectWith(HostProfile host, TabTransport to) async {
    ref.read(homeTabProvider.notifier).state = 1;
    try {
      await ref.read(sessionControllerProvider.notifier).connectWithTransport(
            host,
            to,
            _verifyHostKey,
            keyboardInteractive: _promptKeyboardInteractive,
          );
    } catch (error) {
      _message('连接失败：$error');
    }
  }

  /// 只改「隐藏」这一个字段。
  Future<void> _setHidden(HostProfile host, bool hidden) async {
    final vault = ref.read(vaultControllerProvider.notifier);
    await vault.updateHost(host.id, (current) => withHidden(current, hidden));
    if (!hidden) return;
    _hiddenNotice(
      host.label,
      () => unawaited(
          vault.updateHost(host.id, (current) => withHidden(current, false))),
    );
  }

  /// 藏起来时给一个撤销、说清去哪恢复：列表上已经没有入口了，点错了不能让人找不着。
  void _hiddenNotice(String name, VoidCallback undo) {
    if (!mounted) return;
    final head = localized('已隐藏：');
    final tail = localized('。到「设置 → 安全 → 隐藏的主机」恢复。');
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('$head$name$tail'),
      action: SnackBarAction(label: localized('撤销'), onPressed: undo),
    ));
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: LText(text)));
  }

  /// 已经翻译好、拼上了数据的提示，不再过一遍翻译。
  void _plainMessage(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 首页「最近 AI 工作」：原终端还连着就直接回去（不拨号、不开工具列表），不然打开这台的工具列表，
  /// 那里核对 tmux、给原生继续。卡片是之前读的，先按保险库现在的样子重核主机：改了地址、用户就不直接回去，
  /// 交给工具列表如实报「身份已改变」。
  Future<void> _openRecentAi(AiCliWorkItem item, HostProfile host) async {
    final current = ref
        .read(vaultControllerProvider)
        .data
        ?.hosts
        .where((value) => value.id == host.id)
        .firstOrNull;
    // tmux 的不在这里直接回：卡片没说它还在，点了就该去工具列表里核对。
    if (item.tmuxRun == null &&
        current != null &&
        aiCliHostScope(current) == aiCliHostScope(host) &&
        returnToLiveAiTerminal(ref,
            store: widget.recentWork, host: current, item: item)) {
      return;
    }
    await _showAiCli(current ?? host);
  }

  Future<void> _showAiCli(HostProfile host) async {
    await showShunSheet<void>(
        context: context,
        builder: (_) => AiCliToolsSheet(
            host: host,
            verifyHostKey: _verifyHostKey,
            keyboardInteractive: _promptKeyboardInteractive));
    if (mounted) {
      final hosts = ref.read(vaultControllerProvider).data?.hosts;
      if (hosts != null) unawaited(_loadRecentAi(hosts, force: true));
    }
  }

  /// 规则在 application/host_trust.dart；弹窗和保存在 widgets/connection_prompts.dart。
  Future<bool> _verifyHostKey(
    HostProfile host,
    String algorithm,
    String fingerprint,
  ) =>
      hostKeyVerifier(context)(host, algorithm, fingerprint);

  Future<List<String>?> _promptKeyboardInteractive(
    String name,
    String instruction,
    List<({bool echo, String text})> prompts,
  ) =>
      keyboardInteractivePrompt(context)(name, instruction, prompts);

  /// 表单里把类型换成 Tailscale、RustDesk、UU：这些不是主机表单能建的，关掉表单走各自的流程。
  Future<void> _openOtherType(ConnectionTypeChoice choice) async {
    if (choice.tailscale) {
      await _openTailscaleSettings();
      return;
    }
    final name = choice.name;
    if (name == null) return;
    try {
      final rustdesk = choice.remote == RemoteConnectionType.rustdesk;
      final id = rustdesk
          ? await ref.read(rustDeskProvider.notifier).createEntry(name)
          : await ref.read(uuRemoteProvider.notifier).createEntry(name);
      if (!mounted) return;
      await pushShunPage<void>(
          context,
          (_) => rustdesk
              ? RustDeskHostScreen(hostId: id)
              : UuRemoteHostScreen(hostId: id));
    } on Object catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: LText('$e')));
      }
    }
  }

  /// 只改「置顶」这一个字段。
  Future<void> _togglePinned(HostProfile host) async {
    final next = !host.pinned;
    await ref.read(vaultControllerProvider.notifier).updateHost(
          host.id,
          (current) => HostProfile({...current.data, 'pinned': next}),
        );
    _message(next ? '已置顶' : '已取消置顶');
  }

  /// 以现有主机配置为模板打开新建连接表单，去掉身份 ID、目录绑定和历史时间戳。
  Future<void> _duplicateHost(HostProfile source) async {
    final copy = Map<String, dynamic>.from(source.data)
      ..remove('id')
      ..remove('createdAt')
      ..remove('updatedAt')
      ..remove('lastConnectedAt')
      ..remove('systemInfo')
      ..remove(hiddenHostKey)
      ..remove(CatalogBinding.key)
      ..['pinned'] = false
      ..['label'] = '${source.label} ${localized('副本')}';
    await _editHost(null, HostProfile(copy));
  }

  Future<void> _editHost([HostProfile? host, HostProfile? template]) async {
    final vault = await ref.read(vaultControllerProvider.notifier).ready();
    var resolvedHost = host;
    if (host != null) {
      resolvedHost = vault.hosts.firstWhere(
        (value) => value.id == host.id,
        orElse: () => host,
      );
    }
    if (!mounted) return;
    if (resolvedHost != null && resolvedHost.isStandaloneRemoteDesktop) {
      await showHostEndpointsSheet(context, hostId: resolvedHost.id);
      return;
    }
    ConnectionTypeChoice? other;
    var connect = false;
    final result = await showShunFormSheet<HostProfile>(
      context: context,
      expanded: true,
      // Prism 拖动关闭走 maybePop，复用编辑器的未保存确认。
      builder: (_) => HostEditor(
        host: resolvedHost,
        template: resolvedHost == null ? template : null,
        onConnectRequested: () => connect = true,
        onOtherType: resolvedHost == null ? (choice) => other = choice : null,
        onDelete: resolvedHost == null
            ? null
            : () => _confirmDeleteHost(resolvedHost!),
        // 测试连接和正式连接用同一套指纹核对与交互式登录。
        verifyHostKey: _verifyHostKey,
        keyboardInteractive: _promptKeyboardInteractive,
      ),
    );
    if (result != null && mounted) {
      try {
        await ref.read(vaultControllerProvider.notifier).upsertHost(result);
      } on Object {
        if (mounted) _message('主机保存失败，请重试');
        return;
      }
      if (connect && mounted) await _connect(result);
    }
    if (other case final choice? when mounted) await _openOtherType(choice);
  }

  Future<bool> _confirmDeleteHost(HostProfile host) async {
    final confirmed = await showShunDialog<bool>(
          context: context,
          builder: (context) => ShunAlertDialog(
            destructive: true, title: '删除服务器？',
            // 没开自动同步就不说「会传到其他设备」，那句是上游留下的。
            content: LText(ref.read(forkFeaturesProvider).cloudSync &&
                    ref.read(settingsControllerProvider).autoSyncEnabled
                ? '将从保险库中删除“${host.label}”，此操作可通过云端备份传播到其他设备。'
                : '将从保险库中删除“${host.label}”，删了不能撤销。'),
            actions: [
              ShunButton(
                kind: ShunButtonKind.text,
                onPressed: () => Navigator.pop(context, false),
                label: '取消',
              ),
              ShunButton(
                kind: ShunButtonKind.text,
                onPressed: () => Navigator.pop(context, true),
                label: '删除',
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return false;
    await ref.read(vaultControllerProvider.notifier).deleteHost(host.id);
    return true;
  }
}

class _VaultGroupChip extends StatelessWidget {
  const _VaultGroupChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;

  /// 照 Prism 的 Chip 画（胶囊、选中填主色、36 高），没直接用它：Prism 的 Chip 只在选中时报
  /// 「已选中」，没选中的不报选中状态，读屏听不出这是一组单选。这里给没选中的补上「未选中」，
  /// 并进 Prism 卡片那个按钮节点；选中时卡片自己会报，再标一次两边冲突，读屏会拆成两个节点。
  @override
  Widget build(BuildContext context) {
    final colors = prism.Theme.of(context).colorScheme;
    return SizedBox(
      height: prism.TonalButtonSize.section.button,
      child: prism.Card(
        shape: prism.AppShape.full,
        isSelected: selected,
        fillsSelection: true,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        onPressed: onSelected,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 28),
          child: Semantics(
            selected: selected ? null : false,
            child: LText(
              label,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: prism.AppTextStyle.subheadline
                  .of(context, emphasized: true)
                  .copyWith(
                      color: selected ? colors.onPrimary : colors.onSurface),
            ),
          ),
        ),
      ),
    );
  }
}

enum _HostAction { connect, edit, aiCli, serviceBookmarks, remoteDesktop }

/// 没经代理、没有跳板：路线就是「手机 → 目标」，和上面的连接地址重复，只写「直连」。
bool _isDirect(RoutePlan plan) =>
    plan.entry is DirectEntry && plan.jumps.isEmpty;

class _DetailRow extends StatelessWidget {
  const _DetailRow({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    this.error = false,
    this.child,
  });

  final IconData icon;
  final String label;
  final String value;

  /// [value] 是连接时会报的错，用错误色。
  final bool error;

  /// 有就显示它，不显示 [value]。
  final Widget? child;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 19, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 12),
            SizedBox(
              width: 62,
              child: LText(
                label,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            Expanded(
              child: child ??
                  LSelectableText(
                    value,
                    style: error
                        ? TextStyle(color: Theme.of(context).colorScheme.error)
                        : null,
                  ),
            ),
          ],
        ),
      );
}
