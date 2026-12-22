import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:flutter/material.dart';
import 'package:shun/presentation/localization/localized_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/vault/vault_controller.dart';
import '../../domain/connection/connection_route.dart' show proxyIdentityKey;
import '../../domain/vault/credential_identity.dart';
import '../../domain/models/host.dart';
import '../../infrastructure/ssh/ssh_identity.dart';
import '../ui/components.dart';
import 'credential_field.dart';
import 'identity_editor.dart';
import 'security_key_actions.dart';
import 'ssh_key_import.dart';

/// 「凭据」（R26 F25，以前叫「SSH 密钥库」）：多台主机共用的登录方式和 SSH 密钥放在一处管。
///
/// 和桌面端 Netcatty 的「钥匙串」同一套数据：凭据在 `identities`，密钥在 `keys`。
/// 主机在编辑器里选一个凭据（`identityId`），连接时用它的用户名和登录方式（[applyHostIdentity]）。
class KeychainSheet extends ConsumerWidget {
  const KeychainSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final vault = ref.watch(vaultControllerProvider).data;
    final keys = vault?.keys ?? const <SshKeyProfile>[];
    final identities =
        vault == null ? const <IdentityProfile>[] : vaultIdentities(vault);
    final hosts = vault?.hosts ?? const <HostProfile>[];
    return SafeArea(
      child: Scaffold(
        appBar: ShunSheetBar(
          leading: ShunBarButton(
            tooltip: localized('关闭'),
            onPressed: () => Navigator.pop(context),
            icon: Icons.close,
          ),
          title: const LText('凭据'),
          actions: [
            ShunPopupMenuButton(
                key: const ValueKey('keychain-add'),
                targetBuilder: (open) => ShunBarButton(
                    icon: Icons.add, tooltip: localized('添加'), onPressed: open),
                items: [
                  prism.PopupMenuItem(
                      label: localized('新建凭据'),
                      onPressed: () => editAndSaveIdentity(context, ref)),
                  prism.PopupMenuItem(
                      label: localized('生成 Ed25519 密钥'),
                      onPressed: () => generateSshKey(context, ref)),
                  prism.PopupMenuItem(
                      label: localized('导入 SSH 私钥'),
                      onPressed: () => importSshKey(context, ref)),
                  prism.PopupMenuItem(
                      label: localized('粘贴私钥内容'),
                      onPressed: () => importSshKey(context, ref, paste: true)),
                  prism.PopupMenuItem(
                      label: localized('添加安全密钥'),
                      onPressed: () => addSecurityKey(context, ref))
                ]),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          children: [
            // 两组都是 Prism 分组卡片（R89）。行本身是按钮，删除和公钥是行尾独立的图标按钮：
            // Prism 卡片是按钮语义的边界，行尾只能放自成节点的控件。
            ShunSection(
              title: '登录凭据',
              hint: '多台主机共用一份登录方式，改一次全跟着变。在主机编辑器里选。',
              children: [
                for (final identity in identities)
                  ShunListRow(
                    key: ValueKey('keychain-identity-${identity.id}'),
                    leading: Icon(credentialIcon(identity, keys)),
                    title: identity.label,
                    subtitle: credentialDetail(identity, keys),
                    details: switch (identityUsageText(hosts, identity)) {
                      final usage? => Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: ShunPill(usage),
                        ),
                      null => null,
                    },
                    onTap: () =>
                        editAndSaveIdentity(context, ref, existing: identity),
                    trailing: ShunBarButton(
                      key: ValueKey('keychain-delete-identity-${identity.id}'),
                      tooltip: localized('删除凭据'),
                      onPressed: () => _deleteIdentity(context, ref, identity),
                      icon: Icons.delete_outline,
                    ),
                  ),
                if (identities.isEmpty)
                  ShunListRow(
                    key: const ValueKey('keychain-new-identity'),
                    onTap: () => editAndSaveIdentity(context, ref),
                    leading: const Icon(Icons.person_add_alt),
                    title: '新建凭据',
                  ),
              ],
            ),
            ShunSection(
              title: 'SSH 密钥',
              children: [
                for (final key in keys)
                  // 密钥行点一下没有动作，不用 ShunListRow：Prism 卡片行没 onTap 会被读屏
                  // 报成「不可用的按钮」。ShunSectionItem 只画同样的底色和圆角，读屏是一个分组，
                  // 里面名字、类型是文字，公钥和删除是各自的按钮。
                  ShunSectionItem(
                    padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
                    child: Row(
                      children: [
                        const Icon(Icons.key),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              LText(key.label),
                              const SizedBox(height: 4),
                              ShunPill(
                                localizedOf(
                                    context,
                                    key.data['type']?.toString() ??
                                        'OpenSSH / PEM'),
                              ),
                            ],
                          ),
                        ),
                        if (publicKeyLineOfSshKey(key) case final line?)
                          ShunBarButton(
                            key: ValueKey('keychain-public-key-${key.id}'),
                            tooltip: localized('公钥'),
                            onPressed: () =>
                                showSecurityKeyPublicKey(context, line),
                            icon: Icons.content_copy_outlined,
                          ),
                        ShunBarButton(
                          key: ValueKey('keychain-delete-${key.id}'),
                          tooltip: localized('删除私钥'),
                          onPressed: () => _delete(context, ref, key),
                          icon: Icons.delete_outline,
                        ),
                      ],
                    ),
                  ),
                if (keys.isEmpty)
                  ShunListRow(
                    key: const ValueKey('keychain-generate'),
                    onTap: () => generateSshKey(context, ref),
                    leading: const Icon(Icons.auto_awesome_outlined),
                    title: '生成 Ed25519 密钥',
                  ),
                if (keys.isEmpty)
                  ShunListRow(
                    onTap: () => importSshKey(context, ref),
                    leading: const Icon(Icons.file_open_outlined),
                    title: '导入私钥',
                  ),
                if (keys.isEmpty)
                  ShunListRow(
                    key: const ValueKey('keychain-paste'),
                    title: '粘贴私钥内容',
                    leading: const Icon(Icons.content_paste),
                    onTap: () => importSshKey(context, ref, paste: true),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 先问再删，写出哪些主机和代理在用；确认后它们的引用一并去掉（[VaultController.deleteIdentity]）。
  Future<void> _deleteIdentity(
    BuildContext context,
    WidgetRef ref,
    IdentityProfile identity,
  ) async {
    final controller = ref.read(vaultControllerProvider.notifier);
    final vault = await controller.ready();
    final hosts = hostsUsingIdentity(vault.hosts, identity);
    final proxies = [
      for (final profile in vault.proxyProfiles)
        if (profile.data[proxyIdentityKey] == identity.id) profile,
    ];
    final users = [
      ...hosts.map((h) => h.label),
      ...proxies.map((p) => p.label)
    ];
    // 先写影响几台再列名字：主机多了名字一长串，数不过来。
    final impact = [
      if (hosts.isNotEmpty)
        localized('{n} 台主机').replaceAll('{n}', '${hosts.length}'),
      if (proxies.isNotEmpty)
        localized('{n} 个代理').replaceAll('{n}', '${proxies.length}'),
    ].join('、');
    if (!context.mounted) return;
    final confirmed = await showShunDialog<bool>(
          context: context,
          builder: (context) => ShunAlertDialog(
            destructive: true,
            title: '删除凭据“${identity.label}”？',
            content: LText(users.isEmpty
                ? '没有主机在用它。删了不能撤销。'
                : '$impact在用它：${users.join('、')}。删了以后，主机用自己的用户名、密码连接时问，代理不再带账号密码；删了不能撤销。'),
            actions: [
              ShunButton(
                key: const ValueKey('keychain-cancel-delete-identity'),
                autofocus: true,
                onPressed: () => Navigator.pop(context, false),
                label: '取消',
              ),
              ShunButton(
                kind: ShunButtonKind.text,
                danger: true,
                key: const ValueKey('keychain-confirm-delete-identity'),
                onPressed: () => Navigator.pop(context, true),
                label: '删除',
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    await controller.deleteIdentity(identity.id);
  }

  /// 先问再删，并写出哪些主机、哪些凭据在用它。以前点一下就删：选了「私钥」的主机从此连不上，
  /// 下次打开编辑器时旧引用又被悄悄清掉，用户不知道发生了什么。
  Future<void> _delete(
    BuildContext context,
    WidgetRef ref,
    SshKeyProfile key,
  ) async {
    final controller = ref.read(vaultControllerProvider.notifier);
    final vault = await controller.ready();
    final users = [
      ...vault.hosts
          .where((host) => host.identityFileId == key.id)
          .map((host) => host.label),
      // 引用它的凭据：删了以后用这些凭据的主机在拨号前就报「引用的私钥不存在」。
      for (final identity in vaultIdentities(vault))
        if (identity.keyId == key.id)
          localized('凭据“{name}”').replaceAll('{name}', identity.label),
    ];
    if (!context.mounted) return;
    final confirmed = await showShunDialog<bool>(
          context: context,
          builder: (context) => ShunAlertDialog(
            destructive: true,
            title: '删除私钥“${key.label}”？',
            content: LText(users.isEmpty
                ? '没有主机在用它。删了不能撤销。'
                : '这些在用它：${users.join('、')}。删了以后，其中用私钥登录的会连不上，要重新选一把；删了不能撤销。'),
            actions: [
              ShunButton(
                key: const ValueKey('keychain-cancel-delete'),
                kind: ShunButtonKind.text,
                onPressed: () => Navigator.pop(context, false),
                label: '取消',
              ),
              ShunButton(
                key: const ValueKey('keychain-confirm-delete'),
                onPressed: () => Navigator.pop(context, true),
                label: '删除',
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    final current = await controller.ready();
    await controller.replace(
      current.copyWith(
        keys: current.keys.where((value) => value.id != key.id).toList(),
      ),
    );
  }
}
