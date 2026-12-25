import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../domain/web/intranet_service_bookmark.dart';

abstract interface class ServiceBookmarkStore {
  Future<List<HostServiceBookmark>> listForHost(String hostId);

  Future<void> saveBookmark(HostServiceBookmark bookmark);

  Future<void> deleteBookmark(String hostId, String bookmarkId);

  Future<void> clearHost(String hostId);

  Future<PinnedOriginCertificate?> pinnedCertificateFor(String canonicalOrigin);

  Future<List<PinnedOriginCertificate>> listPinnedCertificates();

  Future<void> pinCertificate(PinnedOriginCertificate pin);

  Future<void> removePinnedCertificate(String canonicalOrigin);
}

final serviceBookmarkStoreProvider = Provider<ServiceBookmarkStore>(
  (_) => const SecureServiceBookmarkStore(),
);

/// 仅本机加密保存的主机服务书签与按站点 TLS 指纹表（R52 验收项 3、4）。
///
/// 独立于 `VaultRepository` 与 `VaultExportService`：
/// - Android 使用独立 `EncryptedSharedPreferences` 表 `shun_service_bookmarks`；
/// - iOS 使用 `first_unlock_this_device`（禁止随 iCloud 备份同步到其它设备）；
/// - 绝不进入保险库加密导出文件、云端备份、扫码互传或连接日志。
final class SecureServiceBookmarkStore implements ServiceBookmarkStore {
  const SecureServiceBookmarkStore([FlutterSecureStorage? storage])
      : _storage = storage ?? _defaultStorage;

  static const _defaultStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
      sharedPreferencesName: 'shun_service_bookmarks',
    ),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  static const int maxBookmarksPerHost = 32;
  static const int maxPinnedOrigins = 128;
  static const int _maxPayloadChars = 65536;
  static const String _tlsPinsKey = 'tls_origin_pins.v1';

  final FlutterSecureStorage _storage;

  String _hostKey(String hostId) {
    final encoded = base64Url.encode(utf8.encode(hostId));
    return 'bookmarks.v1.$encoded';
  }

  @override
  Future<List<HostServiceBookmark>> listForHost(String hostId) async {
    if (hostId.trim().isEmpty) return const [];
    final raw = await _storage.read(key: _hostKey(hostId));
    if (raw == null || raw.isEmpty) return const [];
    if (raw.length > _maxPayloadChars) {
      throw const FormatException('本机服务书签数据超出上限');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map || decoded['version'] != 1 || decoded['items'] is! List) {
      return const [];
    }
    final result = <HostServiceBookmark>[];
    for (final entry in decoded['items'] as List<Object?>) {
      if (entry is Map) {
        final parsed = HostServiceBookmark.fromJson(
          Map<String, Object?>.from(entry),
        );
        if (parsed != null && parsed.hostId == hostId) {
          result.add(parsed);
        }
      }
    }
    result.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return List<HostServiceBookmark>.unmodifiable(result);
  }

  @override
  Future<void> saveBookmark(HostServiceBookmark bookmark) async {
    final labelError = HostServiceBookmark.validateLabel(bookmark.label);
    if (labelError != null) throw FormatException(labelError);
    final portError = HostServiceBookmark.validatePreferredLocalPort(
      bookmark.preferredLocalPort,
    );
    if (portError != null) throw FormatException(portError);

    final current = (await listForHost(bookmark.hostId)).toList();
    current.removeWhere((item) => item.id == bookmark.id);
    current.insert(0, bookmark);
    final trimmed = current.take(maxBookmarksPerHost).toList(growable: false);
    await _writeHostList(bookmark.hostId, trimmed);
  }

  @override
  Future<void> deleteBookmark(String hostId, String bookmarkId) async {
    final current = (await listForHost(hostId))
        .where((item) => item.id != bookmarkId)
        .toList(growable: false);
    if (current.isEmpty) {
      await clearHost(hostId);
    } else {
      await _writeHostList(hostId, current);
    }
  }

  @override
  Future<void> clearHost(String hostId) =>
      _storage.delete(key: _hostKey(hostId));

  Future<void> _writeHostList(
    String hostId,
    List<HostServiceBookmark> items,
  ) async {
    final encoded = jsonEncode(<String, Object?>{
      'version': 1,
      'items': [for (final item in items) item.toJson()],
    });
    await _storage.write(key: _hostKey(hostId), value: encoded);
  }

  @override
  Future<PinnedOriginCertificate?> pinnedCertificateFor(
    String canonicalOrigin,
  ) async {
    final all = await listPinnedCertificates();
    for (final pin in all) {
      if (pin.origin == canonicalOrigin) return pin;
    }
    return null;
  }

  @override
  Future<List<PinnedOriginCertificate>> listPinnedCertificates() async {
    final raw = await _storage.read(key: _tlsPinsKey);
    if (raw == null || raw.isEmpty) return const [];
    if (raw.length > _maxPayloadChars) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! Map || decoded['version'] != 1 || decoded['pins'] is! List) {
      return const [];
    }
    final pins = <PinnedOriginCertificate>[];
    for (final entry in decoded['pins'] as List<Object?>) {
      if (entry is Map) {
        final parsed = PinnedOriginCertificate.fromJson(
          Map<String, Object?>.from(entry),
        );
        if (parsed != null) pins.add(parsed);
      }
    }
    pins.sort((a, b) => b.approvedAtMs.compareTo(a.approvedAtMs));
    return List<PinnedOriginCertificate>.unmodifiable(pins);
  }

  @override
  Future<void> pinCertificate(PinnedOriginCertificate pin) async {
    final current = (await listPinnedCertificates())
        .where((item) => item.origin != pin.origin)
        .toList();
    current.insert(0, pin);
    final trimmed = current.take(maxPinnedOrigins).toList(growable: false);
    await _writePins(trimmed);
  }

  @override
  Future<void> removePinnedCertificate(String canonicalOrigin) async {
    final current = (await listPinnedCertificates())
        .where((item) => item.origin != canonicalOrigin)
        .toList(growable: false);
    if (current.isEmpty) {
      await _storage.delete(key: _tlsPinsKey);
    } else {
      await _writePins(current);
    }
  }

  Future<void> _writePins(List<PinnedOriginCertificate> pins) async {
    final encoded = jsonEncode(<String, Object?>{
      'version': 1,
      'pins': [for (final item in pins) item.toJson()],
    });
    await _storage.write(key: _tlsPinsKey, value: encoded);
  }
}

/// 供单元测试与纯内存检视使用的存储实现。
final class InMemoryServiceBookmarkStore implements ServiceBookmarkStore {
  final Map<String, List<HostServiceBookmark>> _byHost =
      <String, List<HostServiceBookmark>>{};
  final Map<String, PinnedOriginCertificate> _pins =
      <String, PinnedOriginCertificate>{};

  @override
  Future<List<HostServiceBookmark>> listForHost(String hostId) async {
    final list = List<HostServiceBookmark>.of(_byHost[hostId] ?? const []);
    list.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return List<HostServiceBookmark>.unmodifiable(list);
  }

  @override
  Future<void> saveBookmark(HostServiceBookmark bookmark) async {
    final list = _byHost.putIfAbsent(bookmark.hostId, () => []);
    list.removeWhere((item) => item.id == bookmark.id);
    list.insert(0, bookmark);
  }

  @override
  Future<void> deleteBookmark(String hostId, String bookmarkId) async {
    _byHost[hostId]?.removeWhere((item) => item.id == bookmarkId);
  }

  @override
  Future<void> clearHost(String hostId) async {
    _byHost.remove(hostId);
  }

  @override
  Future<PinnedOriginCertificate?> pinnedCertificateFor(
    String canonicalOrigin,
  ) async =>
      _pins[canonicalOrigin];

  @override
  Future<List<PinnedOriginCertificate>> listPinnedCertificates() async =>
      List<PinnedOriginCertificate>.unmodifiable(_pins.values);

  @override
  Future<void> pinCertificate(PinnedOriginCertificate pin) async {
    _pins[pin.origin] = pin;
  }

  @override
  Future<void> removePinnedCertificate(String canonicalOrigin) async {
    _pins.remove(canonicalOrigin);
  }
}

/// 纯内存瞬时会话 Cookie 罐（R52 验收项 4）。
///
/// - 绝不落盘，绝不进入备份导出；
/// - 严格按精确 Origin（`scheme + host + port`）与路径前缀隔离，禁止跨站/跨端口串用，
///   `Secure` Cookie 绝不随明文 `http://` / `ws://` 发送；
/// - 所属 SSH 会话断开或检视页关闭时立即调用 [clear] 清空。
final class IntranetSessionCookieJar {
  final Map<String, Map<String, _StoredSessionCookie>> _byOrigin =
      <String, Map<String, _StoredSessionCookie>>{};

  bool get isEmpty => _byOrigin.values.every((bucket) => bucket.isEmpty);

  int get count =>
      _byOrigin.values.fold<int>(0, (sum, bucket) => sum + bucket.length);

  void clear() => _byOrigin.clear();

  void storeFromSetCookieHeaders(
    IntranetServiceUrl requestUrl,
    Iterable<String> setCookieHeaders,
  ) {
    for (final raw in setCookieHeaders) {
      final parts = raw.split(';');
      if (parts.isEmpty) continue;
      final nameValue = parts.first.trim();
      final eq = nameValue.indexOf('=');
      if (eq <= 0) continue;
      final name = nameValue.substring(0, eq).trim();
      final value = nameValue.substring(eq + 1).trim();
      if (name.isEmpty || _hasControlOrInvalidCookieChars(name, value)) {
        continue;
      }

      var cookiePath = _defaultCookiePath(requestUrl.uri.path);
      var secureOnly = false;
      var domainRejected = false;
      var maxAgeZero = false;

      for (final attr in parts.skip(1)) {
        final trimmed = attr.trim();
        if (trimmed.isEmpty) continue;
        final attrEq = trimmed.indexOf('=');
        final attrName =
            (attrEq < 0 ? trimmed : trimmed.substring(0, attrEq))
                .trim()
                .toLowerCase();
        final attrVal =
            attrEq < 0 ? '' : trimmed.substring(attrEq + 1).trim();
        if (attrName == 'secure') {
          secureOnly = true;
        } else if (attrName == 'path' && attrVal.startsWith('/')) {
          cookiePath = attrVal;
        } else if (attrName == 'domain' && attrVal.isNotEmpty) {
          final normalizedDomain = attrVal.startsWith('.')
              ? attrVal.substring(1).toLowerCase()
              : attrVal.toLowerCase();
          // 严格主机隔离：拒绝把 Cookie 种到上级宽泛域或不同主机上。
          if (normalizedDomain != requestUrl.host) {
            domainRejected = true;
          }
        } else if (attrName == 'max-age') {
          final parsed = int.tryParse(attrVal);
          if (parsed != null && parsed <= 0) {
            maxAgeZero = true;
          }
        }
      }

      if (domainRejected) continue;
      if (secureOnly && !requestUrl.isSecure) continue;

      final bucket = _byOrigin.putIfAbsent(
        requestUrl.canonicalOrigin,
        () => <String, _StoredSessionCookie>{},
      );
      final key = '$cookiePath|$name';
      if (maxAgeZero) {
        bucket.remove(key);
      } else {
        bucket[key] = _StoredSessionCookie(
          name: name,
          value: value,
          path: cookiePath,
          secureOnly: secureOnly,
        );
      }
    }
  }

  String? cookieHeaderFor(IntranetServiceUrl targetUrl) {
    final bucket = _byOrigin[targetUrl.canonicalOrigin];
    if (bucket == null || bucket.isEmpty) return null;
    final targetPath = targetUrl.uri.path.isEmpty ? '/' : targetUrl.uri.path;
    final pairs = <String>[];
    for (final cookie in bucket.values) {
      if (cookie.secureOnly && !targetUrl.isSecure) continue;
      if (!_pathMatches(targetPath, cookie.path)) continue;
      pairs.add('${cookie.name}=${cookie.value}');
    }
    return pairs.isEmpty ? null : pairs.join('; ');
  }

  static bool _hasControlOrInvalidCookieChars(String name, String value) {
    for (final s in [name, value]) {
      for (var i = 0; i < s.length; i++) {
        final c = s.codeUnitAt(i);
        if (c < 0x20 || c == 0x7F || c == 0x3B) return true;
      }
    }
    return false;
  }

  static String _defaultCookiePath(String uriPath) {
    if (uriPath.isEmpty || !uriPath.startsWith('/')) return '/';
    final lastSlash = uriPath.lastIndexOf('/');
    if (lastSlash <= 0) return '/';
    return uriPath.substring(0, lastSlash);
  }

  static bool _pathMatches(String requestPath, String cookiePath) {
    if (requestPath == cookiePath) return true;
    if (requestPath.startsWith(cookiePath)) {
      if (cookiePath.endsWith('/')) return true;
      if (requestPath.length > cookiePath.length &&
          requestPath.codeUnitAt(cookiePath.length) == 0x2F) {
        return true;
      }
    }
    return false;
  }
}

final class _StoredSessionCookie {
  const _StoredSessionCookie({
    required this.name,
    required this.value,
    required this.path,
    required this.secureOnly,
  });

  final String name;
  final String value;
  final String path;
  final bool secureOnly;
}
