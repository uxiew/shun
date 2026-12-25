// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_api/plugin_api.dart' hide SessionState;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/connection/tunnel_supervisor.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/connection/connection_route.dart';
import 'package:shun/domain/desktop/desktop_input_encoder.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/infrastructure/desktop/builtin_rust_desktop_engine.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/presentation/desktop/remote_desktop_workspace_screen.dart';

import '../support/prism_test_host.dart';
import '../support/test_terminal.dart';

void main() {
  const secureStorage =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (_) async => null);
  });

  HostProfile sampleSshHost({String id = 'ops-box'}) => HostProfile({
        'id': id,
        'label': '核心跳板目标',
        'hostname': '10.10.20.8',
        'port': 22,
        'username': 'ops',
        'protocol': 'ssh',
        'hostChain': {
          'hostIds': ['j1'],
        },
      });

  HostProfile sampleJumpHost() => HostProfile({
        'id': 'j1',
        'label': '边缘跳板',
        'hostname': '198.51.100.1',
        'port': 22,
        'username': 'jump',
        'protocol': 'ssh',
      });

  Future<
      ({
        ProviderContainer container,
        _WorkspaceTestSshService sshService,
        _RecordingDesktopRuntime runtime,
      })> mountWorkspace(
    WidgetTester tester, {
    required HostProfile host,
    required HostEndpoint endpoint,
    Size physicalSize = const Size(1080, 2400),
    double dpr = 2.0,
    bool preferGpuTexture = true,
    List<ActiveTerminalSession> activeTabs = const [],
  }) async {
    tester.view.physicalSize = physicalSize;
    tester.view.devicePixelRatio = dpr;
    addTearDown(tester.view.reset);

    final strategy = tester.binding.schedulingStrategy;
    tester.binding.schedulingStrategy =
        ({required int priority, required SchedulerBinding scheduler}) => true;
    addTearDown(() => tester.binding.schedulingStrategy = strategy);

    SharedPreferences.setMockInitialValues({
      'shun_vault_v1': jsonEncode({
        'hosts': [sampleJumpHost().data, host.data],
        'keys': const [],
        'snippets': const [],
        'customGroups': const [],
      }),
    });
    final repository = await VaultRepository.open();
    final sshService = _WorkspaceTestSshService();
    final runtime = _RecordingDesktopRuntime();

    final container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repository),
        sshServiceProvider.overrideWithValue(sshService),
        if (activeTabs.isNotEmpty)
          sessionControllerProvider.overrideWith(
            (ref) => _SeededSessionController(
              sshService,
              ref.read(vaultControllerProvider.notifier),
              ref,
              SessionState(sessions: activeTabs, activeIndex: 0),
            ),
          ),
      ],
    );
    addTearDown(container.dispose);

    final supervisor = container.read(tunnelSupervisorProvider);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: RemoteDesktopWorkspaceScreen(
            host: host,
            endpointId: 'ep_rdp',
            endpoint: endpoint,
            preferGpuTextureWidget: preferGpuTexture,
            customBuiltinRuntime: runtime,
            customOpenTunnel: ({
              required host,
              required endpoint,
              required verifyHostKey,
              keyboardInteractive,
              attempt,
            }) =>
                supervisor.openInMemoryStream(
              host: host,
              endpoint: endpoint,
              verifyHostKey: (_, __, ___) async => true,
              attempt: attempt,
            ),
            customSecretPrompter: ({
              required host,
              required endpoint,
              username,
            }) async =>
                Uint8List.fromList(utf8.encode('PromptedSecret#1')),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    return (container: container, sshService: sshService, runtime: runtime);
  }

  testWidgets(
    '挂载零拷贝 Texture(textureId) 画布、修饰键栏 >= 48dp 触控区、Ctrl+C 单次锁存与双击常驻、中文 IME 与后台自动释放',
    (tester) async {
      final host = sampleSshHost();
      final endpoint = HostEndpoint(
        label: 'Windows 运维台',
        credential: const EndpointCredentialBinding.prompt(),
        resolution: DesktopResolutionPolicy.fixed(width: 1280, height: 720),
        protocol: EndpointProtocolConfig.rdp(
          port: 3389,
          clipboardSharing: true,
        ),
      );

      final (:runtime, :sshService, container: _) = await mountWorkspace(
        tester,
        host: host,
        endpoint: endpoint,
        // 1800 / 2.0 = 900dp 宽度，让修饰键栏全部常用键一次同屏可见
        physicalSize: const Size(1800, 1600),
      );

      // 1. GPU Texture(textureId: 42) 零拷贝挂载验证 + 临时口令擦除验证
      expect(sshService.connectHeadlessCalls, 1);
      expect(runtime.openCount, 1);
      expect(runtime.secretWasZeroedAfterOpen, isTrue);
      final texFinder = find.byKey(const ValueKey('desktop-gpu-texture-42'));
      expect(texFinder, findsOneWidget);
      final texWidget = tester.widget<Texture>(texFinder);
      expect(texWidget.textureId, 42);

      // 2. UX02 无障碍触控热区校验：关键工具栏与修饰键一律 >= 48x48 dp
      for (final keyName in [
        'desktop-toggle-keyboard',
        'desktop-toggle-pointer-mode',
        'desktop-mod-ctrl',
        'desktop-mod-alt',
        'desktop-key-esc',
        'desktop-key-tab',
        'desktop-key-cad',
        'desktop-toggle-fn-row',
        'desktop-open-clipboard',
        'desktop-toggle-terminal-drawer',
      ]) {
        final finder = find.byKey(ValueKey(keyName));
        await tester.ensureVisible(finder);
        final size = tester.getSize(finder);
        expect(
          size.width,
          greaterThanOrEqualTo(48),
          reason: '$keyName width < 48: $size',
        );
        expect(
          size.height,
          greaterThanOrEqualTo(48),
          reason: '$keyName height < 48: $size',
        );
      }

      // 3. 单击 Ctrl（单次锁存 latchedOnce）+ 软键盘提交 'c' -> Ctrl↓, C↓, C↑, Ctrl↑ 并自动解除锁存
      runtime.sentFrames.clear();
      final ctrlBtn = find.byKey(const ValueKey('desktop-mod-ctrl'));
      await tester.ensureVisible(ctrlBtn);
      await tester.tap(ctrlBtn);
      await tester.pump();
      expect(runtime.sentFrames, hasLength(1));
      expect(
        runtime.sentFrames.single.payload,
        equals([0x1d, 0x00, 0x01, 0x00]), // Left Ctrl Make
      );

      final imeField = find.byKey(const ValueKey('desktop-ime-input-bridge'));
      await tester.enterText(imeField, '\u200bc');
      await tester.pump();
      expect(runtime.sentFrames, hasLength(4));
      expect(runtime.sentFrames[1].payload, equals([0x2e, 0x00, 0x01, 0x00]));
      expect(runtime.sentFrames[2].payload, equals([0x2e, 0x00, 0x00, 0x00]));
      expect(runtime.sentFrames[3].payload, equals([0x1d, 0x00, 0x00, 0x00]));

      // 4. 软键盘提交中文词组 -> 0x03 ImeUnicodeCommit UTF-8 帧
      runtime.sentFrames.clear();
      await tester.enterText(imeField, '\u200b你好世界');
      await tester.pump();
      expect(runtime.sentFrames, hasLength(1));
      expect(
        runtime.sentFrames.single.type,
        DesktopControlFrameType.imeUnicodeCommit,
      );
      expect(utf8.decode(runtime.sentFrames.single.payload), '你好世界');

      // 5. 连按两次 Ctrl 进入常驻（locked），切入后台（inactive -> hidden -> paused）时必须自动发送释放帧防止远端卡键
      runtime.sentFrames.clear();
      await tester.tap(ctrlBtn);
      await tester.pump();
      await tester.tap(ctrlBtn);
      await tester.pump();
      expect(runtime.sentFrames, hasLength(1)); // Ctrl down stays held

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(
        runtime.sentFrames.last.payload,
        equals([0x1d, 0x00, 0x00, 0x00]), // Left Ctrl Break emitted on pause!
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      // 6. Ctrl+Alt+Del 原子 6 帧序列与受控显式剪贴板收发
      runtime.sentFrames.clear();
      final cadBtn = find.byKey(const ValueKey('desktop-key-cad'));
      await tester.ensureVisible(cadBtn);
      await tester.tap(cadBtn);
      await tester.pump();
      expect(runtime.sentFrames, hasLength(6));
      expect(runtime.sentFrames[2].payload, equals([0x53, 0x00, 0x03, 0x00]));

      // 远端推送剪贴板文本并在显式弹窗中查看 & 发送
      runtime.pushIncomingFrame(
        DesktopControlFrame(
          type: DesktopControlFrameType.clipboardText,
          payload: Uint8List.fromList(utf8.encode('remote-log-snippet')),
        ),
      );
      await tester.pump();

      final clipBtn = find.byKey(const ValueKey('desktop-open-clipboard'));
      await tester.ensureVisible(clipBtn);
      await tester.tap(clipBtn);
      await tester.pumpAndSettle();
      expect(find.text('remote-log-snippet'), findsOneWidget);

      runtime.sentFrames.clear();
      await tester.enterText(
        find.byKey(const ValueKey('desktop-clipboard-send-field')),
        'local-fix-command',
      );
      await tester.tap(
        find.byKey(const ValueKey('desktop-clipboard-send-confirm')),
      );
      await tester.pumpAndSettle();
      expect(runtime.sentFrames, hasLength(1));
      expect(
        runtime.sentFrames.single.type,
        DesktopControlFrameType.clipboardText,
      );
      expect(
        utf8.decode(runtime.sentFrames.single.payload),
        'local-fix-command',
      );
    },
  );

  testWidgets(
    '直点触控与虚拟触控板双模式手势：单击左键、长按/双指右键、相对位移光标与双指滚轮',
    (tester) async {
      final host = sampleSshHost();
      final endpoint = HostEndpoint(
        label: 'Ubuntu VNC',
        resolution: DesktopResolutionPolicy.fixed(width: 1000, height: 500),
        protocol: EndpointProtocolConfig.vnc(port: 5901),
      );

      final (:runtime, sshService: _, container: _) = await mountWorkspace(
        tester,
        host: host,
        endpoint: endpoint,
        physicalSize: const Size(1200, 1600),
        dpr: 2.0,
      );

      List<
          ({
            int mode,
            int action,
            int buttons,
            double x,
            double y,
            double wheel,
          })> decodePointers() => [
            for (final f in runtime.sentFrames)
              if (f.type == DesktopControlFrameType.pointerEvent)
                () {
                  final v = ByteData.sublistView(f.payload);
                  return (
                    mode: v.getUint8(0),
                    action: v.getUint8(1),
                    buttons: v.getUint16(2, Endian.little),
                    x: v.getFloat32(4, Endian.little),
                    y: v.getFloat32(8, Endian.little),
                    wheel: v.getFloat32(12, Endian.little),
                  );
                }(),
          ];

      final gestureLayer = find.byKey(const ValueKey('desktop-gesture-layer'));
      final center = tester.getCenter(gestureLayer);

      // 1. 直点触控模式：点击画布中心 -> 映射为 (500, 250) 左键 Move + Down + Up
      expect(
        find.byKey(const ValueKey('desktop-virtual-cursor')),
        findsNothing,
      );
      runtime.sentFrames.clear();
      await tester.tapAt(center);
      await tester.pump();
      final directClick = decodePointers();
      expect(directClick.length, greaterThanOrEqualTo(3));
      expect(directClick[0].x, closeTo(500.0, 2.0));
      expect(directClick[0].y, closeTo(250.0, 2.0));
      expect(
        directClick.map((p) => (p.action, p.buttons)),
        containsAllInOrder([
          (DesktopPointerAction.move.code, 0),
          (DesktopPointerAction.down.code, desktopButtonLeft),
          (DesktopPointerAction.up.code, 0),
        ]),
      );

      // 2. 直点触控模式：原地长按 -> 右键（desktopButtonRight = 2）按下并抬起
      runtime.sentFrames.clear();
      final lpGesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 500));
      await lpGesture.up();
      await tester.pump();
      expect(
        decodePointers().map((p) => (p.action, p.buttons)),
        containsAllInOrder([
          (DesktopPointerAction.down.code, desktopButtonRight),
          (DesktopPointerAction.up.code, 0),
        ]),
      );

      // 3. 切换至虚拟触控板模式 -> 出现本地悬浮高对比光标
      await tester.tap(
        find.byKey(const ValueKey('desktop-toggle-pointer-mode')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('desktop-virtual-cursor')),
        findsOneWidget,
      );

      // 单指相对滑动 (+40, +20) -> 发出 trackpadRelative Move 事件，且不误触左键拖拽
      runtime.sentFrames.clear();
      await tester.timedDragFrom(
        center,
        const Offset(40, 20),
        const Duration(milliseconds: 80),
      );
      await tester.pump();
      final relMoves = decodePointers();
      expect(relMoves, isNotEmpty);
      expect(
        relMoves.every(
          (p) =>
              p.mode == DesktopPointerMode.trackpadRelative.code &&
              p.action == DesktopPointerAction.move.code &&
              p.buttons == 0,
        ),
        isTrue,
      );

      // 单指轻点 -> 在当前虚拟光标处触发左键单击
      runtime.sentFrames.clear();
      await tester.tapAt(center - const Offset(80, 80));
      await tester.pump();
      final padLeft = decodePointers();
      expect(
        padLeft.map((p) => (p.action, p.buttons)),
        containsAllInOrder([
          (DesktopPointerAction.down.code, desktopButtonLeft),
          (DesktopPointerAction.up.code, 0),
        ]),
      );

      // 双指同时轻点 -> 触发右键单击
      runtime.sentFrames.clear();
      final g1 = await tester.startGesture(center - const Offset(30, 0));
      final g2 = await tester.startGesture(center + const Offset(30, 0));
      await tester.pump(const Duration(milliseconds: 40));
      await g1.up();
      await g2.up();
      await tester.pump();
      expect(
        decodePointers().map((p) => (p.action, p.buttons)),
        containsAllInOrder([
          (DesktopPointerAction.down.code, desktopButtonRight),
          (DesktopPointerAction.up.code, 0),
        ]),
      );

      // 双指垂直滑动 -> 触发滚轮事件 (action == wheel && wheel != 0)
      runtime.sentFrames.clear();
      final s1 = await tester.startGesture(center - const Offset(30, 0));
      final s2 = await tester.startGesture(center + const Offset(30, 0));
      await tester.pump(const Duration(milliseconds: 16));
      await s1.moveBy(const Offset(0, -60));
      await s2.moveBy(const Offset(0, -60));
      await tester.pump(const Duration(milliseconds: 16));
      await s1.up();
      await s2.up();
      await tester.pump();
      expect(
        decodePointers().any(
          (p) => p.action == DesktopPointerAction.wheel.code && p.wheel != 0,
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    '同屏 SSH 终端抽屉（竖屏底部抽屉 + 横屏右侧分屏）及隧道断流 < 1s 非透明横幅与手动重连（RTE02/RTE04）',
    (tester) async {
      final host = sampleSshHost();
      final terminal = newTestTerminal();
      addTearDown(terminal.dispose);
      final activeTab = ActiveTerminalSession(
        id: 'ssh-tab-1',
        host: host,
        terminal: terminal,
        verifyHostKey: (_, __, ___) async => true,
        keyboardInteractive: null,
      );

      final endpoint = HostEndpoint(
        label: 'PVE 桌面',
        protocol: EndpointProtocolConfig.proxmoxVnc(
          node: 'pve01',
          guestKind: ProxmoxGuestKind.qemu,
          vmid: 100,
        ),
      );

      // 1. 竖屏（680dp < 720dp）打开底部同屏终端抽屉并拖拽调节高度
      final (:runtime, :sshService, container: _) = await mountWorkspace(
        tester,
        host: host,
        endpoint: endpoint,
        physicalSize: const Size(1360, 2200),
        dpr: 2.0,
        activeTabs: [activeTab],
      );

      expect(
        find.byKey(const ValueKey('desktop-terminal-drawer')),
        findsNothing,
      );
      final termBtn = find.byKey(
        const ValueKey('desktop-toggle-terminal-drawer'),
      );
      await tester.ensureVisible(termBtn);
      await tester.tap(termBtn);
      await tester.pump(const Duration(milliseconds: 100));

      final drawerFinder =
          find.byKey(const ValueKey('desktop-terminal-drawer'));
      expect(drawerFinder, findsOneWidget);
      final beforeHeight = tester.getSize(drawerFinder).height;
      await tester.drag(
        find.byKey(const ValueKey('desktop-terminal-resize-handle')),
        const Offset(0, -120),
      );
      await tester.pump();
      expect(tester.getSize(drawerFinder).height, greaterThan(beforeHeight));

      // 2. 旋转至横屏平板视口（1000dp >= 720dp）自动切换为左右并排分屏，无焦点死锁
      tester.view.physicalSize = const Size(2000, 1200);
      await tester.pump(const Duration(milliseconds: 150));
      final canvasRect = tester.getRect(
        find.byKey(const ValueKey('desktop-gesture-layer')),
      );
      final splitDrawerRect = tester.getRect(drawerFinder);
      expect(
        splitDrawerRect.left,
        greaterThanOrEqualTo(canvasRect.right - 1.0),
        reason: '横屏下终端应切换至远控画布右侧并排分屏',
      );

      await tester.tap(find.byKey(const ValueKey('desktop-terminal-close')));
      await tester.pump();
      expect(drawerFinder, findsNothing);

      // 3. 模拟首跳跳板机突然断流：< 1s 内弹出不透明断流横幅，且绝不静默自动重连（RTE02/RTE04）
      sshService.dropActiveChain();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final bannerFinder = find.byKey(
        const ValueKey('desktop-interrupted-banner'),
      );
      expect(bannerFinder, findsOneWidget);
      final bannerMaterial = tester.widget<Material>(bannerFinder);
      expect(
        bannerMaterial.color!.a,
        1.0,
        reason: 'UX02：断线横幅必须完全不透明，不与底层远控像素混叠',
      );

      // 等待 500ms 确认没有任何后台静默重拨
      await tester.pump(const Duration(milliseconds: 500));
      expect(runtime.openCount, 1);
      expect(sshService.connectHeadlessCalls, 1);

      // 4. 用户显式点击「重连」-> 建立第 2 代隧道与 Texture(textureId: 43)
      await tester.tap(find.byKey(const ValueKey('desktop-reconnect-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(bannerFinder, findsNothing);
      expect(runtime.openCount, 2);
      expect(sshService.connectHeadlessCalls, 2);
      expect(
        find.byKey(const ValueKey('desktop-gpu-texture-43')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    '非 GPU 纹理回退模式（preferGpuTextureWidget: false）实时合成 RGBA8888 脏矩形至 RawImage',
    (tester) async {
      final host = sampleSshHost();
      final endpoint = HostEndpoint(
        label: 'Headless VNC',
        resolution: DesktopResolutionPolicy.fixed(width: 4, height: 4),
        protocol: EndpointProtocolConfig.vnc(port: 5900),
      );

      final (:runtime, sshService: _, container: _) = await mountWorkspace(
        tester,
        host: host,
        endpoint: endpoint,
        preferGpuTexture: false,
      );

      final pixels = Uint8List(4 * 4 * 4);
      for (var i = 0; i < pixels.length; i += 4) {
        pixels[i] = 0x20;
        pixels[i + 1] = 0x90;
        pixels[i + 2] = 0xF0;
        pixels[i + 3] = 0xFF;
      }
      runtime.pushRgbaFrame(
        DesktopRgbaFrame(
          seq: 1,
          width: 4,
          height: 4,
          cursorKind: 0,
          dirtyX: 0,
          dirtyY: 0,
          dirtyW: 4,
          dirtyH: 4,
          rgbaBytes: pixels,
        ),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('desktop-rgba-raw-image')),
        findsOneWidget,
      );
    },
  );
}

class _SeededSessionController extends SessionController {
  _SeededSessionController(
    super.ssh,
    super.vault,
    super.ref,
    SessionState initial,
  ) {
    state = initial;
  }
}

class _RecordingDesktopRuntime
    implements DesktopSurfaceRuntime, DesktopRgbaFrameSource {
  int openCount = 0;
  int nextTextureId = 42;
  bool secretWasZeroedAfterOpen = false;
  final List<DesktopControlFrame> sentFrames = [];
  final List<(int, int, int)> resizes = [];
  StreamController<DesktopControlFrame>? _incoming;
  StreamController<DesktopRgbaFrame>? _rgbaFrames;

  @override
  Stream<DesktopRgbaFrame>? frameStreamOf(String sessionHandle) =>
      _rgbaFrames?.stream;

  void pushIncomingFrame(DesktopControlFrame frame) {
    final ctrl = _incoming;
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.add(frame);
    }
  }

  void pushRgbaFrame(DesktopRgbaFrame frame) {
    final ctrl = _rgbaFrames;
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.add(frame);
    }
  }

  @override
  Future<DesktopSurfaceHandle> open({
    required String sessionHandle,
    required int generation,
    required DesktopSurfaceOpenSpec spec,
    required TunneledStreamEndpoint tunnel,
  }) async {
    openCount++;
    final secretRef = spec.ephemeralSecret;
    spec.wipeSecret();
    secretWasZeroedAfterOpen =
        secretRef == null || secretRef.every((b) => b == 0);
    await _incoming?.close();
    await _rgbaFrames?.close();
    _incoming = StreamController<DesktopControlFrame>.broadcast();
    _rgbaFrames = StreamController<DesktopRgbaFrame>.broadcast();
    return DesktopSurfaceHandle(
      sessionHandle: sessionHandle,
      generation: generation,
      flutterTextureId: nextTextureId++,
      incomingFrames: _incoming!.stream,
    );
  }

  @override
  Future<void> resize({
    required String sessionHandle,
    required int generation,
    required int widthPx,
    required int heightPx,
    required int densityDpi,
  }) async {
    resizes.add((widthPx, heightPx, densityDpi));
  }

  @override
  void sendControlFrame({
    required String sessionHandle,
    required int generation,
    required DesktopControlFrame frame,
  }) {
    sentFrames.add(frame);
  }

  @override
  Future<void> close({
    required String sessionHandle,
    required int generation,
  }) async {
    final ctrl = _incoming;
    final rgba = _rgbaFrames;
    _incoming = null;
    _rgbaFrames = null;
    if (ctrl != null && !ctrl.isClosed) {
      await ctrl.close();
    }
    if (rgba != null && !rgba.isClosed) {
      await rgba.close();
    }
  }
}

class _WorkspaceTestSshService extends SshService {
  int connectHeadlessCalls = 0;
  final List<List<_DroppableSshClient>> chains = [];

  void dropActiveChain() {
    if (chains.isNotEmpty) {
      chains.last.first.drop();
    }
  }

  @override
  Future<List<SSHClient>> connectHeadless({
    required RoutePlan routePlan,
    required HostKeyVerifier verifyHostKey,
    KeyboardInteractiveHandler? keyboardInteractive,
    ConnectionAttempt? attempt,
  }) async {
    connectHeadlessCalls++;
    final built = [
      for (final hop in routePlan.hops) _DroppableSshClient(hop.host.id),
    ];
    chains.add(built);
    return built;
  }
}

class _DroppableSshClient implements SSHClient {
  _DroppableSshClient(this.id);
  final String id;
  final _done = Completer<void>();
  final _channels = <_LoopForwardChannel>[];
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
    final ch = _LoopForwardChannel();
    _channels.add(ch);
    return ch;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LoopForwardChannel implements SSHForwardChannel {
  final _in = StreamController<Uint8List>();
  final _out = StreamController<List<int>>();
  bool _dead = false;

  @override
  Stream<Uint8List> get stream => _in.stream;

  @override
  StreamSink<List<int>> get sink => _out.sink;

  @override
  Future<void> get done => _in.done;

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async => destroy();

  @override
  void destroy() {
    if (_dead) return;
    _dead = true;
    if (!_in.isClosed) unawaited(_in.close());
    if (!_out.isClosed) unawaited(_out.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
