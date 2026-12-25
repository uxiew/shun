import 'dart:convert';

import '../connection/connection_route.dart';

/// 明确禁止在书签、重定向或页面链接中执行的危险或外部动作协议（R52 验收项 4）。
const Set<String> forbiddenIntranetSchemes = <String>{
  'file',
  'intent',
  'javascript',
  'vbscript',
  'data',
  'blob',
  'content',
  'android-app',
  'market',
  'mailto',
  'tel',
  'sms',
  'shun',
};

/// 经严格校验的内网 HTTP/HTTPS 或 WebSocket 目标地址。
final class IntranetServiceUrl {
  const IntranetServiceUrl._({
    required this.uri,
    required this.scheme,
    required this.host,
    required this.port,
    required this.pathWithQuery,
  });

  final Uri uri;
  final String scheme;
  final String host;
  final int port;
  final String pathWithQuery;

  bool get isSecure => scheme == 'https' || scheme == 'wss';
  bool get isWebSocket => scheme == 'ws' || scheme == 'wss';

  /// 规范化站点 Origin（全部包含显式端口，确保按站点+端口隔离 TLS 指纹与认证）。
  String get canonicalOrigin {
    final httpScheme = switch (scheme) {
      'wss' => 'https',
      'ws' => 'http',
      _ => scheme,
    };
    final formattedHost = host.contains(':') ? '[$host]' : host;
    return '$httpScheme' '://' '$formattedHost:$port';
  }

  /// HTTP `Host` 请求头值（标准默认端口省略端口号，非默认端口保留）。
  String get hostHeader {
    final formattedHost = host.contains(':') ? '[$host]' : host;
    final isDefault = ((scheme == 'http' || scheme == 'ws') && port == 80) ||
        ((scheme == 'https' || scheme == 'wss') && port == 443);
    return isDefault ? formattedHost : '$formattedHost:$port';
  }

  /// 供界面显示的规范化完整 URL。
  String get displayUrl {
    final formattedHost = host.contains(':') ? '[$host]' : host;
    final isDefault = ((scheme == 'http' || scheme == 'ws') && port == 80) ||
        ((scheme == 'https' || scheme == 'wss') && port == 443);
    final authority = isDefault ? formattedHost : '$formattedHost:$port';
    return '$scheme' '://' '$authority$pathWithQuery';
  }

  /// 脱敏日志表示：剥离路径与查询参数，防止敏感路径或临时 token 进入诊断文本。
  String toRedactedString() => '$canonicalOrigin/***';

  /// 目标是否为远端主机的本机回环地址（在手机外部浏览器中会误指手机自身）。
  bool get isLoopbackTarget {
    final lower = host.toLowerCase();
    if (lower == 'localhost' || lower == '::1' || lower == '0:0:0:0:0:0:0:1') {
      return true;
    }
    if (lower.startsWith('127.')) {
      return true;
    }
    return false;
  }

  /// 判断两个地址是否属于完全相同的认证/Cookie 站点（`scheme` 家族 + `host` + `port`）。
  bool isSameOriginAs(IntranetServiceUrl other) =>
      canonicalOrigin == other.canonicalOrigin;

  /// 解析并校验用户输入的书签 URL 或请求目标。
  ///
  /// [allowWebSocket] 为 `false` 时仅接受 `http` / `https`（用于保存服务书签与 HTTP 请求）；
  /// 为 `true` 时同时接受 `ws` / `wss`（用于受控隧道内的 WebSocket 握手核验）。
  static ({IntranetServiceUrl? url, String? error}) tryParse(
    String rawInput, {
    bool allowWebSocket = false,
  }) {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) {
      return (url: null, error: '请填写服务地址');
    }
    if (trimmed.length > 2048) {
      return (url: null, error: '服务地址过长');
    }
    for (var i = 0; i < trimmed.length; i++) {
      final code = trimmed.codeUnitAt(i);
      if (code <= 0x20 || code == 0x7F) {
        return (url: null, error: '服务地址不能含空白或控制字符');
      }
    }
    final colonIndex = trimmed.indexOf(':');
    if (colonIndex <= 0) {
      return (url: null, error: '服务地址须包含 http 或 https 协议头');
    }
    final rawScheme = trimmed.substring(0, colonIndex).toLowerCase();
    if (forbiddenIntranetSchemes.contains(rawScheme)) {
      return (url: null, error: '已拦截不安全协议：$rawScheme:');
    }
    final allowed = allowWebSocket
        ? const {'http', 'https', 'ws', 'wss'}
        : const {'http', 'https'};
    if (!allowed.contains(rawScheme)) {
      return (
        url: null,
        error: allowWebSocket
            ? '仅支持 http、https、ws 或 wss 地址'
            : '服务书签仅支持 http 或 https 地址',
      );
    }

    final Uri parsed;
    try {
      parsed = Uri.parse(trimmed);
    } on FormatException {
      return (url: null, error: '服务地址格式无效');
    }

    if (!parsed.hasAuthority || parsed.host.trim().isEmpty) {
      return (url: null, error: '服务地址缺少主机名或 IP');
    }
    if (parsed.userInfo.isNotEmpty || trimmed.contains('@')) {
      final authorityStart =
          (colonIndex + 3 <= trimmed.length) ? colonIndex + 3 : colonIndex + 1;
      final authorityEnd = trimmed.indexOf('/', authorityStart);
      final authorityPart = authorityEnd < 0
          ? trimmed.substring(colonIndex + 1)
          : trimmed.substring(colonIndex + 1, authorityEnd);
      if (authorityPart.contains('@')) {
        return (url: null, error: '服务地址不能内嵌用户名或密码');
      }
    }

    final normalizedHost = parsed.host.toLowerCase();
    if (normalizedHost.contains('%')) {
      return (url: null, error: '不支持带网卡后缀的 IPv6 地址');
    }
    for (var i = 0; i < normalizedHost.length; i++) {
      final c = normalizedHost.codeUnitAt(i);
      if (c <= 0x20 || c >= 0x7F) {
        return (url: null, error: '主机名请使用 ASCII 或 Punycode');
      }
    }

    final int effectivePort;
    if (parsed.hasPort) {
      if (parsed.port < 1 || parsed.port > 65535) {
        return (url: null, error: '服务端口须在 1–65535 之间');
      }
      effectivePort = parsed.port;
    } else {
      effectivePort = (rawScheme == 'https' || rawScheme == 'wss') ? 443 : 80;
    }

    final normalizedPath = parsed.path.isEmpty ? '/' : parsed.path;
    final pathWithQuery =
        parsed.hasQuery ? '$normalizedPath?${parsed.query}' : normalizedPath;

    final cleanUri = Uri(
      scheme: rawScheme,
      host: normalizedHost,
      port: effectivePort,
      path: normalizedPath,
      query: parsed.hasQuery ? parsed.query : null,
    );

    return (
      url: IntranetServiceUrl._(
        uri: cleanUri,
        scheme: rawScheme,
        host: normalizedHost,
        port: effectivePort,
        pathWithQuery: pathWithQuery,
      ),
      error: null,
    );
  }

  /// 基于当前地址解析相对或绝对目标（用于 HTTP `Location` 重定向、页面内链接与子资源）。
  ({IntranetServiceUrl? url, String? error, bool blockedScheme}) resolveTarget(
    String reference, {
    bool allowWebSocket = false,
  }) {
    final trimmed = reference.trim();
    if (trimmed.isEmpty) {
      return (url: null, error: '目标地址为空', blockedScheme: false);
    }
    for (var i = 0; i < trimmed.length; i++) {
      final code = trimmed.codeUnitAt(i);
      if (code < 0x20 || code == 0x7F) {
        return (
          url: null,
          error: '目标地址含控制字符',
          blockedScheme: true,
        );
      }
    }
    final schemeMatch = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):').firstMatch(
      trimmed,
    );
    if (schemeMatch != null) {
      final candidateScheme = schemeMatch.group(1)!.toLowerCase();
      if (forbiddenIntranetSchemes.contains(candidateScheme)) {
        return (
          url: null,
          error: '已拦截外部或脚本协议：$candidateScheme:',
          blockedScheme: true,
        );
      }
    }
    final Uri resolved;
    try {
      resolved = uri.resolve(trimmed);
    } on FormatException {
      return (url: null, error: '目标地址格式无效', blockedScheme: false);
    }
    final check = tryParse(
      resolved.removeFragment().toString(),
      allowWebSocket: allowWebSocket,
    );
    if (check.url == null) {
      final isBlocked = check.error != null && check.error!.startsWith('已拦截');
      return (url: null, error: check.error, blockedScheme: isBlocked);
    }
    return (url: check.url, error: null, blockedScheme: false);
  }
}

/// 绑定在某台 SSH 主机名下的本机服务书签（仅存本机加密存储，绝不进入保险库导出或云同步）。
final class HostServiceBookmark {
  const HostServiceBookmark({
    required this.id,
    required this.hostId,
    required this.label,
    required this.url,
    this.preferredLocalPort = 0,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final String id;
  final String hostId;
  final String label;
  final IntranetServiceUrl url;

  /// 用户显式开启本地回环转发时的首选本地端口（`0` 表示由系统分配 `127.0.0.1` 空闲端口）。
  final int preferredLocalPort;
  final int createdAtMs;
  final int updatedAtMs;

  static String? validateLabel(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '请填写书签名称';
    if (trimmed.length > 80) return '书签名称最多 80 个字符';
    for (var i = 0; i < trimmed.length; i++) {
      final c = trimmed.codeUnitAt(i);
      if (c < 0x20 || c == 0x7F) return '书签名称不能含控制字符';
    }
    return null;
  }

  static String? validatePreferredLocalPort(int port) {
    if (port < 0 || port > 65535) {
      return '本地转发端口须为 0（自动）或 1–65535';
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'hostId': hostId,
        'label': label,
        'url': url.displayUrl,
        'preferredLocalPort': preferredLocalPort,
        'createdAtMs': createdAtMs,
        'updatedAtMs': updatedAtMs,
      };

  static HostServiceBookmark? fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final hostId = json['hostId'];
    final label = json['label'];
    final rawUrl = json['url'];
    final preferredLocalPort = json['preferredLocalPort'] ?? 0;
    final createdAtMs = json['createdAtMs'] ?? 0;
    final updatedAtMs = json['updatedAtMs'] ?? 0;
    if (id is! String ||
        id.isEmpty ||
        hostId is! String ||
        hostId.isEmpty ||
        label is! String ||
        validateLabel(label) != null ||
        rawUrl is! String ||
        preferredLocalPort is! int ||
        validatePreferredLocalPort(preferredLocalPort) != null ||
        createdAtMs is! int ||
        updatedAtMs is! int) {
      return null;
    }
    final parsed = IntranetServiceUrl.tryParse(rawUrl);
    if (parsed.url == null) return null;
    return HostServiceBookmark(
      id: id,
      hostId: hostId,
      label: label.trim(),
      url: parsed.url!,
      preferredLocalPort: preferredLocalPort,
      createdAtMs: createdAtMs,
      updatedAtMs: updatedAtMs,
    );
  }
}

/// 按单个 Origin 单独确认并固定的自签/内网 TLS 证书指纹记录。
final class PinnedOriginCertificate {
  const PinnedOriginCertificate({
    required this.origin,
    required this.sha256Hex,
    required this.subject,
    required this.approvedAtMs,
  });

  final String origin;

  /// 小写 64 位十六进制 SHA-256（无分隔符）。
  final String sha256Hex;
  final String subject;
  final int approvedAtMs;

  String get formattedFingerprint => formatSha256Colon(sha256Hex);

  Map<String, Object?> toJson() => <String, Object?>{
        'origin': origin,
        'sha256Hex': sha256Hex.toLowerCase(),
        'subject': subject,
        'approvedAtMs': approvedAtMs,
      };

  static PinnedOriginCertificate? fromJson(Map<String, Object?> json) {
    final origin = json['origin'];
    final sha256Hex = json['sha256Hex'];
    final subject = json['subject'] ?? '';
    final approvedAtMs = json['approvedAtMs'] ?? 0;
    if (origin is! String ||
        !origin.startsWith('https') ||
        sha256Hex is! String ||
        !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(sha256Hex) ||
        subject is! String ||
        approvedAtMs is! int) {
      return null;
    }
    return PinnedOriginCertificate(
      origin: origin,
      sha256Hex: sha256Hex.toLowerCase(),
      subject: subject,
      approvedAtMs: approvedAtMs,
    );
  }
}

String formatSha256Colon(String hex64) {
  final clean = hex64.trim().toUpperCase();
  if (clean.length != 64) return clean;
  final parts = <String>[];
  for (var i = 0; i < 64; i += 2) {
    parts.add(clean.substring(i, i + 2));
  }
  return parts.join(':');
}

/// 评估外部浏览器能否直连书签地址，或必须先诚实说明无法继承 App 内路由并引导显式本地回环转发（R52 验收项 2）。
enum ExternalBrowserDecisionKind {
  /// 外部浏览器绝不能直跳：主机走了代理/跳板，或目标是远端 `127.0.0.1` 回环/内网地址。
  requiresExplicitLocalForward,
}

final class ExternalBrowserPolicyEvaluation {
  const ExternalBrowserPolicyEvaluation({
    required this.kind,
    required this.canInheritAppRoute,
    required this.routeReason,
    required this.sameDeviceBoundaryNotice,
    required this.httpsHostMismatchHint,
  });

  final ExternalBrowserDecisionKind kind;
  final bool canInheritAppRoute;
  final String routeReason;
  final String sameDeviceBoundaryNotice;
  final String? httpsHostMismatchHint;
}

ExternalBrowserPolicyEvaluation evaluateExternalBrowserPolicy({
  required IntranetServiceUrl url,
  required RoutePlan? routePlan,
}) {
  final usesProxy = routePlan != null && routePlan.entry is ProxyEntry;
  final usesJump = routePlan != null && routePlan.jumps.isNotEmpty;
  final String routeReason;
  if (url.isLoopbackTarget) {
    routeReason =
        '目标地址是远端主机的回环地址（${url.host}:${url.port}）。外部浏览器直接打开会连向手机自身，且外部浏览器无法继承本 App 内的 SSH 隧道。';
  } else if (usesProxy || usesJump) {
    routeReason =
        '这台主机经 App 内的代理或跳板机连接。外部浏览器使用手机系统网络，无法继承本 App 的 SSH、代理或跳板路线，不能直接打开该内网地址。';
  } else {
    routeReason =
        '外部浏览器使用手机系统网络，无法继承本 App 的 SSH 转发通道；若该服务仅在远端内网可达，直接交给外部浏览器会连接失败或走错网络。';
  }

  return ExternalBrowserPolicyEvaluation(
    kind: ExternalBrowserDecisionKind.requiresExplicitLocalForward,
    canInheritAppRoute: false,
    routeReason: routeReason,
    sameDeviceBoundaryNotice:
        '仅在你点击确认后，才会在本机开启 127.0.0.1 本地回环端口转发（不绑定外部网卡）。转发开启期间，这部手机上正在运行的其他应用也能访问该本地端口；关闭所属 SSH 标签或点「停止」后立即失效。',
    httpsHostMismatchHint: url.isSecure
        ? '注意：通过本机 127.0.0.1 转发端口在外部浏览器访问 HTTPS 服务时，浏览器可能提示证书域名与 127.0.0.1 不匹配；如需按原始主机名核验自签证书指纹，请优先使用 App 内的「受控内网检视」。'
        : null,
  );
}

/// 受控只读检视器从 HTML / JSON / 纯文本响应中安全提取出的链接或子资源（零 JS 执行）。
enum ExtractedResourceKind { link, subresource, websocket, blocked }

final class ExtractedPageResource {
  const ExtractedPageResource({
    required this.kind,
    required this.label,
    required this.rawHref,
    this.resolvedUrl,
    this.blockedReason,
  });

  final ExtractedResourceKind kind;
  final String label;
  final String rawHref;
  final IntranetServiceUrl? resolvedUrl;
  final String? blockedReason;
}

final class SafeInspectedDocument {
  const SafeInspectedDocument({
    required this.title,
    required this.summaryText,
    required this.headings,
    required this.resources,
    required this.isJson,
    required this.isHtml,
  });

  final String? title;
  final String summaryText;
  final List<String> headings;
  final List<ExtractedPageResource> resources;
  final bool isJson;
  final bool isHtml;
}

/// 将不可信的远端响应体解析为纯只读摘要、标题与受控链接列表（不执行任何脚本、不自动拉取外部资源）。
SafeInspectedDocument inspectUntrustedResponseBody({
  required IntranetServiceUrl baseUrl,
  required String? contentType,
  required String bodyText,
}) {
  final lowerCt = (contentType ?? '').toLowerCase();
  final trimmed = bodyText.trim();

  if (lowerCt.contains('application/json') ||
      lowerCt.contains('+json') ||
      (!lowerCt.contains('html') &&
          ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
              (trimmed.startsWith('[') && trimmed.endsWith(']'))))) {
    try {
      final decoded = jsonDecode(trimmed);
      final pretty = const JsonEncoder.withIndent('  ').convert(decoded);
      return SafeInspectedDocument(
        title: null,
        summaryText: pretty,
        headings: const [],
        resources: const [],
        isJson: true,
        isHtml: false,
      );
    } on FormatException {
      // 非合法 JSON 时退回纯文本展示。
    }
  }

  final looksHtml = lowerCt.contains('text/html') ||
      lowerCt.contains('application/xhtml') ||
      RegExp(r'<!doctype\s+html|<html[\s>]|<head[\s>]|<body[\s>]',
              caseSensitive: false)
          .hasMatch(trimmed);

  if (!looksHtml) {
    return SafeInspectedDocument(
      title: null,
      summaryText: bodyText,
      headings: const [],
      resources: const [],
      isJson: false,
      isHtml: false,
    );
  }

  final titleMatch = RegExp(
    r'<title[^>]*>([\s\S]*?)</title>',
    caseSensitive: false,
  ).firstMatch(bodyText);
  final rawTitle = titleMatch == null
      ? null
      : _collapseWhitespace(
          _decodeBasicHtmlEntities(_stripTags(titleMatch.group(1)!)),
        );
  final title = (rawTitle == null || rawTitle.isEmpty) ? null : rawTitle;

  final headings = <String>[];
  for (final m in RegExp(
    r'<h[1-3][^>]*>([\s\S]*?)</h[1-3]>',
    caseSensitive: false,
  ).allMatches(bodyText)) {
    final text = _collapseWhitespace(
      _decodeBasicHtmlEntities(_stripTags(m.group(1)!)),
    );
    if (text.isNotEmpty && !headings.contains(text)) {
      headings.add(text);
      if (headings.length >= 16) break;
    }
  }

  final resources = <ExtractedPageResource>[];
  final seen = <String>{};

  void collectRef({
    required String rawHref,
    required String label,
    required bool isSubresource,
  }) {
    final cleanHref = _decodeBasicHtmlEntities(rawHref).trim();
    if (cleanHref.isEmpty ||
        cleanHref == '#' ||
        !seen.add('$isSubresource|$cleanHref')) {
      return;
    }
    if (resources.length >= 40) return;
    final resolved = baseUrl.resolveTarget(cleanHref, allowWebSocket: true);
    if (resolved.url == null) {
      resources.add(
        ExtractedPageResource(
          kind: ExtractedResourceKind.blocked,
          label: label.isEmpty ? cleanHref : label,
          rawHref: cleanHref,
          blockedReason: resolved.error ?? '已拦截不支持的链接',
        ),
      );
      return;
    }
    final target = resolved.url!;
    final kind = target.isWebSocket
        ? ExtractedResourceKind.websocket
        : (isSubresource
            ? ExtractedResourceKind.subresource
            : ExtractedResourceKind.link);
    resources.add(
      ExtractedPageResource(
        kind: kind,
        label: label.isEmpty ? target.displayUrl : label,
        rawHref: cleanHref,
        resolvedUrl: target,
      ),
    );
  }

  for (final m in RegExp(
    r'''<a\b[^>]*?\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))[^>]*>([\s\S]*?)</a>''',
    caseSensitive: false,
  ).allMatches(bodyText)) {
    final href = m.group(1) ?? m.group(2) ?? m.group(3) ?? '';
    final label = _collapseWhitespace(
      _decodeBasicHtmlEntities(_stripTags(m.group(4) ?? '')),
    );
    collectRef(rawHref: href, label: label, isSubresource: false);
  }

  for (final m in RegExp(
    r'''<(script|img|link|iframe|form)\b[^>]*?\b(?:src|href|action)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))''',
    caseSensitive: false,
  ).allMatches(bodyText)) {
    final tag = (m.group(1) ?? 'res').toLowerCase();
    final ref = m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
    collectRef(rawHref: ref, label: '<$tag>', isSubresource: true);
  }

  for (final m in RegExp(
    r'''\bwss?://[^\s"'<>]+''',
    caseSensitive: false,
  ).allMatches(bodyText)) {
    collectRef(rawHref: m.group(0)!, label: 'WebSocket', isSubresource: false);
  }

  var readable = bodyText
      .replaceAll(
        RegExp(
          r'<(script|style|noscript|svg|head)\b[^>]*>[\s\S]*?</\1>',
          caseSensitive: false,
        ),
        ' ',
      )
      .replaceAll(
        RegExp(r'</(p|div|li|tr|h[1-6]|section|article|header|footer|br)\s*>',
            caseSensitive: false),
        '\n',
      )
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n');
  readable = _decodeBasicHtmlEntities(_stripTags(readable));
  final lines = <String>[];
  for (final rawLine in readable.split('\n')) {
    final line = _collapseWhitespace(rawLine);
    if (line.isNotEmpty) {
      lines.add(line);
    }
  }

  return SafeInspectedDocument(
    title: title,
    summaryText: lines.join('\n'),
    headings: headings,
    resources: resources,
    isJson: false,
    isHtml: true,
  );
}

String _stripTags(String input) => input.replaceAll(RegExp(r'<[^>]*>'), ' ');

String _collapseWhitespace(String input) =>
    input.replaceAll(RegExp(r'[ \t\r\f]+'), ' ').trim();

String _decodeBasicHtmlEntities(String input) => input
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&apos;', "'");
