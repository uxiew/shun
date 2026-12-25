import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/dart.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/application/connection/port_forward_controller.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/domain/models/vault.dart';
import 'package:shun/domain/vault/host_summary.dart';
import 'package:shun/domain/web/intranet_service_bookmark.dart';
import 'package:shun/infrastructure/ssh/ssh_lease.dart';
import 'package:shun/infrastructure/ssh/ssh_service.dart';
import 'package:shun/infrastructure/storage/encrypted_vault_file.dart';
import 'package:shun/infrastructure/storage/service_bookmark_store.dart';
import 'package:shun/infrastructure/storage/vault_export_service.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/web/tunneled_intranet_client.dart';
import 'package:shun/presentation/web/host_services_sheet.dart';

import '../support/prism_test_host.dart';
import '../support/test_terminal.dart';
import '../support/ui_gallery_fixtures.dart' show UiGallerySessionController;

String _u(String scheme, String rest) => '$scheme' '://' '$rest';

class _FakeSshClient extends Fake implements SSHClient {
  final Completer<void> _done = Completer<void>();
  bool closed = false;

  @override
  bool get isClosed => closed;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    closed = true;
    if (!_done.isCompleted) _done.complete();
  }
}

class _RecordingForwards extends PortForwardController {
  final List<(ActiveTerminalSession, int, String, int)> localStarts = [];

  @override
  Future<void> startLocal({
    required ActiveTerminalSession session,
    required int localPort,
    required String remoteHost,
    required int remotePort,
  }) async {
    localStarts.add((session, localPort, remoteHost, remotePort));
    state = [
      ...state,
      ActivePortForward(
        id: 'r52-fwd-${localStarts.length}',
        kind: ForwardKind.local,
        localPort: localPort == 0 ? 43120 : localPort,
        remoteHost: remoteHost,
        remotePort: remotePort,
        sessionId: session.id,
        client: session.sshClient,
        hostLabel: session.host.label,
      ),
    ];
  }
}

Future<String> _readRawHttpRequestHead(Stream<Uint8List> socket) {
  final completer = Completer<String>();
  final buf = <int>[];
  late final StreamSubscription<Uint8List> sub;
  sub = socket.listen(
    (chunk) {
      buf.addAll(chunk);
      for (var i = 0; i <= buf.length - 4; i++) {
        if (buf[i] == 0x0D &&
            buf[i + 1] == 0x0A &&
            buf[i + 2] == 0x0D &&
            buf[i + 3] == 0x0A) {
          final head = latin1.decode(buf.sublist(0, i + 4));
          unawaited(sub.cancel());
          if (!completer.isCompleted) completer.complete(head);
          return;
        }
      }
    },
    onError: (Object e, StackTrace st) {
      if (!completer.isCompleted) completer.completeError(e, st);
    },
    onDone: () {
      if (!completer.isCompleted) completer.complete(latin1.decode(buf));
    },
  );
  return completer.future;
}

final class _ServerPassthroughSocket extends Stream<Uint8List>
    implements Socket {
  _ServerPassthroughSocket(this._inner, this._stream);

  final Socket _inner;
  final Stream<Uint8List> _stream;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _stream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  Encoding get encoding => _inner.encoding;
  @override
  set encoding(Encoding value) => _inner.encoding = value;
  @override
  void add(List<int> data) => _inner.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);
  @override
  Future<dynamic> addStream(Stream<List<int>> s) => _inner.addStream(s);
  @override
  void write(Object? object) => _inner.write(object);
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _inner.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _inner.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _inner.writeln(object);
  @override
  Future<dynamic> flush() => _inner.flush();
  @override
  Future<dynamic> close() => _inner.close();
  @override
  Future<dynamic> get done => _inner.done;
  @override
  void destroy() => _inner.destroy();
  @override
  InternetAddress get address => _inner.address;
  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;
  @override
  int get port => _inner.port;
  @override
  int get remotePort => _inner.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _inner.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _inner.setRawOption(option);
}

/// 在单次订阅的测试服务端 `Socket` 上读取首段 HTTP 请求头，保留同一订阅供后续 WebSocket 升级复用。
Future<({String rawHead, Socket remainingSocket})>
    _readHeadPreservingSocket(Socket server) {
  final completer = Completer<({String rawHead, Socket remainingSocket})>();
  final buf = <int>[];
  var upgraded = false;
  late final StreamController<Uint8List> restCtrl;
  late final StreamSubscription<Uint8List> sub;

  restCtrl = StreamController<Uint8List>(
    onPause: () => sub.pause(),
    onResume: () => sub.resume(),
    onCancel: () => sub.cancel(),
  );

  sub = server.listen(
    (chunk) {
      if (upgraded) {
        restCtrl.add(chunk);
        return;
      }
      buf.addAll(chunk);
      for (var i = 0; i <= buf.length - 4; i++) {
        if (buf[i] == 0x0D &&
            buf[i + 1] == 0x0A &&
            buf[i + 2] == 0x0D &&
            buf[i + 3] == 0x0A) {
          upgraded = true;
          final rawHead = latin1.decode(buf.sublist(0, i + 4));
          final leftover = buf.sublist(i + 4);
          buf.clear();
          if (leftover.isNotEmpty) {
            restCtrl.add(Uint8List.fromList(leftover));
          }
          completer.complete((
            rawHead: rawHead,
            remainingSocket: _ServerPassthroughSocket(server, restCtrl.stream),
          ));
          return;
        }
      }
    },
    onError: (Object e, StackTrace st) {
      if (!completer.isCompleted) {
        completer.completeError(e, st);
      } else {
        restCtrl.addError(e, st);
      }
    },
    onDone: () {
      if (!completer.isCompleted) {
        completer.complete((
          rawHead: latin1.decode(buf),
          remainingSocket: _ServerPassthroughSocket(server, restCtrl.stream),
        ));
      }
      unawaited(restCtrl.close());
    },
  );

  return completer.future;
}

Map<String, String> _parseRequestHeaders(String rawHead) {
  final result = <String, String>{};
  final lines = rawHead.split('\r\n');
  for (final line in lines.skip(1)) {
    final idx = line.indexOf(':');
    if (idx > 0) {
      result[line.substring(0, idx).trim().toLowerCase()] =
          line.substring(idx + 1).trim();
    }
  }
  return result;
}

Future<String> _certSha256Hex(File certFile) async {
  final derResult = await Process.run('/usr/bin/openssl', [
    'x509',
    '-in',
    certFile.path,
    '-outform',
    'DER',
  ], stdoutEncoding: null);
  if (derResult.exitCode != 0) {
    throw StateError('openssl 读取 DER 失败：${derResult.stderr}');
  }
  final derBytes = derResult.stdout as List<int>;
  final digest = const DartSha256().hashSync(derBytes).bytes;
  return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

Future<({File certFile, File keyFile, String sha256Hex})>
    _generateSelfSignedPem(
  Directory dir,
  String prefix,
  String dnsName,
) async {
  final certFile = File('${dir.path}/$prefix.crt');
  final keyFile = File('${dir.path}/$prefix.key');
  final result = await Process.run('/usr/bin/openssl', [
    'req',
    '-x509',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-keyout',
    keyFile.path,
    '-out',
    certFile.path,
    '-days',
    '2',
    '-subj',
    '/CN=$dnsName/O=$prefix',
    '-addext',
    'subjectAltName=DNS:$dnsName',
  ]);
  if (result.exitCode != 0) {
    throw StateError('openssl 生成测试证书失败：${result.stderr}');
  }
  final hex = await _certSha256Hex(certFile);
  return (certFile: certFile, keyFile: keyFile, sha256Hex: hex);
}

Future<({
  File caCertFile,
  ({File certFile, File keyFile, String sha256Hex}) leaf,
})> _generateCaAndSignedLeafPem(
  Directory dir,
  String dnsName,
) async {
  final caCertFile = File('${dir.path}/root_ca.crt');
  final caKeyFile = File('${dir.path}/root_ca.key');
  final caRes = await Process.run('/usr/bin/openssl', [
    'req',
    '-x509',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-keyout',
    caKeyFile.path,
    '-out',
    caCertFile.path,
    '-days',
    '2',
    '-subj',
    '/CN=Shun Test Intranet CA/O=shun_r52_ca',
    '-addext',
    'basicConstraints=critical,CA:TRUE',
    '-addext',
    'keyUsage=critical,keyCertSign,cRLSign',
  ]);
  if (caRes.exitCode != 0) {
    throw StateError('openssl 生成测试 CA 失败：${caRes.stderr}');
  }

  final leafKeyFile = File('${dir.path}/ca_leaf.key');
  final leafCsrFile = File('${dir.path}/ca_leaf.csr');
  final leafCertFile = File('${dir.path}/ca_leaf.crt');
  final leafExtFile = File('${dir.path}/ca_leaf.ext');
  await leafExtFile.writeAsString(
    'basicConstraints=CA:FALSE\n'
    'keyUsage=critical,digitalSignature,keyEncipherment\n'
    'extendedKeyUsage=serverAuth\n'
    'subjectAltName=DNS:$dnsName\n',
  );
  final csrRes = await Process.run('/usr/bin/openssl', [
    'req',
    '-new',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-keyout',
    leafKeyFile.path,
    '-out',
    leafCsrFile.path,
    '-subj',
    '/CN=$dnsName/O=shun_r52_leaf',
  ]);
  if (csrRes.exitCode != 0) {
    throw StateError('openssl 生成 CSR 失败：${csrRes.stderr}');
  }
  final signRes = await Process.run('/usr/bin/openssl', [
    'x509',
    '-req',
    '-in',
    leafCsrFile.path,
    '-CA',
    caCertFile.path,
    '-CAkey',
    caKeyFile.path,
    '-CAcreateserial',
    '-out',
    leafCertFile.path,
    '-days',
    '2',
    '-sha256',
    '-extfile',
    leafExtFile.path,
  ]);
  if (signRes.exitCode != 0) {
    throw StateError('openssl 签发测试服务端证书失败：${signRes.stderr}');
  }
  final hex = await _certSha256Hex(leafCertFile);
  return (
    caCertFile: caCertFile,
    leaf: (certFile: leafCertFile, keyFile: leafKeyFile, sha256Hex: hex),
  );
}

void main() {
  group('R52 URL 校验、危险协议拦截与外部浏览器路由边界', () {
    test('仅允许 http/https 书签，拦截 file/intent/javascript/data 及内嵌账号密码', () {
      final ok = IntranetServiceUrl.tryParse(_u('http', '127.0.0.1:3000/dash'));
      expect(ok.error, isNull);
      expect(ok.url!.host, '127.0.0.1');
      expect(ok.url!.port, 3000);
      expect(ok.url!.canonicalOrigin, _u('http', '127.0.0.1:3000'));
      expect(ok.url!.toRedactedString(), '${_u('http', '127.0.0.1:3000')}/***');

      for (final bad in [
        'file:///etc/passwd',
        'intent://scan/#Intent;scheme=zxing;end',
        'javascript:alert(document.cookie)',
        'data:text/html,<script>alert(1)</script>',
        'blob:null/123',
        'shun://vault/export',
        _u('http', 'admin:secret@127.0.0.1:3000/'),
        '${_u('http', '127.0.0.1:3000/')}\r\nX-Injected: 1',
      ]) {
        final res = IntranetServiceUrl.tryParse(bad, allowWebSocket: true);
        expect(res.url, isNull, reason: '应当拦截：$bad');
        expect(res.error, isNotNull);
      }
    });

    test('只读页面解析剥离脚本并标红拦截外部动作链接，无任何特权桥', () {
      final base = IntranetServiceUrl.tryParse(
        _u('https', 'pve.internal:8006/index.html'),
      ).url!;
      final wsSample = _u('wss', 'pve.internal:8006/api2/json/nodes/pve/vncws');
      final html = '''
<!doctype html>
<html>
  <head>
    <title>Proxmox Node 01</title>
    <script>window.shunBridge?.exportVault();</script>
  </head>
  <body>
    <h1>Cluster Healthy</h1>
    <p>CPU 12% &amp; RAM 41%</p>
    <a href="/api2/json/version">API Version</a>
    <a href="javascript:stealVault()">Run JS</a>
    <a href="intent://evil#Intent;end">Launch Intent</a>
    <a href="file:///data/data/top.xdwa.shun/prefs.xml">Read Local File</a>
    <script src="/app.bundle.js"></script>
    <div>$wsSample</div>
  </body>
</html>
''';
      final doc = inspectUntrustedResponseBody(
        baseUrl: base,
        contentType: 'text/html; charset=utf-8',
        bodyText: html,
      );
      expect(doc.isHtml, isTrue);
      expect(doc.title, 'Proxmox Node 01');
      expect(doc.summaryText, contains('Cluster Healthy'));
      expect(doc.summaryText, contains('CPU 12% & RAM 41%'));
      expect(doc.summaryText, isNot(contains('exportVault')));

      final blocked = doc.resources
          .where((r) => r.kind == ExtractedResourceKind.blocked)
          .map((r) => r.rawHref)
          .toList();
      expect(
        blocked,
        containsAll([
          'javascript:stealVault()',
          'intent://evil#Intent;end',
          'file:///data/data/top.xdwa.shun/prefs.xml',
        ]),
      );

      final safeLink = doc.resources.firstWhere(
        (r) => r.kind == ExtractedResourceKind.link,
      );
      expect(
        safeLink.resolvedUrl!.displayUrl,
        _u('https', 'pve.internal:8006/api2/json/version'),
      );

      final sub = doc.resources.firstWhere(
        (r) => r.kind == ExtractedResourceKind.subresource,
      );
      expect(
        sub.resolvedUrl!.displayUrl,
        _u('https', 'pve.internal:8006/app.bundle.js'),
      );

      final ws = doc.resources.firstWhere(
        (r) => r.kind == ExtractedResourceKind.websocket,
      );
      expect(ws.resolvedUrl!.displayUrl, wsSample);
    });

    test('外部浏览器策略：诚实拒绝路由继承假承诺，说明回环与同机访问边界', () {
      final loopbackUrl =
          IntranetServiceUrl.tryParse(_u('http', '127.0.0.1:9000/')).url!;
      final loopbackEval = evaluateExternalBrowserPolicy(
        url: loopbackUrl,
        routePlan: null,
      );
      expect(loopbackEval.canInheritAppRoute, isFalse);
      expect(loopbackEval.routeReason, contains('连向手机自身'));
      expect(loopbackEval.sameDeviceBoundaryNotice, contains('127.0.0.1'));
      expect(loopbackEval.sameDeviceBoundaryNotice, contains('其他应用也能访问'));

      final intranetHttps =
          IntranetServiceUrl.tryParse(_u('https', '10.20.30.40:8443/')).url!;
      final proxyHost = HostProfile.create(
        id: 'h-proxy',
        label: 'proxied',
        hostname: '10.20.30.40',
        username: 'ops',
      ).copyWith(
        proxyConfig: const ProxyConfig(
          type: ProxyType.socks5,
          host: '192.0.2.10',
          port: 1080,
        ),
      );
      final plan = hostRouteStatus(
        proxyHost,
        hosts: [proxyHost],
        proxyProfiles: const [],
        keys: const [],
        identities: const [],
      ).plan!;
      final proxyEval = evaluateExternalBrowserPolicy(
        url: intranetHttps,
        routePlan: plan,
      );
      expect(proxyEval.canInheritAppRoute, isFalse);
      expect(proxyEval.routeReason, contains('无法继承本 App 的 SSH、代理或跳板路线'));
      expect(proxyEval.httpsHostMismatchHint, isNotNull);
    });
  });

  group('R52 受控隧道全链路：路线覆盖、零 Direct、跨站隔离与会话失效', () {
    test('地址/内网域名/重定向/子资源/WebSocket 100% 走指定路线，跨站剥离认证头且不透传 Cookie',
        () async {
      final store = InMemoryServiceBookmarkStore();
      final dialedTargets = <String>[];
      final observedRequests = <String, Map<String, String>>{};

      final client = TunneledIntranetClient(
        store: store,
        connector: (targetHost, targetPort) async {
          dialedTargets.add('$targetHost:$targetPort');
          final pair = IntranetTunnelChannel.createInMemoryPair();
          unawaited(() async {
            final rawServer = pair.server.toSocket();
            try {
              final headAndRest = await _readHeadPreservingSocket(rawServer);
              final rawHead = headAndRest.rawHead;
              final server = headAndRest.remainingSocket;
              final requestLine = rawHead.split('\r\n').first;
              final headers = _parseRequestHeaders(rawHead);
              observedRequests['$targetHost:$targetPort $requestLine'] =
                  headers;

              if (targetHost == 'grafana.internal' &&
                  targetPort == 3000 &&
                  requestLine.startsWith('GET /login ')) {
                // 种下当前站点 Cookie，并先同站 302 到 /step2。
                server.add(
                  utf8.encode(
                    'HTTP/1.1 302 Found\r\n'
                    'Set-Cookie: grafana_sess=secret_cookie_a; Path=/; HttpOnly\r\n'
                    'Location: /step2\r\n'
                    'Content-Length: 0\r\n\r\n',
                  ),
                );
              } else if (targetHost == 'grafana.internal' &&
                  targetPort == 3000 &&
                  requestLine.startsWith('GET /step2 ')) {
                // 再跨 Origin（跳往 sso.internal:3001）重定向，验证 Authorization 与 Cookie 被剥离！
                server.add(
                  utf8.encode(
                    'HTTP/1.1 302 Found\r\n'
                    'Location: ${_u('http', 'sso.internal:3001/callback')}\r\n'
                    'Content-Length: 0\r\n\r\n',
                  ),
                );
              } else if (targetHost == 'sso.internal' &&
                  targetPort == 3001 &&
                  requestLine.startsWith('GET /callback ')) {
                const body =
                    '<html><head><title>SSO OK</title></head><body>Ready</body></html>';
                server.add(
                  utf8.encode(
                    'HTTP/1.1 200 OK\r\n'
                    'Content-Type: text/html; charset=utf-8\r\n'
                    'Content-Length: ${body.length}\r\n\r\n'
                    '$body',
                  ),
                );
              } else if (targetHost == 'grafana.internal' &&
                  targetPort == 3000 &&
                  requestLine.startsWith('GET /api/health ')) {
                const jsonBody = '{"database":"ok"}';
                server.add(
                  utf8.encode(
                    'HTTP/1.1 200 OK\r\n'
                    'Content-Type: application/json\r\n'
                    'Content-Length: ${jsonBody.length}\r\n\r\n'
                    '$jsonBody',
                  ),
                );
              } else if (targetHost == 'grafana.internal' &&
                  targetPort == 3000 &&
                  requestLine.startsWith('GET /api/live/ws ')) {
                final key = headers['sec-websocket-key']!;
                final accept = base64.encode(
                  const DartSha1()
                      .hashSync(
                        utf8.encode(
                          '$key' '258EAFA5-E914-47DA-95CA-C5AB0DC85B11',
                        ),
                      )
                      .bytes,
                );
                server.add(
                  utf8.encode(
                    'HTTP/1.1 101 Switching Protocols\r\n'
                    'Upgrade: websocket\r\n'
                    'Connection: Upgrade\r\n'
                    'Sec-WebSocket-Accept: $accept\r\n\r\n',
                  ),
                );
                await server.flush();
                final serverWs = WebSocket.fromUpgradedSocket(
                  server,
                  serverSide: true,
                );
                await for (final msg in serverWs) {
                  serverWs.add('echo:$msg');
                }
                return;
              }
              await server.flush();
              await server.close();
            } catch (_) {
              rawServer.destroy();
            }
          }());
          return pair.client;
        },
      );
      addTearDown(client.close);

      final startUrl =
          IntranetServiceUrl.tryParse(_u('http', 'grafana.internal:3000/login'))
              .url!;
      final resp = await client.fetch(
        startUrl,
        headers: const {'Authorization': 'Bearer top_secret_token'},
      );

      expect(resp.statusCode, 200);
      expect(resp.inspected.title, 'SSO OK');
      expect(resp.redirectChain, hasLength(2));
      expect(resp.redirectChain[0].crossOrigin, isFalse);
      expect(resp.redirectChain[0].strippedAuth, isFalse);
      expect(resp.redirectChain[1].crossOrigin, isTrue);
      expect(resp.redirectChain[1].strippedAuth, isTrue);

      // 同站第二跳携带了 Authorization 与 Cookie。
      final step2Headers =
          observedRequests['grafana.internal:3000 GET /step2 HTTP/1.1']!;
      expect(step2Headers['authorization'], 'Bearer top_secret_token');
      expect(step2Headers['cookie'], 'grafana_sess=secret_cookie_a');

      // 跨站第三跳绝不透传 Authorization 与原站 Cookie！
      final ssoHeaders =
          observedRequests['sso.internal:3001 GET /callback HTTP/1.1']!;
      expect(ssoHeaders.containsKey('authorization'), isFalse);
      expect(ssoHeaders.containsKey('cookie'), isFalse);

      // 子资源同样走隧道（且从 sso.internal 跨回 grafana.internal 时不带 sso 的额外认证头，但自动带上 grafana 自身同站 Cookie）。
      final subResp = await client.fetchSubresource(
        refererUrl: resp.finalUrl,
        rawReference: _u('http', 'grafana.internal:3000/api/health'),
        parentHeaders: const {'Authorization': 'Bearer sso_only'},
      );
      expect(subResp.inspected.isJson, isTrue);
      expect(subResp.inspected.summaryText, contains('"database": "ok"'));
      final subHeaders =
          observedRequests['grafana.internal:3000 GET /api/health HTTP/1.1']!;
      expect(subHeaders.containsKey('authorization'), isFalse);
      expect(subHeaders['cookie'], 'grafana_sess=secret_cookie_a');

      // WebSocket 握手与双向消息同样 100% 经受控隧道传输（内网域名原样送入隧道，本机零 DNS）。
      final wsUrl = IntranetServiceUrl.tryParse(
        _u('ws', 'grafana.internal:3000/api/live/ws'),
        allowWebSocket: true,
      ).url!;
      final ws = await client.connectWebSocket(wsUrl);
      ws.sendText('ping-intranet');
      final echoed =
          await ws.messages.first.timeout(const Duration(seconds: 5));
      expect(echoed, 'echo:ping-intranet');
      final wsHeaders =
          observedRequests['grafana.internal:3000 GET /api/live/ws HTTP/1.1']!;
      expect(wsHeaders['cookie'], 'grafana_sess=secret_cookie_a');
      await ws.close();

      expect(
        dialedTargets,
        equals([
          'grafana.internal:3000',
          'grafana.internal:3000',
          'sso.internal:3001',
          'grafana.internal:3000',
          'grafana.internal:3000',
        ]),
      );
    });

    test('重定向指向危险外部协议（intent/file/javascript）时立即阻断', () async {
      final client = TunneledIntranetClient(
        store: InMemoryServiceBookmarkStore(),
        connector: (_, __) async {
          final pair = IntranetTunnelChannel.createInMemoryPair();
          unawaited(() async {
            final server = pair.server.toSocket();
            await _readRawHttpRequestHead(server);
            server.add(
              utf8.encode(
                'HTTP/1.1 302 Found\r\n'
                'Location: intent://attack#Intent;scheme=shun;end\r\n'
                'Content-Length: 0\r\n\r\n',
              ),
            );
            await server.flush();
            await server.close();
          }());
          return pair.client;
        },
      );
      addTearDown(client.close);

      final url = IntranetServiceUrl.tryParse(_u('http', '10.0.0.5:8080/')).url!;
      await expectLater(
        () => client.fetch(url),
        throwsA(isA<UnsafeIntranetSchemeException>()),
      );
    });

    test('代理/隧道失效时零 Direct 请求；关闭所属会话后在途 WebSocket 与 Cookie 全部失效',
        () async {
      // 1. 在 IOOverrides + HttpOverrides 层拦截一切底层 Socket.connect / HttpClient 直连企图；
      //    当隧道拨号抛错时，客户端必须立即失败，OS 直连与本机 DNS 企图计数必须严格为 0！
      var directSocketAttempts = 0;
      var directHttpClientAttempts = 0;

      final failingClient = TunneledIntranetClient(
        store: InMemoryServiceBookmarkStore(),
        connector: (_, __) async {
          throw const SocketException('SOCKS5 代理不可达');
        },
      );
      final trapUrl =
          IntranetServiceUrl.tryParse(_u('http', '127.0.0.1:18080/secret'))
              .url!;

      await IOOverrides.runZoned(
        () => HttpOverrides.runZoned(
          () async {
            await expectLater(
              () => failingClient.fetch(trapUrl),
              throwsA(isA<SocketException>()),
            );
            await expectLater(
              () => failingClient.connectWebSocket(
                IntranetServiceUrl.tryParse(
                  _u('ws', '127.0.0.1:18080/ws'),
                  allowWebSocket: true,
                ).url!,
              ),
              throwsA(isA<SocketException>()),
            );
          },
          createHttpClient: (_) {
            directHttpClientAttempts++;
            throw StateError('禁止创建系统直连 HttpClient');
          },
        ),
        socketConnect: (host, port, {sourceAddress, sourcePort = 0, timeout}) {
          directSocketAttempts++;
          throw StateError('禁止发起系统 Direct Socket.connect($host:$port)');
        },
        socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) {
          directSocketAttempts++;
          throw StateError('禁止发起系统 Direct Socket.startConnect($host:$port)');
        },
      );

      expect(directSocketAttempts, 0, reason: '代理或隧道失败时绝不能退回 Direct 直连');
      expect(directHttpClientAttempts, 0, reason: '绝不使用系统全局 HttpClient');

      // 2. 会话生命周期绑定：关闭所属会话后活跃 WebSocket、在途 HTTP 与内存 Cookie 立即全部失效。
      final sessionLost = Completer<void>();
      final store = InMemoryServiceBookmarkStore();
      final liveClient = TunneledIntranetClient(
        store: store,
        sessionLost: sessionLost.future,
        sessionClosedLabel: 'prod-jump',
        connector: (_, __) async {
          final pair = IntranetTunnelChannel.createInMemoryPair();
          unawaited(() async {
            final rawServer = pair.server.toSocket();
            final headAndRest = await _readHeadPreservingSocket(rawServer);
            final rawHead = headAndRest.rawHead;
            final server = headAndRest.remainingSocket;
            final headers = _parseRequestHeaders(rawHead);
            if (headers['upgrade'] == 'websocket') {
              final key = headers['sec-websocket-key']!;
              final accept = base64.encode(
                const DartSha1()
                    .hashSync(
                      utf8.encode(
                        '$key' '258EAFA5-E914-47DA-95CA-C5AB0DC85B11',
                      ),
                    )
                    .bytes,
              );
              server.add(
                utf8.encode(
                  'HTTP/1.1 101 Switching Protocols\r\n'
                  'Upgrade: websocket\r\n'
                  'Connection: Upgrade\r\n'
                  'Sec-WebSocket-Accept: $accept\r\n\r\n',
                ),
              );
              await server.flush();
              final serverWs = WebSocket.fromUpgradedSocket(
                server,
                serverSide: true,
              );
              await serverWs.drain<void>().catchError((_) {});
            }
          }());
          return pair.client;
        },
      );

      liveClient.cookieJar.storeFromSetCookieHeaders(
        trapUrl,
        const ['sid=ephemeral_123; Path=/'],
      );
      expect(liveClient.cookieJar.count, 1);

      final ws = await liveClient.connectWebSocket(
        IntranetServiceUrl.tryParse(
          _u('ws', '10.0.0.8:9090/events'),
          allowWebSocket: true,
        ).url!,
      );
      expect(ws.isClosed, isFalse);

      // 模拟所属终端会话关闭。
      sessionLost.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(liveClient.isClosed, isTrue);
      expect(liveClient.cookieJar.isEmpty, isTrue);
      expect(ws.isClosed, isTrue);
      await expectLater(
        () => liveClient.fetch(trapUrl),
        throwsA(isA<ConnectionGone>()),
      );
    });
  });

  group('R52 TLS 证书校验与自签按站点/指纹单独信任', () {
    late Directory certDir;
    late File caCertFile;
    late ({File certFile, File keyFile, String sha256Hex}) caSignedLeaf;
    late ({File certFile, File keyFile, String sha256Hex}) certA;
    late ({File certFile, File keyFile, String sha256Hex}) certB;

    setUpAll(() async {
      certDir = await Directory.systemTemp.createTemp('shun_r52_certs_');
      final caBundle =
          await _generateCaAndSignedLeafPem(certDir, 'panel.internal');
      caCertFile = caBundle.caCertFile;
      caSignedLeaf = caBundle.leaf;
      certA = await _generateSelfSignedPem(certDir, 'cert_a', 'panel.internal');
      certB = await _generateSelfSignedPem(certDir, 'cert_b', 'panel.internal');
    });

    tearDownAll(() async {
      await certDir.delete(recursive: true).catchError((_) => certDir);
    });

    IntranetStreamConnector tlsServerConnector(
      ({File certFile, File keyFile, String sha256Hex}) activeCert,
    ) {
      return (targetHost, targetPort) async {
        final pair = IntranetTunnelChannel.createInMemoryPair();
        final serverCtx = SecurityContext()
          ..useCertificateChain(activeCert.certFile.path)
          ..usePrivateKey(activeCert.keyFile.path);
        unawaited(() async {
          try {
            final tlsServer = await pair.server.toSecureServerSocket(serverCtx);
            await _readRawHttpRequestHead(tlsServer);
            final body = '{"origin":"$targetHost:$targetPort"}';
            tlsServer.add(
              utf8.encode(
                'HTTP/1.1 200 OK\r\n'
                'Content-Type: application/json\r\n'
                'Content-Length: ${body.length}\r\n\r\n'
                '$body',
              ),
            );
            await tlsServer.flush();
            await tlsServer.close();
          } catch (_) {
            await pair.server.close().catchError((_) {});
          }
        }());
        return pair.client;
      };
    }

    bool verifyAgainstTestCa(X509Certificate cert, String host) {
      final peerFile = File(
        '${certDir.path}/verify_peer_${DateTime.now().microsecondsSinceEpoch}.pem',
      );
      peerFile.writeAsStringSync(cert.pem);
      try {
        final chainRes = Process.runSync('/usr/bin/openssl', [
          'verify',
          '-purpose',
          'sslserver',
          '-CAfile',
          caCertFile.path,
          peerFile.path,
        ]);
        if (chainRes.exitCode != 0) return false;
        final textRes = Process.runSync('/usr/bin/openssl', [
          'x509',
          '-in',
          peerFile.path,
          '-text',
          '-noout',
        ]);
        if (textRes.exitCode != 0) return false;
        final text = '${textRes.stdout}';
        return RegExp('DNS:${RegExp.escape(host)}(?:,|\\s|\$)').hasMatch(text);
      } finally {
        if (peerFile.existsSync()) {
          peerFile.deleteSync();
        }
      }
    }

    test('受信任根证书自动通过；自签证书按单个 Origin+SHA256 确认，跨端口不泛化，换证立即阻断',
        () async {
      final store = InMemoryServiceBookmarkStore();
      final url8443 =
          IntranetServiceUrl.tryParse(_u('https', 'panel.internal:8443/status'))
              .url!;
      final url9443 =
          IntranetServiceUrl.tryParse(_u('https', 'panel.internal:9443/status'))
              .url!;
      final urlWrongHost =
          IntranetServiceUrl.tryParse(_u('https', 'other.internal:8443/status'))
              .url!;

      // 1. 当服务端证书由可信根 CA 签发且 SAN 域名匹配时，无需弹窗直接通过（systemTrusted）；
      //    同一张 CA 签发证书若主机名不匹配（other.internal），仍被严格拦截。
      final trustedCtx = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificates(caCertFile.path);
      final trustedClient = TunneledIntranetClient(
        store: store,
        securityContext: trustedCtx,
        trustedRootVerifierForTest: verifyAgainstTestCa,
        connector: tlsServerConnector(caSignedLeaf),
      );
      final okTrusted = await trustedClient.fetch(url8443);
      expect(okTrusted.tlsStatus, IntranetTlsStatus.systemTrusted);
      expect(okTrusted.peerCertSha256Hex, caSignedLeaf.sha256Hex);
      expect(await store.listPinnedCertificates(), isEmpty);
      await expectLater(
        () => trustedClient.fetch(urlWrongHost),
        throwsA(isA<TlsUntrustedCertificateException>()),
      );
      await trustedClient.close();

      // 2. 默认不信任自签证书：未确认时抛出 TlsUntrustedCertificateException，携带精确 SHA-256 指纹。
      var currentServerCert = certA;
      final untrustedCtx = SecurityContext(withTrustedRoots: false);
      final client = TunneledIntranetClient(
        store: store,
        securityContext: untrustedCtx,
        trustedRootVerifierForTest: verifyAgainstTestCa,
        connector: (h, p) => tlsServerConnector(currentServerCert)(h, p),
      );
      addTearDown(client.close);

      await expectLater(
        () => client.fetch(url8443),
        throwsA(
          isA<TlsUntrustedCertificateException>().having(
            (e) => e.challenge.sha256Hex,
            'sha256Hex',
            certA.sha256Hex,
          ),
        ),
      );

      // 3. 用户针对 panel.internal:8443 单独确认该指纹后，8443 放行（pinnedSelfSigned）。
      TlsCertificateChallenge? seenChallenge;
      final pinnedResp = await client.fetch(
        url8443,
        onUntrustedCertificate: (challenge) async {
          seenChallenge = challenge;
          return true;
        },
      );
      expect(seenChallenge, isNotNull);
      expect(seenChallenge!.origin, _u('https', 'panel.internal:8443'));
      expect(pinnedResp.tlsStatus, IntranetTlsStatus.pinnedSelfSigned);

      // 4. 同主机另一端口 panel.internal:9443 仍未放行（证明按站点+端口隔离，无全局忽略）。
      await expectLater(
        () => client.fetch(url9443),
        throwsA(isA<TlsUntrustedCertificateException>()),
      );

      // 5. 服务端在 8443 上更换为另一张自签证书 certB 时，立即阻断并抛 TlsCertificateChangedException！
      currentServerCert = certB;
      await expectLater(
        () => client.fetch(
          url8443,
          onUntrustedCertificate: (_) async => true,
        ),
        throwsA(
          isA<TlsCertificateChangedException>()
              .having((e) => e.expectedSha256Hex, 'expected', certA.sha256Hex)
              .having((e) => e.actualSha256Hex, 'actual', certB.sha256Hex),
        ),
      );
    });
  });

  group('R52 导出隔离与 UI 交互（零自动开端口、显式本地转发确认）', () {
    test('敏感服务书签 URL、查询令牌、TLS 指纹与会话 Cookie 绝不进入加密导出与扫码互传载荷',
        () async {
      final secureMap = <String, String>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async {
          final args = (call.arguments as Map?) ?? const {};
          final key =
              '${args['options']?['sharedPreferencesName'] ?? 'default'}:${args['key']}';
          switch (call.method) {
            case 'write':
              secureMap[key] = args['value'] as String;
              return null;
            case 'read':
              return secureMap[key];
            case 'delete':
              secureMap.remove(key);
              return null;
            default:
              return null;
          }
        },
      );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          null,
        ),
      );

      const secretBookmarkToken = 'intranet_super_secret_token_99182';
      const secretCookieVal = 'cookie_never_exported_77412';
      const store = SecureServiceBookmarkStore();
      final sensitiveUrl = IntranetServiceUrl.tryParse(
        _u('https', '10.99.88.77:8443/admin?api_key=$secretBookmarkToken'),
      ).url!;
      await store.saveBookmark(
        HostServiceBookmark(
          id: 'bm-1',
          hostId: 'host-prod-1',
          label: 'Admin Panel',
          url: sensitiveUrl,
          createdAtMs: 100,
          updatedAtMs: 200,
        ),
      );
      await store.pinCertificate(
        PinnedOriginCertificate(
          origin: sensitiveUrl.canonicalOrigin,
          sha256Hex: 'a' * 64,
          subject: '/CN=internal-secret-ca',
          approvedAtMs: 300,
        ),
      );
      final cookieJar = IntranetSessionCookieJar()
        ..storeFromSetCookieHeaders(
          sensitiveUrl,
          const ['admin_sid=$secretCookieVal; Path=/; Secure'],
        );
      expect(
        cookieJar.cookieHeaderFor(sensitiveUrl),
        contains(secretCookieVal),
      );

      final host = HostProfile.create(
        id: 'host-prod-1',
        label: 'Prod Server',
        hostname: '203.0.113.50',
        username: 'deploy',
      );
      final vault = VaultData.empty().copyWith(hosts: [host]);

      // 1. 加密备份导出文件与解密后的保险库均零包含书签 URL、token、指纹或 Cookie。
      Uint8List? savedCipherBytes;
      final exporter = VaultExportService(
        pickerWritesBytes: true,
        saveFile: ({
          dialogTitle,
          fileName,
          type = FileType.any,
          allowedExtensions,
          bytes,
        }) async {
          savedCipherBytes = bytes;
          return '/tmp/mock-export.json';
        },
      );
      final encoded = await EncryptedVaultFile.encode(
        vault: vault,
        passphrase: 'correct-horse-battery-staple',
        appVersion: '1.4.7',
      );
      final exportRes = await exporter.exportEncrypted(encoded);
      expect(exportRes, VaultExportResult.saved);

      final rawCipherText = utf8.decode(savedCipherBytes!);
      final decrypted = await EncryptedVaultFile.decrypt(
        EncryptedVaultFile.tryParse(savedCipherBytes!)!,
        'correct-horse-battery-staple',
      );
      final decryptedJson =
          jsonEncode(decrypted.toJson(legacySyncSnapshot: true));
      final transferPlain =
          utf8.decode(EncryptedVaultFile.plainForTransfer(vault));

      for (final payload in [rawCipherText, decryptedJson, transferPlain]) {
        expect(payload, isNot(contains(secretBookmarkToken)));
        expect(payload, isNot(contains(secretCookieVal)));
        expect(payload, isNot(contains('10.99.88.77')));
        expect(payload, isNot(contains('internal-secret-ca')));
      }

      // 且本机独立加密存储仍能正常读回该主机的服务书签。
      final reloaded = await store.listForHost('host-prod-1');
      expect(reloaded.single.url.displayUrl, contains(secretBookmarkToken));
    });

    testWidgets('书签面板、受控检视与外部浏览器边界交互：零自动开端口，仅确认后开启 127.0.0.1 转发',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 900);
      addTearDown(tester.view.reset);

      final host = HostProfile.create(
        id: 'web-host',
        label: 'web-host',
        hostname: '198.51.100.20',
        username: 'ops',
      ).copyWith(
        proxyConfig: const ProxyConfig(
          type: ProxyType.socks5,
          host: '192.0.2.1',
          port: 1080,
        ),
      );
      final tab = ActiveTerminalSession(
        id: 'tab-1',
        host: host,
        terminal: newTestTerminal(),
        verifyHostKey: (_, __, ___) async => false,
        keyboardInteractive: null,
        sshClients: [_FakeSshClient()],
      );
      final forwards = _RecordingForwards();
      final bookmarkStore = InMemoryServiceBookmarkStore();

      SharedPreferences.setMockInitialValues({
        'shun_vault_v1': jsonEncode({
          'hosts': [host.toJson()],
        }),
      });
      const storageChannel =
          MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(storageChannel, (_) async => null);
      addTearDown(
        () => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(storageChannel, null),
      );

      final repository = await VaultRepository.open();
      final container = ProviderContainer(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(repository),
          serviceBookmarkStoreProvider.overrideWithValue(bookmarkStore),
          portForwardControllerProvider.overrideWith((_) => forwards),
          sessionControllerProvider.overrideWith(
            (ref) => UiGallerySessionController(
              ref.read(vaultControllerProvider.notifier),
              ref,
              SessionState(sessions: [tab]),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      TunneledIntranetClient buildTestClient(ServiceBookmarkStore s) {
        return TunneledIntranetClient(
          store: s,
          connector: (targetHost, targetPort) async {
            final pair = IntranetTunnelChannel.createInMemoryPair();
            unawaited(() async {
              final server = pair.server.toSocket();
              await _readRawHttpRequestHead(server);
              const html =
                  '<html><head><title>Grafana Internal</title></head>'
                  '<body><h1>Node Dashboard</h1>'
                  '<a href="javascript:evil()">Blocked JS</a></body></html>';
              server.add(
                utf8.encode(
                  'HTTP/1.1 200 OK\r\n'
                  'Content-Type: text/html; charset=utf-8\r\n'
                  'Content-Length: ${html.length}\r\n\r\n'
                  '$html',
                ),
              );
              await server.flush();
              await server.close();
            }());
            return pair.client;
          },
        );
      }

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: Scaffold(
              body: HostServicesSheet(
                host: host,
                session: tab,
                inspectorClientBuilder: buildTestClient,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 打开面板时绝不自动打开任何端口。
      expect(forwards.localStarts, isEmpty);
      expect(find.text('还没有服务书签'), findsOneWidget);

      // 2. 新建一个服务书签。
      await tester.tap(find.byKey(const ValueKey('r52-add-service-bookmark')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('r52-bookmark-label-field')),
        'Grafana',
      );
      await tester.enterText(
        find.byKey(const ValueKey('r52-bookmark-url-field')),
        _u('http', '127.0.0.1:3000/'),
      );
      await tester.tap(find.byKey(const ValueKey('r52-save-service-bookmark')));
      await tester.pumpAndSettle();

      final saved = (await bookmarkStore.listForHost(host.id)).single;
      expect(saved.label, 'Grafana');
      expect(forwards.localStarts, isEmpty);

      // 3. 点击「受控内网检视」：通过隧道加载只读摘要与拦截列表，仍不打开任何本地 TCP 端口！
      await tester.tap(
        find.byKey(ValueKey('r52-inspect-bookmark-${saved.id}')),
      );
      await tester.pumpAndSettle();
      expect(find.text('Grafana Internal'), findsOneWidget);
      expect(find.textContaining('Node Dashboard'), findsOneWidget);
      expect(find.text('已拦截外部协议'), findsOneWidget);
      expect(forwards.localStarts, isEmpty);

      // 返回书签列表。
      await tester.tap(find.byKey(const ValueKey('shun-page-back')));
      await tester.pumpAndSettle();

      // 4. 点击「外部浏览器」：先展示路由不继承与同机访问边界说明，确认前不启动端口转发！
      await tester.tap(
        find.byKey(ValueKey('r52-external-bookmark-${saved.id}')),
      );
      await tester.pumpAndSettle();
      expect(find.text('外部浏览器与本地转发'), findsOneWidget);
      expect(find.textContaining('连向手机自身'), findsOneWidget);
      expect(find.textContaining('其他应用也能访问'), findsOneWidget);
      expect(forwards.localStarts, isEmpty);

      // 5. 用户显式点击「开启本地转发」后才启动 127.0.0.1 转发并展示本地回环地址。
      await tester.tap(find.byKey(const ValueKey('r52-enable-local-forward')));
      await tester.pumpAndSettle();
      expect(forwards.localStarts, hasLength(1));
      expect(forwards.localStarts.single.$3, '127.0.0.1');
      expect(forwards.localStarts.single.$4, 3000);
      expect(
        find.byKey(const ValueKey('r52-active-local-forward-url')),
        findsOneWidget,
      );
    });
  });
}
