import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plugin_api/plugin_api.dart';
import 'package:shun/domain/desktop/desktop_input_encoder.dart';
import 'package:shun/domain/models/host_endpoint.dart';
import 'package:shun/infrastructure/desktop/builtin_rust_desktop_engine.dart';

String? _resolveCompiledDylibPath() {
  final env = io.Platform.environment['SHUN_DESKTOP_CORE_LIB'];
  if (env != null && env.isNotEmpty && io.File(env).existsSync()) {
    return env;
  }
  final home = io.Platform.environment['HOME'] ?? '';
  final candidates = <String>[
    if (home.isNotEmpty)
      '$home/xshun-cargo-target/debug/libshun_desktop_core.dylib',
    if (home.isNotEmpty)
      '$home/xshun-cargo-target/debug/libshun_desktop_core.so',
    '/Users/bing/.gemini/users/user1/xshun-cargo-target/debug/libshun_desktop_core.dylib',
    '/Users/bing/xdw/xshun/target/debug/libshun_desktop_core.dylib',
  ];
  for (final path in candidates) {
    if (io.File(path).existsSync()) return path;
  }
  return null;
}

/// 内存异步字节流读取游标（供模拟远端 TigerVNC / Proxmox / xrdp 服务端精确消费协议帧）。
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
    if (w != null && !w.isCompleted) {
      w.complete();
    }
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

  Future<Uint8List> readUntilDoubleCrlf() async {
    while (true) {
      for (var i = 0; i + 3 < _buf.length; i++) {
        if (_buf[i] == 13 &&
            _buf[i + 1] == 10 &&
            _buf[i + 2] == 13 &&
            _buf[i + 3] == 10) {
          final end = i + 4;
          final out = Uint8List.fromList(_buf.sublist(0, end));
          _buf.removeRange(0, end);
          return out;
        }
      }
      if (_error != null) throw _error!;
      if (_eof) throw StateError('Unexpected EOF before HTTP header end');
      final w = _waiter = Completer<void>();
      await w.future;
    }
  }

  Future<void> dispose() => _sub.cancel();
}

final class _FakeDuplexTunnel {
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
    if (!serverToClient.isClosed) {
      await serverToClient.close();
    }
    if (!clientToServer.isClosed) {
      await clientToServer.close();
    }
  }
}

final class _RecordingGpuAllocator implements DesktopGpuSurfaceAllocator {
  int nextTextureId = 77;
  final List<(int, int, int)> created = [];
  final List<(int, int, int)> resized = [];
  final List<int> released = [];

  @override
  Future<int> createAndAttachSurface({
    required int nativeSessionId,
    required int widthPx,
    required int heightPx,
  }) async {
    created.add((nativeSessionId, widthPx, heightPx));
    return nextTextureId++;
  }

  @override
  Future<void> resizeSurface({
    required int nativeSessionId,
    required int widthPx,
    required int heightPx,
  }) async {
    resized.add((nativeSessionId, widthPx, heightPx));
  }

  @override
  Future<void> releaseSurface({required int nativeSessionId}) async {
    released.add(nativeSessionId);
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

void main() {
  group('Dual-channel desktop input encoder & modifier latch bar', () {
    test(
      'Ctrl+C and Alt+Tab emit AT Set 1 XT scancodes while Chinese IME text emits UTF-8 Unicode commits',
      () {
        final bar = DesktopModifierLatchBar();

        // 1. Tap Ctrl once (latchedOnce) + soft keyboard commits 'c' -> Ctrl↓, C↓, C↑, Ctrl↑
        final ctrlDown = bar.tapModifier(DesktopVirtualKey.ctrlLeft);
        expect(ctrlDown, hasLength(1));
        expect(ctrlDown.single.type, DesktopControlFrameType.keyScancode);
        expect(ctrlDown.single.payload, equals([0x1d, 0x00, 0x01, 0x00]));

        final cChord = bar.routeSoftKeyboardText('c');
        expect(cChord, hasLength(3));
        expect(cChord[0].payload, equals([0x2e, 0x00, 0x01, 0x00])); // C make
        expect(cChord[1].payload, equals([0x2e, 0x00, 0x00, 0x00])); // C break
        expect(
            cChord[2].payload, equals([0x1d, 0x00, 0x00, 0x00])); // Ctrl break
        expect(bar.hasActiveChordModifier, isFalse);

        // 2. Tap Alt once + virtual Tab -> Alt↓, Tab↓, Tab↑, Alt↑
        final altDown = bar.tapModifier(DesktopVirtualKey.altLeft);
        expect(altDown.single.payload, equals([0x38, 0x00, 0x01, 0x00]));
        final tabChord = bar.triggerVirtualKeyTap(DesktopVirtualKey.tab);
        expect(tabChord, hasLength(3));
        expect(tabChord[0].payload, equals([0x0f, 0x00, 0x01, 0x00]));
        expect(tabChord[1].payload, equals([0x0f, 0x00, 0x00, 0x00]));
        expect(tabChord[2].payload, equals([0x38, 0x00, 0x00, 0x00]));

        // 3. Soft keyboard Chinese phrase commits via 0x03 ImeUnicodeCommit
        final chinese = bar.routeSoftKeyboardText('你好世界，远控排障');
        expect(chinese, hasLength(1));
        expect(chinese.single.type, DesktopControlFrameType.imeUnicodeCommit);
        expect(utf8.decode(chinese.single.payload), '你好世界，远控排障');

        // 4. Flutter PhysicalKeyboardKey USB HID mapping & Ctrl+Alt+Del chord
        final hidC = encodeUsbHidKeyFrame(
          usbHidUsage: PhysicalKeyboardKey.keyC.usbHidUsage,
          down: true,
        );
        expect(hidC?.payload, equals([0x2e, 0x00, 0x01, 0x00]));
        final hidUp = encodeUsbHidKeyFrame(
          usbHidUsage: PhysicalKeyboardKey.arrowUp.usbHidUsage,
          down: true,
        );
        expect(hidUp?.payload, equals([0x48, 0x00, 0x03, 0x00])); // E0 + Down

        final cad = encodeCtrlAltDelChord();
        expect(cad, hasLength(6));
        expect(cad[2].payload, equals([0x53, 0x00, 0x03, 0x00])); // Delete E0↓
        expect(cad[3].payload, equals([0x53, 0x00, 0x02, 0x00])); // Delete E0↑
      },
    );

    test(
      'long multi-byte Chinese & Emoji IME commits split cleanly on Unicode scalar boundaries and clipboard obeys opt-in gate',
      () {
        final phrase = '远控排障🚀汉字输入测试' * 45; // > 1024 UTF-8 bytes
        final frames = encodeImeUnicodeCommits(phrase);
        expect(frames.length, greaterThan(1));
        final rebuilt = StringBuffer();
        for (final f in frames) {
          expect(f.payload.length, lessThanOrEqualTo(maxImeCommitBytes));
          rebuilt.write(utf8.decode(f.payload));
        }
        expect(rebuilt.toString(), phrase);

        expect(
          encodeClipboardFrame('secret', clipboardEnabled: false),
          isNull,
        );
        final allowed = encodeClipboardFrame(
          '显式复制文本',
          clipboardEnabled: true,
        );
        expect(allowed?.type, DesktopControlFrameType.clipboardText);
        expect(utf8.decode(allowed!.payload), '显式复制文本');
      },
    );
  });

  group('BuiltinRustDesktopEngine FFI end-to-end (RFB 3.8, Proxmox VNC, RDP)',
      () {
    final dylibPath = _resolveCompiledDylibPath();

    test(
      'RFB 3.8 / TigerVNC over zero-port socketpair: ZRLE frame, dynamic rotation resize, Ctrl+C + Chinese IME, secret wipe & <1s tunnel drop',
      () async {
        expect(
          dylibPath,
          isNotNull,
          reason: 'Expected compiled libshun_desktop_core.dylib',
        );
        final gpu = _RecordingGpuAllocator();
        final engine = BuiltinRustDesktopEngine(
          libraryPath: dylibPath,
          gpuSurfaceAllocator: gpu,
          framePollInterval: const Duration(milliseconds: 5),
        );
        final tunnel = _FakeDuplexTunnel();
        final reader = _AsyncByteReader(tunnel.clientToServer.stream);

        final observedKeysyms = <(int, bool)>[];
        final resizeRequests = <(int, int)>[];
        final gotDualInput = Completer<void>();

        // 驱动模拟 TigerVNC 服务端协程
        final serverFuture = () async {
          tunnel.sendFromServer(ascii.encode('RFB 003.008\n'));
          final clientVer = await reader.readExact(12);
          expect(ascii.decode(clientVer), 'RFB 003.008\n');

          // SecurityType::None (1)
          tunnel.sendFromServer([1, 1]);
          expect(await reader.readU8(), 1);
          tunnel.sendFromServer([0, 0, 0, 0]); // SecurityResult OK
          expect(await reader.readU8(), 1); // ClientInit shared=1

          // ServerInit 32x24
          final sinit = BytesBuilder()
            ..add(_u16be(32))
            ..add(_u16be(24))
            ..add([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 0, 8, 16, 0, 0, 0])
            ..add(_u32be(8))
            ..add(ascii.encode('TigerVNC'));
          tunnel.sendFromServer(sinit.takeBytes());

          // 读取客户端 SetPixelFormat(20) + SetEncodings(28) + FramebufferUpdateRequest(10) = 58B
          await reader.readExact(58);

          // 推送 ExtendedDesktopSize (-308) 激活客户端动态缩放能力 + 1 块 32x24 ZRLE 纯色瓦片
          // ZRLE: subencoding=1 (Solid), CPIXEL (24-bit in low 3 bytes LE: R=0x22, G=0x88, B=0xee)
          final zrleSolid = io.ZLibCodec().encode([1, 0x22, 0x88, 0xee]);
          final upd1 = BytesBuilder()
            ..add([0, 0])
            ..add(_u16be(2)) // 2 rects: ExtendedDesktopSize + ZRLE
            // Rect 1: ExtendedDesktopSize (32x24, 1 screen)
            ..add(_u16be(0))
            ..add(_u16be(0))
            ..add(_u16be(32))
            ..add(_u16be(24))
            ..add(_i32be(-308))
            ..add([1, 0, 0, 0])
            ..add(_u32be(1))
            ..add(_u16be(0))
            ..add(_u16be(0))
            ..add(_u16be(32))
            ..add(_u16be(24))
            ..add(_u32be(0))
            // Rect 2: ZRLE (16) 32x24
            ..add(_u16be(0))
            ..add(_u16be(0))
            ..add(_u16be(32))
            ..add(_u16be(24))
            ..add(_i32be(16))
            ..add(_u32be(zrleSolid.length))
            ..add(zrleSolid);
          tunnel.sendFromServer(upd1.takeBytes());

          // 循环消费客户端请求直到集齐动态旋转与双通道按键
          while (!gotDualInput.isCompleted) {
            final msgType = await reader.readU8();
            switch (msgType) {
              case 3: // FramebufferUpdateRequest (1 + 9 = 10B)
                await reader.readExact(9);
              case 251: // SetDesktopSize (1 + 7 + 16 = 24B)
                final body = await reader.readExact(7);
                final numScreens = body[5];
                await reader.readExact(numScreens * 16);
                final w = (body[1] << 8) | body[2];
                final h = (body[3] << 8) | body[4];
                resizeRequests.add((w, h));
                // 回应 ExtendedDesktopSize 确认新分辨率
                final ack = BytesBuilder()
                  ..add([0, 0])
                  ..add(_u16be(1))
                  ..add(_u16be(0))
                  ..add(_u16be(0))
                  ..add(_u16be(w))
                  ..add(_u16be(h))
                  ..add(_i32be(-308))
                  ..add([1, 0, 0, 0])
                  ..add(_u32be(1))
                  ..add(_u16be(0))
                  ..add(_u16be(0))
                  ..add(_u16be(w))
                  ..add(_u16be(h))
                  ..add(_u32be(0));
                tunnel.sendFromServer(ack.takeBytes());
              case 4: // KeyEvent (1 + 7 = 8B)
                final kb = await reader.readExact(7);
                final down = kb[0] != 0;
                final sym = ByteData.sublistView(kb, 3, 7).getUint32(0);
                observedKeysyms.add((sym, down));
                if (observedKeysyms.any((e) => e.$1 == 0x0100597d && !e.$2)) {
                  gotDualInput.complete();
                }
              case 5: // PointerEvent (1 + 5 = 6B)
                await reader.readExact(5);
              default:
                throw StateError('Unexpected RFB client message: $msgType');
            }
          }
        }();

        final secret = Uint8List.fromList(utf8.encode('EphemeralVncPass!'));
        final spec = DesktopSurfaceOpenSpec(
          protocol: DesktopProtocolKind.vnc,
          initialWidthPx: 32,
          initialHeightPx: 24,
          densityDpi: 160,
          ephemeralSecret: secret,
        );

        final handle = await engine.open(
          sessionHandle: 'vnc-e2e-1',
          generation: 1,
          spec: spec,
          tunnel: tunnel.clientEndpoint,
        );

        // 红线 6：返回瞬间 Dart 堆上的临时口令必须已全零擦除
        expect(secret.every((b) => b == 0), isTrue);
        expect(handle.flutterTextureId, 77);
        expect(gpu.created.single.$2, 32);

        final geometries = <DecodedRemoteGeometry>[];
        final ctrlSub = handle.incomingFrames.listen((f) {
          if (f.type == DesktopControlFrameType.remoteGeometryChanged) {
            geometries.add(DecodedRemoteGeometry.fromFrame(f));
          }
        });

        final firstFrame = await engine
            .frameStreamOf('vnc-e2e-1')!
            .first
            .timeout(const Duration(seconds: 3));
        expect((firstFrame.width, firstFrame.height), (32, 24));
        expect(
          firstFrame.rgbaBytes.sublist(0, 4),
          equals([0x22, 0x88, 0xee, 0xff]),
        );

        // 触发屏幕旋转动态缩放 (64x48)
        await engine.resize(
          sessionHandle: 'vnc-e2e-1',
          generation: 1,
          widthPx: 64,
          heightPx: 48,
          densityDpi: 240,
        );
        expect(gpu.resized.single.$2, 64);

        // 发送 Ctrl+C 硬件扫描码组合 + 中文软键盘提交 "你好"
        final bar = DesktopModifierLatchBar();
        for (final f in [
          ...bar.tapModifier(DesktopVirtualKey.ctrlLeft),
          ...bar.routeSoftKeyboardText('c'),
          ...bar.routeSoftKeyboardText('你好'),
        ]) {
          engine.sendControlFrame(
            sessionHandle: 'vnc-e2e-1',
            generation: 1,
            frame: f,
          );
        }

        await gotDualInput.future.timeout(const Duration(seconds: 3));
        await serverFuture;

        expect(resizeRequests, contains((64, 48)));
        expect(
          observedKeysyms,
          containsAllInOrder([
            (0xffe3, true), // XK_Control_L down
            (0x0063, true), // 'c' down
            (0x0063, false), // 'c' up
            (0xffe3, false), // XK_Control_L up
            (0x01004f60, true), // '你' UCS keysym down
            (0x0100597d, true), // '好' UCS keysym down
          ]),
        );

        // 等待 64x48 几何通知到达
        for (var i = 0;
            i < 40 && !geometries.any((g) => g.width == 64 && g.height == 48);
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(geometries.any((g) => g.width == 64 && g.height == 48), isTrue);

        // 模拟底层 SSH 隧道意外中断：1 秒内会话必须自动终止并回收 GPU 表面，绝不挂起
        final dropWatch = Stopwatch()..start();
        await tunnel.closeServer();
        while (engine.isSessionActive('vnc-e2e-1') &&
            dropWatch.elapsedMilliseconds < 1000) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        dropWatch.stop();
        expect(engine.isSessionActive('vnc-e2e-1'), isFalse);
        expect(dropWatch.elapsedMilliseconds, lessThan(1000));
        expect(gpu.released, hasLength(1));

        await ctrlSub.cancel();
        await reader.dispose();
        await engine.disposeAll();
      },
    );

    test(
      'Proxmox VE VNC (vncproxy + RFC 6455 binary WebSocket -> RFB 3.8) streams frames end-to-end',
      () async {
        final engine = BuiltinRustDesktopEngine(
          libraryPath: dylibPath,
          framePollInterval: const Duration(milliseconds: 5),
        );
        final tunnel = _FakeDuplexTunnel();
        final reader = _AsyncByteReader(tunnel.clientToServer.stream);

        final endpoint = HostEndpoint(
          label: 'PVE Ubuntu',
          protocol: EndpointProtocolConfig.proxmoxVnc(
            node: 'pve01',
            guestKind: ProxmoxGuestKind.qemu,
            vmid: 105,
          ),
        );
        engine.registerEndpointOptions(
          sessionHandle: 'pve-e2e-1',
          generation: 1,
          options: BuiltinDesktopEndpointOptions.fromEndpoint(endpoint),
        );

        Future<Uint8List> readMaskedWsPayload() async {
          final h2 = await reader.readExact(2);
          final masked = (h2[1] & 0x80) != 0;
          var len = h2[1] & 0x7f;
          if (len == 126) {
            final ext = await reader.readExact(2);
            len = (ext[0] << 8) | ext[1];
          }
          final mask = masked ? await reader.readExact(4) : Uint8List(4);
          final body = await reader.readExact(len);
          if (masked) {
            for (var i = 0; i < body.length; i++) {
              body[i] ^= mask[i & 3];
            }
          }
          return body;
        }

        void sendWsBinary(List<int> payload) {
          final b = BytesBuilder()..addByte(0x82);
          if (payload.length < 126) {
            b.addByte(payload.length);
          } else {
            b.addByte(126);
            b.add(_u16be(payload.length));
          }
          b.add(payload);
          tunnel.sendFromServer(b.takeBytes());
        }

        final pveServer = () async {
          // 1. POST /api2/json/nodes/pve01/qemu/105/vncproxy
          final hdr1 = utf8.decode(await reader.readUntilDoubleCrlf());
          expect(
            hdr1,
            contains('POST /api2/json/nodes/pve01/qemu/105/vncproxy HTTP/1.1'),
          );
          expect(
            hdr1,
            contains(
              'Authorization: PVEAPIToken=root@pam!shun=pve-token-secret',
            ),
          );
          final formBody = utf8.decode(await reader.readExact(11));
          expect(formBody, 'websocket=1');

          const jsonResp = '{"data":{"port":"5901","ticket":"PVEVNC:01"}}';
          tunnel.sendFromServer(
            utf8.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: ${jsonResp.length}\r\n\r\n'
              '$jsonResp',
            ),
          );

          // 2. GET .../vncwebsocket Upgrade
          final hdr2 = utf8.decode(await reader.readUntilDoubleCrlf());
          expect(
            hdr2,
            contains(
              '/api2/json/nodes/pve01/qemu/105/vncwebsocket?port=5901&vncticket=PVEVNC%3A01',
            ),
          );
          final keyLine = hdr2
              .split('\r\n')
              .firstWhere((l) => l.startsWith('Sec-WebSocket-Key:'));
          final wsKey = keyLine.split(':').last.trim();
          final digest = await Sha1().hash(
            utf8.encode('$wsKey' '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
          );
          final accept = base64.encode(digest.bytes);
          tunnel.sendFromServer(
            utf8.encode(
              'HTTP/1.1 101 Switching Protocols\r\n'
              'Upgrade: websocket\r\n'
              'Connection: Upgrade\r\n'
              'Sec-WebSocket-Accept: $accept\r\n\r\n',
            ),
          );

          // 3. RFB 3.8 inside WebSocket binary frames
          sendWsBinary(ascii.encode('RFB 003.008\n'));
          expect(ascii.decode(await readMaskedWsPayload()), 'RFB 003.008\n');
          sendWsBinary([1, 1]); // SecurityType::None for concise frame test
          expect(await readMaskedWsPayload(), equals([1]));
          sendWsBinary([0, 0, 0, 0]);
          expect(await readMaskedWsPayload(), equals([1]));

          final sinit = BytesBuilder()
            ..add(_u16be(16))
            ..add(_u16be(16))
            ..add([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 0, 8, 16, 0, 0, 0])
            ..add(_u32be(3))
            ..add(ascii.encode('PVE'));
          sendWsBinary(sinit.takeBytes());

          var initRead = 0;
          while (initRead < 58) {
            initRead += (await readMaskedWsPayload()).length;
          }

          // Push 4x4 emerald Raw rect [0x10, 0xd0, 0x60, 0x00]
          final upd = BytesBuilder()
            ..add([0, 0, 0, 1])
            ..add(_u16be(0))
            ..add(_u16be(0))
            ..add(_u16be(4))
            ..add(_u16be(4))
            ..add(_i32be(0));
          for (var i = 0; i < 16; i++) {
            upd.add([0x10, 0xd0, 0x60, 0x00]);
          }
          sendWsBinary(upd.takeBytes());
        }();

        final secret = Uint8List.fromList(utf8.encode('pve-token-secret'));
        await engine.open(
          sessionHandle: 'pve-e2e-1',
          generation: 1,
          spec: DesktopSurfaceOpenSpec(
            protocol: DesktopProtocolKind.proxmoxVnc,
            initialWidthPx: 16,
            initialHeightPx: 16,
            densityDpi: 160,
            username: 'root@pam!shun',
            ephemeralSecret: secret,
          ),
          tunnel: tunnel.clientEndpoint,
        );
        expect(secret.every((b) => b == 0), isTrue);

        final frame = await engine
            .frameStreamOf('pve-e2e-1')!
            .first
            .timeout(const Duration(seconds: 3));
        await pveServer;
        expect((frame.width, frame.height), (16, 16));
        expect(frame.rgbaBytes.sublist(0, 4), equals([0x10, 0xd0, 0x60, 0xff]));

        await engine.close(sessionHandle: 'pve-e2e-1', generation: 1);
        await tunnel.closeServer();
        await reader.dispose();
        await engine.disposeAll();
      },
    );

    test(
      'RDP (X.224 + CredSSP/NTLMv2 + MCS + DISP dynamic screen rotation + RLE bitmap + Alt+Tab & Chinese UTF-16LE Fast-Path)',
      () async {
        final engine = BuiltinRustDesktopEngine(
          libraryPath: dylibPath,
          framePollInterval: const Duration(milliseconds: 5),
        );
        final tunnel = _FakeDuplexTunnel();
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
          final src = [0x52, 0x44, 0x50, 0x00]; // "RDP\0"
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

        final handshakeReadyForResize = Completer<void>();
        final dispResized = Completer<(int, int)>();
        final fastPathInputObserved = Completer<Uint8List>();

        final rdpServer = () async {
          // 1. X.224 Connection Request -> Confirm (PROTOCOL_HYBRID = 0x02)
          await readTpktBody();
          writeTpkt([
            0x0e,
            0xd0,
            0x00,
            0x00,
            0x12,
            0x34,
            0x00,
            0x02,
            0x00,
            0x08,
            0x00,
            0x02,
            0x00,
            0x00,
            0x00,
          ]);

          // 2. CredSSP TSRequest Type 1 -> Type 2 Challenge -> Type 3 + TSCredentials
          await readDerPacket();
          final ntlmCh = Uint8List(56);
          ntlmCh.setRange(0, 8, ascii.encode('NTLMSSP\x00'));
          ByteData.sublistView(ntlmCh).setUint32(8, 2, Endian.little);
          ntlmCh.setRange(24, 32, [1, 2, 3, 4, 5, 6, 7, 8]);
          final ver = derTlv(0xa0, derTlv(0x02, [0x06]));
          final tok = derTlv(0xa1,
              derTlv(0x30, derTlv(0x30, derTlv(0xa0, derTlv(0x04, ntlmCh)))));
          tunnel.sendFromServer(derTlv(0x30, [...ver, ...tok]));
          await readDerPacket();

          // 3. MCS Connect-Initial -> Connect-Response + ChannelJoin (1007, 1003, 1004, 1005)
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
          await readTpktBody(); // ErectDomain
          await readTpktBody(); // AttachUser
          writeTpkt([0x02, 0xf0, 0x80, 0x2e, 0x00, 0x00, 0x06]);
          for (final ch in [1007, 1003, 1004, 1005]) {
            await readTpktBody();
            writeTpkt([
              0x02,
              0xf0,
              0x80,
              0x3e,
              0x00,
              0x00,
              0x06,
              (ch >> 8) & 0xff,
              ch & 0xff,
            ]);
          }
          await readTpktBody(); // Client Info PDU

          // 4. DemandActive (400x300)
          sendSrvMcs(1003, makeDemandActive(0x10011, 400, 300));
          for (var i = 0; i < 5; i++) {
            await readTpktBody();
          }

          // 5. Open DisplayControl DVC on drdynvc (1005), dvc_id = 3
          final dvcName = ascii.encode(
            'Microsoft::Windows::RDS::DisplayControl\x00',
          );
          final createBody = [0x10, 3, ...dvcName];
          final vcPdu = BytesBuilder()
            ..add(_u32le(createBody.length))
            ..add(_u32le(3))
            ..add(createBody);
          sendSrvMcs(1005, vcPdu.takeBytes());
          await readTpktBody(); // CREATE_RESPONSE_PDU
          handshakeReadyForResize.complete();

          // 6. Receive DISPLAYCONTROL_MONITOR_LAYOUT_PDU from client resize(640, 360)
          final layoutTpkt = await readTpktBody();
          // Parse tail of 58-byte DVC payload: width at tail-28, height at tail-24
          final layoutView = ByteData.sublistView(layoutTpkt);
          final base = layoutTpkt.length - 58;
          final reqW = layoutView.getUint32(base + 30, Endian.little);
          final reqH = layoutView.getUint32(base + 34, Endian.little);
          dispResized.complete((reqW, reqH));

          // Re-activate at 640x360 and push Fast-Path 16bpp RLE pure-red 2x2 bitmap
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
            ..add([0x64, 0x00, 0xf8]); // 4 red RGB565 pixels
          final bmpBytes = bmpUpd.takeBytes();
          final fp = BytesBuilder()
            ..add([0x00, 2 + 3 + bmpBytes.length, 0x01])
            ..add(_u16le(bmpBytes.length))
            ..add(bmpBytes);
          tunnel.sendFromServer(fp.takeBytes());

          // 7. Read 22 bytes of Fast-Path input (Alt↓ + Tab↓ + UTF-16LE "排障")
          fastPathInputObserved.complete(await reader.readExact(22));
        }();

        final secret = Uint8List.fromList(utf8.encode('RdpSecret#2026'));
        await engine.open(
          sessionHandle: 'rdp-e2e-1',
          generation: 1,
          spec: DesktopSurfaceOpenSpec(
            protocol: DesktopProtocolKind.rdp,
            initialWidthPx: 400,
            initialHeightPx: 300,
            densityDpi: 160,
            username: 'ops',
            domain: 'WORKGROUP',
            ephemeralSecret: secret,
          ),
          tunnel: tunnel.clientEndpoint,
        );
        expect(secret.every((b) => b == 0), isTrue);

        await handshakeReadyForResize.future
            .timeout(const Duration(seconds: 3));
        await engine.resize(
          sessionHandle: 'rdp-e2e-1',
          generation: 1,
          widthPx: 640,
          heightPx: 360,
          densityDpi: 240,
        );
        expect(
          await dispResized.future.timeout(const Duration(seconds: 3)),
          (640, 360),
        );

        DesktopRgbaFrame? redFrame;
        await for (final f in engine
            .frameStreamOf('rdp-e2e-1')!
            .timeout(const Duration(seconds: 3))) {
          if (f.width == 640 && f.height == 360 && f.rgbaBytes[0] == 0xff) {
            redFrame = f;
            break;
          }
        }
        expect(redFrame, isNotNull);
        expect(
          redFrame!.rgbaBytes.sublist(0, 4),
          equals([0xff, 0x00, 0x00, 0xff]),
        );

        // Send Alt↓ + Tab↓ XT scancodes + Chinese "排障" IME commit
        for (final f in [
          encodeVirtualKeyFrame(DesktopVirtualKey.altLeft, down: true),
          encodeVirtualKeyFrame(DesktopVirtualKey.tab, down: true),
          ...encodeImeUnicodeCommits('排障'),
        ]) {
          engine.sendControlFrame(
            sessionHandle: 'rdp-e2e-1',
            generation: 1,
            frame: f,
          );
        }

        final fpWire = await fastPathInputObserved.future.timeout(
          const Duration(seconds: 3),
        );
        await rdpServer;
        expect(fpWire.sublist(0, 4), equals([0x04, 0x04, 0x00, 0x38])); // Alt↓
        expect(fpWire.sublist(4, 8), equals([0x04, 0x04, 0x00, 0x0f])); // Tab↓
        // '排' = 0x6392 ([0x92, 0x63]), '障' = 0x969c ([0x9c, 0x96])
        expect(fpWire.sublist(11, 13), equals([0x92, 0x63]));
        expect(fpWire.sublist(17, 19), equals([0x9c, 0x96]));

        await engine.close(sessionHandle: 'rdp-e2e-1', generation: 1);
        await tunnel.closeServer();
        await reader.dispose();
        await engine.disposeAll();
      },
    );

    test(
      'RDP nlaRequired=true fails closed immediately when server attempts X.224 downgrade',
      () async {
        final engine = BuiltinRustDesktopEngine(
          libraryPath: dylibPath,
          framePollInterval: const Duration(milliseconds: 5),
        );
        final tunnel = _FakeDuplexTunnel();
        final reader = _AsyncByteReader(tunnel.clientToServer.stream);

        final downgradeServer = () async {
          final hdr = await reader.readExact(4);
          await reader.readExact(((hdr[2] << 8) | hdr[3]) - 4);
          // Respond with legacy PROTOCOL_RDP (0x00) instead of PROTOCOL_HYBRID
          const body = [
            0x0e,
            0xd0,
            0x00,
            0x00,
            0x12,
            0x34,
            0x00,
            0x02,
            0x00,
            0x08,
            0x00,
            0x00,
            0x00,
            0x00,
            0x00,
          ];
          tunnel.sendFromServer([0x03, 0x00, 0x00, 4 + body.length, ...body]);
        }();

        await engine.open(
          sessionHandle: 'rdp-downgrade-1',
          generation: 1,
          spec: DesktopSurfaceOpenSpec(
            protocol: DesktopProtocolKind.rdp,
            initialWidthPx: 800,
            initialHeightPx: 600,
            densityDpi: 160,
            username: 'Administrator',
            ephemeralSecret: Uint8List.fromList(utf8.encode('Secret!')),
            nlaRequired: true,
          ),
          tunnel: tunnel.clientEndpoint,
        );
        await downgradeServer;

        final watch = Stopwatch()..start();
        while (engine.isSessionActive('rdp-downgrade-1') &&
            watch.elapsedMilliseconds < 1000) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(engine.isSessionActive('rdp-downgrade-1'), isFalse);

        await tunnel.closeServer();
        await reader.dispose();
        await engine.disposeAll();
      },
    );
  });
}
