import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_api/plugin_api.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/connection/tunnel_supervisor.dart';
import 'package:shun/application/vault/credential_availability.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/connection/connection_route.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/models/vault.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/transport/posix_socketpair.dart';

import '../fixtures/net/socks5_fixture.dart';
import '../fixtures/net/trap_server.dart';
import '../support/test_terminal.dart';

/// RDESK-2（ADR-16 §2.2.2, §2.2.3, §2.4）：
/// - `InheritRoute` / `ViaSelfSsh` / `Direct` 三种隧道语义
/// - 零本地 `127.0.0.1` 监听端口（`InMemoryStreamEndpoint` 与真实 POSIX `AF_UNIX` `socketpair` FD）
/// - 外部兼容模式 `openOneShotLoopback` 单次接纳即刻关闭 `ServerSocket`
/// - `RTE02` / `RTE04` / `NET03` / `SEC06` fail-closed（0 直连回退包）
/// - `REG02` 无头 SSH 租约（0 PTY、0 shell、0 `startupCommand`）、单飞去重、终端标签复用与逆序回收
/// - 底层链路断开 `< 1s` 进入 `TunnelSessionPhase.interrupted` 且绝不静默自动重拨
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorage =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async => null);
    SharedPreferences.setMockInitialValues({});
  });

  Future<VaultController> openSeededVault({
    List<HostProfile> hosts = const [],
    List<ProxyProfile> proxyProfiles = const [],
    List<SshKeyProfile> keys = const [],
  }) async {
    final controller = VaultController(await VaultRepository.open());
    await controller.ready();
    await controller.replace(
      VaultData.empty().copyWith(
        hosts: hosts,
        proxyProfiles: proxyProfiles,
        keys: keys,
      ),
    );
    return controller;
  }

  HostProfile sshHost({
    required String id,
    required String label,
    required String hostname,
    int port = 22,
    String username = 'ops',
    List<String> jumpIds = const [],
    Map<String, Object?> extra = const {},
  }) =>
      HostProfile({
        'id': id,
        'label': label,
        'hostname': hostname,
        'port': port,
        'username': username,
        'protocol': 'ssh',
        'startupCommand': 'rm -rf /tmp/must-never-run',
        'sshTcpConnectTimeoutSeconds': 1,
        if (jumpIds.isNotEmpty) 'hostChain': {'hostIds': jumpIds},
        ...extra,
      });

  HostEndpoint rdpEndpoint({
    String label = 'Windows 桌面',
    int port = 3389,
    DesktopTunnelMode tunnel = DesktopTunnelMode.inheritRoute,
    String? remoteBindHost,
  }) =>
      HostEndpoint(
        label: label,
        tunnel: tunnel,
        remoteBindHost: remoteBindHost,
        protocol: RdpEndpointConfig(port: port),
      );

  HostEndpoint vncEndpoint({
    String label = 'VNC 控制台',
    int port = 5901,
    DesktopTunnelMode tunnel = DesktopTunnelMode.viaSelfSsh,
    String? remoteBindHost,
  }) =>
      HostEndpoint(
        label: label,
        tunnel: tunnel,
        remoteBindHost: remoteBindHost,
        protocol: VncEndpointConfig(port: port),
      );

  group('1. EndpointRoutePlan 路由规划与 SEC06 凭据可用性门禁', () {
    test('InheritRoute 多跳跳板：SSH 止于末跳 J2，目标机无需支持 SSH', () {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final j2 = sshHost(id: 'j2', label: '跳板二', hostname: '10.0.2.2');
      // 目标机甚至可以不是 SSH 主机（例如无 sshd 的内网设备）。
      final target = HostProfile({
        'id': 'win-target',
        'label': '内网 Win11',
        'hostname': '10.88.0.15',
        'port': 23,
        'username': 'Administrator',
        'protocol': 'telnet',
        'hostChain': {
          'hostIds': ['j1', 'j2'],
        },
      });
      final plan = resolveEndpointRoutePlan(
        target,
        rdpEndpoint(tunnel: DesktopTunnelMode.inheritRoute),
        hosts: [j1, j2, target],
        proxyProfiles: const [],
      );

      expect(plan.mode, DesktopTunnelMode.inheritRoute);
      expect(plan.sshPlan, isNotNull);
      expect(
        plan.sshPlan!.hops.map((h) => h.host.id).toList(),
        ['j1', 'j2'],
        reason: 'InheritRoute 只认证到末跳跳板 J2，绝不把目标机当作 SSH 节点登录',
      );
      expect(plan.dialEndpoint.authority, '10.88.0.15:3389');
    });

    test('InheritRoute 无跳板：沿用目标代理或直连；Direct 强制忽略代理与跳板', () {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final proxy = ProxyProfile({
        'id': 'corp-socks',
        'label': '办公代理',
        'config': {
          'type': 'socks5',
          'host': '127.0.0.1',
          'port': 1080,
          'username': 'alice',
        },
      });
      final proxiedTarget = sshHost(
        id: 't-proxy',
        label: '代理内网桌面',
        hostname: 'rdp.corp.internal',
        extra: {'proxyProfileId': 'corp-socks'},
      );

      final inheritProxyPlan = resolveEndpointRoutePlan(
        proxiedTarget,
        rdpEndpoint(tunnel: DesktopTunnelMode.inheritRoute),
        hosts: [proxiedTarget],
        proxyProfiles: [proxy],
      );
      expect(inheritProxyPlan.sshPlan, isNull);
      expect(inheritProxyPlan.entry, isA<ProxyEntry>());
      expect(
        (inheritProxyPlan.entry as ProxyEntry).endpoint.authority,
        '127.0.0.1:1080',
      );
      expect(inheritProxyPlan.dialEndpoint.authority, 'rdp.corp.internal:3389');

      final chainedAndProxied = sshHost(
        id: 't-direct-override',
        label: '显式直连桌面',
        hostname: '192.168.50.20',
        jumpIds: ['j1'],
        extra: {'proxyProfileId': 'corp-socks'},
      );
      final directPlan = resolveEndpointRoutePlan(
        chainedAndProxied,
        rdpEndpoint(tunnel: DesktopTunnelMode.direct),
        hosts: [j1, chainedAndProxied],
        proxyProfiles: [proxy],
      );
      expect(directPlan.sshPlan, isNull);
      expect(directPlan.entry, isA<DirectEntry>());
      expect(directPlan.dialEndpoint.authority, '192.168.50.20:3389');
    });

    test('ViaSelfSsh：经完整路线登录目标自身 sshd，支持默认 127.0.0.1 与自定义回环绑定地址', () {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final target = sshHost(
        id: 'linux-gui',
        label: '开发工作站',
        hostname: '10.10.0.8',
        jumpIds: ['j1'],
      );

      final defaultBind = resolveEndpointRoutePlan(
        target,
        vncEndpoint(port: 5901),
        hosts: [j1, target],
        proxyProfiles: const [],
      );
      expect(
        defaultBind.sshPlan!.hops.map((h) => h.host.id).toList(),
        ['j1', 'linux-gui'],
      );
      expect(defaultBind.dialEndpoint.authority, '127.0.0.1:5901');

      final customBind = resolveEndpointRoutePlan(
        target,
        vncEndpoint(port: 5902, remoteBindHost: '10.254.0.1'),
        hosts: [j1, target],
        proxyProfiles: const [],
      );
      expect(customBind.dialEndpoint.authority, '10.254.0.1:5902');

      // Mosh 主机同样具备 SSH 引导身份，可切为 SSH 建 ViaSelfSsh 隧道。
      final moshHost = target.copyWith(protocol: HostProtocol.mosh);
      final moshPlan = resolveEndpointRoutePlan(
        moshHost,
        vncEndpoint(port: 5901),
        hosts: [j1, moshHost],
        proxyProfiles: const [],
      );
      expect(moshPlan.sshPlan!.protocol, HostProtocol.ssh);

      // 非 SSH 主机（如 Telnet）选 ViaSelfSsh 必须在拨号前直接拒绝。
      final telnetHost = target.copyWith(protocol: HostProtocol.telnet);
      expect(
        () => resolveEndpointRoutePlan(
          telnetHost,
          vncEndpoint(port: 5901),
          hosts: [j1, telnetHost],
          proxyProfiles: const [],
        ),
        throwsA(isA<RouteConfigException>()),
      );
    });

    test('无直连端口的纯中继 RustDesk 端点与跳板环路均在规划阶段拒绝', () {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final target = sshHost(
        id: 't1',
        label: '目标',
        hostname: '10.0.1.1', // 与 j1:22 地址不同，但测试端口冲突与无端口
        jumpIds: ['j1'],
      );
      final relayOnlyRustDesk = HostEndpoint(
        label: 'RustDesk 中继',
        protocol: RustDeskEndpointConfig(peerId: '987654321'),
      );
      expect(
        () => resolveEndpointRoutePlan(
          target,
          relayOnlyRustDesk,
          hosts: [j1, target],
          proxyProfiles: const [],
        ),
        throwsA(isA<RouteConfigException>()),
      );

      // 跳板端口与目标远控拨号端点完全重合（10.0.1.1:3389）时防环拒绝。
      final sameAuthorityJump =
          sshHost(id: 'j-dup', label: '重名跳板', hostname: '10.0.1.1', port: 3389);
      final dupTarget = sshHost(
        id: 't-dup',
        label: '重合目标',
        hostname: '10.0.1.1',
        jumpIds: ['j-dup'],
      );
      expect(
        () => resolveEndpointRoutePlan(
          dupTarget,
          rdpEndpoint(port: 3389, tunnel: DesktopTunnelMode.inheritRoute),
          hosts: [sameAuthorityJump, dupTarget],
          proxyProfiles: const [],
        ),
        throwsA(isA<RouteConfigException>()),
      );
    });

    test('SEC06：InheritRoute 不因目标机自身 SSH 密码不可读误拦，但严格拦截跳板与代理坏凭据', () {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final proxy = ProxyProfile({
        'id': 'p1',
        'label': '办公代理',
        'config': {
          'type': 'socks5',
          'host': '127.0.0.1',
          'port': 1080,
          'username': 'proxy-user',
        },
      });
      final target = sshHost(
        id: 'win',
        label: '内网桌面',
        hostname: '10.88.0.15',
        jumpIds: ['j1'],
        extra: {'proxyProfileId': 'p1'},
      );
      final vault = VaultData.empty().copyWith(
        hosts: [j1, target],
        proxyProfiles: [proxy],
      );

      // 目标自身的 SSH 登录密码损坏：InheritRoute 不登录目标 sshd，因此放行；ViaSelfSsh 则必须拦截。
      expect(
        unreadableEndpointTunnelCredentialProblem(
          target,
          rdpEndpoint(tunnel: DesktopTunnelMode.inheritRoute),
          vault,
          const {'host.win.password'},
        ),
        isNull,
      );
      expect(
        unreadableEndpointTunnelCredentialProblem(
          target,
          vncEndpoint(tunnel: DesktopTunnelMode.viaSelfSsh),
          vault,
          const {'host.win.password'},
        ),
        contains('内网桌面'),
      );

      // 跳板机密码或目标入口代理密码损坏：InheritRoute 必须在拨号前拦截；Direct 则不受影响。
      expect(
        unreadableEndpointTunnelCredentialProblem(
          target,
          rdpEndpoint(tunnel: DesktopTunnelMode.inheritRoute),
          vault,
          const {'host.j1.password'},
        ),
        contains('跳板一'),
      );
      expect(
        unreadableEndpointTunnelCredentialProblem(
          target,
          rdpEndpoint(tunnel: DesktopTunnelMode.inheritRoute),
          vault,
          const {'proxy.p1.password'},
        ),
        contains('代理口令'),
      );
      expect(
        unreadableEndpointTunnelCredentialProblem(
          target,
          rdpEndpoint(tunnel: DesktopTunnelMode.direct),
          vault,
          const {'host.j1.password', 'proxy.p1.password', 'host.win.password'},
        ),
        isNull,
      );
    });
  });

  group('2. InheritRoute 多跳无头租约、零本地监听端口与 < 1s 断流感知', () {
    late TrapServer targetTrap;
    late RecordingDialer dialer;
    late _ScriptedTunnelSshService sshService;

    setUp(() async {
      targetTrap = await TrapServer.start();
      dialer = RecordingDialer();
      sshService = _ScriptedTunnelSshService(dialer: dialer.call);
    });

    tearDown(() => targetTrap.close());

    test(
        'J1 -> J2 -> 无 sshd 目标：InMemoryStream 与真实 POSIX socketpair 双向收发、'
        '并发单飞复用、0 PTY/0 启动命令、首跳断开 < 1s 进入 interrupted 且 0 自动重拨', () async {
      final j1 = sshHost(id: 'j1', label: '边缘跳板', hostname: '198.51.100.10');
      final j2 = sshHost(id: 'j2', label: '核心跳板', hostname: '10.20.0.2');
      // 目标地址设为本地 TrapServer：若有任何回退直连，targetTrap.accepted 会立刻 > 0。
      final target = HostProfile({
        'id': 'win-box',
        'label': '财务桌面',
        'hostname': targetTrap.host,
        'port': 22,
        'username': 'Administrator',
        'protocol': 'ssh',
        'startupCommand': 'touch /tmp/forbidden',
        'hostChain': {
          'hostIds': ['j1', 'j2'],
        },
      });
      final vault = await openSeededVault(hosts: [j1, j2, target]);
      addTearDown(vault.dispose);

      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
        idleGrace: const Duration(seconds: 15),
      );
      addTearDown(supervisor.dispose);

      // 让单飞握手挂起 30ms，以确定性覆盖两个端点并发加入同一条无头 SSH 握手。
      sshService.handshakeDelay = const Duration(milliseconds: 30);

      final epRdp = rdpEndpoint(
        port: targetTrap.port,
        tunnel: DesktopTunnelMode.inheritRoute,
      );
      final epVnc = vncEndpoint(
        port: targetTrap.port,
        tunnel: DesktopTunnelMode.inheritRoute,
      );

      final opened = await Future.wait([
        supervisor.openInMemoryStream(
          host: target,
          endpoint: epRdp,
          verifyHostKey: (_, __, ___) async => true,
        ),
        supervisor.openSocketPairFd(
          host: target,
          endpoint: epVnc,
          verifyHostKey: (_, __, ___) async => true,
        ),
      ]);
      final memSession =
          opened[0] as ManagedTunnelSession<InMemoryStreamEndpoint>;
      final fdSession = opened[1] as ManagedTunnelSession<SocketPairFdEndpoint>;

      // 1) 单飞去重与 REG02 无头纪律断言：只建立 1 条 J1->J2 链路，0 PTY，0 exec，0 直拨目标。
      expect(sshService.connectHeadlessCalls, 1);
      expect(sshService.createdChains, hasLength(1));
      final chain = sshService.createdChains.single;
      expect(chain.map((c) => c.hopId).toList(), ['j1', 'j2']);
      for (final client in chain) {
        expect(client.shellCalls, 0, reason: 'REG02：无头隧道租约严禁打开 PTY shell');
        expect(client.executeCalls, 0, reason: 'REG02：无头隧道租约严禁执行启动命令');
      }
      expect(
        chain[1].forwardedTargets,
        [
          '${targetTrap.host}:${targetTrap.port}',
          '${targetTrap.host}:${targetTrap.port}',
        ],
        reason: '两个端点的 direct-tcpip 均由末跳 J2 发起',
      );
      expect(targetTrap.accepted, 0, reason: '宿主机自身绝不能直连目标');
      expect(dialer.dials, isEmpty);
      expect(supervisor.stats.headlessLeaseCount, 1);
      expect(supervisor.stats.activeHeadlessConsumers, 2);
      expect(supervisor.stats.activeTunnelSessions, 2);

      // 2) InMemoryStreamEndpoint 双向二进制帧回环校验（保持入站订阅开启，模拟活跃远控画面会话）。
      final memReply = Completer<Uint8List>();
      final memSub = memSession.endpoint.inbound.listen((chunk) {
        if (!memReply.isCompleted) {
          memReply.complete(chunk);
        }
      });
      addTearDown(memSub.cancel);
      final rdpHandshake = Uint8List.fromList([0x03, 0x00, 0x00, 0x13, 0x0e]);
      memSession.endpoint.outbound.add(rdpHandshake);
      expect(
        await memReply.future.timeout(const Duration(seconds: 2)),
        Uint8List.fromList([for (final b in rdpHandshake) b ^ 0x5a]),
      );

      // 3) SocketPairFdEndpoint 真实 OS AF_UNIX socketpair 大包（192 KiB > 128 KiB 信用窗口）双向校验。
      final rawFd = fdSession.adoptDetachedFd();
      expect(rawFd, greaterThanOrEqualTo(0));
      expect(
        fdSession.adoptDetachedFd,
        throwsStateError,
        reason: 'FD 所有权移交后禁止重复提取，防止 double-close',
      );
      final nativeSide = await PosixDetachedFdClient.fromOwnedFd(rawFd);
      addTearDown(nativeSide.close);

      const payloadSize = 192 * 1024;
      final largePayload = Uint8List.fromList(
        List<int>.generate(payloadSize, (i) => (i * 31 + 7) & 0xff),
      );
      final expectedEcho = Uint8List.fromList(
        [for (final b in largePayload) b ^ 0x5a],
      );
      final received = BytesBuilder(copy: false);
      final gotAll = Completer<Uint8List>();
      final sub = nativeSide.stream.listen((chunk) {
        received.add(chunk);
        if (received.length >= payloadSize && !gotAll.isCompleted) {
          gotAll.complete(received.takeBytes());
        }
      });
      addTearDown(sub.cancel);

      await nativeSide.write(largePayload);
      final echoed = await gotAll.future.timeout(const Duration(seconds: 4));
      expect(echoed, expectedEcho);

      // 4) 首跳 J1 突然掉线：两个活动会话均必须在 < 1s 内转入 interrupted，且 0 次静默重拨。
      final watch = Stopwatch()..start();
      final memInterrupted = memSession.phaseChanges.firstWhere(
        (p) => p == TunnelSessionPhase.interrupted,
      );
      final fdInterrupted = fdSession.phaseChanges.firstWhere(
        (p) => p == TunnelSessionPhase.interrupted,
      );

      chain.first.drop(); // 拔掉首跳 J1！

      await Future.wait([memInterrupted, fdInterrupted])
          .timeout(const Duration(milliseconds: 900));
      watch.stop();
      expect(watch.elapsedMilliseconds, lessThan(1000));
      expect(memSession.phase, TunnelSessionPhase.interrupted);
      expect(fdSession.phase, TunnelSessionPhase.interrupted);
      expect(memSession.interruption?.message, contains('未自动重连'));
      expect(sshService.connectHeadlessCalls, 1, reason: '严禁静默自动重拨');
      expect(targetTrap.accepted, 0);
    });
  });

  group('3. InheritRoute 真实 SOCKS5 代理传输与 RTE02 / NET03 / RTE04 Fail-Closed',
      () {
    late TrapServer targetTrap;
    late RecordingDialer dialer;
    late _ScriptedTunnelSshService sshService;

    setUp(() async {
      targetTrap = await TrapServer.start();
      dialer = RecordingDialer();
      sshService = _ScriptedTunnelSshService(dialer: dialer.call);
    });

    tearDown(() => targetTrap.close());

    test('0 跳 + SOCKS5 认证代理：主机名仅由代理解析，InMemoryStream 与 SocketPairFd 双向互通',
        () async {
      final echoServer =
          await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(echoServer.close);
      final upstreamSockets = <Socket>[];
      addTearDown(() async {
        for (final s in upstreamSockets) {
          s.destroy();
        }
      });
      echoServer.listen((socket) {
        upstreamSockets.add(socket);
        socket.listen(
          (data) => socket.add([0x5a, ...data]),
          onDone: socket.destroy,
          onError: (_) => socket.destroy(),
        );
      });

      final proxy = await Socks5Fixture.start(
        username: 'corp-user',
        password: 'corp-secret',
        names: {
          'rdp-only-on-proxy.internal': (
            host: '127.0.0.1',
            port: echoServer.port,
          ),
        },
      );
      addTearDown(proxy.close);

      final host = sshHost(
        id: 'proxied-win',
        label: '代理后桌面',
        hostname: 'rdp-only-on-proxy.internal',
        extra: {
          'proxyConfig': {
            'type': 'socks5',
            'host': proxy.host,
            'port': proxy.port,
            'username': 'corp-user',
            'password': 'corp-secret',
          },
        },
      );
      final vault = await openSeededVault(hosts: [host]);
      addTearDown(vault.dispose);

      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
      );
      addTearDown(supervisor.dispose);

      // InMemoryStream 验证
      final mem = await supervisor.openInMemoryStream(
        host: host,
        endpoint: rdpEndpoint(port: 3389),
        verifyHostKey: (_, __, ___) async => false,
      );
      final firstReply = mem.endpoint.inbound.first;
      mem.endpoint.outbound.add(Uint8List.fromList(utf8.encode('RFB 003.008')));
      expect(
        await firstReply.timeout(const Duration(seconds: 2)),
        Uint8List.fromList([0x5a, ...utf8.encode('RFB 003.008')]),
      );
      await mem.close();

      // SocketPairFd 验证
      final fdTunnel = await supervisor.openSocketPairFd(
        host: host,
        endpoint: rdpEndpoint(port: 3389),
        verifyHostKey: (_, __, ___) async => false,
      );
      final fdClient =
          await PosixDetachedFdClient.fromOwnedFd(fdTunnel.adoptDetachedFd());
      addTearDown(fdClient.close);
      final secondReply = fdClient.stream.first;
      await fdClient.write(utf8.encode('IRONRDP'));
      expect(
        await secondReply.timeout(const Duration(seconds: 2)),
        Uint8List.fromList([0x5a, ...utf8.encode('IRONRDP')]),
      );
      await fdTunnel.close();

      expect(proxy.attempts, hasLength(2));
      expect(proxy.attempts.first.requestedHost, 'rdp-only-on-proxy.internal');
      expect(proxy.attempts.first.requestedPort, 3389);
      expect(
        dialer.dials,
        [
          '${proxy.host}:${proxy.port}',
          '${proxy.host}:${proxy.port}',
        ],
        reason: '全程只拨代理端点，绝不直拨目标域名或本地陷阱端口',
      );
    });

    test('RTE02 / NET03：SOCKS5 代理拒绝认证、强制降级无认证或 CONNECT 失败时 0 直连回退包', () async {
      final faults = <(String, Socks5Fault, String?)>[
        ('拒绝全部认证方式', Socks5Fault.rejectAllMethods, null),
        ('CONNECT 返回错误码', Socks5Fault.connectError, null),
        ('握手中途断开', Socks5Fault.closeAfterGreeting, null),
        ('配置了账号密码但代理企图降级无认证', Socks5Fault.forceNoAuth, 'alice'),
      ];

      for (final (name, fault, user) in faults) {
        dialer.dials.clear();
        final proxy = await Socks5Fixture.start(
          fault: fault,
          username: user,
          password: user == null ? null : 'secret',
        );
        addTearDown(proxy.close);

        final host = sshHost(
          id: 'trap-host-$name',
          label: '陷阱目标',
          hostname: targetTrap.host,
          extra: {
            'proxyConfig': {
              'type': 'socks5',
              'host': proxy.host,
              'port': proxy.port,
              if (user != null) 'username': user,
              if (user != null) 'password': 'secret',
            },
          },
        );
        final vault = await openSeededVault(hosts: [host]);
        final supervisor = TunnelSupervisor(
          sshService: sshService,
          vaultController: vault,
        );

        await expectLater(
          supervisor.openInMemoryStream(
            host: host,
            endpoint: rdpEndpoint(port: targetTrap.port),
            verifyHostKey: (_, __, ___) async => true,
          ),
          throwsA(isA<RouteHopException>()),
          reason: '场景「$name」必须明确抛 RouteHopException',
        );
        expect(targetTrap.accepted, 0, reason: '场景「$name」绝不能回退直连目标');
        expect(dialer.dials, ['${proxy.host}:${proxy.port}']);

        await supervisor.dispose();
        vault.dispose();
      }
    });

    test('RTE04：跳板指纹拒绝、认证失败或 direct-tcpip 被拒时立即失败、释放半成品且 0 直连回退', () async {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final target = sshHost(
        id: 't1',
        label: '内网目标',
        hostname: targetTrap.host,
        jumpIds: ['j1'],
      );
      final vault = await openSeededVault(hosts: [j1, target]);
      addTearDown(vault.dispose);
      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
      );
      addTearDown(supervisor.dispose);

      // 1) 主机指纹未通过校验
      await expectLater(
        supervisor.openInMemoryStream(
          host: target,
          endpoint: rdpEndpoint(port: targetTrap.port),
          verifyHostKey: (_, __, ___) async => false,
        ),
        throwsA(isA<RouteHopException>()),
      );
      expect(targetTrap.accepted, 0);
      expect(supervisor.stats.headlessLeaseCount, 0);

      // 2) 跳板已登录但拒绝 direct-tcpip 转发（SSHChannelOpenError）
      sshService.forwardError =
          SSHChannelOpenError(1, 'administratively prohibited');
      await expectLater(
        supervisor.openInMemoryStream(
          host: target,
          endpoint: rdpEndpoint(port: targetTrap.port),
          verifyHostKey: (_, __, ___) async => true,
        ),
        throwsA(
          isA<RouteHopException>().having(
            (e) => e.message,
            'message',
            allOf(contains('跳板一'), contains('拒绝打开转发通道')),
          ),
        ),
      );
      expect(targetTrap.accepted, 0);
      expect(
        supervisor.stats.activeHeadlessConsumers,
        0,
        reason: 'forwardLocal 失败时必须立即归还租约消费者计数',
      );
    });
  });

  group('4. 活跃终端 SSH 标签复用（ViaSelfSsh 全匹配 & InheritRoute 前缀匹配）与逆序回收', () {
    late RecordingDialer dialer;
    late _ScriptedTunnelSshService sshService;

    setUp(() {
      dialer = RecordingDialer();
      sshService = _ScriptedTunnelSshService(dialer: dialer.call);
    });

    test('ViaSelfSsh 复用已打开终端标签：0 额外握手，关闭隧道不断终端，终端断开 < 1s 中断隧道', () async {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final target = sshHost(
        id: 'dev-box',
        label: '开发机',
        hostname: '10.0.2.9',
        jumpIds: ['j1'],
      );
      final vault = await openSeededVault(hosts: [j1, target]);
      addTearDown(vault.dispose);

      final route = resolveRoutePlan(
        target,
        hosts: [j1, target],
        proxyProfiles: const [],
      );
      final tabJ1 = _FakeSshClient('j1');
      final tabTarget = _FakeSshClient('dev-box');
      final tab = ActiveTerminalSession(
        id: 'tab-1',
        host: target,
        terminal: newTestTerminal(),
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
        sshClients: [tabJ1, tabTarget],
        routePlan: route,
      );
      addTearDown(tab.abort);

      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
        activeSessions: () => [tab],
      );
      addTearDown(supervisor.dispose);

      // 第一次：打开隧道并主动关闭 -> 终端标签必须保持完好在线。
      final s1 = await supervisor.openInMemoryStream(
        host: target,
        endpoint: vncEndpoint(port: 5901, tunnel: DesktopTunnelMode.viaSelfSsh),
        verifyHostKey: (_, __, ___) async => true,
      );
      expect(s1.reusedExistingSession, isTrue);
      expect(sshService.connectHeadlessCalls, 0, reason: '直接复用活跃终端标签，零新握手');
      expect(tabTarget.forwardedTargets, ['127.0.0.1:5901']);

      await s1.close();
      expect(s1.phase, TunnelSessionPhase.closed);
      expect(tab.connected, isTrue, reason: '关闭远控隧道绝不能把借用的终端标签一起关掉');
      expect(tabTarget.isClosed, isFalse);

      // 第二次：打开隧道后关闭终端标签 -> 隧道在 < 1s 内进入 interrupted。
      final s2 = await supervisor.openInMemoryStream(
        host: target,
        endpoint: vncEndpoint(
          port: 5902,
          remoteBindHost: '127.0.0.2',
          tunnel: DesktopTunnelMode.viaSelfSsh,
        ),
        verifyHostKey: (_, __, ___) async => true,
      );
      expect(s2.reusedExistingSession, isTrue);
      expect(tabTarget.forwardedTargets.last, '127.0.0.2:5902');

      final interrupted = s2.phaseChanges.firstWhere(
        (p) => p == TunnelSessionPhase.interrupted,
      );
      await tab.close();
      await interrupted.timeout(const Duration(milliseconds: 900));
      expect(s2.phase, TunnelSessionPhase.interrupted);
      expect(sshService.connectHeadlessCalls, 0);
    });

    test('InheritRoute 前缀跳板复用：借用连往 linux-app 的终端标签的前两跳 J1->J2 转发到 win-box:3389',
        () async {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final j2 = sshHost(id: 'j2', label: '跳板二', hostname: '10.0.2.2');
      final linuxApp = sshHost(
        id: 'linux-app',
        label: '应用机',
        hostname: '10.88.0.10',
        jumpIds: ['j1', 'j2'],
      );
      final winBox = HostProfile({
        'id': 'win-box',
        'label': '同网段 Windows',
        'hostname': '10.88.0.99',
        'port': 23,
        'username': 'Administrator',
        'protocol': 'telnet',
        'hostChain': {
          'hostIds': ['j1', 'j2'],
        },
      });
      final vault = await openSeededVault(hosts: [j1, j2, linuxApp, winBox]);
      addTearDown(vault.dispose);

      final linuxRoute = resolveRoutePlan(
        linuxApp,
        hosts: [j1, j2, linuxApp],
        proxyProfiles: const [],
      );
      final cJ1 = _FakeSshClient('j1');
      final cJ2 = _FakeSshClient('j2');
      final cLinux = _FakeSshClient('linux-app');
      final tab = ActiveTerminalSession(
        id: 'tab-linux',
        host: linuxApp,
        terminal: newTestTerminal(),
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
        sshClients: [cJ1, cJ2, cLinux],
        routePlan: linuxRoute,
      );
      addTearDown(tab.abort);

      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
        activeSessions: () => [tab],
      );
      addTearDown(supervisor.dispose);

      final tunnel = await supervisor.openInMemoryStream(
        host: winBox,
        endpoint:
            rdpEndpoint(port: 3389, tunnel: DesktopTunnelMode.inheritRoute),
        verifyHostKey: (_, __, ___) async => true,
      );
      expect(tunnel.reusedExistingSession, isTrue);
      expect(sshService.connectHeadlessCalls, 0);
      expect(cJ2.forwardedTargets, ['10.88.0.99:3389']);
      expect(cLinux.forwardedTargets, isEmpty);

      // 主动关隧道不影响 linuxApp 终端会话。
      await tunnel.close();
      expect(tab.connected, isTrue);
      expect(cJ2.isClosed, isFalse);

      // 再次借用并模拟第二跳 J2 掉线 -> < 1s 内转入 interrupted。
      final tunnel2 = await supervisor.openInMemoryStream(
        host: winBox,
        endpoint:
            rdpEndpoint(port: 3389, tunnel: DesktopTunnelMode.inheritRoute),
        verifyHostKey: (_, __, ___) async => true,
      );
      final interrupted = tunnel2.phaseChanges.firstWhere(
        (p) => p == TunnelSessionPhase.interrupted,
      );
      cJ2.drop();
      await interrupted.timeout(const Duration(milliseconds: 900));
      expect(tunnel2.phase, TunnelSessionPhase.interrupted);
    });

    test('无头租约 idleGrace 温热复用与超时逆序（J2 -> J1）自动回收', () async {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final j2 = sshHost(id: 'j2', label: '跳板二', hostname: '10.0.2.2');
      final target = sshHost(
        id: 'win-target',
        label: '目标桌面',
        hostname: '10.88.0.50',
        jumpIds: ['j1', 'j2'],
      );
      final vault = await openSeededVault(hosts: [j1, j2, target]);
      addTearDown(vault.dispose);

      final closeLog = <String>[];
      sshService.closeLog = closeLog;

      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
        idleGrace: const Duration(milliseconds: 120),
      );
      addTearDown(supervisor.dispose);

      final first = await supervisor.openInMemoryStream(
        host: target,
        endpoint: rdpEndpoint(tunnel: DesktopTunnelMode.inheritRoute),
        verifyHostKey: (_, __, ___) async => true,
      );
      expect(first.reusedExistingSession, isFalse);
      expect(sshService.connectHeadlessCalls, 1);

      await first.close();
      expect(supervisor.stats.idleHeadlessLeases, 1);
      expect(closeLog, isEmpty, reason: '宽限期内保持温热，供重绘或切分辨率秒开');

      await Future<void>.delayed(const Duration(milliseconds: 35));
      final second = await supervisor.openInMemoryStream(
        host: target,
        endpoint: rdpEndpoint(tunnel: DesktopTunnelMode.inheritRoute),
        verifyHostKey: (_, __, ___) async => true,
      );
      expect(second.reusedExistingSession, isTrue);
      expect(sshService.connectHeadlessCalls, 1);

      await second.close();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(supervisor.stats.headlessLeaseCount, 0);
      expect(
        closeLog,
        ['j2', 'j1'],
        reason: '无头多跳链路回收必须严格按末跳到首跳逆序关闭',
      );
    });
  });

  group('5. openOneShotLoopback 一次性单连接回环严格关闭纪律（ADR-16 §2.2.3）', () {
    late RecordingDialer dialer;
    late _ScriptedTunnelSshService sshService;

    setUp(() {
      dialer = RecordingDialer();
      sshService = _ScriptedTunnelSshService(dialer: dialer.call);
    });

    test('首个客户端连入后立即关闭 ServerSocket：首连接正常收发，第二连接当场被内核拒绝', () async {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final target = sshHost(
        id: 'ext-rdp',
        label: '外部客户端桌面',
        hostname: '10.88.0.77',
        jumpIds: ['j1'],
      );
      final vault = await openSeededVault(hosts: [j1, target]);
      addTearDown(vault.dispose);

      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
      );
      addTearDown(supervisor.dispose);

      final oneShot = await supervisor.openOneShotLoopback(
        host: target,
        endpoint:
            rdpEndpoint(port: 3389, tunnel: DesktopTunnelMode.inheritRoute),
        verifyHostKey: (_, __, ___) async => true,
      );
      addTearDown(oneShot.close);
      expect(oneShot.port, greaterThan(0));

      final firstClient = await Socket.connect('127.0.0.1', oneShot.port);
      addTearDown(firstClient.destroy);
      await oneShot.accepted.timeout(const Duration(seconds: 2));

      // 等 _closeListener 异步完成，确认监听端口已被彻底关闭。
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(oneShot.isListenerClosed, isTrue);

      // 首连接仍在正常收发的同时，第二个连接企图抢连同一本地端口必须被直接拒绝！
      await expectLater(
        Socket.connect(
          '127.0.0.1',
          oneShot.port,
          timeout: const Duration(milliseconds: 500),
        ),
        throwsA(isA<SocketException>()),
      );

      final replyFuture = firstClient.first;
      final sent = utf8.encode('hello-oneshot');
      firstClient.add(sent);
      expect(
        await replyFuture.timeout(const Duration(seconds: 2)),
        Uint8List.fromList([for (final b in sent) b ^ 0x5a]),
      );
    });

    test('超时无人连入时自动销毁监听端口并进入 interrupted', () async {
      final j1 = sshHost(id: 'j1', label: '跳板一', hostname: '10.0.1.1');
      final target = sshHost(
        id: 'ext-timeout',
        label: '超时外部桌面',
        hostname: '10.88.0.78',
        jumpIds: ['j1'],
      );
      final vault = await openSeededVault(hosts: [j1, target]);
      addTearDown(vault.dispose);

      final supervisor = TunnelSupervisor(
        sshService: sshService,
        vaultController: vault,
      );
      addTearDown(supervisor.dispose);

      final oneShot = await supervisor.openOneShotLoopback(
        host: target,
        endpoint:
            rdpEndpoint(port: 3389, tunnel: DesktopTunnelMode.inheritRoute),
        verifyHostKey: (_, __, ___) async => true,
        acceptTimeout: const Duration(milliseconds: 80),
      );
      final port = oneShot.port;

      await oneShot.done.timeout(const Duration(seconds: 2));
      expect(oneShot.isListenerClosed, isTrue);
      expect(oneShot.phase, TunnelSessionPhase.interrupted);
      expect(oneShot.interruption?.message, contains('超时'));

      await expectLater(
        Socket.connect(
          '127.0.0.1',
          port,
          timeout: const Duration(milliseconds: 500),
        ),
        throwsA(isA<SocketException>()),
      );
    });
  });
}

/// 继承真实 [SshService]（保留完整的 [openRawEndpointStream]、[proxyHandshake] 与拨号器硬超时），
/// 仅将 [connectHeadless] 脚本化为可控多跳 [_FakeSshClient] 链，以便在零外部 `sshd` 依赖下精确验证：
/// - 每一跳主机指纹校验、单飞并发、0 PTY / 0 `execute`
/// - 任意中间跳（如 `J1` 或 `J2`）瞬时断线传播与逆序销毁顺序
class _ScriptedTunnelSshService extends SshService {
  _ScriptedTunnelSshService({super.dialer});

  Duration handshakeDelay = Duration.zero;
  Object? forwardError;
  List<String>? closeLog;
  int connectHeadlessCalls = 0;
  final createdChains = <List<_FakeSshClient>>[];

  @override
  Future<List<SSHClient>> connectHeadless({
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    ConnectionAttempt? attempt,
  }) async {
    final pending = attempt ?? ConnectionAttempt();
    pending.throwIfCancelled();
    if (routePlan.protocol != HostProtocol.ssh || routePlan.secretsForgotten) {
      throw const FormatException('远控隧道需要有效的 SSH 路线');
    }
    connectHeadlessCalls++;
    if (handshakeDelay > Duration.zero) {
      await pending.waitFor<void>(Future<void>.delayed(handshakeDelay));
    }

    final built = <_FakeSshClient>[];
    try {
      for (var i = 0; i < routePlan.hops.length; i++) {
        pending.throwIfCancelled();
        final hop = routePlan.hops[i];
        final accepted = await verifyHostKey(
          hop.host,
          'ssh-ed25519',
          'SHA256:fake-${hop.host.id}',
        );
        if (!accepted) {
          final who = i == routePlan.jumps.length
              ? '目标“${hop.host.label}”'
              : '跳板机“${hop.host.label}”';
          throw RouteHopException(
            i,
            '$who（${hop.endpoint.authority}）SSH 握手或登录失败：'
            '主机指纹没有通过校验，已在发送任何登录信息之前断开',
            SSHHostkeyError('host key rejected'),
            relayed: i > 0 || routePlan.entry is ProxyEntry,
          );
        }
        built.add(
          _FakeSshClient(
            hop.host.id,
            onForwardError: () => forwardError,
            closeLog: closeLog,
          ),
        );
      }
      createdChains.add(built);
      return built;
    } catch (_) {
      for (final c in built.reversed) {
        unawaited(c.close());
      }
      rethrow;
    }
  }
}

class _FakeSshClient implements SSHClient {
  _FakeSshClient(
    this.hopId, {
    Object? Function()? onForwardError,
    List<String>? closeLog,
  })  : _onForwardError = onForwardError,
        _closeLog = closeLog;

  final String hopId;
  final Object? Function()? _onForwardError;
  final List<String>? _closeLog;

  final _done = Completer<void>();
  final _channels = <_FakeEchoForwardChannel>[];
  final forwardedTargets = <String>[];
  int shellCalls = 0;
  int executeCalls = 0;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _closeLog?.add(hopId);
    for (final channel in List.of(_channels)) {
      channel.destroy();
    }
    _channels.clear();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  /// 模拟该跳底层 TCP/网线瞬时中断。
  void drop() {
    if (_closed) return;
    _closed = true;
    for (final channel in List.of(_channels)) {
      channel.destroy();
    }
    _channels.clear();
    if (!_done.isCompleted) {
      _done.complete();
    }
  }

  @override
  Future<SSHForwardChannel> forwardLocal(
    String remoteHost,
    int remotePort, {
    String localHost = 'localhost',
    int localPort = 0,
  }) async {
    if (_closed) {
      throw StateError('SSHClient($hopId) already closed');
    }
    final err = _onForwardError?.call();
    if (err != null) {
      throw err;
    }
    forwardedTargets.add('$remoteHost:$remotePort');
    final channel = _FakeEchoForwardChannel();
    _channels.add(channel);
    return channel;
  }

  @override
  Future<SSHSession> shell({
    SSHPtyConfig? pty = const SSHPtyConfig(),
    Map<String, String>? environment,
    SSHX11Config? x11,
  }) {
    shellCalls++;
    throw UnsupportedError('REG02 violation: unexpected shell() on $hopId');
  }

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    Map<String, String>? environment,
    SSHX11Config? x11,
  }) {
    executeCalls++;
    throw UnsupportedError(
      'REG02 violation: unexpected execute($command) on $hopId',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 内存内模拟远端 `direct-tcpip` 字节流服务：逐字节异或 `0x5a` 回显（保持流式 1:1 字节等长，不受 OS 分包边界影响）。
class _FakeEchoForwardChannel implements SSHForwardChannel {
  _FakeEchoForwardChannel() {
    _outbound.stream.listen(
      (data) {
        if (_destroyed || _inbound.isClosed) return;
        final reply = Uint8List(data.length);
        for (var i = 0; i < data.length; i++) {
          reply[i] = data[i] ^ 0x5a;
        }
        _inbound.add(reply);
      },
      onDone: destroy,
      onError: (_) => destroy(),
    );
  }

  final _inbound = StreamController<Uint8List>();
  final _outbound = StreamController<List<int>>();
  bool _destroyed = false;

  @override
  Stream<Uint8List> get stream => _inbound.stream;

  @override
  StreamSink<List<int>> get sink => _outbound.sink;

  @override
  Future<void> get done => _inbound.done;

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async => destroy();

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    if (!_inbound.isClosed) {
      unawaited(_inbound.close());
    }
    if (!_outbound.isClosed) {
      unawaited(_outbound.close());
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
