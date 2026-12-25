// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_api/plugin_api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/plugins/plugin_discovery.dart';
import 'package:shun/application/plugins/plugin_registry.dart';
import 'package:shun/domain/desktop/desktop_input_encoder.dart';
import 'package:shun/domain/plugins/builtin_plugins.dart';
import 'package:shun/domain/plugins/official_plugins.dart';
import 'package:shun/infrastructure/desktop/android_aidl_desktop_engine.dart';
import 'package:shun/infrastructure/desktop/builtin_rust_desktop_engine.dart';
import 'package:shun/infrastructure/plugins/android_plugin_bridge.dart';
import 'package:shun/infrastructure/plugins/plugin_approval_store.dart';
import 'package:shun/infrastructure/plugins/rustdesk_external.dart';
import 'package:shun/infrastructure/transport/posix_socketpair.dart';

class _TestableAndroidPluginBridge extends AndroidPluginBridge {
  _TestableAndroidPluginBridge({required super.channel});

  @override
  bool get supported => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. AndroidAidlDesktopEngine (IShunProvider v1.1 + socketpair FD)', () {
    const pluginChannel = MethodChannel('top.xdwa.shun/plugins');
    const companionPkg = 'example.shun.fixture.surface';
    const companionSvc =
        'example.shun.fixture.surface.SurfaceCompanionProviderService';
    const certSha256 =
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

    String buildDescriptorJson({
      int apiMinor = 1,
      List<String> capabilities = const ['remote-desktop-surface'],
      List<String> permissions = const [
        'own-session-input-output',
        'own-session-ephemeral-secret',
      ],
      List<String> routeSupport = const ['host-tunnel'],
    }) =>
        jsonEncode({
          'schemaVersion': 1,
          'pluginId': AndroidAidlDesktopEngine.rustDeskSurfacePluginId,
          'displayName': 'Shun RustDesk Surface Companion',
          'version': '0.1.0',
          'apiMajor': 1,
          'apiMinor': apiMinor,
          'deployment': 'android-service',
          'packageName': companionPkg,
          'serviceClass': companionSvc,
          'license': 'AGPL-3.0-only',
          'sourceUrl': 'https://example.invalid/shun-rustdesk-surface',
          'capabilities': capabilities,
          'supportedRoutes': routeSupport,
          'platforms': ['android'],
          'permissions': permissions,
        });

    Future<
        ({
          AndroidAidlDesktopEngine engine,
          PluginRegistry registry,
          List<MethodCall> calls,
          Uint8List? Function() lastWriteBytes,
        })> buildHarness({
      int apiMinor = 1,
      List<String> descriptorPerms = const [
        'own-session-input-output',
        'own-session-ephemeral-secret',
      ],
      Set<Permission> approvedPerms = const {
        Permission.ownSessionInputOutput,
        Permission.ownSessionEphemeralSecret,
      },
      List<String> routeSupport = const ['host-tunnel'],
    }) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final store = PluginApprovalStore(prefs);
      await store.save(
        ApprovedBinding(
          pluginId: AndroidAidlDesktopEngine.rustDeskSurfacePluginId,
          packageName: companionPkg,
          signingDigest: certSha256,
          capabilities: const {Capability.remoteDesktopSurface},
          permissions: approvedPerms,
        ),
      );

      final descriptorJson = buildDescriptorJson(
        apiMinor: apiMinor,
        permissions: descriptorPerms,
        routeSupport: routeSupport,
      );

      final calls = <MethodCall>[];
      Uint8List? writtenBytes;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pluginChannel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'discover':
            return <Object?>[
              <String, Object?>{
                'package': companionPkg,
                'serviceClass': companionSvc,
                'descriptor': descriptorJson,
                'versionName': '0.1.0',
                'versionCode': 1,
                'signers': [
                  <String, Object?>{
                    'sha256': certSha256,
                    'androidDebug': false,
                  },
                ],
              },
            ];
          case 'connect':
            return <String, Object?>{'descriptor': descriptorJson};
          case 'ping':
            final m = Map<Object?, Object?>.from(call.arguments as Map);
            return m['nonce'];
          case 'openSurfaceSession':
            return <String, Object?>{'textureId': 91};
          case 'writeSession':
            final m = Map<Object?, Object?>.from(call.arguments as Map);
            writtenBytes = m['bytes'] as Uint8List?;
            return null;
          case 'resizeSurfaceSession':
          case 'ackSession':
            return null;
          case 'closeSurfaceSession':
            final m = Map<Object?, Object?>.from(call.arguments as Map);
            scheduleMicrotask(() {
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                  .handlePlatformMessage(
                pluginChannel.name,
                const StandardMethodCodec().encodeMethodCall(
                  MethodCall('event', <String, Object?>{
                    'type': 'sessionEvent',
                    'package': companionPkg,
                    'handle': m['handle'],
                    'generation': m['generation'],
                    'sequence': 99,
                    'state': 'closed',
                  }),
                ),
                (_) {},
              );
            });
            return true;
          default:
            return null;
        }
      });

      final bridge = _TestableAndroidPluginBridge(channel: pluginChannel);
      final registry = PluginRegistry(
        policy: AdmissionPolicy(
          builtinIds: BuiltinPlugins.ids,
          reservedOfficialIds: OfficialPlugins.reserved,
          allowDebugSigners: false,
        ),
      );
      final discovery = PluginDiscovery(bridge, store, registry);
      final engine = AndroidAidlDesktopEngine(
        bridge: bridge,
        registry: registry,
        loadDiscovery: () async => discovery,
      );
      return (
        engine: engine,
        registry: registry,
        calls: calls,
        lastWriteBytes: () => writtenBytes,
      );
    }

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pluginChannel, null);
    });

    test(
      'openSurfaceSession 校验 v1.1 权限、立即清零临时口令、建立 Texture(textureId: 91) 并双向收发二进制控制帧',
      () async {
        final harness = await buildHarness();
        final pair = await PosixDetachedFdClient.createDetachedPair();
        addTearDown(pair.hostClient.close);

        final secret = Uint8List.fromList(utf8.encode('CompanionSecret!99'));
        final spec = DesktopSurfaceOpenSpec(
          protocol: DesktopProtocolKind.rustdeskDirect,
          initialWidthPx: 1280,
          initialHeightPx: 720,
          densityDpi: 240,
          username: 'ops',
          ephemeralSecret: secret,
          clipboardEnabled: true,
        );

        final handle = await harness.engine.open(
          sessionHandle: 'aidl-rd-1',
          generation: 1,
          spec: spec,
          tunnel: SocketPairFdEndpoint(pair.peerFd),
        );
        PosixDetachedFdClient.closeRawFd(pair.peerFd);

        // 1. 临时口令必须在 open 返回瞬间已在 Dart 堆上全零擦除
        expect(secret.every((b) => b == 0), isTrue);
        expect(handle.flutterTextureId, 91);

        final openCall = harness.calls.singleWhere(
          (c) => c.method == 'openSurfaceSession',
        );
        final openArgs = Map<Object?, Object?>.from(openCall.arguments as Map);
        expect(openArgs['widthPx'], 1280);
        expect(openArgs['heightPx'], 720);
        expect(openArgs['densityDpi'], 240);
        expect(openArgs['tunnelFd'], pair.peerFd);

        // 2. Host -> Plugin 控制流编码校验
        final keyFrame = DesktopControlFrame(
          type: DesktopControlFrameType.keyScancode,
          payload: Uint8List.fromList([0x1d, 0x00, 0x01, 0x00]),
        );
        harness.engine.sendControlFrame(
          sessionHandle: 'aidl-rd-1',
          generation: 1,
          frame: keyFrame,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(harness.lastWriteBytes(), isNotNull);
        expect(harness.lastWriteBytes(), equals(keyFrame.encode()));

        // 3. Plugin -> Host 控制流解码校验（8 字节 u16x4 RemoteGeometryChanged 帧）
        final received = <DesktopControlFrame>[];
        final sub = handle.incomingFrames.listen(received.add);
        addTearDown(sub.cancel);

        final geoPayload = ByteData(8)
          ..setUint16(0, 1920, Endian.little)
          ..setUint16(2, 1080, Endian.little)
          ..setUint16(4, 1, Endian.little)
          ..setUint16(6, 0, Endian.little);
        final wireGeo = DesktopControlFrame(
          type: DesktopControlFrameType.remoteGeometryChanged,
          payload: geoPayload.buffer.asUint8List(),
        ).encode();

        await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
          pluginChannel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('sessionData', <String, Object?>{
              'package': companionPkg,
              'handle': 'aidl-rd-1',
              'generation': 1,
              'bytes': wireGeo,
            }),
          ),
          (_) {},
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(received, hasLength(1));
        final decodedGeo = DecodedRemoteGeometry.fromFrame(received.single);
        expect((decodedGeo.width, decodedGeo.height), (1920, 1080));

        // 4. 动态缩放与主动关闭
        await harness.engine.resize(
          sessionHandle: 'aidl-rd-1',
          generation: 1,
          widthPx: 1920,
          heightPx: 1080,
          densityDpi: 320,
        );
        expect(
          harness.calls.any((c) => c.method == 'resizeSurfaceSession'),
          isTrue,
        );

        await harness.engine.close(sessionHandle: 'aidl-rd-1', generation: 1);
        expect(
          harness.calls.any((c) => c.method == 'closeSurfaceSession'),
          isTrue,
        );
        expect(harness.engine.isSessionActive('aidl-rd-1'), isFalse);
      },
    );

    test(
      '伴生插件未获批 own-session-ephemeral-secret 或 apiMinor < 1 时严格 Fail-Closed 且仍立即清零口令',
      () async {
        // 场景 A：apiMinor == 0（v1.0 旧插件不支持 openSurfaceSession）
        final oldHarness = await buildHarness(apiMinor: 0);
        final secretA = Uint8List.fromList(utf8.encode('MustWipeA'));
        await expectLater(
          oldHarness.engine.open(
            sessionHandle: 'old-1',
            generation: 1,
            spec: DesktopSurfaceOpenSpec(
              protocol: DesktopProtocolKind.rustdeskDirect,
              initialWidthPx: 800,
              initialHeightPx: 600,
              densityDpi: 160,
              ephemeralSecret: secretA,
            ),
            tunnel: const SocketPairFdEndpoint(-1),
          ),
          throwsA(isA<PluginUnavailable>()),
        );
        expect(secretA.every((b) => b == 0), isTrue);

        // 场景 B：缺少 Permission.ownSessionEphemeralSecret 时严禁移交口令
        final noSecretHarness = await buildHarness(
          descriptorPerms: const ['own-session-input-output'],
          approvedPerms: const {Permission.ownSessionInputOutput},
        );
        final secretB = Uint8List.fromList(utf8.encode('MustWipeB'));
        await expectLater(
          noSecretHarness.engine.open(
            sessionHandle: 'nosec-1',
            generation: 1,
            spec: DesktopSurfaceOpenSpec(
              protocol: DesktopProtocolKind.rustdeskDirect,
              initialWidthPx: 800,
              initialHeightPx: 600,
              densityDpi: 160,
              ephemeralSecret: secretB,
            ),
            tunnel: const SocketPairFdEndpoint(-1),
          ),
          throwsA(isA<PluginUnavailable>()),
        );
        expect(secretB.every((b) => b == 0), isTrue);
      },
    );
  });

  group('2. 外部单次本地回环 URI 与 RDX02 边界隔离 + AGPL-3.0 许可证物理隔离静态门禁', () {
    test(
      'rustDeskLoopbackConnectUri 仅允许 127.0.0.1:<1..65535>，且与 RDX02 Peer ID 白名单物理正交',
      () {
        final link = rustDeskLoopbackConnectUri(49152);
        expect(link, 'rustdesk://connect/127.0.0.1:49152');
        expect(rustDeskLoopbackUriPattern.hasMatch(link), isTrue);
        // RDX02 原有 Peer ID 白名单照旧拒绝 IP:port，确保普通外部 ID 填写框绝不放开任意直连地址
        expect(rustDeskConnectUri.hasMatch(link), isFalse);

        expect(() => rustDeskLoopbackConnectUri(0), throwsRangeError);
        expect(() => rustDeskLoopbackConnectUri(65536), throwsRangeError);
        for (final bad in [
          'rustdesk://connect/127.0.0.1:0',
          'rustdesk://connect/192.168.1.2:21118',
          'rustdesk://connect/127.0.0.1:21118?password=x',
          'rustdesk://config/127.0.0.1:21118',
        ]) {
          expect(
            rustDeskLoopbackUriPattern.hasMatch(bad),
            isFalse,
            reason: bad,
          );
        }
      },
    );

    test(
      'BuiltinRustDesktopEngine 在进程内严禁运行 rustdeskDirect（AGPL 隔离强门禁）',
      () async {
        final builtin = BuiltinRustDesktopEngine();
        final secret = Uint8List.fromList(utf8.encode('WipeOnReject'));
        await expectLater(
          builtin.open(
            sessionHandle: 'reject-agpl',
            generation: 1,
            spec: DesktopSurfaceOpenSpec(
              protocol: DesktopProtocolKind.rustdeskDirect,
              initialWidthPx: 800,
              initialHeightPx: 600,
              densityDpi: 160,
              ephemeralSecret: secret,
            ),
            tunnel: InMemoryStreamEndpoint(
              inbound: const Stream<Uint8List>.empty(),
              outbound: StreamController<Uint8List>().sink,
            ),
          ),
          throwsUnsupportedError,
        );
        expect(secret.every((b) => b == 0), isTrue);
      },
    );

    test(
      '静态全仓许可证与伴生插件权限审计：主工程 0 AGPL 依赖/0 librustdesk 链接，fixture-surface 0 INTERNET 权限',
      () {
        // 1. pubspec.yaml 与 pubspec.lock 不包含任何 rustdesk / hbb_common / AGPL 依赖包
        final pubspec = io.File('pubspec.yaml').readAsStringSync();
        final pubspecLock = io.File('pubspec.lock').readAsStringSync();
        for (final forbidden in ['librustdesk', 'hbb_common', 'agpl']) {
          expect(
            pubspec.toLowerCase(),
            isNot(contains(forbidden)),
            reason: 'pubspec.yaml must not depend on $forbidden',
          );
          expect(
            pubspecLock.toLowerCase(),
            isNot(contains(forbidden)),
            reason: 'pubspec.lock must not lock $forbidden',
          );
        }

        // 2. 主工程 lib/、android/、ios/、packages/ 零 AGPL SPDX 头与零 librustdesk 动态链接
        final agplSpdx = RegExp(
          r'SPDX-License-Identifier:\s*[^\n]*AGPL',
          caseSensitive: false,
        );
        final forbiddenFfi = RegExp(
          r'librustdesk\.(so|dylib|dll)|System\.loadLibrary\(\s*"rustdesk"',
        );
        for (final root in ['lib', 'android', 'ios', 'packages']) {
          final dir = io.Directory(root);
          if (!dir.existsSync()) continue;
          for (final entity in dir.listSync(recursive: true)) {
            if (entity is! io.File) continue;
            final p = entity.path;
            if (!p.endsWith('.dart') &&
                !p.endsWith('.kt') &&
                !p.endsWith('.java') &&
                !p.endsWith('.swift') &&
                !p.endsWith('.gradle.kts') &&
                !p.endsWith('.xml')) {
              continue;
            }
            final text = entity.readAsStringSync();
            expect(
              agplSpdx.hasMatch(text),
              isFalse,
              reason: 'Main Apache-2.0 repo file $p must not carry AGPL SPDX',
            );
            expect(
              forbiddenFfi.hasMatch(text),
              isFalse,
              reason: 'Main Apache-2.0 repo file $p must not link librustdesk',
            );
          }
        }

        // 3. plugins/fixture-surface 伴生插件参考骨架：Apache-2.0、零 INTERNET 权限、强制 CallerVerifier 与口令清零
        final manifest = io.File(
          'plugins/fixture-surface/src/main/AndroidManifest.xml',
        ).readAsStringSync();
        expect(manifest, isNot(contains('android.permission.INTERNET')));

        final serviceJava = io.File(
          'plugins/fixture-surface/src/main/java/example/shun/fixture/surface/SurfaceCompanionProviderService.java',
        ).readAsStringSync();
        expect(serviceJava, contains('SPDX-License-Identifier: Apache-2.0'));
        expect(serviceJava, contains('verifier.requireTrustedCaller()'));
        expect(
          serviceJava,
          contains('Arrays.fill(ephemeralSecret, (byte) 0)'),
        );
      },
    );
  });
}
