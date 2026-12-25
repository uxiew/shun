import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../domain/web/intranet_service_bookmark.dart';
import '../ssh/ssh_lease.dart';
import '../storage/service_bookmark_store.dart';

const String _wsGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

/// 一条受控隧道字节流（例如 `SshLease` 上的 `direct-tcpip` 转发通道）。
final class IntranetTunnelChannel {
  IntranetTunnelChannel({
    required this.inbound,
    required this.send,
    required this.close,
    FutureOr<void> Function()? closeWrite,
  }) : _closeWrite = closeWrite;

  final Stream<Uint8List> inbound;
  final void Function(Uint8List chunk) send;
  final Future<void> Function() close;
  final FutureOr<void> Function()? _closeWrite;

  Future<void> closeWrite() async {
    if (_closeWrite != null) {
      await _closeWrite();
    }
  }

  /// 创建一对纯内存双向隧道通道（零系统套接字、零 `bind`、零本地端口），供测试或内存态桥接使用。
  static ({IntranetTunnelChannel client, IntranetTunnelChannel server})
      createInMemoryPair() {
    final clientToServer = StreamController<Uint8List>();
    final serverToClient = StreamController<Uint8List>();

    final clientSide = IntranetTunnelChannel(
      inbound: serverToClient.stream,
      send: (chunk) {
        if (!clientToServer.isClosed) {
          clientToServer.add(Uint8List.fromList(chunk));
        }
      },
      closeWrite: () {
        if (!clientToServer.isClosed) {
          unawaited(clientToServer.close());
        }
      },
      close: () async {
        if (!clientToServer.isClosed) {
          unawaited(clientToServer.close());
        }
      },
    );

    final serverSide = IntranetTunnelChannel(
      inbound: clientToServer.stream,
      send: (chunk) {
        if (!serverToClient.isClosed) {
          serverToClient.add(Uint8List.fromList(chunk));
        }
      },
      closeWrite: () {
        if (!serverToClient.isClosed) {
          unawaited(serverToClient.close());
        }
      },
      close: () async {
        if (!serverToClient.isClosed) {
          unawaited(serverToClient.close());
        }
      },
    );

    return (client: clientSide, server: serverSide);
  }

  /// 将当前隧道字节流直接包装为纯内存 `Socket`（零 OS 套接字系统调用）。
  Socket toSocket() {
    final raw = _ChannelRawSocket(this);
    return _RawSocketAdapter(raw, onForceClose: raw.forceClose);
  }

  /// 在当前隧道字节流之上运行系统 BoringSSL 服务端握手（零 `bind` 系统调用，仅供测试桩验证 TLS）。
  Future<Socket> toSecureServerSocket(SecurityContext context) async {
    final raw = _ChannelRawSocket(this);
    try {
      final secure = await RawSecureSocket.secureServer(raw, context);
      return _RawSocketAdapter(
        secure,
        onForceClose: () async {
          await secure.close().catchError((_) => secure);
          await raw.forceClose();
        },
      );
    } catch (_) {
      await raw.forceClose();
      rethrow;
    }
  }
}

/// 隧道拨号函数：`targetHost` 原样送往远端 SSH 通道（或上游代理），本机不做 DNS 解析、不发起 Direct 连接。
typedef IntranetStreamConnector = Future<IntranetTunnelChannel> Function(
  String targetHost,
  int targetPort,
);

enum IntranetTlsStatus {
  /// 明文 HTTP / WS（经加密 SSH 隧道承载，远端最后一跳为明文）。
  plaintextHttp,

  /// HTTPS / WSS，远端证书通过操作系统可信根证书与主机名校验。
  systemTrusted,

  /// HTTPS / WSS，远端使用自签/内网证书，且与用户针对该 Origin 单独确认固定的 SHA-256 指纹完全一致。
  pinnedSelfSigned,
}

final class TlsCertificateChallenge {
  const TlsCertificateChallenge({
    required this.origin,
    required this.sha256Hex,
    required this.subject,
    required this.issuer,
    required this.startValidity,
    required this.endValidity,
  });

  final String origin;
  final String sha256Hex;
  final String subject;
  final String issuer;
  final DateTime startValidity;
  final DateTime endValidity;

  String get formattedFingerprint => formatSha256Colon(sha256Hex);
}

final class TlsUntrustedCertificateException implements Exception {
  const TlsUntrustedCertificateException(this.challenge);

  final TlsCertificateChallenge challenge;

  @override
  String toString() =>
      '站点 ${challenge.origin} 的 TLS 证书未通过系统信任校验，需单独核对指纹（${challenge.formattedFingerprint}）';
}

final class TlsCertificateChangedException implements Exception {
  const TlsCertificateChangedException({
    required this.origin,
    required this.expectedSha256Hex,
    required this.actualSha256Hex,
    required this.subject,
  });

  final String origin;
  final String expectedSha256Hex;
  final String actualSha256Hex;
  final String subject;

  @override
  String toString() =>
      '站点 $origin 的 TLS 证书指纹已变化，已阻断连接（原指纹 ${formatSha256Colon(expectedSha256Hex)}，现指纹 ${formatSha256Colon(actualSha256Hex)}）';
}

final class UnsafeIntranetSchemeException implements Exception {
  const UnsafeIntranetSchemeException(this.message);

  final String message;

  @override
  String toString() => message;
}

final class IntranetProtocolException implements Exception {
  const IntranetProtocolException(this.message);

  final String message;

  @override
  String toString() => message;
}

final class IntranetRedirectHop {
  const IntranetRedirectHop({
    required this.from,
    required this.to,
    required this.statusCode,
    required this.crossOrigin,
    required this.strippedAuth,
  });

  final IntranetServiceUrl from;
  final IntranetServiceUrl to;
  final int statusCode;
  final bool crossOrigin;
  final bool strippedAuth;
}

final class IntranetHttpResponse {
  const IntranetHttpResponse({
    required this.requestedUrl,
    required this.finalUrl,
    required this.statusCode,
    required this.reasonPhrase,
    required this.headers,
    required this.bodyBytes,
    required this.bodyTruncated,
    required this.tlsStatus,
    this.peerCertSha256Hex,
    required this.redirectChain,
    required this.inspected,
  });

  final IntranetServiceUrl requestedUrl;
  final IntranetServiceUrl finalUrl;
  final int statusCode;
  final String reasonPhrase;
  final Map<String, List<String>> headers;
  final Uint8List bodyBytes;
  final bool bodyTruncated;
  final IntranetTlsStatus tlsStatus;
  final String? peerCertSha256Hex;
  final List<IntranetRedirectHop> redirectChain;
  final SafeInspectedDocument inspected;

  String? headerValue(String lowercaseName) {
    final values = headers[lowercaseName.toLowerCase()];
    if (values == null || values.isEmpty) return null;
    return values.first;
  }

  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);
}

final class TunneledWebSocketSession {
  TunneledWebSocketSession._({
    required this.url,
    required this.tlsStatus,
    this.peerCertSha256Hex,
    required WebSocket webSocket,
    required Future<void> Function() closeBridge,
  })  : _webSocket = webSocket,
        _closeBridge = closeBridge;

  final IntranetServiceUrl url;
  final IntranetTlsStatus tlsStatus;
  final String? peerCertSha256Hex;
  final WebSocket _webSocket;
  final Future<void> Function() _closeBridge;
  bool _closed = false;

  bool get isClosed => _closed || _webSocket.readyState == WebSocket.closed;

  Stream<Object?> get messages => _webSocket;

  void sendText(String text) {
    if (isClosed) {
      throw const SocketException('内网 WebSocket 通道已关闭');
    }
    _webSocket.add(text);
  }

  void sendBytes(List<int> bytes) {
    if (isClosed) {
      throw const SocketException('内网 WebSocket 通道已关闭');
    }
    _webSocket.add(bytes);
  }

  Future<void> close([int? code, String? reason]) async {
    if (_closed) return;
    _closed = true;
    try {
      await _webSocket
          .close(code ?? WebSocketStatus.normalClosure, reason)
          .timeout(const Duration(milliseconds: 500));
    } catch (_) {
      // 底层会话已断开时直接销毁隧道桥接。
    }
    await _closeBridge();
  }
}

/// 绑定单代 SSH 会话租约（或受控隧道连接器）的零直连内网 HTTP/HTTPS/WebSocket 客户端（R52）。
///
/// 核心保证：
/// 1. **100% 走用户指定路线**：地址、DNS（远端解析）、重定向、子资源与 WebSocket 全部经 [_connector] 拨号；
///    本机不调 `InternetAddress.lookup`，代理或 SSH 失败绝不降级直连。
/// 2. **零本地监听端口、零 `bind` 系统调用**：直接将隧道字节流适配为内存态 `RawSocket` 驱动 BoringSSL
///    `RawSecureSocket.secure`，不绑定任何 TCP/UDP/UNIX 端口或网卡。
/// 3. **会话关闭即刻全毁**：所属 `SshLease` 一旦断开或关闭，所有在途流、WebSocket 与内存 Cookie 立即清空销毁。
/// 4. **按站点指纹确认 TLS 与跨站认证隔离**：无全局忽略证书错误开关；跨 Origin 重定向自动剥离 `Authorization` 与 `Cookie`。
final class TunneledIntranetClient {
  TunneledIntranetClient({
    required IntranetStreamConnector connector,
    required ServiceBookmarkStore store,
    Future<void>? sessionLost,
    IntranetSessionCookieJar? cookieJar,
    SecurityContext? securityContext,
    String sessionClosedLabel = '当前主机',
    @visibleForTesting
    bool Function(X509Certificate cert, String host)?
        trustedRootVerifierForTest,
  })  : _connector = connector,
        _store = store,
        cookieJar = cookieJar ?? IntranetSessionCookieJar(),
        _securityContext =
            securityContext ?? SecurityContext(withTrustedRoots: true),
        _sessionClosedLabel = sessionClosedLabel,
        _trustedRootVerifierForTest = trustedRootVerifierForTest {
    sessionLost?.then((_) => unawaited(close()));
  }

  factory TunneledIntranetClient.fromSshLease(
    SshLease lease, {
    required ServiceBookmarkStore store,
    IntranetSessionCookieJar? cookieJar,
    SecurityContext? securityContext,
  }) {
    return TunneledIntranetClient(
      store: store,
      cookieJar: cookieJar,
      securityContext: securityContext,
      sessionLost: lease.lost,
      sessionClosedLabel: lease.hostLabel,
      connector: (targetHost, targetPort) async {
        final channel = await lease.read(
          (client) => client.forwardLocal(targetHost, targetPort),
        );
        return IntranetTunnelChannel(
          inbound: channel.stream,
          send: (chunk) => channel.sink.add(chunk),
          closeWrite: () async {
            try {
              await channel.sink.close();
            } catch (_) {}
          },
          close: () async {
            try {
              await channel.close();
            } catch (_) {}
          },
        );
      },
    );
  }

  static const int defaultMaxBodyBytes = 512 * 1024;
  static const int defaultMaxHeaderBytes = 32 * 1024;
  static const int defaultMaxRedirects = 5;

  final IntranetStreamConnector _connector;
  final ServiceBookmarkStore _store;
  final IntranetSessionCookieJar cookieJar;
  final SecurityContext _securityContext;
  final String _sessionClosedLabel;
  final bool Function(X509Certificate cert, String host)?
      _trustedRootVerifierForTest;

  final Set<_ChannelRawSocket> _activeChannels = <_ChannelRawSocket>{};
  final Set<TunneledWebSocketSession> _activeWebSockets =
      <TunneledWebSocketSession>{};
  bool _closed = false;

  bool get isClosed => _closed;

  int get activeChannelCount => _activeChannels.length;

  /// 执行受控 GET 请求（含手动有界重定向、TLS 指纹核验、跨站认证剥离与只读结构化提取）。
  Future<IntranetHttpResponse> fetch(
    IntranetServiceUrl initialUrl, {
    Map<String, String>? headers,
    int maxRedirects = defaultMaxRedirects,
    int maxBodyBytes = defaultMaxBodyBytes,
    Duration timeout = const Duration(seconds: 15),
    Future<bool> Function(TlsCertificateChallenge challenge)?
        onUntrustedCertificate,
  }) async {
    _ensureOpen();
    if (initialUrl.isWebSocket) {
      throw const IntranetProtocolException('WebSocket 地址请使用 WebSocket 连通性核验');
    }

    var currentUrl = initialUrl;
    var activeHeaders = _sanitizeCustomHeaders(headers);
    final redirectChain = <IntranetRedirectHop>[];

    for (var hop = 0; hop <= maxRedirects; hop++) {
      _ensureOpen();
      final hopResult = await _executeSingleHttpGet(
        currentUrl,
        customHeaders: activeHeaders,
        maxBodyBytes: maxBodyBytes,
        timeout: timeout,
        onUntrustedCertificate: onUntrustedCertificate,
      );

      final setCookies = hopResult.headers['set-cookie'];
      if (setCookies != null && setCookies.isNotEmpty && !_closed) {
        cookieJar.storeFromSetCookieHeaders(currentUrl, setCookies);
      }

      if (_isRedirectStatus(hopResult.statusCode)) {
        final location = hopResult.headers['location']?.firstOrNull;
        if (location != null && location.trim().isNotEmpty) {
          if (hop >= maxRedirects) {
            throw const IntranetProtocolException('重定向次数超过上限（最多 5 次）');
          }
          final resolved = currentUrl.resolveTarget(
            location,
            allowWebSocket: false,
          );
          if (resolved.blockedScheme) {
            throw UnsafeIntranetSchemeException(
              resolved.error ?? '已拦截危险重定向协议',
            );
          }
          if (resolved.url == null) {
            throw IntranetProtocolException(
              resolved.error ?? '重定向目标地址无效',
            );
          }
          final nextUrl = resolved.url!;
          final crossOrigin = !currentUrl.isSameOriginAs(nextUrl);
          var strippedAuth = false;
          if (crossOrigin) {
            strippedAuth = _stripSensitiveHeadersInPlace(activeHeaders);
          }
          redirectChain.add(
            IntranetRedirectHop(
              from: currentUrl,
              to: nextUrl,
              statusCode: hopResult.statusCode,
              crossOrigin: crossOrigin,
              strippedAuth: strippedAuth,
            ),
          );
          currentUrl = nextUrl;
          continue;
        }
      }

      final bodyText = utf8.decode(hopResult.bodyBytes, allowMalformed: true);
      final contentType = hopResult.headers['content-type']?.firstOrNull;
      final inspected = inspectUntrustedResponseBody(
        baseUrl: currentUrl,
        contentType: contentType,
        bodyText: bodyText,
      );

      return IntranetHttpResponse(
        requestedUrl: initialUrl,
        finalUrl: currentUrl,
        statusCode: hopResult.statusCode,
        reasonPhrase: hopResult.reasonPhrase,
        headers: hopResult.headers,
        bodyBytes: hopResult.bodyBytes,
        bodyTruncated: hopResult.bodyTruncated,
        tlsStatus: hopResult.tlsStatus,
        peerCertSha256Hex: hopResult.peerCertSha256Hex,
        redirectChain: List<IntranetRedirectHop>.unmodifiable(redirectChain),
        inspected: inspected,
      );
    }

    throw const IntranetProtocolException('重定向次数超过上限（最多 5 次）');
  }

  /// 基于当前页面上下文拉取子资源或跳转链接（强制继承同一隧道与跨站隔离规则）。
  Future<IntranetHttpResponse> fetchSubresource({
    required IntranetServiceUrl refererUrl,
    required String rawReference,
    Map<String, String>? parentHeaders,
    Future<bool> Function(TlsCertificateChallenge challenge)?
        onUntrustedCertificate,
  }) async {
    _ensureOpen();
    final resolved = refererUrl.resolveTarget(
      rawReference,
      allowWebSocket: false,
    );
    if (resolved.blockedScheme) {
      throw UnsafeIntranetSchemeException(resolved.error ?? '已拦截外部或脚本协议');
    }
    if (resolved.url == null) {
      throw IntranetProtocolException(resolved.error ?? '子资源地址无效');
    }
    final target = resolved.url!;
    final forwarded = _sanitizeCustomHeaders(parentHeaders);
    if (!refererUrl.isSameOriginAs(target)) {
      _stripSensitiveHeadersInPlace(forwarded);
    }
    return fetch(
      target,
      headers: forwarded,
      onUntrustedCertificate: onUntrustedCertificate,
    );
  }

  /// 经同一受控隧道完成 RFC 6455 `ws` / `wss` 握手并返回会话句柄（所属 SSH 会话断开时自动关闭）。
  Future<TunneledWebSocketSession> connectWebSocket(
    IntranetServiceUrl wsUrl, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 15),
    Future<bool> Function(TlsCertificateChallenge challenge)?
        onUntrustedCertificate,
  }) async {
    _ensureOpen();
    if (!wsUrl.isWebSocket) {
      throw const IntranetProtocolException('WebSocket 连接仅支持 ws 或 wss 地址');
    }

    final opened = await _openConnectedSocketWithTlsPolicy(
      wsUrl,
      timeout: timeout,
      onUntrustedCertificate: onUntrustedCertificate,
    );

    final rawChannel = opened.rawChannel;
    final socket = opened.socket;
    try {
      final random = Random.secure();
      final nonce = Uint8List.fromList(
        List<int>.generate(16, (_) => random.nextInt(256)),
      );
      final secKey = base64.encode(nonce);
      final expectedAccept = base64.encode(
        const DartSha1()
            .hashSync(utf8.encode('$secKey$_wsGuid'))
            .bytes,
      );

      final custom = _sanitizeCustomHeaders(headers);
      final cookie = cookieJar.cookieHeaderFor(wsUrl);
      final req = StringBuffer()
        ..write('GET ${wsUrl.pathWithQuery} HTTP/1.1\r\n')
        ..write('Host: ${wsUrl.hostHeader}\r\n')
        ..write('Upgrade: websocket\r\n')
        ..write('Connection: Upgrade\r\n')
        ..write('Sec-WebSocket-Key: $secKey\r\n')
        ..write('Sec-WebSocket-Version: 13\r\n')
        ..write('Origin: ${wsUrl.canonicalOrigin}\r\n');
      if (cookie != null &&
          !custom.keys.any((k) => k.toLowerCase() == 'cookie')) {
        req.write('Cookie: $cookie\r\n');
      }
      for (final entry in custom.entries) {
        req.write('${entry.key}: ${entry.value}\r\n');
      }
      req.write('\r\n');

      final reader = _BufferedSocketReader(socket);
      socket.add(utf8.encode(req.toString()));
      await socket.flush().timeout(timeout);
      final head = await reader
          .readHttpHeaderBlock(maxBytes: defaultMaxHeaderBytes)
          .timeout(timeout);
      if (head.statusCode != 101) {
        throw IntranetProtocolException(
          'WebSocket 握手被拒绝（HTTP ${head.statusCode}）',
        );
      }
      final upgrade = head.headers['upgrade']?.firstOrNull?.toLowerCase() ?? '';
      final accept = head.headers['sec-websocket-accept']?.firstOrNull?.trim();
      if (!upgrade.contains('websocket') || accept != expectedAccept) {
        throw const IntranetProtocolException('WebSocket 握手响应头校验未通过');
      }

      final leftover = reader.detachRemainingAndPause();
      final adaptedSocket = _UpgradedSocketAdapter(
        inner: socket,
        initialBytes: leftover,
        sourceStream: reader.remainingStream,
      );
      final ws = WebSocket.fromUpgradedSocket(
        adaptedSocket,
        serverSide: false,
      );

      late final TunneledWebSocketSession session;
      session = TunneledWebSocketSession._(
        url: wsUrl,
        tlsStatus: opened.tlsStatus,
        peerCertSha256Hex: opened.peerCertSha256Hex,
        webSocket: ws,
        closeBridge: () async {
          _activeWebSockets.remove(session);
          _activeChannels.remove(rawChannel);
          socket.destroy();
          await rawChannel.forceClose();
        },
      );
      _activeWebSockets.add(session);
      if (_closed) {
        await session.close();
        throw ConnectionGone(_sessionClosedLabel);
      }
      return session;
    } catch (_) {
      _activeChannels.remove(rawChannel);
      socket.destroy();
      await rawChannel.forceClose();
      rethrow;
    }
  }

  /// 立即销毁全部在途通道、已建立的 WebSocket 与内存 Cookie。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    cookieJar.clear();
    final wsSessions = List<TunneledWebSocketSession>.of(_activeWebSockets);
    _activeWebSockets.clear();
    for (final ws in wsSessions) {
      await ws.close();
    }
    final channels = List<_ChannelRawSocket>.of(_activeChannels);
    _activeChannels.clear();
    for (final ch in channels) {
      await ch.forceClose();
    }
  }

  void _ensureOpen() {
    if (_closed) {
      throw ConnectionGone(_sessionClosedLabel);
    }
  }

  Future<_RawHttpResult> _executeSingleHttpGet(
    IntranetServiceUrl url, {
    required Map<String, String> customHeaders,
    required int maxBodyBytes,
    required Duration timeout,
    required Future<bool> Function(TlsCertificateChallenge challenge)?
        onUntrustedCertificate,
  }) async {
    final opened = await _openConnectedSocketWithTlsPolicy(
      url,
      timeout: timeout,
      onUntrustedCertificate: onUntrustedCertificate,
    );
    final rawChannel = opened.rawChannel;
    final socket = opened.socket;
    try {
      final cookie = cookieJar.cookieHeaderFor(url);
      final req = StringBuffer()
        ..write('GET ${url.pathWithQuery} HTTP/1.1\r\n')
        ..write('Host: ${url.hostHeader}\r\n')
        ..write('User-Agent: shun-intranet-inspector/1.0\r\n')
        ..write('Accept: text/html,application/json,text/plain,*/*;q=0.8\r\n')
        ..write('Accept-Encoding: gzip, identity\r\n')
        ..write('Connection: close\r\n');
      if (cookie != null &&
          !customHeaders.keys.any((k) => k.toLowerCase() == 'cookie')) {
        req.write('Cookie: $cookie\r\n');
      }
      for (final entry in customHeaders.entries) {
        req.write('${entry.key}: ${entry.value}\r\n');
      }
      req.write('\r\n');

      final reader = _BufferedSocketReader(socket);
      socket.add(utf8.encode(req.toString()));
      await socket.flush().timeout(timeout);
      final head = await reader
          .readHttpHeaderBlock(maxBytes: defaultMaxHeaderBytes)
          .timeout(timeout);

      final ({Uint8List bytes, bool truncated}) rawBody;
      if (head.statusCode == 204 ||
          head.statusCode == 304 ||
          (head.statusCode >= 100 && head.statusCode < 200)) {
        rawBody = (bytes: Uint8List(0), truncated: false);
      } else {
        final transferEncoding =
            (head.headers['transfer-encoding']?.join(',') ?? '').toLowerCase();
        final contentLengthRaw = head.headers['content-length']?.firstOrNull;
        if (transferEncoding.contains('chunked')) {
          rawBody = await reader
              .readChunkedBody(maxBytes: maxBodyBytes)
              .timeout(timeout);
        } else if (contentLengthRaw != null) {
          final length = int.tryParse(contentLengthRaw.trim());
          if (length == null || length < 0) {
            throw const IntranetProtocolException('响应 Content-Length 格式无效');
          }
          rawBody = await reader
              .readFixedOrEofBody(expectedLength: length, maxBytes: maxBodyBytes)
              .timeout(timeout);
        } else {
          rawBody = await reader
              .readFixedOrEofBody(expectedLength: null, maxBytes: maxBodyBytes)
              .timeout(timeout);
        }
      }

      reader.dispose();
      _ensureOpen();

      final contentEncoding =
          (head.headers['content-encoding']?.firstOrNull ?? '')
              .trim()
              .toLowerCase();
      var decodedBytes = rawBody.bytes;
      var truncated = rawBody.truncated;
      if (contentEncoding == 'gzip' && decodedBytes.isNotEmpty && !truncated) {
        final gunzipped = _boundedGzipDecode(decodedBytes, maxBodyBytes);
        decodedBytes = gunzipped.bytes;
        truncated = truncated || gunzipped.truncated;
      }

      return _RawHttpResult(
        statusCode: head.statusCode,
        reasonPhrase: head.reasonPhrase,
        headers: head.headers,
        bodyBytes: decodedBytes,
        bodyTruncated: truncated,
        tlsStatus: opened.tlsStatus,
        peerCertSha256Hex: opened.peerCertSha256Hex,
      );
    } finally {
      _activeChannels.remove(rawChannel);
      socket.destroy();
      unawaited(rawChannel.forceClose());
    }
  }

  Future<
      ({
        _ChannelRawSocket rawChannel,
        Socket socket,
        IntranetTlsStatus tlsStatus,
        String? peerCertSha256Hex,
      })> _openConnectedSocketWithTlsPolicy(
    IntranetServiceUrl url, {
    required Duration timeout,
    required Future<bool> Function(TlsCertificateChallenge challenge)?
        onUntrustedCertificate,
  }) async {
    while (true) {
      _ensureOpen();
      final channel = await _connector(url.host, url.port).timeout(timeout);
      if (_closed) {
        await channel.close();
        throw ConnectionGone(_sessionClosedLabel);
      }
      final rawChannel = _ChannelRawSocket(channel);
      _activeChannels.add(rawChannel);
      if (_closed) {
        _activeChannels.remove(rawChannel);
        await rawChannel.forceClose();
        throw ConnectionGone(_sessionClosedLabel);
      }

      if (!url.isSecure) {
        return (
          rawChannel: rawChannel,
          socket: _RawSocketAdapter(
            rawChannel,
            onForceClose: rawChannel.forceClose,
          ),
          tlsStatus: IntranetTlsStatus.plaintextHttp,
          peerCertSha256Hex: null,
        );
      }

      final pinned = await _store.pinnedCertificateFor(url.canonicalOrigin);
      TlsCertificateChallenge? untrustedChallenge;
      TlsCertificateChangedException? changedException;
      var matchedPin = false;
      String? observedSha256;

      try {
        final secure = await RawSecureSocket.secure(
          rawChannel,
          host: url.host,
          context: _securityContext,
          onBadCertificate: (X509Certificate cert) {
            final sha256Hex = _hexEncode(
              const DartSha256().hashSync(cert.der).bytes,
            );
            observedSha256 = sha256Hex;
            final testVerifier = _trustedRootVerifierForTest;
            if (testVerifier != null && testVerifier(cert, url.host)) {
              return true;
            }
            if (pinned != null) {
              if (pinned.sha256Hex.toLowerCase() == sha256Hex) {
                matchedPin = true;
                return true;
              }
              changedException = TlsCertificateChangedException(
                origin: url.canonicalOrigin,
                expectedSha256Hex: pinned.sha256Hex,
                actualSha256Hex: sha256Hex,
                subject: cert.subject,
              );
              return false;
            }
            untrustedChallenge = TlsCertificateChallenge(
              origin: url.canonicalOrigin,
              sha256Hex: sha256Hex,
              subject: cert.subject,
              issuer: cert.issuer,
              startValidity: cert.startValidity,
              endValidity: cert.endValidity,
            );
            return false;
          },
        ).timeout(timeout);

        final peerCert = secure.peerCertificate;
        if (observedSha256 == null && peerCert != null) {
          observedSha256 = _hexEncode(
            const DartSha256().hashSync(peerCert.der).bytes,
          );
        }

        // 若该站点此前已固定过指纹，即使切换为系统受信任根签发的新证书也核对指纹变更。
        if (pinned != null &&
            !matchedPin &&
            observedSha256 != null &&
            observedSha256 != pinned.sha256Hex.toLowerCase()) {
          await secure.close().catchError((_) => secure);
          throw TlsCertificateChangedException(
            origin: url.canonicalOrigin,
            expectedSha256Hex: pinned.sha256Hex,
            actualSha256Hex: observedSha256!,
            subject: peerCert?.subject ?? '',
          );
        }

        final wrappedSocket = _RawSocketAdapter(
          secure,
          onForceClose: () async {
            await secure.close().catchError((_) => secure);
            await rawChannel.forceClose();
          },
        );

        return (
          rawChannel: rawChannel,
          socket: wrappedSocket,
          tlsStatus: matchedPin
              ? IntranetTlsStatus.pinnedSelfSigned
              : IntranetTlsStatus.systemTrusted,
          peerCertSha256Hex: observedSha256,
        );
      } catch (error) {
        _activeChannels.remove(rawChannel);
        await rawChannel.forceClose();
        if (_closed) {
          throw ConnectionGone(_sessionClosedLabel);
        }
        if (error is TlsCertificateChangedException) {
          rethrow;
        }
        if (changedException != null) {
          throw changedException!;
        }
        if (untrustedChallenge != null) {
          final challenge = untrustedChallenge!;
          if (onUntrustedCertificate != null) {
            final approved = await onUntrustedCertificate(challenge);
            if (approved) {
              _ensureOpen();
              await _store.pinCertificate(
                PinnedOriginCertificate(
                  origin: challenge.origin,
                  sha256Hex: challenge.sha256Hex,
                  subject: challenge.subject,
                  approvedAtMs: DateTime.now().millisecondsSinceEpoch,
                ),
              );
              continue;
            }
          }
          throw TlsUntrustedCertificateException(challenge);
        }
        rethrow;
      }
    }
  }

  static bool _isRedirectStatus(int code) =>
      code == 301 || code == 302 || code == 303 || code == 307 || code == 308;

  static Map<String, String> _sanitizeCustomHeaders(
    Map<String, String>? headers,
  ) {
    final clean = <String, String>{};
    if (headers == null) return clean;
    for (final entry in headers.entries) {
      final name = entry.key.trim();
      final value = entry.value.trim();
      if (name.isEmpty) continue;
      final lower = name.toLowerCase();
      if (lower == 'host' ||
          lower == 'connection' ||
          lower == 'content-length' ||
          lower == 'transfer-encoding') {
        continue;
      }
      if (_containsCrlfOrNul(name) || _containsCrlfOrNul(value)) {
        throw const IntranetProtocolException('请求头包含非法控制字符');
      }
      clean[name] = value;
    }
    return clean;
  }

  static bool _stripSensitiveHeadersInPlace(Map<String, String> headers) {
    final keysToRemove = <String>[];
    for (final key in headers.keys) {
      final lower = key.toLowerCase();
      if (lower == 'authorization' ||
          lower == 'proxy-authorization' ||
          lower == 'cookie') {
        keysToRemove.add(key);
      }
    }
    for (final key in keysToRemove) {
      headers.remove(key);
    }
    return keysToRemove.isNotEmpty;
  }

  static bool _containsCrlfOrNul(String text) {
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c == 0x00 || c == 0x0A || c == 0x0D) return true;
    }
    return false;
  }

  static ({Uint8List bytes, bool truncated}) _boundedGzipDecode(
    Uint8List compressed,
    int maxBytes,
  ) {
    final out = BytesBuilder(copy: false);
    var truncated = false;
    final sink = ByteConversionSink.withCallback((chunks) {
      for (final b in chunks) {
        if (out.length >= maxBytes) {
          truncated = true;
          break;
        }
        out.addByte(b);
      }
    });
    try {
      final decoder = gzip.decoder.startChunkedConversion(sink);
      var offset = 0;
      const step = 8192;
      while (offset < compressed.length && !truncated) {
        final end = min(offset + step, compressed.length);
        decoder.addSlice(compressed, offset, end, end == compressed.length);
        offset = end;
      }
      if (!truncated) decoder.close();
    } on FormatException {
      throw const IntranetProtocolException('gzip 响应体解压失败');
    }
    return (bytes: out.takeBytes(), truncated: truncated);
  }
}

final class _RawHttpResult {
  const _RawHttpResult({
    required this.statusCode,
    required this.reasonPhrase,
    required this.headers,
    required this.bodyBytes,
    required this.bodyTruncated,
    required this.tlsStatus,
    required this.peerCertSha256Hex,
  });

  final int statusCode;
  final String reasonPhrase;
  final Map<String, List<String>> headers;
  final Uint8List bodyBytes;
  final bool bodyTruncated;
  final IntranetTlsStatus tlsStatus;
  final String? peerCertSha256Hex;
}

/// 纯内存隧道字节流到 `RawSocket` 的零系统调用适配器，供明文流与 BoringSSL `RawSecureSocket` 直接复用。
final class _ChannelRawSocket extends Stream<RawSocketEvent>
    implements RawSocket {
  _ChannelRawSocket(this._channel) {
    _sub = _channel.inbound.listen(
      (chunk) {
        if (_closed || chunk.isEmpty) return;
        _inboundQueue.add(Uint8List.fromList(chunk));
        if (_readEventsEnabled && !_events.isClosed) {
          _events.add(RawSocketEvent.read);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_events.isClosed) {
          _events.addError(error, stack);
        }
      },
      onDone: () {
        _inboundDone = true;
        if (_inboundQueue.isEmpty) {
          _emitReadClosedOnce();
        } else if (_readEventsEnabled && !_events.isClosed) {
          _events.add(RawSocketEvent.read);
        }
      },
    );
  }

  final IntranetTunnelChannel _channel;
  final Queue<Uint8List> _inboundQueue = Queue<Uint8List>();
  final StreamController<RawSocketEvent> _events =
      StreamController<RawSocketEvent>.broadcast();
  StreamSubscription<Uint8List>? _sub;

  bool _readEventsEnabled = true;
  bool _writeEventsEnabled = false;
  bool _inboundDone = false;
  bool _readClosedEmitted = false;
  bool _sendShutdown = false;
  bool _closed = false;

  void _emitReadClosedOnce() {
    if (_readClosedEmitted || _events.isClosed) return;
    _readClosedEmitted = true;
    _events.add(RawSocketEvent.readClosed);
  }

  @override
  bool get readEventsEnabled => _readEventsEnabled;

  @override
  set readEventsEnabled(bool value) {
    _readEventsEnabled = value;
    if (value && !_events.isClosed) {
      if (_inboundQueue.isNotEmpty) {
        scheduleMicrotask(() {
          if (_readEventsEnabled &&
              _inboundQueue.isNotEmpty &&
              !_events.isClosed) {
            _events.add(RawSocketEvent.read);
          }
        });
      } else if (_inboundDone) {
        scheduleMicrotask(_emitReadClosedOnce);
      }
    }
  }

  @override
  bool get writeEventsEnabled => _writeEventsEnabled;

  @override
  set writeEventsEnabled(bool value) {
    _writeEventsEnabled = value;
    if (value && !_sendShutdown && !_closed && !_events.isClosed) {
      _writeEventsEnabled = false;
      scheduleMicrotask(() {
        if (!_sendShutdown && !_closed && !_events.isClosed) {
          _events.add(RawSocketEvent.write);
        }
      });
    }
  }

  @override
  int available() {
    var sum = 0;
    for (final chunk in _inboundQueue) {
      sum += chunk.length;
    }
    return sum;
  }

  @override
  Uint8List? read([int? len]) {
    if (_inboundQueue.isEmpty) {
      if (_inboundDone) {
        scheduleMicrotask(_emitReadClosedOnce);
      }
      return null;
    }
    final targetLen = len ?? available();
    if (targetLen <= 0) return Uint8List(0);
    final out = BytesBuilder(copy: false);
    var remaining = targetLen;
    while (remaining > 0 && _inboundQueue.isNotEmpty) {
      final head = _inboundQueue.removeFirst();
      if (head.length <= remaining) {
        out.add(head);
        remaining -= head.length;
      } else {
        out.add(Uint8List.sublistView(head, 0, remaining));
        _inboundQueue.addFirst(
          Uint8List.fromList(Uint8List.sublistView(head, remaining)),
        );
        remaining = 0;
      }
    }
    if (_inboundQueue.isNotEmpty) {
      if (_readEventsEnabled && !_events.isClosed) {
        scheduleMicrotask(() {
          if (_readEventsEnabled &&
              _inboundQueue.isNotEmpty &&
              !_events.isClosed) {
            _events.add(RawSocketEvent.read);
          }
        });
      }
    } else if (_inboundDone) {
      scheduleMicrotask(_emitReadClosedOnce);
    }
    final bytes = out.takeBytes();
    return bytes.isEmpty ? null : bytes;
  }

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    if (_closed || _sendShutdown) return 0;
    final end = count == null ? buffer.length : offset + count;
    if (end <= offset) return 0;
    final slice = Uint8List.fromList(buffer.sublist(offset, end));
    _channel.send(slice);
    return slice.length;
  }

  @override
  void shutdown(SocketDirection direction) {
    if (direction == SocketDirection.send ||
        direction == SocketDirection.both) {
      if (!_sendShutdown) {
        _sendShutdown = true;
        unawaited(_channel.closeWrite());
      }
    }
    if (direction == SocketDirection.receive ||
        direction == SocketDirection.both) {
      _inboundDone = true;
      _inboundQueue.clear();
      scheduleMicrotask(_emitReadClosedOnce);
    }
  }

  @override
  Future<RawSocket> close() async {
    await forceClose();
    return this;
  }

  Future<void> forceClose() async {
    if (_closed) return;
    _closed = true;
    _sendShutdown = true;
    final sub = _sub;
    _sub = null;
    unawaited(sub?.cancel().catchError((_) {}));
    await _channel.close().catchError((_) {});
    if (!_events.isClosed) {
      _events.add(RawSocketEvent.closed);
      unawaited(_events.close());
    }
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final sub = _events.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
    if (_readEventsEnabled && _inboundQueue.isNotEmpty) {
      scheduleMicrotask(() {
        if (_readEventsEnabled &&
            _inboundQueue.isNotEmpty &&
            !_events.isClosed) {
          _events.add(RawSocketEvent.read);
        }
      });
    } else if (_inboundDone) {
      scheduleMicrotask(_emitReadClosedOnce);
    }
    return sub;
  }

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get port => 0;

  @override
  int get remotePort => 0;

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  Uint8List getRawOption(RawSocketOption option) => Uint8List(0);

  @override
  void setRawOption(RawSocketOption option) {}

  @override
  SocketMessage? readMessage([int? count]) => null;

  @override
  int sendMessage(
    List<SocketControlMessage> controlMessages,
    List<int> data, [
    int offset = 0,
    int? count,
  ]) =>
      write(data, offset, count);
}

final class _PendingWrite {
  _PendingWrite(this.bytes);

  final Uint8List bytes;
  int offset = 0;
}

/// 将任意 `RawSocket`（包含 `_ChannelRawSocket` 与 `RawSecureSocket`）适配为标准 `Socket` 流。
final class _RawSocketAdapter extends Stream<Uint8List> implements Socket {
  _RawSocketAdapter(
    this._raw, {
    required Future<void> Function() onForceClose,
  }) : _onForceClose = onForceClose {
    _outCtrl = StreamController<Uint8List>(
      onListen: () {
        _raw.readEventsEnabled = true;
        _drainReads();
      },
      onPause: () {
        _raw.readEventsEnabled = false;
      },
      onResume: () {
        _raw.readEventsEnabled = true;
        _drainReads();
      },
      onCancel: () {
        _raw.readEventsEnabled = false;
      },
    );
    _rawSub = _raw.listen(
      (event) {
        switch (event) {
          case RawSocketEvent.read:
            _drainReads();
          case RawSocketEvent.write:
            _pumpWrites();
          case RawSocketEvent.readClosed:
            _drainReads();
            if (!_outCtrl.isClosed) {
              unawaited(_outCtrl.close());
            }
          case RawSocketEvent.closed:
            _drainReads();
            if (!_outCtrl.isClosed) {
              unawaited(_outCtrl.close());
            }
            _completeDone();
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!_outCtrl.isClosed) {
          _outCtrl.addError(error, stack);
        }
        _completeDoneError(error, stack);
      },
      onDone: () {
        _drainReads();
        if (!_outCtrl.isClosed) {
          unawaited(_outCtrl.close());
        }
        _completeDone();
      },
    );
    scheduleMicrotask(_drainReads);
  }

  final RawSocket _raw;
  final Future<void> Function() _onForceClose;
  late final StreamController<Uint8List> _outCtrl;
  StreamSubscription<RawSocketEvent>? _rawSub;

  final Queue<_PendingWrite> _writeQueue = Queue<_PendingWrite>();
  final List<Completer<void>> _flushWaiters = <Completer<void>>[];
  final Completer<void> _doneCompleter = Completer<void>();

  @override
  Encoding encoding = utf8;

  bool _closing = false;
  bool _destroyed = false;

  void _drainReads() {
    if (_destroyed || _outCtrl.isClosed) return;
    while (!_outCtrl.isClosed) {
      final Uint8List? chunk;
      try {
        chunk = _raw.read();
      } on SocketException {
        break;
      }
      if (chunk == null || chunk.isEmpty) break;
      _outCtrl.add(chunk);
    }
  }

  void _pumpWrites() {
    if (_destroyed) return;
    while (_writeQueue.isNotEmpty && !_destroyed) {
      final head = _writeQueue.first;
      final remaining = head.bytes.length - head.offset;
      int written = 0;
      try {
        written = _raw.write(head.bytes, head.offset, remaining);
      } catch (e, st) {
        _failFlushWaiters(e, st);
        _completeDoneError(e, st);
        return;
      }
      if (written <= 0) {
        _raw.writeEventsEnabled = true;
        return;
      }
      head.offset += written;
      if (head.offset >= head.bytes.length) {
        _writeQueue.removeFirst();
      } else {
        _raw.writeEventsEnabled = true;
        return;
      }
    }
    if (_writeQueue.isEmpty) {
      final waiters = List<Completer<void>>.of(_flushWaiters);
      _flushWaiters.clear();
      for (final w in waiters) {
        if (!w.isCompleted) w.complete();
      }
      if (_closing && !_destroyed) {
        _finishGracefulClose();
      }
    }
  }

  void _finishGracefulClose() {
    try {
      _raw.shutdown(SocketDirection.send);
    } catch (_) {}
    unawaited(
      _raw.close().then<void>(
        (_) => _completeDone(),
        onError: (Object e, StackTrace st) => _completeDone(),
      ),
    );
  }

  void _failFlushWaiters(Object error, StackTrace stack) {
    final waiters = List<Completer<void>>.of(_flushWaiters);
    _flushWaiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) w.completeError(error, stack);
    }
  }

  void _completeDone() {
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
  }

  void _completeDoneError(Object error, StackTrace stack) {
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.completeError(error, stack);
    }
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _outCtrl.stream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  void add(List<int> data) {
    if (_closing || _destroyed || data.isEmpty) return;
    _writeQueue.add(_PendingWrite(Uint8List.fromList(data)));
    _pumpWrites();
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    _completeDoneError(error, stackTrace ?? StackTrace.current);
  }

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
      await flush();
    }
  }

  @override
  void write(Object? object) => add(encoding.encode('$object'));

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  Future<dynamic> flush() {
    if (_destroyed || _writeQueue.isEmpty) {
      return Future<void>.value();
    }
    final waiter = Completer<void>();
    _flushWaiters.add(waiter);
    _pumpWrites();
    return waiter.future;
  }

  @override
  Future<dynamic> close() {
    if (_destroyed) return _doneCompleter.future;
    if (!_closing) {
      _closing = true;
      if (_writeQueue.isEmpty) {
        _finishGracefulClose();
      } else {
        _pumpWrites();
      }
    }
    return _doneCompleter.future;
  }

  @override
  Future<dynamic> get done => _doneCompleter.future;

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    _writeQueue.clear();
    final waiters = List<Completer<void>>.of(_flushWaiters);
    _flushWaiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) w.complete();
    }
    final sub = _rawSub;
    _rawSub = null;
    unawaited(sub?.cancel().catchError((_) {}));
    if (!_outCtrl.isClosed) {
      unawaited(_outCtrl.close());
    }
    _completeDone();
    unawaited(_onForceClose());
  }

  @override
  InternetAddress get address => _raw.address;

  @override
  InternetAddress get remoteAddress => _raw.remoteAddress;

  @override
  int get port => _raw.port;

  @override
  int get remotePort => _raw.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _raw.setOption(option, enabled);

  @override
  Uint8List getRawOption(RawSocketOption option) => _raw.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);
}

final class _ParsedHttpHead {
  const _ParsedHttpHead({
    required this.statusCode,
    required this.reasonPhrase,
    required this.headers,
  });

  final int statusCode;
  final String reasonPhrase;
  final Map<String, List<String>> headers;
}

/// 面向单连接 HTTP/1.1 响应与 WebSocket `101` 升级的精确字节流读取器。
final class _BufferedSocketReader {
  _BufferedSocketReader(Socket socket) {
    _sub = socket.listen(
      (chunk) {
        if (_detachedToStream) {
          _forwardController?.add(chunk);
          return;
        }
        _buffer.addAll(chunk);
        _wakeWaiter();
      },
      onError: (Object error, StackTrace stack) {
        if (_detachedToStream) {
          _forwardController?.addError(error, stack);
          return;
        }
        _error = error;
        _done = true;
        _wakeWaiter();
      },
      onDone: () {
        if (_detachedToStream) {
          unawaited(_forwardController?.close());
          return;
        }
        _done = true;
        _wakeWaiter();
      },
    );
  }

  final List<int> _buffer = <int>[];
  var _cursor = 0;
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;
  late final StreamSubscription<Uint8List> _sub;

  bool _detachedToStream = false;
  StreamController<Uint8List>? _forwardController;

  int get _available => _buffer.length - _cursor;

  void _compactIfNeeded() {
    if (_cursor > 4096 && _cursor >= (_buffer.length >> 1)) {
      _buffer.removeRange(0, _cursor);
      _cursor = 0;
    }
  }

  void _wakeWaiter() {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) {
      w.complete();
    }
  }

  Future<bool> _fillMore() async {
    if (_error != null) {
      final err = _error!;
      _error = null;
      throw err;
    }
    if (_done) return false;
    final w = _waiter = Completer<void>();
    await w.future;
    if (_error != null) {
      final err = _error!;
      _error = null;
      throw err;
    }
    return _available > 0 || !_done;
  }

  Future<_ParsedHttpHead> readHttpHeaderBlock({required int maxBytes}) async {
    while (true) {
      final endIdx = _findCrlfCrlf();
      if (endIdx >= 0) {
        final rawHead = Uint8List.fromList(_buffer.sublist(_cursor, endIdx));
        _cursor = endIdx + 4;
        _compactIfNeeded();
        return _parseHeadBytes(rawHead);
      }
      if (_available > maxBytes) {
        throw const IntranetProtocolException('HTTP 响应头超出 32 KiB 上限');
      }
      if (!await _fillMore() && _findCrlfCrlf() < 0) {
        throw const IntranetProtocolException('远端在完成 HTTP 响应头前关闭了连接');
      }
    }
  }

  int _findCrlfCrlf() {
    final end = _buffer.length - 3;
    for (var i = _cursor; i < end; i++) {
      if (_buffer[i] == 0x0D &&
          _buffer[i + 1] == 0x0A &&
          _buffer[i + 2] == 0x0D &&
          _buffer[i + 3] == 0x0A) {
        return i;
      }
    }
    return -1;
  }

  static _ParsedHttpHead _parseHeadBytes(Uint8List bytes) {
    final text = latin1.decode(bytes);
    final lines = text.split('\r\n');
    if (lines.isEmpty || !lines.first.startsWith('HTTP/1.')) {
      throw const IntranetProtocolException('远端返回的不是有效 HTTP/1.x 响应');
    }
    final statusMatch =
        RegExp(r'^HTTP/1\.[01]\s+(\d{3})(?:\s+(.*))?$').firstMatch(lines.first);
    if (statusMatch == null) {
      throw const IntranetProtocolException('HTTP 状态行格式无效');
    }
    final statusCode = int.parse(statusMatch.group(1)!);
    final reason = (statusMatch.group(2) ?? '').trim();

    final headers = <String, List<String>>{};
    for (final line in lines.skip(1)) {
      if (line.isEmpty) continue;
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim().toLowerCase();
      final value = line.substring(colon + 1).trim();
      headers.putIfAbsent(name, () => <String>[]).add(value);
    }

    return _ParsedHttpHead(
      statusCode: statusCode,
      reasonPhrase: reason,
      headers: headers,
    );
  }

  Future<({Uint8List bytes, bool truncated})> readFixedOrEofBody({
    required int? expectedLength,
    required int maxBytes,
  }) async {
    final out = BytesBuilder(copy: false);
    var totalSeen = 0;
    while (expectedLength == null || totalSeen < expectedLength) {
      if (_available == 0) {
        if (!await _fillMore() && _available == 0) {
          break;
        }
      }
      if (_available == 0) break;
      final remainingTarget = expectedLength == null
          ? _available
          : min(_available, expectedLength - totalSeen);
      final slice = _buffer.sublist(_cursor, _cursor + remainingTarget);
      _cursor += remainingTarget;
      _compactIfNeeded();
      totalSeen += slice.length;

      final room = maxBytes - out.length;
      if (room > 0) {
        if (slice.length <= room) {
          out.add(slice);
        } else {
          out.add(slice.sublist(0, room));
          return (bytes: out.takeBytes(), truncated: true);
        }
      } else if (slice.isNotEmpty) {
        return (bytes: out.takeBytes(), truncated: true);
      }
      if (expectedLength != null &&
          totalSeen > maxBytes &&
          out.length >= maxBytes) {
        return (bytes: out.takeBytes(), truncated: true);
      }
    }
    final truncated = expectedLength != null && expectedLength > maxBytes;
    return (bytes: out.takeBytes(), truncated: truncated);
  }

  Future<({Uint8List bytes, bool truncated})> readChunkedBody({
    required int maxBytes,
  }) async {
    final out = BytesBuilder(copy: false);
    var truncated = false;
    while (true) {
      final sizeLine = await _readCrlfLine(maxLineBytes: 1024);
      final semi = sizeLine.indexOf(';');
      final hexPart =
          (semi < 0 ? sizeLine : sizeLine.substring(0, semi)).trim();
      final chunkSize = int.tryParse(hexPart, radix: 16);
      if (chunkSize == null || chunkSize < 0) {
        throw const IntranetProtocolException('chunked 分块长度无效');
      }
      if (chunkSize == 0) {
        // 读取结尾 trailer 直至空行。
        while (true) {
          final trailer = await _readCrlfLine(maxLineBytes: 4096);
          if (trailer.isEmpty) break;
        }
        break;
      }
      final chunk = await _readExactBytes(chunkSize);
      final room = maxBytes - out.length;
      if (room >= chunk.length) {
        out.add(chunk);
      } else {
        if (room > 0) out.add(chunk.sublist(0, room));
        truncated = true;
        break;
      }
      final crlf = await _readExactBytes(2);
      if (crlf[0] != 0x0D || crlf[1] != 0x0A) {
        throw const IntranetProtocolException('chunked 分块缺少 CRLF 结尾');
      }
    }
    return (bytes: out.takeBytes(), truncated: truncated);
  }

  Future<String> _readCrlfLine({required int maxLineBytes}) async {
    while (true) {
      final end = _buffer.length - 1;
      for (var i = _cursor; i < end; i++) {
        if (_buffer[i] == 0x0D && _buffer[i + 1] == 0x0A) {
          final line = latin1.decode(_buffer.sublist(_cursor, i));
          _cursor = i + 2;
          _compactIfNeeded();
          return line;
        }
      }
      if (_available > maxLineBytes) {
        throw const IntranetProtocolException('HTTP 分块行超出长度上限');
      }
      if (!await _fillMore()) {
        throw const IntranetProtocolException('读取 HTTP 分块流时连接提前断开');
      }
    }
  }

  Future<Uint8List> _readExactBytes(int count) async {
    while (_available < count) {
      if (!await _fillMore() && _available < count) {
        throw const IntranetProtocolException('读取 HTTP 响应体时连接提前断开');
      }
    }
    final bytes = Uint8List.fromList(_buffer.sublist(_cursor, _cursor + count));
    _cursor += count;
    _compactIfNeeded();
    return bytes;
  }

  Uint8List detachRemainingAndPause() {
    final leftover = _available > 0
        ? Uint8List.fromList(_buffer.sublist(_cursor))
        : Uint8List(0);
    _buffer.clear();
    _cursor = 0;
    _forwardController = StreamController<Uint8List>(
      onPause: () => _sub.pause(),
      onResume: () => _sub.resume(),
      onCancel: () => _sub.cancel(),
    );
    _detachedToStream = true;
    if (_done) {
      unawaited(_forwardController!.close());
    }
    return leftover;
  }

  Stream<Uint8List> get remainingStream => _forwardController!.stream;

  void dispose() {
    _done = true;
    unawaited(_sub.cancel());
  }
}

/// 将已完成 `101` 握手的底层套接字与可能同包到达的剩余帧字节合并交给 `WebSocket.fromUpgradedSocket`。
final class _UpgradedSocketAdapter extends Stream<Uint8List> implements Socket {
  _UpgradedSocketAdapter({
    required Socket inner,
    required Uint8List initialBytes,
    required Stream<Uint8List> sourceStream,
  })  : _inner = inner,
        _merged = _mergeInitial(initialBytes, sourceStream);

  final Socket _inner;
  final Stream<Uint8List> _merged;

  static Stream<Uint8List> _mergeInitial(
    Uint8List initialBytes,
    Stream<Uint8List> rest,
  ) async* {
    if (initialBytes.isNotEmpty) {
      yield initialBytes;
    }
    yield* rest;
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      _merged.listen(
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
  Future<dynamic> addStream(Stream<List<int>> stream) =>
      _inner.addStream(stream);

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
  bool setOption(SocketOption option, bool enabled) {
    try {
      return _inner.setOption(option, enabled);
    } catch (_) {
      return false;
    }
  }

  @override
  Uint8List getRawOption(RawSocketOption option) => _inner.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) {
    try {
      _inner.setRawOption(option);
    } catch (_) {}
  }

  @override
  InternetAddress get address => _inner.address;

  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;

  @override
  int get port => _inner.port;

  @override
  int get remotePort => _inner.remotePort;
}

String _hexEncode(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}
