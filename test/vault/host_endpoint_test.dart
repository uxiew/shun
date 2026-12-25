import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shun/domain/models/host.dart';

void main() {
  group('HostEndpoint 与 xshun WorkspaceDocument v4 同构序列化与校验', () {
    test('四种协议变体与四种凭据绑定 JSON 往返完全一致且无持密字段', () {
      final host = HostProfile.create(
        id: 'h-office',
        label: '内网主机',
        hostname: '10.20.0.15',
        username: 'ops',
      ).withEndpoints({
        'ep_rdp': HostEndpoint(
          label: 'Windows 运维桌面',
          tunnel: DesktopTunnelMode.inheritRoute,
          credential: const EndpointCredentialBinding.inheritHost(),
          resolution: const DesktopResolutionPolicy.dynamicFit(),
          protocol: EndpointProtocolConfig.rdp(
            port: 3389,
            domain: 'CORP',
            usernameOverride: 'Administrator',
            nlaRequired: true,
            clipboardSharing: false,
            audioPlayback: true,
          ),
        ),
        'ep_vnc': HostEndpoint(
          label: '回环 VNC',
          tunnel: DesktopTunnelMode.viaSelfSsh,
          remoteBindHost: '127.0.0.1',
          credential: EndpointCredentialBinding.direct('c_a3f9c2k1'),
          resolution: DesktopResolutionPolicy.fixed(width: 1920, height: 1080),
          protocol: EndpointProtocolConfig.vnc(
            port: 5901,
            viewOnly: true,
            colorDepth: VncColorDepth.highColor16,
          ),
        ),
        'ep_pve': HostEndpoint(
          label: 'PVE 虚拟机',
          tunnel: DesktopTunnelMode.inheritRoute,
          credential: EndpointCredentialBinding.alias(
            'ca_0123456789ABCDEFGHJKMNPQRS',
          ),
          protocol: EndpointProtocolConfig.proxmoxVnc(
            apiPort: 8006,
            node: 'pve01',
            guestKind: ProxmoxGuestKind.qemu,
            vmid: 101,
          ),
        ),
        'ep_rustdesk': HostEndpoint(
          label: 'RustDesk 隧道',
          tunnel: DesktopTunnelMode.direct,
          credential: const EndpointCredentialBinding.prompt(),
          protocol: EndpointProtocolConfig.rustdesk(
            peerId: '987654321',
            directPort: 21118,
            preferEmbedded: true,
          ),
        ),
      });

      final jsonText = jsonEncode(host.toJson());
      for (final forbidden in [
        '"password"',
        '"private_key"',
        '"token"',
        '"secret"',
        '"passphrase"',
      ]) {
        expect(jsonText, isNot(contains(forbidden)), reason: forbidden);
      }

      final decoded = HostProfile(
        jsonDecode(jsonText) as Map<String, dynamic>,
      );
      expect(
        decoded.parseEndpointsStrict().keys.toList(),
        ['ep_pve', 'ep_rdp', 'ep_rustdesk', 'ep_vnc'],
      );
      expect(decoded.endpoints, host.endpoints);
      expect(
        decoded.endpoints['ep_vnc']!.effectiveRemoteBindHost,
        '127.0.0.1',
      );
      expect(
        decoded.endpoints['ep_rdp']!.effectiveRemoteBindHost,
        isNull,
      );
    });

    test('严格拒绝非法 EndpointId、路径穿越、越界端口与未知字段', () {
      for (final badId in [
        '',
        'ep_',
        'rdp',
        'ep_RDP',
        'ep_rdp-1',
        'ep_123456789012345678901234567890123',
      ]) {
        expect(() => requireValidEndpointId(badId), throwsFormatException);
      }

      // 非 via_self_ssh 却带 remote_bind_host
      expect(
        () => HostEndpoint(
          label: 'RDP',
          tunnel: DesktopTunnelMode.inheritRoute,
          remoteBindHost: '127.0.0.1',
          protocol: EndpointProtocolConfig.rdp(),
        ),
        throwsFormatException,
      );

      // Proxmox node 含路径分隔符 `/`
      expect(
        () => EndpointProtocolConfig.proxmoxVnc(
          node: 'pve/../etc',
          guestKind: ProxmoxGuestKind.lxc,
          vmid: 100,
        ),
        throwsFormatException,
      );

      // RustDesk 既无 peerId 又无 directPort，或 peerId 混入链接密码参数
      expect(() => EndpointProtocolConfig.rustdesk(), throwsFormatException);
      expect(
        () => EndpointProtocolConfig.rustdesk(
          peerId: 'rustdesk://connect/123?password=abc',
        ),
        throwsFormatException,
      );

      // JSON 中混入未知字段（如 password）严格拒绝
      expect(
        () => HostEndpoint.fromJson({
          'label': 'RDP',
          'tunnel': 'inherit_route',
          'credential': 'prompt',
          'resolution': {'mode': 'dynamic_fit'},
          'protocol': {
            'kind': 'rdp',
            'port': 3389,
            'password': 'leaked',
          },
        }),
        throwsFormatException,
      );
    });

    test('无损兼容未来版本的未知协议变体，编辑其他端点时不丢失未知条目', () {
      final host = HostProfile({
        'id': 'h1',
        'label': 'future-host',
        'hostname': '10.0.0.1',
        'username': 'root',
        'port': 22,
        hostEndpointsKey: {
          'ep_future_spice': {
            'label': 'SPICE Desktop',
            'tunnel': 'inherit_route',
            'credential': 'inherit_host',
            'resolution': {'mode': 'dynamic_fit'},
            'protocol': {'kind': 'spice', 'port': 5930},
          },
          'ep_rdp': {
            'label': 'RDP',
            'tunnel': 'inherit_route',
            'credential': 'inherit_host',
            'resolution': {'mode': 'dynamic_fit'},
            'protocol': {'kind': 'rdp', 'port': 3389},
          },
        },
      });

      // 普通列表读取不崩溃，返回已知端点；严格校验能报出未知 kind
      expect(host.endpoints.keys, ['ep_rdp']);
      expect(host.parseEndpointsStrict, throwsFormatException);

      // 新增或移除已知端点时，未知端点原样保留在 data[shunEndpoints] 中
      final updated = host.upsertEndpoint(
        'ep_vnc',
        HostEndpoint(
          label: 'VNC',
          protocol: EndpointProtocolConfig.vnc(port: 5900),
        ),
      );
      final rawMap = updated.data[hostEndpointsKey] as Map;
      expect(
        rawMap.keys.toList(),
        ['ep_future_spice', 'ep_rdp', 'ep_vnc'],
      );

      final cleaned = updated
          .removeEndpoint('ep_rdp')
          .removeEndpoint('ep_vnc')
          .removeEndpoint('ep_future_spice');
      expect(cleaned.data.containsKey(hostEndpointsKey), isFalse);
    });
  });
}
