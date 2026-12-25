// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 xwfe

import 'dart:convert';
import 'dart:typed_data';

import 'package:plugin_api/plugin_api.dart';
import 'package:test/test.dart';

Map<String, Object?> _surfaceManifest({int apiMinor = 1}) => {
  'schemaVersion': 1,
  'pluginId': 'example.surface_rdp',
  'displayName': 'Surface RDP Provider',
  'version': '0.1.0',
  'apiMajor': 1,
  'apiMinor': apiMinor,
  'deployment': 'android-service',
  'capabilities': ['remote-desktop-surface'],
  'supportedRoutes': ['host-tunnel'],
  'platforms': ['android'],
  'permissions': ['own-session-ephemeral-secret', 'own-session-input-output'],
  'packageName': 'example.desktop.surface',
  'serviceClass': 'example.desktop.surface.SurfaceProviderService',
  'license': 'Apache-2.0',
};

void main() {
  group('plugin_api v1.1 版本门禁与 host-tunnel 路由', () {
    test('宿主版本为 1.1，且 remote-desktop-surface 最低要求 minor 1', () {
      expect(hostApiMajor, 1);
      expect(hostApiMinor, 1);
      expect(Capability.remoteDesktopSurface.sinceMinor, 1);
    });

    test('apiMinor=0 的独立插件声明 remote-desktop-surface 直接拒绝，杜绝旧 Stub 空事务', () {
      expect(
        () => PluginDescriptor.fromMap(_surfaceManifest(apiMinor: 0)),
        throwsA(
          isA<DescriptorException>().having(
            (e) => e.message,
            'message',
            contains('apiMinor >= 1'),
          ),
        ),
      );
    });

    test('apiMinor=1 的内嵌画面插件解析通过，且 AuthorCheck 无多余告警', () {
      final check = AuthorCheck.run(
        jsonEncode(_surfaceManifest(apiMinor: 1)),
        packageName: 'example.desktop.surface',
        serviceClass: 'example.desktop.surface.SurfaceProviderService',
      );
      expect(check.ok, isTrue);
      expect(check.errors, isEmpty);
      expect(check.warnings, isEmpty);
    });

    test('external-app 不能声明 remote-desktop-surface 或 host-tunnel', () {
      final externalSurface = _surfaceManifest()
        ..['deployment'] = 'external-app'
        ..['supportedRoutes'] = ['provider-managed']
        ..remove('packageName')
        ..remove('serviceClass');
      expect(
        () => PluginDescriptor.fromMap(externalSurface),
        throwsA(isA<DescriptorException>()),
      );

      final externalHostTunnel = _surfaceManifest()
        ..['deployment'] = 'external-app'
        ..['capabilities'] = ['remote-desktop-external']
        ..['supportedRoutes'] = ['host-tunnel']
        ..remove('packageName')
        ..remove('serviceClass');
      expect(
        () => PluginDescriptor.fromMap(externalHostTunnel),
        throwsA(isA<DescriptorException>()),
      );
    });

    test('声明了 host-tunnel 的插件在 hostTunneledStream 下放行全部四种宿主路由', () {
      final surface = PluginDescriptor.fromMap(_surfaceManifest());
      for (final route in RequestedRoute.values) {
        expect(
          checkRoute(surface, TransportKind.hostTunneledStream, route),
          isA<RouteAllowed>(),
          reason: '$route',
        );
      }

      final withoutTunnel = PluginDescriptor.fromMap(
        _surfaceManifest()..['supportedRoutes'] = ['system-default'],
      );
      expect(
        checkRoute(
          withoutTunnel,
          TransportKind.hostTunneledStream,
          RequestedRoute.proxyJump,
        ),
        isA<RouteUnsupported>(),
      );
    });
  });

  group('DesktopSurfaceOpenSpec 与二进制控制帧编解码', () {
    test('ephemeralSecret 支持原地擦除且绝不出现在 toString()', () {
      final secret = Uint8List.fromList(utf8.encode('TopSecretTicket!'));
      final spec = DesktopSurfaceOpenSpec(
        protocol: DesktopProtocolKind.rdp,
        initialWidthPx: 1920,
        initialHeightPx: 1080,
        densityDpi: 320,
        username: 'Administrator',
        domain: 'CORP',
        ephemeralSecret: secret,
      );
      expect(spec.toString(), isNot(contains('TopSecretTicket!')));
      expect(spec.toString(), contains('<redacted>'));

      spec.wipeSecret();
      expect(secret.every((b) => b == 0), isTrue);
    });

    test('非法尺寸、DPI 或带控制字符的用户名被拒绝', () {
      expect(
        () => DesktopSurfaceOpenSpec(
          protocol: DesktopProtocolKind.vnc,
          initialWidthPx: 0,
          initialHeightPx: 1080,
          densityDpi: 160,
        ),
        throwsArgumentError,
      );
      expect(
        () => DesktopSurfaceOpenSpec(
          protocol: DesktopProtocolKind.vnc,
          initialWidthPx: 1280,
          initialHeightPx: 720,
          densityDpi: 20,
        ),
        throwsArgumentError,
      );
      expect(
        () => DesktopSurfaceOpenSpec(
          protocol: DesktopProtocolKind.rdp,
          initialWidthPx: 1280,
          initialHeightPx: 720,
          densityDpi: 160,
          username: 'admin\nroot',
        ),
        throwsArgumentError,
      );
    });

    test('控制帧支持粘包与半包流式解码，并对未知帧类型立即报错', () {
      final f1 = DesktopControlFrame(
        type: DesktopControlFrameType.keyScancode,
        flags: 1,
        payload: Uint8List.fromList([0x1d, 0x00, 0x01, 0x00]),
      );
      final textBytes = Uint8List.fromList(utf8.encode('中文输入测试'));
      final f2 = DesktopControlFrame(
        type: DesktopControlFrameType.imeUnicodeCommit,
        payload: textBytes,
      );
      final combined = Uint8List.fromList([...f1.encode(), ...f2.encode()]);

      final decoder = DesktopControlFrameDecoder();
      // 先喂前 3 个字节（帧头未满）
      expect(decoder.addChunk(combined.sublist(0, 3)), isEmpty);
      expect(decoder.bufferedBytes, 3);
      // 再喂到第二帧一半
      final firstBatch = decoder.addChunk(combined.sublist(3, 12));
      expect(firstBatch, hasLength(1));
      expect(firstBatch.single.type, DesktopControlFrameType.keyScancode);
      expect(firstBatch.single.flags, 1);
      expect(firstBatch.single.payload, [0x1d, 0x00, 0x01, 0x00]);
      // 喂完剩余字节
      final secondBatch = decoder.addChunk(combined.sublist(12));
      expect(secondBatch, hasLength(1));
      expect(secondBatch.single.type, DesktopControlFrameType.imeUnicodeCommit);
      expect(utf8.decode(secondBatch.single.payload), '中文输入测试');
      expect(decoder.bufferedBytes, 0);

      // 未知帧类型 0x7f 立即抛 FormatException
      expect(
        () => decoder.addChunk(Uint8List.fromList([0x7f, 0x00, 0x00, 0x00])),
        throwsFormatException,
      );
    });
  });
}
