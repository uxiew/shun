// SPDX-License-Identifier: Apache-2.0
//
// RDESK-1..4 真机端到端验收（Pixel 9 Pro / Android arm64-v8a，宿主包 top.xdwa.shun.debug）：
// 1. 真实 libshun_desktop_core.so（16 KiB 对齐）+ DesktopSurfaceChannel（TextureRegistry.SurfaceProducer
//    -> JNI ANativeWindow 零拷贝渲染）+ PosixSocketPair（零 127.0.0.1 TCP 监听端口）+
//    RemoteDesktopWorkspaceScreen（Texture(textureId)、>=48dp 修饰键栏、Ctrl+C 扫描码 + 中文 IME 提交、
//    同屏真 libghostty.so 终端抽屉、< 1s 不透明断流横幅、10 轮开关 FD 零泄漏）；
// 2. 真实 libshun_desktop_core.so RDP（X.224 NLA + CredSSP/NTLMv2 + MCS + DISP 动态缩放 +
//    16bpp RLE 位图 + Fast-Path Alt+Tab & 中文 UTF-16LE + X.224 NLA 降级硬拒）；
// 3. 真实 Android Binder IPC 插件 API v1.1（example.shun.fixture.surface / shun.rustdesk.surface：
//    发现、批准、双向证书校验、openSurfaceSession 跨进程 Surface 渲染 + controlStream 0x81 几何帧、
//    resizeSurfaceSession、closeSurfaceSession 及 PLG04 换签拦截）。

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:plugin_api/plugin_api.dart' hide SessionState;
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/plugins/plugin_discovery.dart';
import 'package:shun/application/plugins/plugin_registry.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/connection/connection_route.dart';
import 'package:shun/domain/desktop/desktop_input_encoder.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/plugins/builtin_plugins.dart';
import 'package:shun/infrastructure/desktop/android_aidl_desktop_engine.dart';
import 'package:shun/infrastructure/desktop/builtin_rust_desktop_engine.dart';
import 'package:shun/infrastructure/plugins/android_plugin_bridge.dart';
import 'package:shun/infrastructure/plugins/plugin_approval_store.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';
import 'package:shun/presentation/desktop/remote_desktop_workspace_screen.dart';
import 'package:shun/presentation/ui/prism_localizations.dart';

const _scenario = String.fromEnvironment(
  'RDESK_SCENARIO',
  defaultValue: 'full',
);
const _surfacePkg = 'example.shun.fixture.surface';
const _surfacePluginId = 'shun.rustdesk.surface';

void _report(String key, Object? value) => debugPrint('RDESK $key=$value');

const _prismDelegates = <LocalizationsDelegate<Object>>[
  ShunPrismLocalizationsDelegate(),
];

Widget _prismBuilder(BuildContext context, Widget? child) => prism.MeasureScope(
      measure: prism.Measure.of(context, 1),
      child: prism.ViewScope(
        size: MediaQuery.sizeOf(context),
        isMobile: true,
        child: child!,
      ),
    );

int _fdCount() =>
    io.Directory('/proc/self/fd').listSync(followLinks: false).length;

int? _loopbackTcpListenCountIfReadable() {
  try {
    var count = 0;
    for (final path in ['/proc/self/net/tcp', '/proc/self/net/tcp6']) {
      final f = io.File(path);
      if (!f.existsSync()) continue;
      for (final line in f.readAsLinesSync().skip(1)) {
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length < 4) continue;
        final local = parts[1].toUpperCase();
        final state = parts[3].toUpperCase();
        // 0A == TCP_LISTEN; 0100007F == 127.0.0.1
        if (state == '0A' &&
            (local.startsWith('0100007F:') ||
                local.startsWith('00000000000000000000000001000000:') ||
                local.startsWith('0000000000000000FFFF00000100007F:'))) {
          count++;
        }
      }
    }
    return count;
  } on io.FileSystemException {
    return null;
  }
}

Uint8List _u16be(int v) => Uint8List(2)
  ..[0] = (v >> 8) & 0xff
  ..[1] = v & 0xff;

Uint8List _u16le(int v) => Uint8List(2)
  ..[0] = v & 0xff
  ..[1] = (v >> 8) & 0xff;

Uint8List _u32be(int v) {
  final bd = ByteData(4)..setUint32(0, v, Endian.big);
  return bd.buffer.asUint8List();
}

Uint8List _i32be(int v) {
  final bd = ByteData(4)..setInt32(0, v, Endian.big);
  return bd.buffer.asUint8List();
}

Uint8List _u32le(int v) {
  final bd = ByteData(4)..setUint32(0, v, Endian.little);
  return bd.buffer.asUint8List();
}

final class _AsyncByteReader {
  _AsyncByteReader(Stream<Uint8List> stream) {
    _sub = stream.listen(
      (chunk) {
        if (chunk.isEmpty) return;
        _buf.addAll(chunk);
        _wake();
      },
      onError: (Object e) {
        _error = e;
        _eof = true;
        _wake();
      },
      onDone: () {
        _eof = true;
        _wake();
      },
    );
  }

  final List<int> _buf = <int>[];
  late final StreamSubscription<Uint8List> _sub;
  Completer<void>? _waiter;
  Object? _error;
  bool _eof = false;

  void _wake() {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  Future<Uint8List> readExact(int count) async {
    while (_buf.length < count) {
      if (_error != null) throw _error!;
      if (_eof) {
        throw StateError('Expected $count bytes, got EOF at ${_buf.length}');
      }
      final w = _waiter = Completer<void>();
      await w.future;
    }
    final out = Uint8List.fromList(_buf.sublist(0, count));
    _buf.removeRange(0, count);
    return out;
  }

  Future<int> readU8() async => (await readExact(1))[0];

  Future<void> dispose() => _sub.cancel();
}

final class _DuplexProtocolWire {
  final serverToClient = StreamController<Uint8List>();
  final clientToServer = StreamController<Uint8List>();

  InMemoryStreamEndpoint get clientEndpoint => InMemoryStreamEndpoint(
        inbound: serverToClient.stream,
        outbound: clientToServer.sink,
      );

  void sendFromServer(List<int> bytes) {
    if (!serverToClient.isClosed) {
      serverToClient.add(
        bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      );
    }
  }

  Future<void> closeServer() async {
    if (!serverToClient.hasListener && !serverToClient.isClosed) {
      serverToClient.stream.listen((_) {});
    }
    if (!clientToServer.hasListener && !clientToServer.isClosed) {
      clientToServer.stream.listen((_) {});
    }
    if (!serverToClient.isClosed) await serverToClient.close();
    if (!clientToServer.isClosed) await clientToServer.close();
  }
}

/// 接入真实 `TunnelSupervisor.openSocketPairFd` 的进程内跳板链模拟 SSH 服务：
/// 让真机完整走通 `RoutePlan` -> `TunnelSupervisor` -> `PosixSocketPair` 匿名 FD ->
/// `BuiltinRustDesktopEngine` (`libshun_desktop_core.so`) -> `SurfaceProducer` (`ANativeWindow`)。
final class _RealDeviceLoopbackSshService extends SshService {
  _RealDeviceLoopbackSshService(this.attachChannel);

  final void Function(_PairedForwardChannel channel) attachChannel;
  final List<_DroppableHopClient> hops = [];

  void dropFirstHop() {
    if (hops.isNotEmpty) hops.first.drop();
  }

  @override
  Future<List<SSHClient>> connectHeadless({
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    ConnectionAttempt? attempt,
  }) async {
    final built = [
      for (final hop in routePlan.hops)
        _DroppableHopClient(hop.host.id, attachChannel),
    ];
    hops
      ..clear()
      ..addAll(built);
    return built;
  }
}

final class _DroppableHopClient implements SSHClient {
  _DroppableHopClient(this.id, this.attachChannel);

  final String id;
  final void Function(_PairedForwardChannel channel) attachChannel;
  final _done = Completer<void>();
  final _channels = <_PairedForwardChannel>[];
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get done => _done.future;

  void drop() {
    if (_closed) return;
    _closed = true;
    for (final c in List.of(_channels)) {
      c.destroy();
    }
    _channels.clear();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> close() async => drop();

  @override
  Future<SSHForwardChannel> forwardLocal(
    String remoteHost,
    int remotePort, {
    String localHost = 'localhost',
    int localPort = 0,
  }) async {
    final ch = _PairedForwardChannel();
    _channels.add(ch);
    attachChannel(ch);
    return ch;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _PairedForwardChannel implements SSHForwardChannel {
  final serverToClient = StreamController<Uint8List>();
  final clientToServer = StreamController<List<int>>();
  bool _dead = false;

  Stream<Uint8List> get clientBytes => clientToServer.stream.map(
        (chunk) => chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
      );

  void sendFromServer(List<int> bytes) {
    if (!_dead && !serverToClient.isClosed) {
      serverToClient.add(
        bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      );
    }
  }

  @override
  Stream<Uint8List> get stream => serverToClient.stream;

  @override
  StreamSink<List<int>> get sink => clientToServer.sink;

  @override
  Future<void> get done => serverToClient.done;

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async => destroy();

  @override
  void destroy() {
    if (_dead) return;
    _dead = true;
    if (!serverToClient.isClosed) unawaited(serverToClient.close());
    if (!clientToServer.isClosed) unawaited(clientToServer.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _SeededSessionController extends SessionController {
  _SeededSessionController(
    super.ssh,
    super.vault,
    super.ref,
    SessionState initial,
  ) {
    state = initial;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'RDESK 真机端到端场景：$_scenario',
    (tester) async {
      final strategy = tester.binding.schedulingStrategy;
      tester.binding.schedulingStrategy =
          ({required int priority, required SchedulerBinding scheduler}) =>
              true;
      addTearDown(() => tester.binding.schedulingStrategy = strategy);

      if (_scenario == 'impostor') {
        await tester.pumpWidget(const ColoredBox(color: Colors.black));
        await tester.pump();
        await _verifyImpostorRejectedOnDevice();
        return;
      }

      await _verifyRealWorkspaceNativeRfbAndGhosttyDrawer(tester);
      await _verifyRealNativeRdpCredSspDispAndFailClosed();
      await _verifyRealBinderAidlV11SurfaceCompanion(tester);
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

Future<void> _verifyRealWorkspaceNativeRfbAndGhosttyDrawer(
  WidgetTester tester,
) async {
  final listenBefore = _loopbackTcpListenCountIfReadable();
  final jumpHost = HostProfile({
    'id': 'j1',
    'label': '边缘跳板',
    'hostname': '198.51.100.1',
    'port': 22,
    'username': 'jump',
    'protocol': 'ssh',
  });
  final targetHost = HostProfile({
    'id': 'ops-box',
    'label': '内网桌面主机',
    'hostname': '10.10.20.8',
    'port': 22,
    'username': 'ops',
    'protocol': 'ssh',
    'hostChain': {
      'hostIds': ['j1'],
    },
  });
  final endpoint = HostEndpoint(
    label: 'TigerVNC 桌面',
    credential: const EndpointCredentialBinding.prompt(),
    resolution: DesktopResolutionPolicy.fixed(width: 64, height: 48),
    protocol: EndpointProtocolConfig.vnc(
      port: 5901,
      clipboardSharing: true,
    ),
  );

  final observedKeysyms = <(int, bool)>[];
  final gotChineseKeysym = Completer<void>();
  _AsyncByteReader? activeReader;

  void serveRfbOverChannel(_PairedForwardChannel ch) {
    final reader = _AsyncByteReader(ch.clientBytes);
    activeReader = reader;
    unawaited(() async {
      try {
        ch.sendFromServer(ascii.encode('RFB 003.008\n'));
        await reader.readExact(12);
        ch.sendFromServer([1, 1]); // SecurityType::None
        await reader.readU8();
        ch.sendFromServer([0, 0, 0, 0]);
        await reader.readU8();

        final sinit = BytesBuilder()
          ..add(_u16be(64))
          ..add(_u16be(48))
          ..add([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 0, 8, 16, 0, 0, 0])
          ..add(_u32be(8))
          ..add(ascii.encode('PixelVNC'));
        ch.sendFromServer(sinit.takeBytes());
        await reader.readExact(58);

        final zrleSolid = io.ZLibCodec().encode([1, 0x22, 0x88, 0xee]);
        final upd = BytesBuilder()
          ..add([0, 0])
          ..add(_u16be(2))
          ..add(_u16be(0))
          ..add(_u16be(0))
          ..add(_u16be(64))
          ..add(_u16be(48))
          ..add(_i32be(-308))
          ..add([1, 0, 0, 0])
          ..add(_u32be(1))
          ..add(_u16be(0))
          ..add(_u16be(0))
          ..add(_u16be(64))
          ..add(_u16be(48))
          ..add(_u32be(0))
          ..add(_u16be(0))
          ..add(_u16be(0))
          ..add(_u16be(64))
          ..add(_u16be(48))
          ..add(_i32be(16))
          ..add(_u32be(zrleSolid.length))
          ..add(zrleSolid);
        ch.sendFromServer(upd.takeBytes());

        while (!gotChineseKeysym.isCompleted) {
          final msg = await reader.readU8();
          switch (msg) {
            case 3:
              await reader.readExact(9);
            case 251:
              final b = await reader.readExact(7);
              await reader.readExact(b[5] * 16);
            case 4:
              final kb = await reader.readExact(7);
              final down = kb[0] != 0;
              final sym = ByteData.sublistView(kb, 3, 7).getUint32(0);
              observedKeysyms.add((sym, down));
              if (sym == 0x0100673a && !down && !gotChineseKeysym.isCompleted) {
                gotChineseKeysym.complete();
              }
            case 5:
              await reader.readExact(5);
            default:
              return;
          }
        }
      } catch (_) {}
    }());
  }

  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
    'shun_vault_v1',
    jsonEncode({
      'hosts': [jumpHost.data, targetHost.data],
      'keys': const [],
      'snippets': const [],
      'customGroups': const [],
    }),
  );
  final repository = await VaultRepository.open();
  final sshService = _RealDeviceLoopbackSshService(serveRfbOverChannel);
  final builtinEngine = BuiltinRustDesktopEngine(
    framePollInterval: const Duration(milliseconds: 8),
  );

  // 挂载真实 libghostty.so 终端会话以验证远控 GPU 表面 + Ghostty 同屏抽屉
  final ghostty = GhosttyTerminalAdapter();
  addTearDown(ghostty.dispose);
  ghostty.feed(
    Uint8List.fromList(
      utf8.encode('ops@pixel9pro:~\$ ss -lntp | grep 5901\r\nLISTEN 127.0.0.1:5901\r\n'),
    ),
  );
  final activeTab = ActiveTerminalSession(
    id: 'real-ghostty-tab-1',
    host: targetHost,
    terminal: ghostty,
    verifyHostKey: (_, __, ___) async => true,
    keyboardInteractive: null,
  );

  final container = ProviderContainer(
    overrides: [
      vaultRepositoryProvider.overrideWithValue(repository),
      sshServiceProvider.overrideWithValue(sshService),
      sessionControllerProvider.overrideWith(
        (ref) => _SeededSessionController(
          sshService,
          ref.read(vaultControllerProvider.notifier),
          ref,
          SessionState(sessions: [activeTab], activeIndex: 0),
        ),
      ),
    ],
  );
  addTearDown(container.dispose);

  final promptedSecret = Uint8List.fromList(utf8.encode('Pixel9ProSecret!'));
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: _prismDelegates,
        builder: _prismBuilder,
        home: RemoteDesktopWorkspaceScreen(
          host: targetHost,
          endpointId: 'ep_vnc',
          endpoint: endpoint,
          customBuiltinRuntime: builtinEngine,
          customSecretPrompter: ({
            required host,
            required endpoint,
            username,
          }) async =>
              promptedSecret,
        ),
      ),
    ),
  );

  // 等待真实 SurfaceProducer -> JNI ANativeWindow 挂载并渲染首帧 Texture(textureId)
  var textureMounted = false;
  int? mountedTextureId;
  for (var i = 0; i < 80; i++) {
    await tester.pump(const Duration(milliseconds: 25));
    final textures = tester.widgetList<Texture>(find.byType(Texture)).toList();
    if (textures.isNotEmpty) {
      textureMounted = true;
      mountedTextureId = textures.first.textureId;
      break;
    }
  }
  expect(
    textureMounted,
    isTrue,
    reason: '真机应通过 DesktopSurfaceChannel SurfaceProducer 挂载真实 GPU Texture',
  );
  expect(mountedTextureId, greaterThanOrEqualTo(0));
  expect(
    promptedSecret.every((b) => b == 0),
    isTrue,
    reason: '当次远控口令在跨过 FFI 握手后必须原地清零',
  );

  final listenDuring = _loopbackTcpListenCountIfReadable();
  if (listenBefore != null && listenDuring != null) {
    expect(
      listenDuring,
      equals(listenBefore),
      reason: '内嵌远控走匿名 PosixSocketPair，不得在 127.0.0.1 新增 TCP 监听端口',
    );
  }
  _report('rfb.textureId', mountedTextureId);
  _report('rfb.loopbackListenBeforeDuring', '$listenBefore -> $listenDuring');

  // 真机 UI 触发 Ctrl 单次锁存 + 'c' + 中文词组「你好真机」
  final ctrlBtn = find.byKey(const ValueKey('desktop-mod-ctrl'));
  await tester.ensureVisible(ctrlBtn);
  final ctrlSize = tester.getSize(ctrlBtn);
  expect(ctrlSize.width, greaterThanOrEqualTo(48));
  expect(ctrlSize.height, greaterThanOrEqualTo(48));

  await tester.tap(ctrlBtn);
  await tester.pump(const Duration(milliseconds: 20));
  final imeBridge = find.byKey(const ValueKey('desktop-ime-input-bridge'));
  await tester.enterText(imeBridge, '\u200bc');
  await tester.pump(const Duration(milliseconds: 20));
  await tester.enterText(imeBridge, '\u200b你好真机');
  await tester.pump(const Duration(milliseconds: 20));

  await gotChineseKeysym.future.timeout(const Duration(seconds: 5));
  expect(
    observedKeysyms,
    containsAllInOrder([
      (0xffe3, true), // XK_Control_L down
      (0x0063, true), // 'c' down
      (0x0063, false), // 'c' up
      (0xffe3, false), // XK_Control_L up
      (0x01004f60, true), // '你'
      (0x0100597d, true), // '好'
      (0x0100771f, true), // '真'
      (0x0100673a, true), // '机'
    ]),
  );
  _report('rfb.dualChannelKeysyms', observedKeysyms.length);

  // 打开同屏真 Ghostty 终端抽屉并验证无焦点死锁
  final termBtn = find.byKey(const ValueKey('desktop-toggle-terminal-drawer'));
  final modScrollable = find.descendant(
    of: find.byKey(const ValueKey('desktop-modifier-bar')),
    matching: find.byType(Scrollable),
  );
  await tester.scrollUntilVisible(
    termBtn,
    180,
    scrollable: modScrollable,
  );
  await tester.pump(const Duration(milliseconds: 25));
  await tester.tap(termBtn);
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 25));
  }
  expect(
    find.byKey(const ValueKey('desktop-terminal-drawer')),
    findsOneWidget,
  );
  _report('rfb.coScreenGhosttyDrawer', 'mounted');

  await tester.tap(find.byKey(const ValueKey('desktop-terminal-close')));
  await tester.pump(const Duration(milliseconds: 50));

  // 掐断首跳跳板连接，验证 < 1000 ms 内弹出不透明断流横幅（alpha == 1.0）
  final dropSw = Stopwatch()..start();
  sshService.dropFirstHop();
  var bannerShown = false;
  while (dropSw.elapsedMilliseconds < 1000) {
    await tester.pump(const Duration(milliseconds: 20));
    if (find.byKey(const ValueKey('desktop-interrupted-banner')).evaluate().isNotEmpty) {
      bannerShown = true;
      break;
    }
  }
  dropSw.stop();
  expect(bannerShown, isTrue);
  expect(dropSw.elapsedMilliseconds, lessThan(1000));
  final bannerMat = tester.widget<Material>(
    find.byKey(const ValueKey('desktop-interrupted-banner')),
  );
  expect(bannerMat.color!.a, 1.0);
  _report('rfb.interruptedBannerMs', dropSw.elapsedMilliseconds);

  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 50));
  await activeReader?.dispose();

  // 先热身 1 轮完成 Android ImageReaderSurfaceProducer / GraphicBuffer 池初始化，再连开连关 10 轮验证无逐轮 FD 泄漏
  Future<void> runOneRfbCycle(int cycle) async {
    final wire = _DuplexProtocolWire();
    final r = _AsyncByteReader(wire.clientToServer.stream);
    unawaited(() async {
      try {
        wire.sendFromServer(ascii.encode('RFB 003.008\n'));
        await r.readExact(12);
        wire.sendFromServer([1, 1]);
        await r.readU8();
        wire.sendFromServer([0, 0, 0, 0]);
        await r.readU8();
        final sinit = BytesBuilder()
          ..add(_u16be(16))
          ..add(_u16be(16))
          ..add([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 0, 8, 16, 0, 0, 0])
          ..add(_u32be(4))
          ..add(ascii.encode('CYCL'));
        wire.sendFromServer(sinit.takeBytes());
        await r.readExact(58);
      } catch (_) {}
    }());
    final h = await builtinEngine.open(
      sessionHandle: 'cycle-$cycle',
      generation: cycle + 1,
      spec: DesktopSurfaceOpenSpec(
        protocol: DesktopProtocolKind.vnc,
        initialWidthPx: 16,
        initialHeightPx: 16,
        densityDpi: 160,
      ),
      tunnel: wire.clientEndpoint,
    );
    expect(h.flutterTextureId, greaterThanOrEqualTo(0));
    await builtinEngine.close(
      sessionHandle: 'cycle-$cycle',
      generation: cycle + 1,
    );
    await wire.closeServer();
    await r.dispose();
    await tester.pump(const Duration(milliseconds: 25));
  }

  await runOneRfbCycle(0);
  await tester.pump(const Duration(milliseconds: 80));
  final fdWarm = _fdCount();
  for (var cycle = 1; cycle <= 10; cycle++) {
    await runOneRfbCycle(cycle);
  }
  await tester.pump(const Duration(milliseconds: 120));
  final fdAfter = _fdCount();
  _report('rfb.10cycles.fds', '$fdWarm -> $fdAfter');
  expect(
    fdAfter - fdWarm,
    lessThanOrEqualTo(4),
    reason: '10 轮真实 socketpair + SurfaceProducer 开关（总计分配 >40 个 FD）后不得出现逐轮线性泄漏',
  );
  await builtinEngine.disposeAll();
}

Future<void> _verifyRealNativeRdpCredSspDispAndFailClosed() async {
  final engine = BuiltinRustDesktopEngine(
    framePollInterval: const Duration(milliseconds: 5),
  );
  final tunnel = _DuplexProtocolWire();
  final reader = _AsyncByteReader(tunnel.clientToServer.stream);

  Future<Uint8List> readTpktBody() async {
    final hdr = await reader.readExact(4);
    expect(hdr[0], 0x03);
    final len = (hdr[2] << 8) | hdr[3];
    return reader.readExact(len - 4);
  }

  void writeTpkt(List<int> body) {
    final total = 4 + body.length;
    final pkt = BytesBuilder()
      ..add([0x03, 0x00, (total >> 8) & 0xff, total & 0xff])
      ..add(body);
    tunnel.sendFromServer(pkt.takeBytes());
  }

  Future<Uint8List> readDerPacket() async {
    final head = await reader.readExact(2);
    final out = BytesBuilder()..add(head);
    int contentLen;
    if ((head[1] & 0x80) == 0) {
      contentLen = head[1];
    } else {
      final count = head[1] & 0x7f;
      final lb = await reader.readExact(count);
      out.add(lb);
      contentLen = 0;
      for (final b in lb) {
        contentLen = (contentLen << 8) | b;
      }
    }
    out.add(await reader.readExact(contentLen));
    return out.takeBytes();
  }

  Uint8List derTlv(int tag, List<int> content) {
    final b = BytesBuilder()..addByte(tag);
    final len = content.length;
    if (len < 0x80) {
      b.addByte(len);
    } else if (len <= 0xff) {
      b.add([0x81, len]);
    } else {
      b.add([0x82, (len >> 8) & 0xff, len & 0xff]);
    }
    b.add(content);
    return b.takeBytes();
  }

  void sendSrvMcs(int channelId, List<int> payload) {
    final mcs = BytesBuilder()
      ..add([0x02, 0xf0, 0x80, 0x68, 0x00, 0x06])
      ..add(_u16be(channelId))
      ..addByte(0x70);
    if (payload.length < 128) {
      mcs.addByte(payload.length);
    } else {
      mcs.add(_u16be(payload.length | 0x8000));
    }
    mcs.add(payload);
    writeTpkt(mcs.takeBytes());
  }

  Uint8List makeDemandActive(int shareId, int w, int h) {
    final bmp = Uint8List(28);
    final bv = ByteData.sublistView(bmp);
    bv.setUint16(0, 0x0002, Endian.little);
    bv.setUint16(2, 28, Endian.little);
    bv.setUint16(4, 32, Endian.little);
    bv.setUint16(12, w, Endian.little);
    bv.setUint16(14, h, Endian.little);
    final src = [0x52, 0x44, 0x50, 0x00];
    final total = 6 + 8 + src.length + 4 + bmp.length;
    final pdu = BytesBuilder()
      ..add(_u16le(total))
      ..add(_u16le(0x0011))
      ..add(_u16le(1002))
      ..add(_u32le(shareId))
      ..add(_u16le(src.length))
      ..add(_u16le(4 + bmp.length))
      ..add(src)
      ..add(_u16le(1))
      ..add(_u16le(0))
      ..add(bmp);
    return pdu.takeBytes();
  }

  final handshakeReady = Completer<void>();
  final dispResized = Completer<(int, int)>();
  final fastPathObserved = Completer<Uint8List>();

  final rdpServer = () async {
    await readTpktBody();
    writeTpkt([
      0x0e, 0xd0, 0x00, 0x00, 0x12, 0x34, 0x00,
      0x02, 0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x00,
    ]);
    await readDerPacket();
    final ntlmCh = Uint8List(56);
    ntlmCh.setRange(0, 8, ascii.encode('NTLMSSP\x00'));
    ByteData.sublistView(ntlmCh).setUint32(8, 2, Endian.little);
    ntlmCh.setRange(24, 32, [1, 2, 3, 4, 5, 6, 7, 8]);
    final ver = derTlv(0xa0, derTlv(0x02, [0x06]));
    final tok = derTlv(
      0xa1,
      derTlv(0x30, derTlv(0x30, derTlv(0xa0, derTlv(0x04, ntlmCh)))),
    );
    tunnel.sendFromServer(derTlv(0x30, [...ver, ...tok]));
    await readDerPacket();

    await readTpktBody();
    final scNet = BytesBuilder()
      ..add([0x02, 0xf0, 0x80, 0x7f, 0x66, 0x10])
      ..add(_u16le(0x0c03))
      ..add(_u16le(12))
      ..add(_u16le(1003))
      ..add(_u16le(2))
      ..add(_u16le(1004))
      ..add(_u16le(1005));
    writeTpkt(scNet.takeBytes());
    await readTpktBody();
    await readTpktBody();
    writeTpkt([0x02, 0xf0, 0x80, 0x2e, 0x00, 0x00, 0x06]);
    for (final ch in [1007, 1003, 1004, 1005]) {
      await readTpktBody();
      writeTpkt([
        0x02, 0xf0, 0x80, 0x3e, 0x00, 0x00, 0x06,
        (ch >> 8) & 0xff, ch & 0xff,
      ]);
    }
    await readTpktBody();

    sendSrvMcs(1003, makeDemandActive(0x10011, 400, 300));
    for (var i = 0; i < 5; i++) {
      await readTpktBody();
    }

    final dvcName = ascii.encode('Microsoft::Windows::RDS::DisplayControl\x00');
    final createBody = [0x10, 3, ...dvcName];
    final vcPdu = BytesBuilder()
      ..add(_u32le(createBody.length))
      ..add(_u32le(3))
      ..add(createBody);
    sendSrvMcs(1005, vcPdu.takeBytes());
    await readTpktBody();
    handshakeReady.complete();

    final layoutTpkt = await readTpktBody();
    final layoutView = ByteData.sublistView(layoutTpkt);
    final base = layoutTpkt.length - 58;
    dispResized.complete((
      layoutView.getUint32(base + 30, Endian.little),
      layoutView.getUint32(base + 34, Endian.little),
    ));

    sendSrvMcs(1003, makeDemandActive(0x10012, 640, 360));
    for (var i = 0; i < 5; i++) {
      await readTpktBody();
    }
    final bmpUpd = BytesBuilder()
      ..add(_u16le(1))
      ..add(_u16le(1))
      ..add(_u16le(0))
      ..add(_u16le(0))
      ..add(_u16le(1))
      ..add(_u16le(1))
      ..add(_u16le(2))
      ..add(_u16le(2))
      ..add(_u16le(16))
      ..add(_u16le(0x0401))
      ..add(_u16le(3))
      ..add([0x64, 0x00, 0xf8]);
    final bmpBytes = bmpUpd.takeBytes();
    final fp = BytesBuilder()
      ..add([0x00, 2 + 3 + bmpBytes.length, 0x01])
      ..add(_u16le(bmpBytes.length))
      ..add(bmpBytes);
    tunnel.sendFromServer(fp.takeBytes());

    fastPathObserved.complete(await reader.readExact(22));
  }();

  final rdpSecret = Uint8List.fromList(utf8.encode('RdpRealDevice#1'));
  final rdpHandle = await engine.open(
    sessionHandle: 'real-rdp-1',
    generation: 1,
    spec: DesktopSurfaceOpenSpec(
      protocol: DesktopProtocolKind.rdp,
      initialWidthPx: 400,
      initialHeightPx: 300,
      densityDpi: 320,
      username: 'ops',
      domain: 'WORKGROUP',
      ephemeralSecret: rdpSecret,
    ),
    tunnel: tunnel.clientEndpoint,
  );
  expect(rdpSecret.every((b) => b == 0), isTrue);
  expect(rdpHandle.flutterTextureId, greaterThanOrEqualTo(0));

  await handshakeReady.future.timeout(const Duration(seconds: 4));
  await engine.resize(
    sessionHandle: 'real-rdp-1',
    generation: 1,
    widthPx: 640,
    heightPx: 360,
    densityDpi: 320,
  );
  expect(
    await dispResized.future.timeout(const Duration(seconds: 4)),
    (640, 360),
  );

  DesktopRgbaFrame? redFrame;
  await for (final f in engine
      .frameStreamOf('real-rdp-1')!
      .timeout(const Duration(seconds: 4))) {
    if (f.width == 640 && f.height == 360 && f.rgbaBytes[0] == 0xff) {
      redFrame = f;
      break;
    }
  }
  expect(redFrame, isNotNull);
  expect(redFrame!.rgbaBytes.sublist(0, 4), equals([0xff, 0x00, 0x00, 0xff]));

  for (final f in [
    encodeVirtualKeyFrame(DesktopVirtualKey.altLeft, down: true),
    encodeVirtualKeyFrame(DesktopVirtualKey.tab, down: true),
    ...encodeImeUnicodeCommits('排障'),
  ]) {
    engine.sendControlFrame(
      sessionHandle: 'real-rdp-1',
      generation: 1,
      frame: f,
    );
  }
  final fpWire = await fastPathObserved.future.timeout(
    const Duration(seconds: 4),
  );
  await rdpServer;
  expect(fpWire.sublist(0, 4), equals([0x04, 0x04, 0x00, 0x38]));
  expect(fpWire.sublist(4, 8), equals([0x04, 0x04, 0x00, 0x0f]));
  expect(fpWire.sublist(11, 13), equals([0x92, 0x63]));
  expect(fpWire.sublist(17, 19), equals([0x9c, 0x96]));
  _report('rdp.textureAndDisp', 'tex=${rdpHandle.flutterTextureId} disp=640x360');

  await engine.close(sessionHandle: 'real-rdp-1', generation: 1);
  await tunnel.closeServer();
  await reader.dispose();

  // X.224 NLA 降级硬拒
  final dgTunnel = _DuplexProtocolWire();
  final dgReader = _AsyncByteReader(dgTunnel.clientToServer.stream);
  unawaited(() async {
    try {
      final hdr = await dgReader.readExact(4);
      await dgReader.readExact(((hdr[2] << 8) | hdr[3]) - 4);
      const body = [
        0x0e, 0xd0, 0x00, 0x00, 0x12, 0x34, 0x00,
        0x02, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
      ];
      dgTunnel.sendFromServer([0x03, 0x00, 0x00, 4 + body.length, ...body]);
    } catch (_) {}
  }());
  await engine.open(
    sessionHandle: 'real-rdp-downgrade',
    generation: 1,
    spec: DesktopSurfaceOpenSpec(
      protocol: DesktopProtocolKind.rdp,
      initialWidthPx: 400,
      initialHeightPx: 300,
      densityDpi: 320,
      username: 'Administrator',
      ephemeralSecret: Uint8List.fromList(utf8.encode('Secret!')),
      nlaRequired: true,
    ),
    tunnel: dgTunnel.clientEndpoint,
  );
  final sw = Stopwatch()..start();
  while (engine.isSessionActive('real-rdp-downgrade') &&
      sw.elapsedMilliseconds < 1000) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(engine.isSessionActive('real-rdp-downgrade'), isFalse);
  _report('rdp.nlaDowngradeFailClosedMs', sw.elapsedMilliseconds);

  await dgTunnel.closeServer();
  await dgReader.dispose();
  await engine.disposeAll();
}

Future<void> _verifyRealBinderAidlV11SurfaceCompanion(
  WidgetTester tester,
) async {
  final prefs = await SharedPreferences.getInstance();
  final bridge = AndroidPluginBridge();
  final registry = PluginRegistry(
    policy: AdmissionPolicy(
      builtinIds: BuiltinPlugins.ids,
      allowDebugSigners: kDebugMode,
    ),
  );
  final approvalStore = PluginApprovalStore(prefs);
  final discovery = PluginDiscovery(bridge, approvalStore, registry);
  await discovery.refresh();

  final found = registry.entries.where((e) => e.packageName == _surfacePkg);
  expect(
    found,
    isNotEmpty,
    reason: '真机应发现已安装的 $_surfacePkg（插件 API 1.1）',
  );
  var entry = found.single;
  expect(entry.descriptor?.pluginId, _surfacePluginId);
  expect(entry.descriptor?.apiMinor, 1);
  expect(
    entry.descriptor?.capabilities,
    contains(Capability.remoteDesktopSurface),
  );
  expect(
    entry.descriptor?.supportedRoutes,
    contains(RouteSupport.hostTunnel),
  );

  if (entry.status == PluginStatus.needsApproval) {
    await discovery.approve(entry);
    entry = registry.entries.singleWhere((e) => e.packageName == _surfacePkg);
  }
  expect(entry.status, PluginStatus.ready, reason: entry.reason);

  final check = await discovery.check(entry);
  _report('aidl.handshakeCheck', check.message);
  expect(check.ok, isTrue, reason: check.message);
  expect(check.message, contains('握手成功'));

  final aidlEngine = AndroidAidlDesktopEngine(
    bridge: bridge,
    registry: registry,
    loadDiscovery: () async => discovery,
  );

  final fd0 = _fdCount();
  final wire = _DuplexProtocolWire();
  final secret = Uint8List.fromList(utf8.encode('CompanionTicket#1'));
  final geometries = <DecodedRemoteGeometry>[];
  final gotInitialGeo = Completer<void>();
  final gotResizedGeo = Completer<void>();

  final handle = await aidlEngine.open(
    sessionHandle: 'aidl-surf-1',
    generation: 1,
    spec: DesktopSurfaceOpenSpec(
      protocol: DesktopProtocolKind.rustdeskDirect,
      initialWidthPx: 320,
      initialHeightPx: 240,
      densityDpi: 320,
      ephemeralSecret: secret,
    ),
    tunnel: wire.clientEndpoint,
  );
  expect(secret.every((b) => b == 0), isTrue);
  expect(handle.flutterTextureId, greaterThanOrEqualTo(0));

  final sub = handle.incomingFrames.listen((frame) {
    if (frame.type == DesktopControlFrameType.remoteGeometryChanged) {
      final geo = DecodedRemoteGeometry.fromFrame(frame);
      geometries.add(geo);
      if (geo.width == 320 && geo.height == 240 && !gotInitialGeo.isCompleted) {
        gotInitialGeo.complete();
      }
      if (geo.width == 640 && geo.height == 480 && !gotResizedGeo.isCompleted) {
        gotResizedGeo.complete();
      }
    }
  });

  await gotInitialGeo.future.timeout(const Duration(seconds: 5));
  expect(aidlEngine.phaseOf('aidl-surf-1'), SessionPhase.active);

  // 发送指针与按键控制帧到跨进程伴生插件 controlStream
  aidlEngine.sendControlFrame(
    sessionHandle: 'aidl-surf-1',
    generation: 1,
    frame: encodeVirtualKeyFrame(DesktopVirtualKey.esc, down: true),
  );
  aidlEngine.sendControlFrame(
    sessionHandle: 'aidl-surf-1',
    generation: 1,
    frame: encodeVirtualKeyFrame(DesktopVirtualKey.esc, down: false),
  );

  // 触发跨进程 resizeSurfaceSession(640, 480)
  await aidlEngine.resize(
    sessionHandle: 'aidl-surf-1',
    generation: 1,
    widthPx: 640,
    heightPx: 480,
    densityDpi: 320,
  );
  await gotResizedGeo.future.timeout(const Duration(seconds: 5));

  await aidlEngine.close(sessionHandle: 'aidl-surf-1', generation: 1);
  expect(aidlEngine.isSessionActive('aidl-surf-1'), isFalse);
  await sub.cancel();
  await wire.closeServer();
  await aidlEngine.disposeAll();
  await discovery.disconnect(_surfacePkg);
  await tester.pump(const Duration(milliseconds: 120));
  await Future<void>.delayed(const Duration(milliseconds: 150));

  final fd1 = _fdCount();
  _report(
    'aidl.surfaceSession',
    'tex=${handle.flutterTextureId} geos=${geometries.map((g) => '${g.width}x${g.height}').toList()} fds=$fd0->$fd1',
  );
  expect(fd1 - fd0, lessThanOrEqualTo(8));
}

Future<void> _verifyImpostorRejectedOnDevice() async {
  // 模拟此前已批准 author 证书，而设备上当前装的是换签后的 surface-impostor.apk（PLG04）。
  const fakeOldApprovedAuthorSha256 =
      '1111111111111111111111111111111111111111111111111111111111111111';
  final prefs = await SharedPreferences.getInstance();
  final store = PluginApprovalStore(prefs);
  await store.save(
    ApprovedBinding(
      pluginId: _surfacePluginId,
      packageName: _surfacePkg,
      signingDigest: fakeOldApprovedAuthorSha256,
      capabilities: const {Capability.remoteDesktopSurface},
      permissions: const {
        Permission.ownSessionInputOutput,
        Permission.ownSessionEphemeralSecret,
      },
    ),
  );

  final bridge = AndroidPluginBridge();
  final registry = PluginRegistry(
    policy: AdmissionPolicy(
      builtinIds: BuiltinPlugins.ids,
      allowDebugSigners: kDebugMode,
    ),
  );
  final discovery = PluginDiscovery(bridge, store, registry);
  await discovery.refresh();

  final entry = registry.entries.singleWhere((e) => e.packageName == _surfacePkg);
  _report('aidl.impostorStatus', '${entry.status} (${entry.reason})');
  expect(entry.status, PluginStatus.rejected);
  expect(entry.reason, contains('证书'));

  final aidlEngine = AndroidAidlDesktopEngine(
    bridge: bridge,
    registry: registry,
    loadDiscovery: () async => discovery,
  );
  final wire = _DuplexProtocolWire();
  final secret = Uint8List.fromList(utf8.encode('NeverLeakToImpostor'));
  await expectLater(
    aidlEngine.open(
      sessionHandle: 'impostor-blocked',
      generation: 1,
      spec: DesktopSurfaceOpenSpec(
        protocol: DesktopProtocolKind.rustdeskDirect,
        initialWidthPx: 320,
        initialHeightPx: 240,
        densityDpi: 320,
        ephemeralSecret: secret,
      ),
      tunnel: wire.clientEndpoint,
    ),
    throwsA(anything),
  );
  expect(secret.every((b) => b == 0), isTrue);
  _report('aidl.impostorOpenBlocked', 'secretWiped=true');
  await wire.closeServer();
  await aidlEngine.disposeAll();
}
