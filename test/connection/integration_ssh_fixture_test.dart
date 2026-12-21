import 'dart:async';
import 'dart:convert';
import 'dart:io' hide ProcessSignal;

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shun/application/connection/connection_diagnosis.dart';
import 'package:shun/application/connection/connection_events.dart';
import 'package:shun/application/app/home_navigation.dart';
import 'package:shun/application/vault/host_trust.dart';
import 'package:shun/application/connection/port_forward_controller.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/connection/connection_route.dart';
import 'package:shun/domain/connection/proxy_profiles.dart';
import 'package:shun/domain/connection/restore_hold.dart';
import 'package:shun/infrastructure/ssh/server_monitor_service.dart';
import 'package:shun/infrastructure/ssh/sftp_service.dart';
import 'package:shun/infrastructure/ssh/ssh_lease.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/ssh/system_management_service.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/transport/proxy_transport.dart';
import 'package:shun/presentation/settings/connection_event_text.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fixtures/docker_fixture.dart';
import '../fixtures/net/socks5_fixture.dart';
import '../fixtures/net/trap_server.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';
import 'package:shun/infrastructure/terminal/terminal_session_adapter.dart';

import '../support/test_terminal.dart';

// 依赖 tool/fixture-environment 的真实 OpenSSH / dante。没起 fixture 时整组 skip，
// 证据里记 NOT_RUN，不算通过。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture = DockerFixture.load();
  final skip = fixture == null ? DockerFixture.skipReason : false;

  const secureStorage =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async => null);
  });

  /// 主机密码存在系统安全存储里。测试里换成内存表，controller 销毁重建后还能读回来。
  void useMemorySecureStorage() {
    final secrets = <String, String>{};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async {
      final args = (call.arguments as Map?) ?? const {};
      final key = args['key'] as String?;
      switch (call.method) {
        case 'write':
          secrets[key!] = args['value'] as String;
        case 'read':
          return secrets[key];
        case 'containsKey':
          return secrets.containsKey(key);
        case 'delete':
          secrets.remove(key);
        case 'readAll':
          return Map<String, String>.from(secrets);
        case 'deleteAll':
          secrets.clear();
      }
      return null;
    });
  }

  final seenFingerprints = <String, String>{};
  Future<bool> verifyByLogicalName(
      HostProfile host, String algorithm, String fingerprint) async {
    seenFingerprints[host.hostname] = fingerprint;
    final f = fixture!;
    final expected = {
      '127.0.0.1': f.edgeFingerprint,
      f.hop2Name: f.hop2Fingerprint,
      f.hop3Name: f.hop3Fingerprint,
      f.targetName: f.targetFingerprint,
    }[host.hostname];
    return fingerprint == expected;
  }

  HostProfile edgeHost(Map<String, Object?> extra) => HostProfile({
        'id': 'edge-${extra.hashCode}',
        'label': 'edge',
        'hostname': fixture!.edgeHost,
        'port': fixture.edgePort,
        'username': fixture.user,
        'password': fixture.password,
        'authMethod': 'password',
        'protocol': 'ssh',
        ...extra,
      });

  HostProfile targetViaProxy(Map<String, Object?> proxyConfig) => HostProfile({
        'id': 'target',
        'label': 'target',
        'hostname': fixture!.targetName,
        'port': fixture.targetPort,
        'username': fixture.user,
        'password': fixture.password,
        'authMethod': 'password',
        'protocol': 'ssh',
        'proxyConfig': proxyConfig,
      });

  /// 独立于被测代码的检查通道：直接用 dartssh2 登录 ssh-edge 执行命令。
  Future<String> remote(String command) async {
    final f = fixture!;
    final client = SSHClient(
      await SSHSocket.connect(f.edgeHost, f.edgePort),
      username: f.user,
      onPasswordRequest: () => f.password,
      onVerifyHostKey: (_, fp) => utf8.decode(fp) == f.edgeFingerprint,
    );
    try {
      return utf8.decode(await client.run(command)).trim();
    } finally {
      client.close();
    }
  }

  Future<void> killEdgeSessions() async {
    final result = await Process.run('docker', [
      'compose',
      '-f',
      'tool/fixture-environment/compose.yaml',
      'exec',
      '-T',
      'ssh-edge',
      'pkill',
      '-KILL',
      '-f',
      'sshd-session',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }

  Future<void> waitUntil(bool Function() condition,
      {Duration timeout = const Duration(seconds: 10)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('等待条件超时');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<String> runInSession(ActiveTerminalSession session, String command) =>
      session.sshClient!.run(command).then((out) => utf8.decode(out).trim());

  Future<ActiveTerminalSession> connect(
    HostProfile host, {
    TcpDialer? dialer,
    TerminalSessionAdapter? terminal,
  }) =>
      SshService(dialer: dialer).connect(
        sessionId: 'it',
        host: host,
        hosts: [host],
        keys: const [],
        proxyProfiles: const [],
        verifyHostKey: verifyByLogicalName,
        terminal: terminal ?? GhosttyTerminalAdapter(),
      );

  /// 容器里 sshd（22 端口）上 ESTABLISHED 的 TCP 连接数。直接读内核连接表，不经 SSH 登录，
  /// 检查本身不会被算进去。这是「App 说关了，socket 是不是真关了」的独立观察口（R08 停止条件）。
  Future<int> sshdConnections(String service) async {
    final result = await Process.run('docker', [
      'compose',
      '-f',
      'tool/fixture-environment/compose.yaml',
      'exec',
      '-T',
      service,
      'sh',
      '-c',
      'cat /proc/net/tcp /proc/net/tcp6 2>/dev/null',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    var count = 0;
    for (final line in (result.stdout as String).split('\n')) {
      final fields = line.trim().split(RegExp(r'\s+'));
      if (fields.length < 4 || !fields[1].contains(':')) continue;
      if (fields[1].endsWith(':0016') && fields[3] == '01') count++;
    }
    return count;
  }

  Future<void> killSessions(String service) async {
    final result = await Process.run('docker', [
      'compose',
      '-f',
      'tool/fixture-environment/compose.yaml',
      'exec',
      '-T',
      service,
      'pkill',
      '-KILL',
      '-f',
      'sshd-session',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }

  /// 某台 sshd 容器到目前为止的日志行。按"前后新增的行"看，不依赖宿主机和容器的时钟对齐。
  Future<List<String>> sshdLog(String service) async {
    final result = await Process.run('docker', [
      'compose',
      '-f',
      'tool/fixture-environment/compose.yaml',
      'logs',
      '--no-color',
      service,
    ]);
    return '${result.stdout}'.split('\n');
  }

  Future<List<String>> newLines(String service, List<String> before) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final after = await sshdLog(service);
    return after.sublist(before.length - 1);
  }

  group('R26 没存密码：连接时问（Tailscale 导入的主机各自配）', () {
    Future<ActiveTerminalSession> connectAsking(
      HostProfile host,
      KeyboardInteractiveHandler ask,
    ) =>
        SshService().connect(
          sessionId: 'it',
          host: host,
          hosts: [host],
          verifyHostKey: verifyByLogicalName,
          keyboardInteractive: ask,
          terminal: GhosttyTerminalAdapter(),
        );

    test('服务器收密码：问一次、答对就登上；取消就报登录被拒，不拿空密码去试', () async {
      final host = edgeHost({'id': 'r26-nopass', 'authMethod': 'auto'})
        ..data.remove('password');
      final asked = <String>[];
      final session =
          await connectAsking(host, (name, instruction, prompts) async {
        asked.add('$name|$instruction|${prompts.map((p) => p.text).join(',')}');
        return [fixture!.password];
      });
      addTearDown(session.close);
      expect(await runInSession(session, 'whoami'), fixture!.user);
      expect(asked, ['输入密码|${fixture.user}@${fixture.edgeHost}|密码']);

      final before = await sshdLog('ssh-edge');
      var cancelled = 0;
      await expectLater(
        connectAsking(host, (_, __, ___) async {
          cancelled++;
          return null;
        }),
        throwsA(predicate((Object e) => '$e'.contains('登录被拒绝'))),
      );
      expect(cancelled, greaterThanOrEqualTo(1));
      final lines = await newLines('ssh-edge', before);
      expect(lines.where((l) => l.contains('Failed password')), isEmpty,
          reason: '取消了就不发密码，服务器不该记一次密码错误');
    }, skip: skip);

    test('存了密码的不问', () async {
      final host = edgeHost({'id': 'r26-saved', 'authMethod': 'auto'});
      var asked = 0;
      final session = await connectAsking(host, (_, __, ___) async {
        asked++;
        return null;
      });
      addTearDown(session.close);
      expect(asked, 0);
    }, skip: skip);
  });

  group('NET01 经 SOCKS5 建立真实 SSH', () {
    test('dante 无认证 → 仅代理可解析的目标', () async {
      final session = await connect(targetViaProxy({
        'type': 'socks5',
        'host': fixture!.socksAuthHost,
        'port': fixture.socksNoAuthPort,
      }));
      addTearDown(session.close);
      expect(await runInSession(session, 'hostname'), 'target');
    }, skip: skip);

    test('dante 用户名密码 → 仅代理可解析的目标', () async {
      final session = await connect(targetViaProxy({
        'type': 'socks5',
        'host': fixture!.socksAuthHost,
        'port': fixture.socksAuthPort,
        'username': fixture.socksUser,
        'password': fixture.socksPassword,
      }));
      addTearDown(session.close);
      expect(await runInSession(session, 'hostname'), 'target');
    }, skip: skip);

    for (final auth in [false, true]) {
      test('握手逐字节分片（${auth ? '用户名密码' : '无认证'}）', () async {
        final proxy = await Socks5Fixture.start(
          username: auth ? 'u' : null,
          password: auth ? 'p' : null,
          fragmentDelay: const Duration(milliseconds: 5),
          names: {
            'edge.fixture.invalid': (
              host: fixture!.edgeHost,
              port: fixture.edgePort
            ),
          },
        );
        addTearDown(proxy.close);
        final host = edgeHost({
          'hostname': 'edge.fixture.invalid',
          'proxyConfig': {
            'type': 'socks5',
            'host': proxy.host,
            'port': proxy.port,
            if (auth) 'username': 'u',
            if (auth) 'password': 'p',
          },
        });
        final session = await SshService().connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'it',
          host: host,
          hosts: [host],
          keys: const [],
          proxyProfiles: const [],
          verifyHostKey: (_, __, fp) async => fp == fixture.edgeFingerprint,
        );
        addTearDown(session.close);
        expect(await runInSession(session, 'hostname'), 'ssh-edge');
        final attempt = proxy.attempts.single;
        expect(attempt.selectedMethod, auth ? 2 : 0);
        expect((attempt.username, attempt.password),
            auth ? ('u', 'p') : (null, null));
        expect(attempt.addressType, 3, reason: '目标名以域名形式交给代理');
      }, skip: skip);
    }

    test('配置了代理密码时，代理选"无认证"必须拒绝（A02）', () async {
      final proxy = await Socks5Fixture.start(
        username: 'u',
        password: 'p',
        fault: Socks5Fault.forceNoAuth,
        names: {
          'edge.fixture.invalid': (
            host: fixture!.edgeHost,
            port: fixture.edgePort
          ),
        },
      );
      addTearDown(proxy.close);
      final host = edgeHost({
        'hostname': 'edge.fixture.invalid',
        'proxyConfig': {
          'type': 'socks5',
          'host': proxy.host,
          'port': proxy.port,
          'username': 'u',
          'password': 'p',
        },
      });
      await expectLater(
        SshService().connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'it',
          host: host,
          hosts: [host],
          keys: const [],
          proxyProfiles: const [],
          verifyHostKey: (_, __, fp) async => fp == fixture.edgeFingerprint,
        ),
        throwsA(isA<RouteHopException>()
            .having((e) => e.cause, 'cause', isA<ProxyHandshakeException>())
            .having((e) => e.message, 'message', contains('防止降级'))),
      );
      expect(proxy.attempts.single.offeredMethods, [2],
          reason: '有凭据时只应提供用户名密码方法');
    }, skip: skip);

    test('配置了代理密码，却连到只允许无认证的 dante：拒绝，不降级', () async {
      final f = fixture!;
      final host = targetViaProxy({
        'type': 'socks5',
        'host': f.socksAuthHost,
        'port': f.socksNoAuthPort,
        'username': f.socksUser,
        'password': f.socksPassword,
      });
      await expectLater(
        connect(host),
        throwsA(isA<RouteHopException>()
            .having((e) => e.cause, 'cause', isA<ProxyHandshakeException>())),
      );
    }, skip: skip);
  });

  test('NET02 目标名只交给代理：本机只拨代理端点，指纹按逻辑名校验', () async {
    final dialer = RecordingDialer();
    seenFingerprints.clear();
    final session = await connect(
      targetViaProxy({
        'type': 'socks5',
        'host': fixture!.socksAuthHost,
        'port': fixture.socksAuthPort,
        'username': fixture.socksUser,
        'password': fixture.socksPassword,
      }),
      dialer: dialer.call,
    );
    addTearDown(session.close);
    expect(await runInSession(session, 'hostname'), 'target');
    expect(dialer.dials, ['${fixture.socksAuthHost}:${fixture.socksAuthPort}']);
    expect(seenFingerprints, {fixture.targetName: fixture.targetFingerprint},
        reason: '主机信任的键是目标逻辑名，不是 127.0.0.1 代理地址');
  }, skip: skip);

  group('JMP 真实 ProxyJump：按 RoutePlan 逐跳建立（R05）', () {
    HostProfile node(String id, String hostname, int port,
            [Map<String, Object?> extra = const {}]) =>
        HostProfile({
          'id': id,
          'label': id,
          'hostname': hostname,
          'port': port,
          'username': fixture!.user,
          'password': fixture.password,
          'authMethod': 'password',
          'protocol': 'ssh',
          ...extra,
        });

    Future<void> expectReachesTarget(
      List<HostProfile> jumps,
      List<String> expectedVerifyOrder,
    ) async {
      final f = fixture!;
      final dialer = RecordingDialer();
      final verified = <String>[];
      final target = node('target', f.targetName, f.targetPort, {
        'hostChain': {
          'hostIds': [for (final jump in jumps) jump.id],
        },
      });
      final session = await SshService(dialer: dialer.call).connect(
        terminal: GhosttyTerminalAdapter(),
        sessionId: 'jmp',
        host: target,
        hosts: [...jumps, target],
        keys: const [],
        proxyProfiles: const [],
        verifyHostKey: (host, algorithm, fingerprint) {
          verified.add(host.hostname);
          return verifyByLogicalName(host, algorithm, fingerprint);
        },
      );
      addTearDown(session.close);
      expect(await runInSession(session, 'hostname'), 'target');
      expect(dialer.dials, ['${f.edgeHost}:${f.edgePort}'],
          reason: '手机只拨第一跳，后面每一跳都经上一跳转发');
      expect(verified, expectedVerifyOrder, reason: '每一跳都先验主机指纹，再往下一跳走');
      expect(session.sshClients, hasLength(jumps.length + 1));
    }

    test('一跳：边缘 → 目标', () {
      final f = fixture!;
      return expectReachesTarget(
        [node('edge', f.edgeHost, f.edgePort)],
        [f.edgeHost, f.targetName],
      );
    });

    test('两跳：边缘 → hop2 → 目标', () {
      final f = fixture!;
      return expectReachesTarget(
        [
          node('edge', f.edgeHost, f.edgePort),
          node('hop2', f.hop2Name, f.hop2Port)
        ],
        [f.edgeHost, f.hop2Name, f.targetName],
      );
    });

    // ---- R07 ----

    List<HostProfile> threeJumps() {
      final f = fixture!;
      return [
        node('edge', f.edgeHost, f.edgePort),
        node('hop2', f.hop2Name, f.hop2Port),
        node('hop3', f.hop3Name, f.hop3Port),
      ];
    }

    HostProfile targetVia(List<HostProfile> jumps,
            [Map<String, Object?> extra = const {}]) =>
        node('target', fixture!.targetName, fixture.targetPort, {
          'hostChain': {
            'hostIds': [for (final jump in jumps) jump.id],
          },
          ...extra,
        });

    Future<RouteHopException> hopFailure(
      HostProfile target,
      List<HostProfile> jumps, {
      HostKeyVerifier? verify,
      TcpDialer? dialer,
    }) async {
      try {
        final session = await SshService(dialer: dialer).connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'jmp',
          host: target,
          hosts: [...jumps, target],
          keys: const [],
          proxyProfiles: const [],
          verifyHostKey: verify ?? verifyByLogicalName,
        );
        await session.close();
      } on RouteHopException catch (error) {
        return error;
      }
      fail('应当在某一跳失败');
    }

    test('JMP01 三跳：边缘 → hop2 → hop3 → 目标', () {
      final f = fixture!;
      return expectReachesTarget(
        threeJumps(),
        [f.edgeHost, f.hop2Name, f.hop3Name, f.targetName],
      );
    });

    test('JMP01 跳板只转发：日志里跳板只有登录、没开 shell 或执行命令，目标才开 shell', () async {
      final f = fixture!;
      const jumpServices = ['ssh-edge', 'ssh-hop2', 'ssh-hop3'];
      final before = {
        for (final s in [...jumpServices, 'target']) s: await sshdLog(s),
      };
      await expectReachesTarget(
        threeJumps(),
        [f.edgeHost, f.hop2Name, f.hop3Name, f.targetName],
      );
      for (final service in jumpServices) {
        final lines = await newLines(service, before[service]!);
        expect(lines.join('\n'), contains('Accepted password for fixture'),
            reason: '$service 应当被登录过（每跳独立认证）');
        expect(lines.join('\n'), isNot(contains('Starting session')),
            reason: '$service 上不该开 shell 或执行任何命令（不靠远端 ssh 命令转发）');
      }
      expect((await newLines('target', before['target']!)).join('\n'),
          contains('Starting session: shell'));
    });

    test('JMP01 关掉后按同一条路线重连（恢复）', () async {
      final f = fixture!;
      final jumps = threeJumps().take(2).toList();
      final target = targetVia(jumps);
      for (final purpose in ConnectionPurpose.values) {
        final dialer = RecordingDialer();
        final session = await SshService(dialer: dialer.call).connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'jmp-$purpose',
          host: target,
          hosts: [...jumps, target],
          keys: const [],
          proxyProfiles: const [],
          verifyHostKey: verifyByLogicalName,
          purpose: purpose,
        );
        expect(await runInSession(session, 'hostname'), 'target');
        expect(dialer.dials, ['${f.edgeHost}:${f.edgePort}']);
        await session.close();
      }
    });

    const hopNames = ['edge', 'hop2', 'hop3', 'target'];
    const hopServices = ['ssh-edge', 'ssh-hop2', 'ssh-hop3', 'target'];
    for (var bad = 0; bad < hopNames.length; bad++) {
      test('JMP02 / SEC02 ${hopNames[bad]} 的指纹对不上：在这一跳阻断，这台一次登录都没收到', () async {
        final f = fixture!;
        final logical = [f.edgeHost, f.hop2Name, f.hop3Name, f.targetName];
        final before = await sshdLog(hopServices[bad]);
        final error = await hopFailure(
          targetVia(threeJumps()),
          threeJumps(),
          verify: (host, algorithm, fingerprint) async =>
              host.hostname != logical[bad] &&
              await verifyByLogicalName(host, algorithm, fingerprint),
        );
        expect(error.hop, bad);
        expect(error.message, contains('“${hopNames[bad]}”'));
        expect(error.message, contains('主机指纹没有通过校验'));
        final lines = (await newLines(hopServices[bad], before)).join('\n');
        expect(lines, contains('[preauth]'), reason: '连接在认证前就断了');
        for (final authEvent in ['Accepted', 'Failed', 'Postponed']) {
          expect(lines, isNot(contains(authEvent)),
              reason: '指纹没通过时不能发出任何登录数据（$authEvent）');
        }
      });
    }

    group('JMP04 代理入口 + 跳板', () {
      late Socks5Fixture proxy;
      late RecordingDialer dialer;
      setUp(() async {
        final f = fixture!;
        proxy = await Socks5Fixture.start(names: {
          'edge.fixture.invalid': (host: f.edgeHost, port: f.edgePort),
        });
        dialer = RecordingDialer();
      });
      tearDown(() => proxy.close());

      Map<String, Object?> viaProxy() => {
            'proxyConfig': {
              'type': 'socks5',
              'host': proxy.host,
              'port': proxy.port,
            },
          };
      Future<bool> verify(HostProfile host, String algorithm, String fp) =>
          host.hostname == 'edge.fixture.invalid'
              ? Future.value(fp == fixture!.edgeFingerprint)
              : verifyByLogicalName(host, algorithm, fp);
      List<HostProfile> jumps({String edge = 'edge.fixture.invalid'}) => [
            node('edge', edge, 22),
            node('hop2', fixture!.hop2Name, fixture.hop2Port),
          ];

      test('走通：手机只拨代理一次，代理只 CONNECT 第一跳，后面经跳板转发', () async {
        final path = jumps();
        final target = targetVia(path, viaProxy());
        final session = await SshService(dialer: dialer.call).connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'jmp4',
          host: target,
          hosts: [...path, target],
          keys: const [],
          proxyProfiles: const [],
          verifyHostKey: verify,
        );
        addTearDown(session.close);
        expect(await runInSession(session, 'hostname'), 'target');
        expect(dialer.dials, ['${proxy.host}:${proxy.port}']);
        expect(proxy.attempts.map((a) => a.requestedHost),
            ['edge.fixture.invalid']);
      });

      test('R40 可复用代理更新后两台主机下一次连接换入口，删除后零拨号', () async {
        useMemorySecureStorage();
        SharedPreferences.setMockInitialValues({});
        final repository = await VaultRepository.open();
        final controller = VaultController(repository);
        addTearDown(controller.dispose);
        final second = await Socks5Fixture.start(names: {
          'edge.fixture.invalid': (
            host: fixture!.edgeHost,
            port: fixture.edgePort
          ),
        });
        addTearDown(second.close);
        ProxyProfile profile(Socks5Fixture endpoint) => ProxyProfile({
              'id': 'shared',
              'label': 'shared',
              'config': {
                'type': 'socks5',
                'host': endpoint.host,
                'port': endpoint.port,
              },
            });
        final path = jumps();
        final targets = [
          for (final id in ['a', 'b'])
            HostProfile({
              ...targetVia(path, {'proxyProfileId': 'shared'}).data,
              'id': id,
            })
        ];
        final original = profile(proxy);
        await controller.saveProxyProfile(original);
        await controller.addHosts([...path, ...targets]);
        Future<ActiveTerminalSession> connect(HostProfile host) async {
          final vault = await controller.ready();
          return SshService(dialer: dialer.call).connect(
            terminal: GhosttyTerminalAdapter(),
            sessionId: 'r40-${host.id}',
            host: host,
            hosts: vault.hosts,
            keys: vault.keys,
            proxyProfiles: vault.proxyProfiles,
            verifyHostKey: verify,
          );
        }

        final active = await connect(targets.first);
        addTearDown(active.close);
        expect(await runInSession(active, 'hostname'), 'target');
        final updated = profile(second);
        await controller.saveProxyProfile(updated, expected: original);
        for (final host in targets) {
          final session = await connect(host);
          try {
            expect(await runInSession(session, 'hostname'), 'target');
          } finally {
            await session.close();
          }
        }
        expect(dialer.dials, [
          '${proxy.host}:${proxy.port}',
          '${second.host}:${second.port}',
          '${second.host}:${second.port}'
        ]);
        expect(await runInSession(active, 'hostname'), 'target');
        await controller.deleteProxyProfile(
            ProxyDeletion(await controller.ready(), updated));
        await expectLater(
            connect(targets.first), throwsA(isA<RouteConfigException>()));
        expect(dialer.dials.length, 3);
      });

      test('代理连不到第一跳：报第一跳、经代理阶段，不绕过代理', () async {
        final path = jumps(edge: 'nosuch.fixture.invalid');
        final error = await hopFailure(targetVia(path, viaProxy()), path,
            verify: verify, dialer: dialer.call);
        expect(error.hop, 0);
        expect(error.message, contains('经代理连接失败'));
        expect(error.message, contains('主机不可达'));
        expect(dialer.dials, ['${proxy.host}:${proxy.port}']);
      });

      // 用"存在的主机 + 关着的端口"而不是不存在的域名：本机 DNS 是 fake-ip，
      // 跳板机在容器里查任何名字都会拿到 198.18.x.x，转发通道会先被确认、再断开，
      // 失败就落到了下一跳的握手阶段，测不到"转发被拒"。
      test('第一跳转发不到第二跳：报第一跳的转发阶段和去向', () async {
        final path = [
          node('edge', 'edge.fixture.invalid', 22),
          node('hop2', fixture!.hop2Name, 2222),
        ];
        final error = await hopFailure(targetVia(path, viaProxy()), path,
            verify: verify, dialer: dialer.call);
        expect(error.hop, 0);
        expect(error.message, contains('“edge”'));
        expect(error.message, contains('转发失败（到 ${fixture.hop2Name}:2222）'));
        expect(dialer.dials, ['${proxy.host}:${proxy.port}']);
      });

      test('最后一跳转发不到目标端口：报第二跳的转发阶段', () async {
        final path = jumps();
        final target = HostProfile({
          ...targetVia(path, viaProxy()).data,
          'port': 2222,
        });
        final error =
            await hopFailure(target, path, verify: verify, dialer: dialer.call);
        expect(error.hop, 1);
        expect(error.message, contains('“hop2”'));
        expect(error.message, contains('转发失败（到 ${fixture!.targetName}:2222）'));
        expect(dialer.dials, ['${proxy.host}:${proxy.port}']);
      });
    });

    test('SEC01 信任记录按逻辑目标：换一个本地 SOCKS 端口连同一目标，记录的仍是 target:22', () async {
      final f = fixture!;
      final trusted = <String, String>{};
      Future<bool> knownHosts(
          HostProfile host, String algorithm, String fp) async {
        final key = '${host.hostname}:${host.port}';
        final known = trusted[key];
        if (known == null) {
          // 模拟"用户核对后接受"。首次必须经过这一步，不自动信任。
          if (fp != f.targetFingerprint) return false;
          trusted[key] = fp;
          return true;
        }
        return known == fp;
      }

      for (final port in [f.socksAuthPort, f.socksNoAuthPort]) {
        final host = targetViaProxy({
          'type': 'socks5',
          'host': f.socksAuthHost,
          'port': port,
          if (port == f.socksAuthPort) 'username': f.socksUser,
          if (port == f.socksAuthPort) 'password': f.socksPassword,
        });
        final session = await SshService().connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'sec1',
          host: host,
          hosts: [host],
          keys: const [],
          proxyProfiles: const [],
          verifyHostKey: knownHosts,
        );
        expect(await runInSession(session, 'hostname'), 'target');
        await session.close();
      }
      expect(trusted.keys, ['${f.targetName}:${f.targetPort}'],
          reason: '不能按 127.0.0.1 或代理端口记信任');
    });

    test('SEC03 代理把连接偷偷转到另一台 SSH：已信任的目标指纹对不上，认证前阻断', () async {
      final f = fixture!;
      final evil = await Socks5Fixture.start(names: {
        f.targetName: (host: f.edgeHost, port: f.edgePort),
      });
      addTearDown(evil.close);
      final before = await sshdLog('ssh-edge');
      final host = targetViaProxy({
        'type': 'socks5',
        'host': evil.host,
        'port': evil.port,
      });
      final error = await hopFailure(host, const []);
      expect(error.hop, 0);
      expect(error.message, contains('主机指纹没有通过校验'));
      final lines = (await newLines('ssh-edge', before)).join('\n');
      expect(lines, isNot(contains('Accepted')));
      expect(lines, isNot(contains('Failed')));
    });
  }, skip: skip);

  group('R06 经外部 SOCKS 与拆包的真实行为', () {
    test('SOX01 同一个外部 SOCKS 连两个不同目标：两条独立 CONNECT；会话关了代理照常可用', () async {
      final f = fixture!;
      final dialer = RecordingDialer();
      final proxy = {
        'type': 'socks5',
        'host': f.socksAuthHost,
        'port': f.socksAuthPort,
        'username': f.socksUser,
        'password': f.socksPassword,
      };
      HostProfile via(String id, String name, int port) => HostProfile({
            'id': id,
            'label': id,
            'hostname': name,
            'port': port,
            'username': f.user,
            'password': f.password,
            'authMethod': 'password',
            'protocol': 'ssh',
            'proxyConfig': proxy,
          });
      final a = await connect(via('a', f.targetName, f.targetPort),
          dialer: dialer.call);
      final b =
          await connect(via('b', f.hop2Name, f.hop2Port), dialer: dialer.call);
      expect(await runInSession(a, 'hostname'), 'target');
      expect(await runInSession(b, 'hostname'), 'ssh-hop2',
          reason: '第二个目标走自己的 CONNECT，不复用第一条已连上的流');
      final socks = '${f.socksAuthHost}:${f.socksAuthPort}';
      expect(dialer.dials, [socks, socks]);
      await a.close();
      await b.close();
      // 外部代理不是 App 启动的，App 关会话也不去停它：马上再连一次照常可用。
      final c = await connect(via('c', f.targetName, f.targetPort));
      addTearDown(c.close);
      expect(await runInSession(c, 'hostname'), 'target');
    });

    test('SOX02 真实 sshd 的版本行被逐字节拆开：照样连上', () async {
      final f = fixture!;
      final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(relay.close);
      relay.listen((client) async {
        client.setOption(SocketOption.tcpNoDelay, true);
        final upstream = await Socket.connect(f.edgeHost, f.edgePort);
        client.listen(upstream.add,
            onDone: upstream.destroy, onError: (_) => upstream.destroy());
        // 服务器发来的前 40 个字节（含版本行）一字节一个包、间隔 2 ms 转给客户端，之后原样转发。
        final fromServer = StreamIterator(upstream);
        var split = 0;
        while (await fromServer.moveNext()) {
          final chunk = fromServer.current;
          var offset = 0;
          while (split < 40 && offset < chunk.length) {
            client.add([chunk[offset++]]);
            await client.flush();
            split++;
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
          if (offset < chunk.length) client.add(chunk.sublist(offset));
        }
        client.destroy();
      });
      final session = await connect(edgeHost({'port': relay.port}));
      addTearDown(session.close);
      expect(await runInSession(session, 'hostname'), 'ssh-edge');
    });
  }, skip: skip);

  test('TER01 真实 SSH 大段中文输出没有替换符', () async {
    // 真实 sshd 的输出按网络分包，经连接层原样送进终端适配器（R16：连接层不再转字符串）。
    final terminal = GhosttyTerminalAdapter();
    final session = await connect(edgeHost({}), terminal: terminal);
    addTearDown(session.close);
    String screen() => terminal.allText();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    session.sshSession!.write(utf8.encode(
      r"i=0; while [ $i -lt 2000 ]; do printf '中文字符测试🙂'; i=$((i+1)); done; echo; echo __END__"
      '\n',
    ));
    await waitUntil(
        () => RegExp(r'^__END__', multiLine: true).hasMatch(screen()),
        timeout: const Duration(seconds: 20));
    final text = screen();
    expect(text, isNot(contains('�')));
    expect('测'.allMatches(text).length, greaterThanOrEqualTo(2000));
  }, skip: skip);

  group('R17 Ghostty 走真实 SSH', () {
    // 远端命令里用 $((...)) 算出要找的标记，命令回显里只有算式、没有结果，
    // 等到结果就说明命令真跑完了，不会被回显骗过去。
    Future<GhosttyTerminalAdapter> ghostty() async {
      final terminal = GhosttyTerminalAdapter();
      final session = await connect(edgeHost({}), terminal: terminal);
      addTearDown(() async {
        await session.close();
        terminal.dispose();
      });
      await waitUntil(() => terminal.allText().trim().isNotEmpty);
      return terminal;
    }

    test('TER01 大段中文、emoji 原样到屏幕，没有替换符', () async {
      final terminal = await ghostty();
      terminal.sendText(
        r"i=0; while [ $i -lt 2000 ]; do printf '中文字符测试🙂'; i=$((i+1)); done; echo; echo END-$((1+1))"
        '\r',
      );
      await waitUntil(() => terminal.allText().contains('END-2'),
          timeout: const Duration(seconds: 20));
      final text = terminal.allText();
      expect(text, isNot(contains('�')));
      expect('测'.allMatches(text).length, greaterThanOrEqualTo(2000));
    }, skip: skip);

    test('TER03 vim 进出备用屏：退出后原来的屏幕还在、后面的输出接在下面', () async {
      final terminal = await ghostty();
      terminal.sendText('clear; echo MAIN-\$((40+2))\r');
      await waitUntil(() => terminal.allText().contains('MAIN-42'));
      expect(terminal.isAlternateScreen, isFalse);

      terminal.sendText('vim -u NONE -N /tmp/ter03.txt\r');
      await waitUntil(() => terminal.isAlternateScreen);
      terminal.sendText('iINSIDE-VIM');
      await waitUntil(() => terminal.allText().contains('INSIDE-VIM'));
      expect(terminal.allText(), isNot(contains('MAIN-42')),
          reason: '备用屏里看不到主屏的内容');

      terminal.sendText('\x1b:q!\r');
      await waitUntil(() => !terminal.isAlternateScreen);
      terminal.sendText('echo AFTER-\$((2+3))\r');
      await waitUntil(() => terminal.allText().contains('AFTER-5'));
      final text = terminal.allText();
      expect(text, isNot(contains('INSIDE-VIM')), reason: '备用屏的内容不该留在主屏');
      expect(text.indexOf('MAIN-42'), lessThan(text.indexOf('AFTER-5')),
          reason: '退出 vim 后的输出接在原来内容下面，没有覆盖旧屏');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('TER10 约 4.9 MB 连续输出、中途卡住 3 次：一行不丢、按顺序，内存有界', () async {
      final terminal = await ghostty();
      final rssBefore = ProcessInfo.currentRss;
      final watch = Stopwatch()..start();
      terminal.sendText('seq 1 700000; echo DONE-\$((6*7))\r');
      // 故意让消费变慢：Flutter 里画面和喂终端在同一个 isolate，画得慢就是这样一段一段卡住。
      // 卡住时 SSH 数据留在 socket 和 SSH 窗口里（有上限），不是在 App 里排成无界队列。
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        final stall = Stopwatch()..start();
        while (stall.elapsedMilliseconds < 1500) {}
      }
      await waitUntil(() => terminal.allText().contains('DONE-42'),
          timeout: const Duration(seconds: 120));
      watch.stop();
      final lines = [
        for (final line in terminal.recentLines(1 << 20))
          if (RegExp(r'^\d+$').hasMatch(line.text)) int.parse(line.text),
      ];
      // 留下来的是最后几千行，而且是连续的：中间丢过字节就会断号或混行。
      expect(lines.last, 700000);
      expect(lines.length, inInclusiveRange(4000, 5024));
      for (var i = 1; i < lines.length; i++) {
        expect(lines[i], lines[i - 1] + 1, reason: '第 $i 行断号');
      }
      final rssGrowth = (ProcessInfo.currentRss - rssBefore) / (1 << 20);
      // ignore: avoid_print
      print('TER10：${watch.elapsedMilliseconds} ms，RSS 增长 '
          '${rssGrowth.toStringAsFixed(1)} MiB，保留 ${lines.length} 行');
      expect(rssGrowth, lessThan(64), reason: '滚动区有上限，内存不该跟着输出一直涨');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 180)));
  });

  test('TER06 连续改 20 次尺寸：远端最后的尺寸就是终端现在的尺寸', () async {
    final terminal = GhosttyTerminalAdapter();
    final session = await connect(edgeHost({}), terminal: terminal);
    addTearDown(session.close);
    await waitUntil(() => terminal.allText().trim().isNotEmpty);
    // 像键盘弹出动画那样一帧少一行，再像旋转那样换一次宽度。
    for (var rows = 50; rows > 30; rows--) {
      resizeTestTerminal(terminal, 100, rows);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    resizeTestTerminal(terminal, 140, 31);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    terminal.sendText('stty size; echo SIZE-\$((1+1))\r');
    await waitUntil(() => terminal.allText().contains('SIZE-2'));
    expect(terminal.allText(), contains('31 140'));
  }, skip: skip);

  group('REG02 / NET11 断线恢复不重跑 startup、不重放输入', () {
    late ProviderContainer container;
    late SessionController controller;

    setUp(() async {
      if (fixture == null) return;
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();
      container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
      ]);
      controller = container.read(sessionControllerProvider.notifier);
      await remote(
          'rm -f ~/startup.log ~/managed.log ~/net11-marker ~/r23-premature ~/r23-input.bin');
    });

    tearDown(() async {
      if (fixture == null) return;
      for (final session in [...controller.state.sessions]) {
        await session.close();
      }
      container.dispose();
    });

    Future<int> lines(String file) async =>
        int.parse(await remote('cat $file 2>/dev/null | wc -l'));

    Future<void> dropAndRestore(ActiveTerminalSession old) async {
      await killEdgeSessions();
      await waitUntil(() => !old.connected);
      await controller.reconnectDisconnected();
      await waitUntil(() => controller.state.sessions
          .any((s) => s.id == old.id && s.connected && !identical(s, old)));
    }

    test('普通主机：startup 只在新连接执行一次；半行输入不被重放', () async {
      await controller.connect(
        edgeHost({'startupCommand': 'echo fresh >> ~/startup.log'}),
        verifyByLogicalName,
      );
      final old = controller.state.sessions.single;
      await waitUntil(() => true);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(await lines('~/startup.log'), 1, reason: 'Fresh 应执行一次');

      controller.sendToSession(old.id, 'printf R23-OLD-SCREEN\r');
      await waitUntil(() => old.terminal.allText().contains('R23-OLD-SCREEN'));
      controller.sendToSession(old.id, 'touch ~/net11-marker');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await dropAndRestore(old);
      final restored =
          controller.state.sessions.singleWhere((s) => s.id == old.id);
      expect(restored.inputResultUnknown, isTrue);
      expect(old.terminal.allText(), isNot(contains('R23-OLD-SCREEN')),
          reason: '恢复后的新 shell 不能沿用旧画面');
      expect(old.terminal.allText(), contains('结果未知'),
          reason: '断线前最后输入是否执行成功无法从 SSH 写入推断');

      // 只按一个回车：如果旧的半行被重放进新 shell，这个回车会把它执行掉。
      controller.sendToSession(old.id, '', enter: true);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(
          await remote('test -e ~/net11-marker && echo yes || echo no'), 'no',
          reason: '旧输入被重放到了新连接');
      expect(await lines('~/startup.log'), 1, reason: 'Restore 不得重跑 startup');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('R16 恢复后新 shell 的窗口大小就是终端现在的大小，不停在 80x24', () async {
      await controller.connect(edgeHost({}), verifyByLogicalName);
      final old = controller.state.sessions.single;
      // 视图布局后量出的尺寸。新 PTY 按 80x24 打开，尺寸没变时引擎不会再通知，
      // 以前恢复后远端就一直是 80x24，vim、htop 排版错到屏幕尺寸再变一次为止。
      resizeTestTerminal(old.terminal, 132, 43);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      controller.sendToSession(old.id, 'stty size > ~/r16-size', enter: true);
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(await remote('cat ~/r16-size'), '43 132');

      await dropAndRestore(old);
      final restored =
          controller.state.sessions.singleWhere((s) => s.id == old.id);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      controller.sendToSession(restored.id, 'stty size > ~/r16-size',
          enter: true);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(await remote('cat ~/r16-size'), '43 132');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('托管终端：管理命令只执行一次，恢复后不重跑', () async {
      await controller.connect(edgeHost({}), verifyByLogicalName);
      final parent = controller.state.sessions.single;
      await controller.openManagedTerminal(
        parent,
        label: 'managed',
        command: 'echo managed >> ~/managed.log',
      );
      final managed = controller.state.sessions.last;
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(await lines('~/managed.log'), 1);

      await dropAndRestore(managed);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(await lines('~/managed.log'), 1, reason: '恢复重跑了托管命令');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('恢复连接提交前的输入直接丢弃，提交后才送给新 shell', () async {
      final terminal = GhosttyTerminalAdapter();
      final restored = await SshService().connect(
        sessionId: 'r23-input-gate',
        host: edgeHost({}),
        verifyHostKey: verifyByLogicalName,
        terminal: terminal,
        purpose: ConnectionPurpose.restore,
      );
      addTearDown(() async {
        await restored.close();
        terminal.dispose();
      });
      terminal.sendText('touch ~/r23-premature\r');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
          await remote('test -e ~/r23-premature && echo yes || echo no'), 'no');
      restored.activateInput();
      terminal.sendText('touch ~/r23-premature\r');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await remote('test -e ~/r23-premature && echo yes || echo no'),
          'yes');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('NET11 多行输入断线：记录远端字节，恢复后不补发', () async {
      await controller.connect(edgeHost({}), verifyByLogicalName);
      final old = controller.state.sessions.single;
      controller.sendToSession(old.id, 'stty raw -echo; cat > ~/r23-input.bin',
          enter: true);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      old.terminal.paste('R23-one\nR23-two\nR23-three');
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      var received = 0;
      while (DateTime.now().isBefore(deadline)) {
        received =
            int.tryParse(await remote('wc -c < ~/r23-input.bin 2>/dev/null')) ??
                0;
        if (received >= 20) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(received, greaterThanOrEqualTo(20));

      await killEdgeSessions();
      await waitUntil(() => !old.connected);
      final delivered = await remote('od -An -tx1 ~/r23-input.bin');
      await controller.reconnectDisconnected();
      await waitUntil(() => controller.state.sessions
          .any((s) => s.id == old.id && s.connected && !identical(s, old)));
      final restored =
          controller.state.sessions.singleWhere((s) => s.id == old.id);
      expect(restored.inputResultUnknown, isTrue);
      controller.sendToSession(restored.id, '', enter: true);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(await remote('od -An -tx1 ~/r23-input.bin'), delivered,
          reason: '新 shell 收到的手动回车不得带入旧输入或补发粘贴');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('R08 连接代次、取消与资源所有权（真实 OpenSSH）', () {
    late VaultRepository repository;
    late ProviderContainer container;
    late SessionController controller;

    ProviderContainer open() {
      final value = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
      ]);
      container = value;
      controller = value.read(sessionControllerProvider.notifier);
      return value;
    }

    setUp(() async {
      if (fixture == null) return;
      useMemorySecureStorage();
      SharedPreferences.setMockInitialValues({});
      repository = await VaultRepository.open();
      open();
    });

    tearDown(() async {
      if (fixture == null) return;
      container.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });

    Future<void> eventually(Future<bool> Function() condition, String what,
        {Duration timeout = const Duration(seconds: 5)}) async {
      final deadline = DateTime.now().add(timeout);
      while (!await condition()) {
        if (DateTime.now().isAfter(deadline)) fail('等待超时：$what');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    /// 主机指纹核对可以被「挂住」，模拟用户还没在弹窗里点确认。
    /// hold() 之后第一个到达的核对会停住：reached 完成表示它确实停在这里了，release 放行。
    final gate = (
      pending: <Completer<bool>>[],
      reached: <Completer<void>>[],
    );
    Future<bool> Function(HostProfile, String, String) gatedVerifier(
        Map<String, String> fingerprints) {
      return (host, algorithm, fingerprint) async {
        if (gate.pending.isNotEmpty) {
          final waiting = gate.pending.removeAt(0);
          gate.reached.removeAt(0).complete();
          if (!await waiting.future) return false;
        }
        return fingerprint == fingerprints[host.hostname];
      };
    }

    ({Future<void> reached, void Function() release}) hold() {
      final waiting = Completer<bool>();
      final reached = Completer<void>();
      gate.pending.add(waiting);
      gate.reached.add(reached);
      return (reached: reached.future, release: () => waiting.complete(true));
    }

    setUp(() {
      gate.pending.clear();
      gate.reached.clear();
    });

    HostProfile targetViaDante(String id) {
      final f = fixture!;
      return HostProfile({
        ...targetViaProxy({
          'type': 'socks5',
          'host': f.socksAuthHost,
          'port': f.socksAuthPort,
          'username': f.socksUser,
          'password': f.socksPassword,
        }).data,
        'id': id,
        'label': id,
      });
    }

    test('NET09 真实连接：指纹确认挂着时取消→马上再连→旧确认迟到，旧连接不复活', () async {
      final f = fixture!;
      final host = targetViaDante('net09');
      await container.read(vaultControllerProvider.notifier).upsertHost(host);
      final verify = gatedVerifier({f.targetName: f.targetFingerprint});
      final baseline = await sshdConnections('target');

      final held = hold();
      final first = controller.connect(host, verify);
      await held.reached;
      expect(controller.state.pendingConnections.single.stage?.step,
          ConnectionStep.handshake);
      expect(await sshdConnections('target'), baseline + 1,
          reason: '取消前第一次尝试确实已经连到目标（卡在指纹确认）');

      final watch = Stopwatch()..start();
      controller.cancelPendingConnection(
          controller.state.pendingConnections.single.id);
      await first;
      expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
      await eventually(() async => await sshdConnections('target') == baseline,
          '取消后目标上那条连接被关掉');

      await controller.connect(host, verify);
      held.release(); // 旧尝试的指纹确认这时才到
      await Future<void>.delayed(const Duration(seconds: 1));

      final session = controller.state.sessions.single;
      expect(session.connected, isTrue);
      expect(await runInSession(session, 'hostname'), 'target');
      expect(controller.state.pendingConnections, isEmpty);
      expect(await sshdConnections('target'), baseline + 1,
          reason: '只剩新连接；旧尝试迟到的确认没有让它复活出第二条');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('NET09 恢复进行中关标签：恢复出的连接被关，服务器上不留连接', () async {
      final f = fixture!;
      final verify = gatedVerifier({'127.0.0.1': f.edgeFingerprint});
      await controller.connect(edgeHost({'id': 'restore-close'}), verify);
      final old = controller.state.sessions.single;
      // 先挂住再断线：断线当场自动恢复就开始了，用的也是 verify。断线后才挂的话，自动恢复可能已经
      // 核对完、连回去了，下面的 reached 永远等不到，等满 60 秒超时（10-25 全量里撞过一次）。
      final held = hold();
      await killSessions('ssh-edge');
      await waitUntil(() => !old.connected);

      final restoring = controller.reconnectDisconnected();
      await held.reached; // 恢复已经连到服务器，卡在指纹确认
      await controller.close(0);
      held.release();
      await restoring;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(controller.state.sessions, isEmpty);
      await eventually(
          () async => await sshdConnections('ssh-edge') == 0, '边缘上不留连接');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('NET10 两个主机各走不同代理账号；连接中改其中一个：互不污染，运行中的连接不换代理和身份', () async {
      final f = fixture!;
      final proxyB = await Socks5Fixture.start(
        username: 'account-b',
        password: 'secret-b',
        names: {'edge-b.internal': (host: f.edgeHost, port: f.edgePort)},
      );
      addTearDown(proxyB.close);
      final hostA = targetViaDante('net10-a');
      final hostB = HostProfile({
        'id': 'net10-b',
        'label': 'net10-b',
        'hostname': 'edge-b.internal',
        'port': 22,
        'username': f.user,
        'password': f.password,
        'authMethod': 'password',
        'protocol': 'ssh',
        'proxyConfig': {
          'type': 'socks5',
          'host': proxyB.host,
          'port': proxyB.port,
          'username': 'account-b',
          'password': 'secret-b',
        },
      });
      final vault = container.read(vaultControllerProvider.notifier);
      await vault.upsertHost(hostA);
      await vault.upsertHost(hostB);
      final verify = gatedVerifier({
        f.targetName: f.targetFingerprint,
        'edge-b.internal': f.edgeFingerprint,
      });

      // A 卡在指纹确认时，B 同时连；再把 A 的代理改成 B 的账号、用户名改掉。
      final held = hold();
      final connectingA = controller.connect(hostA, verify);
      await held.reached;
      await controller.connect(hostB, verify);
      await vault.upsertHost(HostProfile({
        ...hostA.data,
        'username': 'nobody',
        'proxyConfig': hostB.data['proxyConfig'],
      }));
      held.release();
      await connectingA;

      final sessionA =
          controller.state.sessions.firstWhere((s) => s.host.id == hostA.id);
      final sessionB =
          controller.state.sessions.firstWhere((s) => s.host.id == hostB.id);
      expect(await runInSession(sessionA, 'hostname'), 'target',
          reason: 'A 按开始连接时的路线走 dante，用的是 A 的代理账号');
      expect(await runInSession(sessionA, 'whoami'), f.user);
      expect(await runInSession(sessionB, 'hostname'), 'ssh-edge');
      expect(
          proxyB.attempts
              .map((a) => '${a.username}/${a.password}->${a.requestedHost}'),
          ['account-b/secret-b->edge-b.internal'],
          reason: 'B 的代理只见过 B 自己的账号和目标');

      // 连接回写（最近连接时间、系统识别）落盘后，A 的编辑还在。
      await Future<void>.delayed(const Duration(seconds: 2));
      final savedA =
          (await vault.ready()).hosts.firstWhere((h) => h.id == hostA.id);
      expect(savedA.username, 'nobody');
      expect((savedA.data['proxyConfig'] as Map)['username'], 'account-b');

      // A 断线自动恢复：沿用原路线（dante + A 的账号 + 原用户名），不拿改过的配置。
      await killSessions('target');
      await waitUntil(() => !sessionA.connected);
      await controller.reconnectDisconnected();
      final restoredA =
          controller.state.sessions.firstWhere((s) => s.host.id == hostA.id);
      expect(identical(restoredA, sessionA), isFalse);
      expect(await runInSession(restoredA, 'hostname'), 'target');
      expect(await runInSession(restoredA, 'whoami'), f.user);
      expect(proxyB.attempts, hasLength(1), reason: '恢复没有改走 B 的代理');
      expect(await runInSession(sessionB, 'hostname'), 'ssh-edge',
          reason: 'B 全程不受影响');

      // 新开一次 A：这才用上改过的配置（B 的代理账号 + 新用户名）。
      await expectLater(controller.connect(hostA, verify), throwsA(anything));
      expect(proxyB.attempts, hasLength(2));
      expect(proxyB.attempts.last.username, 'account-b');
      expect(proxyB.attempts.last.requestedHost, f.targetName);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('断线后借这条连接开的端口转发失效：本机端口关掉，不改走别的路线；条目标成已停止（R24）', () async {
      final f = fixture!;
      await controller.connect(
          edgeHost({'id': 'forward-owner'}), verifyByLogicalName);
      final session = controller.state.sessions.single;
      final forwards = container.read(portForwardControllerProvider.notifier);
      await forwards.startLocal(
        session: session,
        localPort: 0,
        remoteHost: f.targetName,
        remotePort: f.targetPort,
      );
      final port =
          container.read(portForwardControllerProvider).single.localPort;
      Future<String> banner() async {
        final Socket socket;
        try {
          socket = await Socket.connect('127.0.0.1', port);
        } on SocketException {
          return ''; // 本机端口已经关了，连不上
        }
        try {
          final first = await socket.first.timeout(const Duration(seconds: 3));
          return String.fromCharCodes(first);
        } on StateError {
          return ''; // 一个字节都没收到就被关了
        } finally {
          socket.destroy();
        }
      }

      expect(await banner(), startsWith('SSH-2.0-'), reason: '转发正常时经边缘到达目标');
      await killSessions('ssh-edge');
      await waitUntil(() => !session.connected);
      final watch = Stopwatch()..start();
      expect(await banner(), isEmpty, reason: '断线后转发不能再通');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      final item = container.read(portForwardControllerProvider).single;
      expect(item.running, isFalse, reason: '条目留在列表里，标成已停止');
      expect(item.endedReason, contains('不会自动重开'));
      await expectLater(
          Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()),
          reason: '本机端口已经关掉，不是「连上又被挂断」');
      await forwards.stop(item.id);
      expect(container.read(portForwardControllerProvider), isEmpty);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('无全局跳板池：两条经同一跳板的连接各有自己的跳板连接；关一条不影响另一条', () async {
      final vault = container.read(vaultControllerProvider.notifier);
      final edge = edgeHost({'id': 'pool-edge', 'label': 'edge'});
      final chained = HostProfile({
        ...targetViaProxy(const {}).data,
        'id': 'pool-target',
        'proxyConfig': null,
        'hostChain': {
          'hostIds': ['pool-edge'],
        },
      });
      await vault.upsertHost(edge);
      await vault.upsertHost(chained);
      await controller.connect(chained, verifyByLogicalName);
      await controller.connect(chained, verifyByLogicalName);
      final [a, b] = controller.state.sessions;
      expect(await sshdConnections('ssh-edge'), 2, reason: '每条终端连接自己连一次跳板，不共用');
      expect(await sshdConnections('target'), 2);

      await controller.close(0);
      await eventually(
          () async => await sshdConnections('ssh-edge') == 1, '关掉的那条的跳板连接被释放');
      expect(await sshdConnections('target'), 1);
      expect(await runInSession(b, 'hostname'), 'target');
      expect(a.connected, isFalse);
      await controller.close(0);
      await eventually(
          () async => await sshdConnections('ssh-edge') == 0, '全部关掉后跳板上不留连接');
      expect(await sshdConnections('target'), 0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('LIFE06（连接层部分）100 轮连接/取消/断线恢复/关闭/销毁：fd 与服务器连接不逐轮增长', () async {
      final f = fixture!;
      final vault = container.read(vaultControllerProvider.notifier);
      final edge = edgeHost({'id': 'life-edge', 'label': 'edge'});
      final chained = HostProfile({
        ...targetViaProxy(const {}).data,
        'id': 'life-target',
        'proxyConfig': null,
        'hostChain': {
          'hostIds': ['life-edge'],
        },
      });
      await vault.upsertHost(edge);
      await vault.upsertHost(chained);
      final verify = gatedVerifier({
        '127.0.0.1': f.edgeFingerprint,
        f.targetName: f.targetFingerprint,
      });
      // 用 lsof 数本进程的数字 fd。macOS 上用 Dart 列 /dev/fd 会碰到列目录自己开的那个 fd，直接报 EBADF。
      int openFds() {
        final result = Process.runSync('lsof', ['-p', '$pid', '-F', 'f']);
        return (result.stdout as String)
            .split('\n')
            .where((line) => RegExp(r'^f\d+$').hasMatch(line))
            .length;
      }

      Future<void> round(int i) async {
        switch (i % 5) {
          case 0: // 连上 → 关标签
            await controller.connect(edge, verify);
            await controller.close(0);
          case 1: // 指纹确认挂着时取消，确认迟到
            final held = hold();
            final connecting = controller.connect(edge, verify);
            await held.reached;
            controller.cancelPendingConnection(
                controller.state.pendingConnections.single.id);
            await connecting;
            held.release();
          case 2: // 断线 → 恢复 → 关标签
            await controller.connect(edge, verify);
            final old = controller.state.sessions.single;
            await killSessions('ssh-edge');
            await waitUntil(() => !old.connected);
            await controller.reconnectDisconnected();
            expect(controller.state.sessions.single.connected, isTrue);
            await controller.close(0);
          case 3: // 经跳板到目标 → 关标签
            await controller.connect(chained, verify);
            await controller.close(0);
          case 4: // 连着的时候整个 controller 销毁（应用退出）
            await controller.connect(chained, verify);
            container.dispose();
            open();
        }
      }

      for (var i = 0; i < 5; i++) {
        await round(i); // 预热：让 VM 和 DNS 之类的一次性资源先分配好
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final baseFds = openFds();
      final samples = <String>[];
      // 默认 100 轮；看内存是否走平时可以设 R08_LIFE06_ROUNDS=500 跑长一点。
      final rounds =
          int.tryParse(Platform.environment['R08_LIFE06_ROUNDS'] ?? '') ?? 100;
      for (var i = 0; i < rounds; i++) {
        await round(i);
        if ((i + 1) % (rounds ~/ 5) == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          final edgeConns = await sshdConnections('ssh-edge');
          final targetConns = await sshdConnections('target');
          samples.add('round=${i + 1} fds=${openFds()} (基线 $baseFds) '
              'edge=$edgeConns target=$targetConns '
              'rss=${(ProcessInfo.currentRss / 1048576).toStringAsFixed(1)}MB');
          expect(edgeConns, 0, reason: samples.last);
          expect(targetConns, 0, reason: samples.last);
        }
      }
      // ignore: avoid_print
      print('LIFE06 采样：\n${samples.join('\n')}');
      expect(openFds(), lessThanOrEqualTo(baseFds + 3),
          reason: 'fd 逐轮增长：\n${samples.join('\n')}');
    }, skip: skip, timeout: const Timeout(Duration(minutes: 6)));
  });

  group('R09 所有 SSH 入口走同一条路线、私钥与信任（真实 OpenSSH）', () {
    late ProviderContainer container;
    late SessionController controller;
    late RecordingDialer dialer;

    setUp(() async {
      if (fixture == null) return;
      useMemorySecureStorage();
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();
      dialer = RecordingDialer();
      container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        sshServiceProvider.overrideWithValue(SshService(dialer: dialer.call)),
      ]);
      controller = container.read(sessionControllerProvider.notifier);
    });

    tearDown(() async {
      if (fixture == null) return;
      container.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });

    /// 建好终端后依次用终端、SFTP、服务器监控、系统管理、本地端口转发访问同一台主机。
    /// 断言：手机只拨了入口一次；目标机上自始至终只有这一条 TCP 连接——没有任何入口自己另开一条。
    Future<void> everyEntryUsesTheRoute(
      HostProfile target,
      List<HostProfile> jumps, {
      required String expectedHostname,
      required String targetContainer,
      required String entry,
    }) async {
      final vault = container.read(vaultControllerProvider.notifier);
      for (final host in [...jumps, target]) {
        await vault.upsertHost(host);
      }
      expect(await sshdConnections(targetContainer), 0);
      expect(await controller.connect(target, verifyByLogicalName), isTrue);
      final session = controller.state.sessions.single;

      expect(await runInSession(session, 'hostname'), expectedHostname,
          reason: '终端');
      final listing = await SftpService(session).list('/etc');
      expect(listing.map((e) => e.name), contains('hostname'), reason: 'SFTP');
      final info = await ServerMonitorService().detect(session);
      expect(info.platform, isNotEmpty, reason: '服务器监控：识别');
      await ServerMonitorService().poll(session);
      final processes = await SystemManagementService().listProcesses(session);
      expect(processes, isNotEmpty, reason: '系统管理：进程列表');
      expect(await sshdConnections(targetContainer), 1,
          reason: '终端、SFTP、监控、系统管理都在同一条 SSH 连接里，没有谁另开一条');

      final forwards = container.read(portForwardControllerProvider.notifier);
      await forwards.startLocal(
        session: session,
        localPort: 0,
        remoteHost: '127.0.0.1',
        remotePort: 22,
      );
      final port =
          container.read(portForwardControllerProvider).single.localPort;
      final socket = await Socket.connect('127.0.0.1', port);
      final banner = Completer<List<int>>();
      final reading = socket.listen((chunk) {
        if (!banner.isCompleted) banner.complete(chunk);
      });
      expect(
          String.fromCharCodes(
              await banner.future.timeout(const Duration(seconds: 3))),
          startsWith('SSH-2.0-'),
          reason: '端口转发：经目标机转到它自己的 22 端口');
      // 转发连接还开着时再数：多出来的一条是目标机上从 127.0.0.1 连回自己 22 端口的那条，
      // 不是手机另开的。
      expect(await sshdConnections(targetContainer), 2);
      await reading.cancel();
      socket.destroy();

      expect(dialer.dials, [entry], reason: '手机只拨了入口一次，没有任何入口直连');
      await forwards
          .stop(container.read(portForwardControllerProvider).single.id);
      await controller.close(0);
    }

    test('RTE04 经 dante 代理：终端、SFTP、监控、系统管理、端口转发都在这一条连接里', () async {
      final f = fixture!;
      await everyEntryUsesTheRoute(
        targetViaProxy({
          'type': 'socks5',
          'host': f.socksAuthHost,
          'port': f.socksAuthPort,
          'username': f.socksUser,
          'password': f.socksPassword,
        }),
        const [],
        expectedHostname: 'target',
        targetContainer: 'target',
        entry: '${f.socksAuthHost}:${f.socksAuthPort}',
      );
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('RTE04 经边缘跳板：同上，手机只拨边缘机', () async {
      final f = fixture!;
      final edge = edgeHost({'id': 'rte04-edge', 'label': 'edge'});
      await everyEntryUsesTheRoute(
        HostProfile({
          ...targetViaProxy(const {}).data,
          'id': 'rte04-target',
          'proxyConfig': null,
          'hostChain': {
            'hostIds': ['rte04-edge'],
          },
        }),
        [edge],
        expectedHostname: 'target',
        targetContainer: 'target',
        entry: '${f.edgeHost}:${f.edgePort}',
      );
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('RTE04 直连：同上，手机只拨目标本身', () async {
      final f = fixture!;
      await everyEntryUsesTheRoute(
        edgeHost({'id': 'rte04-direct'}),
        const [],
        expectedHostname: 'ssh-edge',
        targetContainer: 'ssh-edge',
        entry: '${f.edgeHost}:${f.edgePort}',
      );
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('服务器没开 SFTP：10 秒内报清楚原因，不无限转圈；终端连接不受影响', () async {
      final f = fixture!;
      final vault = container.read(vaultControllerProvider.notifier);
      final edge = edgeHost({'id': 'nosftp-edge', 'label': 'edge'});
      final hop3 = HostProfile({
        'id': 'nosftp-hop3',
        'label': 'hop3',
        'hostname': f.hop3Name,
        'port': f.hop3Port,
        'username': f.user,
        'password': f.password,
        'authMethod': 'password',
        'protocol': 'ssh',
        'hostChain': {
          'hostIds': ['nosftp-edge'],
        },
      });
      await vault.upsertHost(edge);
      await vault.upsertHost(hop3);
      expect(await controller.connect(hop3, verifyByLogicalName), isTrue);
      final session = controller.state.sessions.single;
      final watch = Stopwatch()..start();
      Object? error;
      try {
        await SftpService(session).list('/');
      } catch (e) {
        error = e;
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 13)));
      expect('$error', contains('服务器没有回应 SFTP'));
      expect(await runInSession(session, 'hostname'), 'ssh-hop3');
      await controller.close(0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('SEC06 加密私钥：口令对能登录；口令错、密文被改都在拨号前拒绝', () async {
      final f = fixture!;
      final dir = await Directory.systemTemp.createTemp('shun-sec06-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/id')..writeAsStringSync(f.privateKeyPem);
      await Process.run('chmod', ['600', file.path]);
      final reencrypt = await Process.run('ssh-keygen',
          ['-q', '-p', '-P', '', '-N', 'right-pass', '-f', file.path]);
      expect(reencrypt.exitCode, 0, reason: '${reencrypt.stderr}');
      final encrypted = file.readAsStringSync();
      expect(encrypted, contains('OPENSSH PRIVATE KEY'));

      final lines = const LineSplitter().convert(encrypted.trim());
      final blob = base64.decode(lines.sublist(1, lines.length - 1).join());
      blob[blob.length - 72] ^= 0xff; // 私钥种子里的一个字节
      final tampered =
          [lines.first, base64.encode(blob), lines.last].join('\n');

      Future<Object?> login(String pem, String passphrase) async {
        final host = edgeHost({
          'id': 'sec06',
          'authMethod': 'key',
          'password': null,
          'identityFileId': 'k',
        });
        final key = SshKeyProfile({
          'id': 'k',
          'label': 'k',
          'privateKey': pem,
          'passphrase': passphrase
        });
        try {
          final session = await SshService(dialer: dialer.call).connect(
            terminal: GhosttyTerminalAdapter(),
            sessionId: 'sec06',
            host: host,
            hosts: [host],
            keys: [key],
            verifyHostKey: verifyByLogicalName,
          );
          final name = await runInSession(session, 'hostname');
          await session.close();
          return name;
        } catch (error) {
          return error;
        }
      }

      expect(await login(encrypted, 'right-pass'), 'ssh-edge');
      expect(dialer.dials, hasLength(1));

      final wrong = await login(encrypted, 'wrong-pass');
      expect('$wrong', contains('私钥口令不对'));
      final damaged = await login(tampered, 'right-pass');
      expect('$damaged', contains('私钥内容已损坏'));
      expect(dialer.dials, hasLength(1), reason: '口令错、密文被改时一次都没拨');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('R26 F25 凭据「SSH 密钥 + 密码」：服务器要先公钥再密码时登得进；只给一样登不进', () async {
      final f = fixture!;
      final key = SshKeyProfile(
          {'id': 'k', 'label': 'k', 'privateKey': f.privateKeyPem});
      // 主机自己的用户名、密码、私钥都不对或没有：能登进去只能是用了身份里的。
      Future<Object?> login(Map<String, dynamic> identity) async {
        final host = edgeHost({
          'id': 'f25',
          'username': 'nobody-here',
          'authMethod': 'auto',
          'password': null,
          'identityId': 'i',
        });
        try {
          final session = await SshService().connect(
            terminal: GhosttyTerminalAdapter(),
            sessionId: 'f25',
            host: host,
            hosts: [host],
            keys: [key],
            identities: [
              {'id': 'i', 'label': 'i', 'username': 'twostep', ...identity},
            ],
            verifyHostKey: verifyByLogicalName,
          );
          final name = await runInSession(session, 'whoami');
          await session.close();
          return name;
        } catch (error) {
          return error;
        }
      }

      expect(
        await login(
            {'authMethod': 'key', 'keyId': 'k', 'password': f.password}),
        'twostep',
      );
      expect('${await login({'authMethod': 'key', 'keyId': 'k'})}',
          contains('登录被拒绝'),
          reason: '只有公钥：第二步没有密码可发');
      expect(
          '${await login({'authMethod': 'password', 'password': f.password})}',
          contains('登录被拒绝'),
          reason: '只有密码：服务器要先过公钥');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('SEC04 信任按逻辑名：同一台机器换个名字要重新核对；只改大小写或用户名不用', () async {
      final f = fixture!;
      var knownHosts = <Map<String, dynamic>>[];
      final prompts = <String>[];
      Future<bool> verify(HostProfile host, String type, String fp) =>
          verifyHostKeyWithKnownHosts(
            knownHosts: knownHosts,
            hostname: host.hostname,
            port: host.port,
            keyType: type,
            fingerprint: fp,
            confirmNew: () async {
              prompts.add(host.hostname);
              return fp == f.edgeFingerprint;
            },
            onChanged: (_) async => false,
            save: (value) async => knownHosts = value,
          );
      Future<void> connectAs(Map<String, Object?> extra) async {
        final host = edgeHost(extra);
        final session = await SshService().connect(
          terminal: GhosttyTerminalAdapter(),
          sessionId: 'sec04',
          host: host,
          hosts: [host],
          verifyHostKey: verify,
        );
        await session.close();
      }

      await connectAs({'hostname': 'localhost'});
      expect(prompts, ['localhost'], reason: '第一次见要核对');
      await connectAs({'hostname': 'LOCALHOST'});
      expect(prompts, ['localhost'], reason: '只是大小写不同，不再问');

      Object? wrongUser;
      try {
        await connectAs({'hostname': 'localhost', 'username': 'nobody-here'});
      } catch (error) {
        wrongUser = error;
      }
      expect('$wrongUser', contains('登录被拒绝'),
          reason: '换了用户名：信任照旧（没再问），登录按新用户名进行');
      expect(prompts, ['localhost']);

      await connectAs({'hostname': '127.0.0.1'});
      expect(prompts, ['localhost', '127.0.0.1'], reason: '同一台机器的另一个名字不隐式沿用信任');
      expect(knownHosts.map((e) => e['hostname']), ['localhost', '127.0.0.1']);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('R10 测试连接（真实 OpenSSH）', () {
    Future<({List<ConnectionStep> steps, Object? error, ProbeOutcome? outcome})>
        probe(HostProfile host, List<HostProfile> hosts,
            {HostKeyVerifier? verify,
            void Function(ConnectionAttempt)? onStart}) async {
      final steps = <ConnectionStep>[];
      final attempt = ConnectionAttempt(onStage: (s) => steps.add(s.step));
      onStart?.call(attempt);
      try {
        final outcome = await SshService().probe(
          host: host,
          hosts: hosts,
          verifyHostKey: verify ?? verifyByLogicalName,
          attempt: attempt,
        );
        return (steps: steps, error: null, outcome: outcome);
      } catch (error) {
        return (steps: steps, error: error, outcome: null);
      }
    }

    test('经 dante：阶段是 经代理 → 握手 → 检查 PTY；远端真的分配了 /dev/pts；结束后服务器上不留连接',
        () async {
      final f = fixture!;
      final host = targetViaProxy({
        'type': 'socks5',
        'host': f.socksAuthHost,
        'port': f.socksAuthPort,
        'username': f.socksUser,
        'password': f.socksPassword,
      });
      final result = await probe(host, [host]);
      expect(result.error, isNull, reason: '${result.error}');
      expect(result.steps,
          [ConnectionStep.proxy, ConnectionStep.handshake, ConnectionStep.pty]);
      expect(result.outcome!.tty, matches(RegExp(r'^/dev/pts/\d+$')),
          reason: '真实 PTY，不是本地回显');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await sshdConnections('target'), 0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('经跳板：逐跳阶段；目标上只执行了一条命令（tty），没开 shell，也没执行启动命令', () async {
      Future<String> onTarget(String command) async {
        final result = await Process.run('docker', [
          'compose', '-f', 'tool/fixture-environment/compose.yaml', 'exec',
          '-T', 'target', 'sh', '-c', command, //
        ]);
        return '${result.stdout}'.trim();
      }

      await onTarget('rm -f /home/fixture/probe-startup.log');
      final edge = edgeHost({'id': 'probe-edge', 'label': 'edge'});
      final target = HostProfile({
        ...targetViaProxy(const {}).data,
        'id': 'probe-target',
        'proxyConfig': null,
        'hostChain': {
          'hostIds': ['probe-edge'],
        },
        'startupCommand': 'echo started >> ~/probe-startup.log',
      });
      final before = await sshdLog('target');
      final result = await probe(target, [edge, target]);
      expect(result.error, isNull, reason: '${result.error}');
      expect(result.steps, [
        ConnectionStep.dial,
        ConnectionStep.handshake,
        ConnectionStep.forward,
        ConnectionStep.handshake,
        ConnectionStep.pty,
      ]);
      final log = (await newLines('target', before)).join('\n');
      expect(log, contains('Starting session: command'));
      expect(log, isNot(contains('Starting session: shell')),
          reason: '测试连接不打开交互式 shell（不会触发 .bashrc 里的 tmux）');
      expect(
          await onTarget(
              'test -e /home/fixture/probe-startup.log && echo yes || echo no'),
          'no',
          reason: '测试连接不得执行启动命令');
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('指纹对不上：在握手阶段失败、认证前断开，不能用测试入口绕过', () async {
      final before = await sshdLog('ssh-edge');
      final result = await probe(edgeHost({'id': 'probe-bad-key'}), const [],
          verify: (_, __, ___) async => false);
      expect(result.error, isA<RouteHopException>());
      expect('${result.error}', contains('主机指纹没有通过校验'));
      expect(result.steps.last, ConnectionStep.handshake);
      final log = (await newLines('ssh-edge', before)).join('\n');
      expect(log, isNot(contains('Accepted')));
      expect(log, isNot(contains('Failed')));
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('指纹确认挂着时停止：马上结束，服务器上不留连接', () async {
      final gate = Completer<bool>();
      final reached = Completer<void>();
      ConnectionAttempt? attempt;
      final running = probe(
        edgeHost({'id': 'probe-cancel'}),
        const [],
        verify: (host, type, fp) async {
          reached.complete();
          return gate.future;
        },
        onStart: (a) => attempt = a,
      );
      await reached.future;
      expect(await sshdConnections('ssh-edge'), 1);
      attempt!.cancel();
      final result = await running;
      expect(result.error, isA<ConnectionCancelledException>());
      gate.complete(true);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await sshdConnections('ssh-edge'), 0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));
  });

  // R19 / TER09、GST04、SEC10：粘贴在真实 OpenSSH + 真 bash（readline）上到底会不会执行，核对粘贴预览里的说法：
  // bracketed paste 开着时 bash 等回车；关着时前面各行粘贴即执行；断线、恢复后不补发。
  // 放在这个文件里而不是单独一个文件：同一个测试环境，并行跑时别的测试数 ssh-edge 的连接、读它的日志，会被这里的会话搅乱。
  group('R19 粘贴到真 bash', () {
    /// 登录后换成 bash（登录 shell 是 busybox sh，不支持 bracketed paste），等提示符出来。
    Future<void> startBash(TerminalSessionAdapter terminal) async {
      await waitUntil(() => terminal.allText().trim().isNotEmpty);
      terminal.sendText("exec bash --norc --noprofile; PS1='r19\$ '\r");
      terminal.sendText('echo BASH-\$((40+2))\r');
      await waitUntil(() => terminal.allText().contains('BASH-42'));
    }

    Future<String> files() =>
        remote('cd; ls r19-* 2>/dev/null | tr "\\n" " "').then((v) => v.trim());

    for (final MapEntry(key: engine, value: newTerminal)
        in <String, TerminalSessionAdapter Function()>{
      'Ghostty': GhosttyTerminalAdapter.new,
    }.entries) {
      Future<TerminalSessionAdapter> bash() async {
        await remote('rm -f ~/r19-*');
        final terminal = newTerminal();
        final session = await connect(edgeHost({}), terminal: terminal);
        addTearDown(() async {
          await session.close();
          terminal.dispose();
        });
        await startBash(terminal);
        return terminal;
      }

      test('$engine：bracketed paste 开着（bash 默认）：多行进了输入行、没执行；按回车才执行', () async {
        final terminal = await bash();
        await waitUntil(() => terminal.bracketedPasteMode);
        terminal.paste('touch ~/r19-a\ntouch ~/r19-b');
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(await files(), isEmpty, reason: 'bash 等着回车，没执行');

        terminal.sendText('\r');
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(await files(), 'r19-a r19-b');
      }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

      test('$engine：bracketed paste 关着：除了最后一行，前面各行粘贴即执行', () async {
        final terminal = await bash();
        terminal.sendText("bind 'set enable-bracketed-paste off'\r");
        terminal.sendText('echo OFF-\$((40+3))\r');
        await waitUntil(() => terminal.allText().contains('OFF-43'));
        await waitUntil(() => !terminal.bracketedPasteMode);

        terminal.paste('touch ~/r19-c\ntouch ~/r19-d');
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(await files(), 'r19-c', reason: '第一行粘贴时就执行了');
      }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

      test('$engine：伪造的结束标记、Ctrl-C 被挡掉；但这只是清洗，按回车照样执行', () async {
        final terminal = await bash();
        await waitUntil(() => terminal.bracketedPasteMode);
        terminal.paste('touch ~/r19-e\x1b[201~\ntouch ~/r19-f\x03');
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(await files(), isEmpty, reason: '伪造的结束标记没能提前结束粘贴');
        terminal.sendText('\r');
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        expect(await files(), contains('r19-e'), reason: '按了回车照样执行：粘贴清洗不等于不执行');
      }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));
    }

    test('断线：发不出去；恢复成新连接后不补发；旧目标再发也不行', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();
      final container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
      ]);
      addTearDown(container.dispose);
      final controller = container.read(sessionControllerProvider.notifier);
      await remote('rm -f ~/r19-*');
      await controller.connect(edgeHost({}), verifyByLogicalName);
      final old = controller.state.sessions.single;
      addTearDown(() async {
        for (final session in [...controller.state.sessions]) {
          await session.close();
        }
      });
      await startBash(old.terminal);

      await killEdgeSessions();
      await waitUntil(() => !old.connected);
      expect(
        () => controller.pasteInto(old, 'touch ~/r19-lost', enter: true),
        throwsA(isA<TerminalTargetChangedException>()),
      );

      await controller.reconnectDisconnected();
      await waitUntil(() => controller.state.sessions
          .any((s) => s.id == old.id && s.connected && !identical(s, old)));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await files(), isEmpty, reason: '恢复后没有补发断线时的粘贴');
      expect(
        () => controller.pasteInto(old, 'touch ~/r19-lost', enter: true),
        throwsA(isA<TerminalTargetChangedException>().having(
            (e) => e.problem, 'problem', TerminalTargetProblem.replaced)),
      );
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));
  });

  // R24：文件、监控、系统管理、端口转发借标签上那条 SSH。不用网络的部分在 r24_borrowers_test.dart。
  group('R24 借用者跟着连接走（真实 OpenSSH）', () {
    late ProviderContainer container;
    late SessionController controller;
    late RecordingDialer dialer;

    setUp(() async {
      if (fixture == null) return;
      useMemorySecureStorage();
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();
      dialer = RecordingDialer();
      container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        sshServiceProvider.overrideWithValue(SshService(dialer: dialer.call)),
      ]);
      controller = container.read(sessionControllerProvider.notifier);
    });

    tearDown(() async {
      if (fixture == null) return;
      container.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });

    Future<void> eventually(FutureOr<bool> Function() condition, String what,
        {Duration timeout = const Duration(seconds: 15)}) async {
      final deadline = DateTime.now().add(timeout);
      while (!await condition()) {
        if (DateTime.now().isAfter(deadline)) fail('等待超时：$what');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    test('REG01 经跳板：终端 + 文件页开着时目标断线，标签照常自动恢复；旧一代的跳板连接被关掉', () async {
      final vault = container.read(vaultControllerProvider.notifier);
      final edge = edgeHost({'id': 'reg01-edge', 'label': 'edge'});
      final host = HostProfile({
        ...targetViaProxy(const {}).data,
        'id': 'reg01-target',
        'proxyConfig': null,
        'hostChain': {
          'hostIds': ['reg01-edge'],
        },
      });
      await vault.upsertHost(edge);
      await vault.upsertHost(host);
      expect(await controller.connect(host, verifyByLogicalName), isTrue);
      final old = controller.state.sessions.single;
      await SftpService(old).list('/etc');
      expect(await sshdConnections('ssh-edge'), 1);
      expect(await sshdConnections('target'), 1);

      // 只杀目标上的会话：目标 client 断了，跳板 client 还活着。修之前 abort 在关目标 client 时抛错，
      // 跳板永远不关、标签不进自动恢复。
      await killSessions('target');
      await eventually(() {
        final now = controller.state.sessions.single;
        return !identical(now, old) && now.connected;
      }, '标签自动恢复成新连接');
      await eventually(
          () async => await sshdConnections('ssh-edge') == 1, '跳板上只剩新一代的连接');
      expect(await sshdConnections('target'), 1);
      expect(old.sshClients.every((c) => c.isClosed), isTrue,
          reason: '旧一代的目标和跳板 client 都关了');
      await controller.close(0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('上传到一半断线：几秒内报「结果未知」，不再永远等；同一个文件页再列目录报「已断开」', () async {
      final f = fixture!;
      final host = edgeHost({'id': 'r24-upload'});
      await container.read(vaultControllerProvider.notifier).upsertHost(host);
      expect(await controller.connect(host, verifyByLogicalName), isTrue);
      final old = controller.state.sessions.single;
      final sftp = SftpService(old);
      await sftp.list('/tmp');
      final bytes = StreamController<Uint8List>();
      // 修之前：断线后这里 15 秒都不返回（dartssh2 的 SFTP 不再回复挂着的请求）。
      final upload = expectLater(
          sftp.writeStream('/tmp/r24-upload.bin', bytes.stream),
          throwsA(isA<OutcomeUnknown>()));
      bytes.add(Uint8List(64 * 1024));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await killSessions('ssh-edge');
      // 从会话被杀算起，不算 `docker compose exec` 自己的耗时：空闲时量到 0.1–1.4 秒，全量并行、整机卡顿时更久，
      // 以前算进 8 秒里，10-21 全量超过一次。App 报错和 exec 返回几乎同时（10-26 量 5 次都 ≤ 1 ms）。
      final watch = Stopwatch()..start();
      bytes.add(Uint8List(64 * 1024));
      await upload.timeout(const Duration(seconds: 8));
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      await expectLater(sftp.list('/tmp').timeout(const Duration(seconds: 5)),
          throwsA(isA<ConnectionGone>()));
      expect(dialer.dials.toSet(), {'${f.edgeHost}:${f.edgePort}'},
          reason: '借用者自己没有另拨任何地方');
      await bytes.close();
      await controller.close(0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    /// 本机端口上读一行 SSH 版本标识；端口已关、连上就被挂断都返回空串。
    Future<String> banner(int port) async {
      final Socket socket;
      try {
        socket = await Socket.connect('127.0.0.1', port);
      } on SocketException {
        return '';
      }
      try {
        final first = await socket.first.timeout(const Duration(seconds: 3));
        return String.fromCharCodes(first);
      } on StateError {
        return '';
      } finally {
        socket.destroy();
      }
    }

    // 同一套检查在三条路线上各跑一遍。[entry] 是本机唯一该拨的地址（RTE04），
    // [lastHop] 是断线时杀会话的容器（标签最终登录的那台）。
    void matrix(
      String route, {
      required HostProfile Function() host,
      List<HostProfile> Function()? also,
      required String Function() entry,
      required String lastHop,
    }) {
      test('$route：浏览、预览上限、上传下载、取消、转发 / 监控 / 系统管理；断线后各自明确失败，换代后不接到新连接上',
          () async {
        final vault = container.read(vaultControllerProvider.notifier);
        for (final extra in also?.call() ?? const <HostProfile>[]) {
          await vault.upsertHost(extra);
        }
        final profile = host();
        await vault.upsertHost(profile);
        expect(await controller.connect(profile, verifyByLogicalName), isTrue);
        final old = controller.state.sessions.single;
        final sftp = SftpService(old);
        final monitor = ServerMonitorService();
        final system = SystemManagementService();
        final forwards = container.read(portForwardControllerProvider.notifier);
        final dir = '/tmp/r24-${route.toLowerCase()}';
        final keep = '$dir/keep.txt';
        Stream<Uint8List> text(String value) =>
            Stream.value(Uint8List.fromList(utf8.encode(value)));

        // 浏览、上传、下载
        await runInSession(old, 'rm -rf $dir');
        await sftp.ensureDirectory(dir);
        await writeStreamAtomically(sftp, keep, text('original'),
            totalBytes: 8);
        expect((await sftp.list(dir)).map((e) => e.name), contains('keep.txt'));
        expect(utf8.decode(await sftp.readBounded(keep)), 'original');
        await expectLater(
            writeStreamAtomically(sftp, keep, text('other'), totalBytes: 5),
            throwsA(isA<TargetExists>()),
            reason: '没同意替换就不动已有的文件');

        // 预览上限：比上限多 1 字节的文件不读进来
        await runInSession(
            old, 'head -c ${previewLimit + 1} /dev/zero > $dir/big.bin');
        await expectLater(
            sftp.readBounded('$dir/big.bin'), throwsA(isA<PreviewTooLarge>()));

        // 取消：报「已取消」，目标不出现
        final token = TransferCancellationToken();
        final cancelSource = StreamController<Uint8List>();
        final cancelled = expectLater(
            writeStreamAtomically(
                sftp, '$dir/cancelled.bin', cancelSource.stream,
                totalBytes: 1 << 20, cancellationToken: token),
            throwsA(isA<TransferCancelledException>()));
        cancelSource.add(Uint8List(32 * 1024));
        await Future<void>.delayed(const Duration(milliseconds: 300));
        token.cancel();
        await cancelled;
        await cancelSource.close();
        expect(await sftp.fileSize('$dir/cancelled.bin'), isNull);

        // 转发、监控、系统管理都能用（转发到这台自己的 sshd）
        await forwards.startLocal(
            session: old,
            localPort: 0,
            remoteHost: '127.0.0.1',
            remotePort: 22);
        final forward = container.read(portForwardControllerProvider).single;
        expect(await banner(forward.localPort), startsWith('SSH-2.0-'));
        expect((await monitor.poll(old)).memoryTotalBytes, greaterThan(0));
        expect(await system.listProcesses(old), isNotEmpty);

        // 断线：一个覆盖 keep.txt 的上传、一个原地写（编辑器保存那种）都在半路
        final atomicSource = StreamController<Uint8List>();
        final atomic = expectLater(
            writeStreamAtomically(sftp, keep, atomicSource.stream,
                    totalBytes: 1 << 20, replace: true)
                .timeout(const Duration(seconds: 8)),
            throwsA(isA<TransferInterrupted>()));
        final inPlaceSource = StreamController<Uint8List>();
        final inPlace = expectLater(
            sftp
                .writeStream('$dir/in-place.bin', inPlaceSource.stream)
                .timeout(const Duration(seconds: 8)),
            throwsA(isA<OutcomeUnknown>()));
        atomicSource.add(Uint8List(64 * 1024));
        inPlaceSource.add(Uint8List(64 * 1024));
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final watch = Stopwatch()..start();
        await killSessions(lastHop);
        atomicSource.add(Uint8List(64 * 1024));
        inPlaceSource.add(Uint8List(64 * 1024));
        await atomic;
        await inPlace;
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));

        await expectLater(sftp.list(dir), throwsA(isA<ConnectionGone>()));
        await expectLater(monitor.poll(old), throwsA(isA<ConnectionGone>()));
        await expectLater(system.signalProcess(old, 1, ProcessSignal.cont),
            throwsA(isA<ConnectionGone>()),
            reason: '断了以后的改动根本不发');
        await eventually(
            () => !container.read(portForwardControllerProvider).single.running,
            '转发标成已停止');
        expect(await banner(forward.localPort), isEmpty, reason: '本机端口已关');

        // 换代：标签自己恢复成新连接；旧一代的借用者不接到新连接上
        await eventually(() {
          final now = controller.state.sessions.single;
          return !identical(now, old) && now.connected;
        }, '标签自动恢复成新连接', timeout: const Duration(seconds: 30));
        final fresh = controller.state.sessions.single;
        await expectLater(sftp.list(dir), throwsA(isA<ConnectionGone>()),
            reason: '旧的文件页还是旧一代');
        await expectLater(monitor.poll(old), throwsA(isA<ConnectionGone>()));
        expect(forwards.forwardsOn(fresh), isEmpty, reason: '转发不在新连接上自动重开');
        expect(await banner(forward.localPort), isEmpty);
        final again = SftpService(fresh);
        expect(utf8.decode(await again.readBounded(keep)), 'original',
            reason: '断线不重发写入：要覆盖的目标没动过');
        expect((await monitor.poll(fresh)).memoryTotalBytes, greaterThan(0),
            reason: '从新连接重新打开就能用');
        await runInSession(fresh, 'rm -rf $dir');
        expect(dialer.dials.toSet(), {entry()},
            reason: 'RTE04：本机只拨入口（含自动恢复）；借用者没有另拨');
        await forwards.stop(forward.id);
        await controller.close(0);
      }, skip: skip, timeout: const Timeout(Duration(seconds: 120)));
    }

    test('REG01 关标签：文件页、转发、监控开着时关掉，各自报「已断开」，连接真关了，不再拨号', () async {
      final f = fixture!;
      final host = edgeHost({'id': 'r24-close'});
      await container.read(vaultControllerProvider.notifier).upsertHost(host);
      expect(await controller.connect(host, verifyByLogicalName), isTrue);
      final old = controller.state.sessions.single;
      final sftp = SftpService(old);
      final monitor = ServerMonitorService();
      final forwards = container.read(portForwardControllerProvider.notifier);
      await sftp.list('/tmp');
      await monitor.poll(old);
      await forwards.startLocal(
          session: old, localPort: 0, remoteHost: '127.0.0.1', remotePort: 22);
      final forward = container.read(portForwardControllerProvider).single;
      expect(await banner(forward.localPort), startsWith('SSH-2.0-'));
      final dials = dialer.dials.length;

      await controller.close(0);
      await expectLater(sftp.list('/tmp'), throwsA(isA<ConnectionGone>()));
      await expectLater(monitor.poll(old), throwsA(isA<ConnectionGone>()));
      final stopped = container.read(portForwardControllerProvider).single;
      expect(stopped.running, isFalse);
      expect(stopped.endedReason, contains('标签已关闭'));
      expect(await banner(forward.localPort), isEmpty);
      await eventually(() async => await sshdConnections('ssh-edge') == 0,
          '边缘上这条 SSH 连接关掉了');
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(dialer.dials, hasLength(dials), reason: '关了就是关了，没有借用者去重拨');
      expect(dialer.dials.toSet(), {'${f.edgeHost}:${f.edgePort}'});
      await forwards.stop(stopped.id);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    matrix('Direct',
        host: () => edgeHost({'id': 'r24-direct', 'label': 'direct'}),
        entry: () => '${fixture!.edgeHost}:${fixture.edgePort}',
        lastHop: 'ssh-edge');
    matrix('SOCKS',
        host: () => HostProfile({
              ...targetViaProxy({
                'type': 'socks5',
                'host': fixture!.socksAuthHost,
                'port': fixture.socksAuthPort,
                'username': fixture.socksUser,
                'password': fixture.socksPassword,
              }).data,
              'id': 'r24-socks',
            }),
        entry: () => '${fixture!.socksAuthHost}:${fixture.socksAuthPort}',
        lastHop: 'target');
    matrix('Jump',
        also: () => [
              edgeHost({'id': 'r24-jump-edge', 'label': 'edge'})
            ],
        host: () => HostProfile({
              ...targetViaProxy(const {}).data,
              'id': 'r24-jump',
              'proxyConfig': null,
              'hostChain': {
                'hostIds': ['r24-jump-edge'],
              },
            }),
        entry: () => '${fixture!.edgeHost}:${fixture.edgePort}',
        lastHop: 'target');
  });

  group('R25 连接记录（真实 OpenSSH）', () {
    late ProviderContainer container;
    late SessionController controller;
    late RecordingDialer dialer;
    late MemoryConnectionEventStore store;

    setUp(() async {
      if (fixture == null) return;
      useMemorySecureStorage();
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();
      dialer = RecordingDialer();
      store = MemoryConnectionEventStore();
      container = ProviderContainer(overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        sshServiceProvider.overrideWithValue(SshService(dialer: dialer.call)),
        connectionEventStoreProvider.overrideWithValue(store),
      ]);
      controller = container.read(sessionControllerProvider.notifier);
    });

    tearDown(() async {
      if (fixture == null) return;
      container.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });

    List<ConnectionEvent> events() =>
        container.read(connectionEventLogProvider);

    Future<void> eventually(bool Function() condition, String what,
        {Duration timeout = const Duration(seconds: 20)}) async {
      final deadline = DateTime.now().add(timeout);
      while (!condition()) {
        if (DateTime.now().isAfter(deadline)) fail('等待超时：$what');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    /// 存下来的 JSON 和导出的文字里，不该有的一样都没有：密码、代理账号口令、地址、名字。
    Future<void> expectNothingSecret() async {
      final f = fixture!;
      await container.read(connectionEventLogProvider.notifier).ready;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final stored = store.saved!;
      final exported = exportConnectionEvents(events(), now: DateTime.now());
      for (final secret in [
        f.password,
        f.socksUser,
        f.socksPassword,
        f.targetName,
        f.edgeHost,
        f.socksAuthHost,
        'R25-LABEL',
      ]) {
        expect(stored, isNot(contains(secret)), reason: '存盘的里有 $secret');
        expect(exported, isNot(contains(secret)), reason: '导出的里有 $secret');
      }
      expect(exported, isNot(contains('r25-')), reason: '导出不带主机 ID');
    }

    void expectTimesAddUp(ConnectionEvent event) {
      var sum = event.preparation!;
      for (var i = 0; i < event.stages.length; i++) {
        final d = event.stageDuration(i);
        expect(d, isNotNull, reason: '第 $i 个阶段有用时');
        expect(d!.isNegative, isFalse);
        sum += d;
      }
      expect(sum, event.total, reason: '准备 + 各阶段 = 总用时（同一个单调时钟）');
    }

    test('UX10 Direct / SOCKS / Jump 各连一次：阶段和路线对得上，用时加得上，记录不另拨号、不带秘密',
        () async {
      final f = fixture!;
      final vault = container.read(vaultControllerProvider.notifier);
      final direct =
          edgeHost({'id': 'r25-direct', 'label': 'R25-LABEL-direct'});
      final socks = HostProfile({
        ...targetViaProxy({
          'type': 'socks5',
          'host': f.socksAuthHost,
          'port': f.socksAuthPort,
          'username': f.socksUser,
          'password': f.socksPassword,
        }).data,
        'id': 'r25-socks',
        'label': 'R25-LABEL-socks',
      });
      final edge = edgeHost({'id': 'r25-edge', 'label': 'R25-LABEL-edge'});
      final jump = HostProfile({
        ...targetViaProxy(const {}).data,
        'id': 'r25-jump',
        'label': 'R25-LABEL-jump',
        'proxyConfig': null,
        'hostChain': {
          'hostIds': ['r25-edge'],
        },
      });
      for (final host in [direct, socks, edge, jump]) {
        await vault.upsertHost(host);
      }
      for (final host in [direct, socks, jump]) {
        expect(await controller.connect(host, verifyByLogicalName), isTrue);
      }
      expect(dialer.dials, hasLength(3), reason: '三次连接各拨一次入口，记录本身不拨号');

      final byHost = {for (final e in events()) e.hostId: e};
      expect(byHost.keys, ['r25-direct', 'r25-socks', 'r25-jump']);
      for (final e in byHost.values) {
        expect(e.kind, ConnectionEventKind.open);
        expect(e.outcome, ConnectionOutcome.connected);
        expect(e.protocol, HostProtocol.ssh);
        expectTimesAddUp(e);
      }
      List<(ConnectionStep, int)> steps(ConnectionEvent e) =>
          [for (final s in e.stages) (s.step, s.hop)];
      expect(byHost['r25-direct']!.entry, ConnectionEntryKind.direct);
      expect(byHost['r25-direct']!.hopIds, ['r25-direct']);
      expect(steps(byHost['r25-direct']!), [
        (ConnectionStep.dial, 0),
        (ConnectionStep.handshake, 0),
        (ConnectionStep.shell, 0),
      ]);
      expect(byHost['r25-socks']!.entry, ConnectionEntryKind.socks5);
      expect(steps(byHost['r25-socks']!), [
        (ConnectionStep.proxy, 0),
        (ConnectionStep.handshake, 0),
        (ConnectionStep.shell, 0),
      ]);
      expect(byHost['r25-jump']!.hopIds, ['r25-edge', 'r25-jump']);
      expect(steps(byHost['r25-jump']!), [
        (ConnectionStep.dial, 0),
        (ConnectionStep.handshake, 0),
        (ConnectionStep.forward, 0),
        (ConnectionStep.handshake, 1),
        (ConnectionStep.shell, 0),
      ]);

      final exported = exportConnectionEvents(events(), now: DateTime.now());
      expect(exported, contains('手机 → SOCKS5 代理 → 目标'));
      expect(exported, contains('手机 → 跳板 1 → 目标'));
      expect(exported, contains('主机 3'));
      // 握手用时不称 ping、不称延迟：「ping」只在说明里以「不是 ping」出现。
      for (final e in events()) {
        for (final line in connectionStageLines(e, (hop) => 'x')) {
          expect(line.label.toLowerCase(), isNot(contains('ping')));
          expect(line.label, isNot(contains('延迟')));
        }
      }
      await expectNothingSecret();
      for (var i = 0; i < 3; i++) {
        await controller.close(0);
      }
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('UX10 跳板后面的目标密码错：记「失败在目标、服务器拒绝登录」；取消记成取消，不算失败', () async {
      final vault = container.read(vaultControllerProvider.notifier);
      final edge = edgeHost({'id': 'r25-fail-edge', 'label': 'R25-LABEL-edge'});
      final jump = HostProfile({
        ...targetViaProxy(const {}).data,
        'id': 'r25-fail',
        'label': 'R25-LABEL-fail',
        'password': 'R25-LABEL-wrong-password',
        'proxyConfig': null,
        'hostChain': {
          'hostIds': ['r25-fail-edge'],
        },
      });
      await vault.upsertHost(edge);
      await vault.upsertHost(jump);
      await expectLater(controller.connect(jump, verifyByLogicalName),
          throwsA(isA<RouteHopException>()));
      final failed = events().last;
      expect(failed.outcome, ConnectionOutcome.failed);
      expect(failed.failure, ConnectionFailureKind.authFailed);
      expect(failed.failureHop, 1, reason: '第 2 跳（目标）');
      expect(failed.stages.last.step, ConnectionStep.handshake);
      expect(failed.stages.last.hop, 1);
      expectTimesAddUp(failed);

      // 指纹框挂着时点「终止连接」
      final asked = Completer<void>();
      final never = Completer<bool>();
      final pending = controller.connect(edge, (host, algorithm, fp) {
        if (!asked.isCompleted) asked.complete();
        return never.future;
      });
      await asked.future.timeout(const Duration(seconds: 10));
      controller.cancelPendingConnection(controller.state.pendingConnections
          .firstWhere((p) => p.phase == PendingConnectionPhase.connecting)
          .id);
      expect(await pending, isFalse);
      final cancelled = events().last;
      expect(cancelled.hostId, 'r25-fail-edge');
      expect(cancelled.outcome, ConnectionOutcome.cancelled);
      expect(cancelled.failure, isNull);
      expect(cancelled.stages.map((s) => s.step),
          [ConnectionStep.dial, ConnectionStep.handshake]);
      await expectNothingSecret();
      await controller.close(0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('UX10 断线与自动恢复：一条「断开」（连了多久）、一条「自动恢复第 1 次、连上了」；清除立即生效', () async {
      final host = edgeHost({'id': 'r25-drop', 'label': 'R25-LABEL-drop'});
      await container.read(vaultControllerProvider.notifier).upsertHost(host);
      expect(await controller.connect(host, verifyByLogicalName), isTrue);
      final old = controller.state.sessions.single;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await killEdgeSessions();
      await eventually(() {
        final now = controller.state.sessions.single;
        return !identical(now, old) && now.connected;
      }, '标签自动恢复成新连接');
      final kinds = [for (final e in events()) e.kind];
      expect(kinds, [
        ConnectionEventKind.open,
        ConnectionEventKind.drop,
        ConnectionEventKind.restore,
      ]);
      final drop = events()[1];
      expect(drop.dropReason, ConnectionDropReason.closed);
      expect(drop.connectedFor,
          greaterThanOrEqualTo(const Duration(milliseconds: 300)));
      final restore = events()[2];
      expect(restore.attempt, 1);
      expect(restore.outcome, ConnectionOutcome.connected);
      expectTimesAddUp(restore);
      expect(dialer.dials, hasLength(2), reason: '新开一次、恢复一次，没有别的拨号');
      await expectNothingSecret();

      final log = container.read(connectionEventLogProvider.notifier);
      await log.clearHost('r25-drop');
      expect(events(), isEmpty);
      expect(jsonDecode(store.saved!), isEmpty, reason: '清除已经写进文件');
      await controller.close(0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 90)));

    test('R26 在 shell 里 exit：记成「退出」，标签关掉、回到「连接」页，不再拨号', () async {
      final host = edgeHost({'id': 'r26-exit', 'label': 'R26-LABEL-exit'});
      await container.read(vaultControllerProvider.notifier).upsertHost(host);
      expect(await controller.connect(host, verifyByLogicalName), isTrue);
      container.read(homeTabProvider.notifier).state = 1;
      final tab = controller.state.sessions.single;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      controller.typeInto(tab.id, 'exit\r');
      await eventually(() => controller.state.sessions.isEmpty, 'exit 后标签关掉');
      // 真机上是断开当场就重拨；等过第一次退避（1 秒）再看。
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(dialer.dials, hasLength(1), reason: 'exit 不是断线，不去重连');
      expect(controller.state.sessions, isEmpty);
      expect(controller.state.recovering, isEmpty);
      expect(tab.remoteExited, isTrue, reason: 'OpenSSH 先发 exit-status 再关通道');
      expect(container.read(homeTabProvider), 0);
      expect(events().last.dropReason, ConnectionDropReason.exited);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('UX10 「全部断开」后用户点「重新连接」：记成重新连接，不记成自动恢复', () async {
      final host = edgeHost({'id': 'r25-manual', 'label': 'R25-LABEL-manual'});
      await container.read(vaultControllerProvider.notifier).upsertHost(host);
      expect(await controller.connect(host, verifyByLogicalName), isTrue);
      final old = controller.state.sessions.single;
      controller.stopAll(const RestoreHold.untilUser('R25 测试'),
          notice: 'R25 测试');
      await eventually(
          () => !controller.state.sessions.single.connected, '全部断开后标签断了');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(dialer.dials, hasLength(1), reason: '全部断开以后不自动重连');

      await controller.reconnect(old.id, verifyHostKey: verifyByLogicalName);
      await eventually(() {
        final now = controller.state.sessions.single;
        return !identical(now, old) && now.connected;
      }, '点重新连接后连上');
      final attempts = [
        for (final e in events())
          if (e.isAttempt) e,
      ];
      expect([for (final e in attempts) e.kind],
          [ConnectionEventKind.open, ConnectionEventKind.reconnect]);
      expect(attempts.last.outcome, ConnectionOutcome.connected);
      expectTimesAddUp(attempts.last);
      expect(dialer.dials, hasLength(2), reason: '新开一次、点重新连接一次');
      await expectNothingSecret();
      await controller.close(0);
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));
  });
}
