import '../../domain/connection/connection_route.dart' show proxyIdentityKey;
import '../../domain/models/host.dart';
import '../../domain/models/vault.dart';
import '../../domain/connection/tailscale_ssh.dart';
import '../../domain/vault/credential_identity.dart';
import '../../domain/vault/vault_secrets.dart';

/// 路线要用到的凭据解不开，连接在拨号前被拒绝。[message] 说明是哪台机器的哪种凭据。
class CredentialUnavailableException implements Exception {
  const CredentialUnavailableException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 连 [target] 实际要用到的凭据里，有没有解不开的（[unreadable] 是安全存储里解不开的键，
/// 见 VaultRepository.unreadableSecrets）。有就返回给人看的一句话，都能用时返回 null。
///
/// 只看这条路线真会用到的：目标和各跳板的登录密码或私钥、Telnet 密码、目标上的代理口令。
/// 解不开的凭据以前会让整个保险库加载失败；现在只拦用到它的连接，而且不拿空密码去试——
/// 那等于悄悄降级成「没有保存密码」，用户只会看到一句「登录被拒绝」（SEC06）。
String? unreadableCredentialProblem(
  HostProfile target,
  VaultData vault,
  Set<String> unreadable,
) {
  if (unreadable.isEmpty) return null;
  final byId = {for (final host in vault.hosts) host.id: host};
  final hops = [
    for (final id in target.hostChainIds)
      if (byId[id] != null) byId[id]!,
    target,
  ];
  return _checkHopsCredentials(
    hops: hops,
    target: target,
    checkTargetSshAuth: true,
    checkTargetProxy: true,
    vault: vault,
    unreadable: unreadable,
  );
}

/// 建立远控端点 [endpoint] 底层隧道所要用的跳板机 SSH 凭据或入口代理口令中，是否有无法解密的项（SEC06）。
///
/// - [DesktopTunnelMode.direct]：隧道直拨目标，不用跳板或代理。
/// - [DesktopTunnelMode.inheritRoute]：只检查各跳板机的 SSH 凭据与 [target] 上的代理口令，
///   不检查 [target] 自身的 SSH 私钥/密码（目标机可能根本没有 `sshd`）。
/// - [DesktopTunnelMode.viaSelfSsh]：与普通 SSH 连接一致，检查全部跳板、目标机 SSH 凭据及代理口令。
String? unreadableEndpointTunnelCredentialProblem(
  HostProfile target,
  HostEndpoint endpoint,
  VaultData vault,
  Set<String> unreadable,
) {
  if (unreadable.isEmpty) return null;
  switch (endpoint.tunnel) {
    case DesktopTunnelMode.direct:
      return null;
    case DesktopTunnelMode.viaSelfSsh:
      return unreadableCredentialProblem(target, vault, unreadable);
    case DesktopTunnelMode.inheritRoute:
      final byId = {for (final host in vault.hosts) host.id: host};
      final hops = [
        for (final id in target.hostChainIds)
          if (byId[id] != null) byId[id]!,
        target,
      ];
      return _checkHopsCredentials(
        hops: hops,
        target: target,
        checkTargetSshAuth: false,
        checkTargetProxy: true,
        vault: vault,
        unreadable: unreadable,
      );
  }
}

String? _checkHopsCredentials({
  required List<HostProfile> hops,
  required HostProfile target,
  required bool checkTargetSshAuth,
  required bool checkTargetProxy,
  required VaultData vault,
  required Set<String> unreadable,
}) {
  final identities = vaultIdentityMaps(vault);
  for (final stored in hops) {
    final isTarget = identical(stored, target);
    final problems = <String>{};
    final identity = hostIdentity(stored, identities);
    final host = HostProfile(Map<String, dynamic>.from(stored.data));
    applyHostIdentity(host.data, identities);
    final checkAuth = !isTarget || checkTargetSshAuth;
    if (checkAuth) {
      final standard = sshLoginModeOf(host) == SshLoginMode.standard;
      if (standard &&
          identity != null &&
          unreadable.contains('identity.${identity.id}.password')) {
        problems.add('凭据“${identity.label}”的密码');
      } else if (standard &&
          identity?.password == null &&
          host.authMethod != HostAuthMethod.key &&
          unreadable.contains('host.${host.id}.password')) {
        problems.add('登录密码');
      }
      if (host.protocol == HostProtocol.telnet &&
          unreadable.contains('host.${host.id}.telnetPassword')) {
        problems.add('Telnet 密码');
      }
      final keyId = host.identityFileId;
      if (standard &&
          keyId != null &&
          host.authMethod != HostAuthMethod.password &&
          (unreadable.contains('key.$keyId.private') ||
              unreadable.contains('key.$keyId.passphrase'))) {
        problems.add('私钥');
      }
    }
    if (isTarget && checkTargetProxy) {
      final proxyId = host.proxyProfileId;
      final proxyCredential = vault.proxyProfiles
          .where((profile) => profile.id == proxyId)
          .firstOrNull
          ?.data[proxyIdentityKey];
      if ((host.data['proxyConfig'] is Map &&
              unreadable.contains('host.${host.id}.proxyPassword')) ||
          (proxyId != null && unreadable.contains('proxy.$proxyId.password')) ||
          (proxyCredential != null &&
              unreadable.contains('identity.$proxyCredential.password'))) {
        problems.add('代理口令');
      }
    }
    if (problems.isNotEmpty) {
      final who = isTarget ? '目标“${stored.label}”' : '跳板机“${stored.label}”';
      final what = problems.join('、');
      return '$who：$what无法解密'
          '（设备密钥可能已失效，或数据被改动过）。请在编辑器里重新填写后再连接。';
    }
  }
  return null;
}
