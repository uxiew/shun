import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsNode;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shun/presentation/ui/components.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/presentation/vault/hidden_hosts_screen.dart';
import 'package:shun/application/app/home_navigation.dart';
import 'package:shun/application/connection/session_controller.dart';
import 'package:shun/application/app/settings_controller.dart';
import 'package:shun/application/tailscale/tailscale_catalog_access.dart';
import 'package:shun/application/tailscale/tailscale_catalog_refresh.dart';
import 'package:shun/application/vault/vault_controller.dart';
import 'package:shun/domain/models/host.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/tailscale/catalog_cache.dart';
import 'package:shun/infrastructure/tailscale/catalog_cache_repository.dart';
import 'package:shun/infrastructure/tailscale/catalog_secret_store.dart';
import 'package:shun/infrastructure/tailscale/tailscale_api.dart';
import 'package:shun/infrastructure/tailscale/tailscale_device.dart';
import 'package:shun/presentation/vault/vault_screen.dart';
import 'package:shun/presentation/tailscale/tailscale_settings_screen.dart';
import 'package:shun/presentation/tailscale/catalog_import_sheet.dart';
import 'package:shun/presentation/vault/host_actions_sheet.dart';
import 'package:shun/presentation/vault/vault_host_items.dart';
import '../support/prism_test_host.dart';

// R43 / UX09：主机列表里的 Tailscale 分节。
// 两个来源里放同名、同 IP、同设备 ID 的设备；控制面已连接 / 未连接 / 不知道 / 列表里不见了；
// 一个来源 5 分钟前读的、另一个 3 天前读的且最近一次读取失败。
// 这里底栏不停在「连接」页：前台自动刷新另有 catalog_auto_refresh_test，这份只看手动操作和显示。
// 服务器是 MockClient（按官方响应形状回），缓存仓库在内存里（widget 测试的假时钟下真实文件读写不会完成）。

class _MemoryRepository extends CatalogCacheRepository {
  _MemoryRepository() : super(() async => Directory.systemTemp);
  final caches = <String, CatalogCache>{};

  @override
  Future<CatalogCache?> load(String catalogId) async => caches[catalogId];
  @override
  Future<List<CatalogCache>> loadAll() async => caches.values.toList();
  @override
  Future<void> save(CatalogCache cache) async =>
      caches[cache.catalogId] = cache;
  @override
  Future<void> delete(String catalogId) async => caches.remove(catalogId);
}

class _MemoryBackend implements CatalogSecretBackend {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

Map<String, Object?> device(String id, String hostname, String ip,
        {Object? connected}) =>
    {
      'id': id,
      'name': '$hostname.tail0000.ts.net',
      'hostname': hostname,
      'addresses': [ip],
      'os': 'linux',
      if (connected != null) 'connectedToControl': connected,
    };

CatalogCache source(
  String id,
  String label,
  List<Map<String, Object?>> devices,
  DateTime at, {
  Set<String> missing = const {},
  bool failedSince = false,
}) {
  var cache = CatalogCache(catalogId: id, tailnet: '-', label: label).merge(
      TailscaleDeviceSnapshot.parse(jsonEncode({'devices': devices})), at);
  cache = cache.copyWith(devices: {
    for (final MapEntry(:key, :value) in cache.devices.entries)
      key: missing.contains(key) ? value.markMissing(at) : value,
  });
  return failedSince
      ? cache.recordFailure('HTTP 500', at.add(const Duration(hours: 1)))
      : cache;
}

/// 一台绑定到目录设备的主机。[applied] 为地址上次由目录写入的值；和 hostname 一样就还跟随目录。
Map<String, Object?> bound(
  String id,
  String label,
  String catalogId,
  String deviceId, {
  String hostname = '100.64.0.1',
  String? applied = '100.64.0.1',
  String username = 'admin',
  int port = 2222,
  Map<String, Object?> extra = const {},
}) =>
    {
      'id': id,
      'label': label,
      'hostname': hostname,
      'username': username,
      'port': port,
      'protocol': 'ssh',
      CatalogBinding.key: CatalogBinding(
        catalogId: catalogId,
        deviceId: deviceId,
        appliedAddress: applied,
      ).toJson(),
      ...extra,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const secureStorage =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  late _MemoryRepository repo;
  late _MemoryBackend secrets;
  late List<http.Request> requests;
  late List<Map<String, Object?>> listed;
  late Completer<void>? gate;
  late bool failDevices;
  late ProviderContainer container;

  final now = DateTime.now();

  Future<void> open(
    WidgetTester tester, {
    List<Map<String, Object?>> extraHosts = const [],
    List<String> groups = const [],
    String view = 'list',
  }) async {
    tester.view.physicalSize = const Size(900, 3200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'shun_vault_v1': jsonEncode({
        'hosts': [
          bound('a-nas', '家里 NAS', 'ts-home', '1'),
          // 另一个来源里的同名、同 IP、同设备 ID：是另一台主机，各用各的账号。
          bound('b-nas', '公司 NAS', 'ts-work', '1', username: 'ops', port: 22),
          // 用户改过地址：不再跟随目录。
          bound('a-pc', '书房', 'ts-home', '3',
              hostname: 'pc.lan', applied: '100.64.0.3'),
          {
            'id': 'plain',
            'label': 'plain',
            'hostname': '192.0.2.10',
            'username': 'root',
            'protocol': 'ssh',
          },
          ...extraHosts,
        ],
        'keys': const [],
        'snippets': const [],
        'customGroups': groups,
      }),
      'shun_settings_v1': jsonEncode({'serverViewMode': view}),
    });
    final vault = await VaultRepository.open();
    final client = MockClient((request) async {
      requests.add(request);
      if (request.url.path == '/api/v2/oauth/token') {
        return http.Response(
          jsonEncode({
            'access_token': 'tok',
            'token_type': 'Bearer',
            'expires_in': 3600,
            'scope': 'devices:core:read',
          }),
          200,
        );
      }
      await gate?.future;
      if (failDevices) return http.Response('{"message":"boom"}', 500);
      return http.Response(jsonEncode({'devices': listed}), 200);
    });
    container = ProviderContainer(overrides: [
      homeTabProvider.overrideWith((ref) => 4),
      vaultRepositoryProvider.overrideWithValue(vault),
      catalogCacheRepositoryProvider.overrideWithValue(repo),
      tailscaleCatalogAccessProvider.overrideWithValue(TailscaleCatalogAccess(
        TailscaleCatalogSecretStore(secrets),
        (credential) => TailscaleCatalogClient.fixture(
          client,
          Uri.parse('http://127.0.0.1:1'),
          credential,
        ),
      )),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: VaultScreen())),
    ));
    await tester.pumpAndSettle();
  }

  Finder inGroup(String catalogId, Finder matching) => find.descendant(
      of: find.byKey(ValueKey('vault-catalog-$catalogId')), matching: matching);
  Finder key(String value) => find.byKey(ValueKey(value));
  final sections = key('vault-catalog-sections');

  HostProfile saved(String id) => container
      .read(vaultControllerProvider)
      .data!
      .hosts
      .firstWhere((h) => h.id == id);
  Object? fields(String id) => jsonDecode(jsonEncode(saved(id).data));

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorage, (call) async => null);
    repo = _MemoryRepository();
    secrets = _MemoryBackend();
    requests = [];
    gate = null;
    failDevices = false;
    repo.caches['ts-home'] = source(
      'ts-home',
      'Home',
      [
        device('1', 'nas', '100.64.0.1', connected: true),
        device('2', 'laptop', '100.64.0.2', connected: false),
        device('3', 'pc', '100.64.0.3'),
      ],
      now.subtract(const Duration(minutes: 5, seconds: 5)),
    );
    repo.caches['ts-work'] = source(
      'ts-work',
      'Work',
      [
        device('1', 'nas', '100.64.0.1', connected: false),
        device('4', 'build', '100.64.0.9', connected: true),
      ],
      now.subtract(const Duration(days: 3, hours: 2)),
      missing: {'4'},
      failedSince: true,
    );
    // 只有 Home 在本机存了 OAuth client；Work 每次要粘 token。
    await TailscaleCatalogSecretStore(secrets).saveOAuthClient(
      'ts-home',
      const OAuthClientCredential(clientId: 'cid', clientSecret: 'csecret'),
    );
    listed = [
      device('1', 'nas', '100.64.0.50', connected: false),
      device('2', 'laptop', '100.64.0.2', connected: false),
      device('3', 'pc', '100.64.0.33', connected: true),
    ];
  });

  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(secureStorage, null));

  testWidgets('两来源同名同 IP：各在各的组、各是各的主机，不合并；普通列表里不重复', (tester) async {
    await open(tester);
    expect(inGroup('ts-home', key('vault-catalog-host-a-nas')), findsOneWidget);
    expect(inGroup('ts-work', key('vault-catalog-host-b-nas')), findsOneWidget);
    expect(inGroup('ts-home', key('vault-catalog-host-b-nas')), findsNothing);
    expect(inGroup('ts-work', key('vault-catalog-host-a-nas')), findsNothing);
    expect(inGroup('ts-home', find.text('家里 NAS')), findsOneWidget,
        reason: '显示的是用户起的别名，不是目录里的设备名');
    expect(
        inGroup('ts-home', find.text('admin@100.64.0.1:2222')), findsOneWidget);
    expect(inGroup('ts-work', find.text('ops@100.64.0.1:22')), findsOneWidget);
    // 两边的设备 1 都已导入，不再当成没导入的设备列出来。
    expect(key('vault-catalog-device-ts-home-1'), findsNothing);
    expect(key('vault-catalog-device-ts-work-1'), findsNothing);
    expect(key('vault-catalog-device-ts-home-2'), findsOneWidget);
    // 每台只出现一次：在分节里就不在普通列表里。
    expect(key('vault-host-menu-a-nas'), findsOneWidget);
    expect(key('vault-host-menu-plain'), findsOneWidget);
    expect(
        find.descendant(of: sections, matching: key('vault-host-menu-plain')),
        findsNothing);
  });

  testWidgets('没起名的来源：保险库里这一组叫「未命名来源」，不是内部 ID', (tester) async {
    repo.caches['ts-work'] =
        const CatalogCache(catalogId: 'ts-work', tailnet: '-').merge(
            TailscaleDeviceSnapshot.parse(jsonEncode({
              'devices': [device('1', 'nas', '100.64.0.1')]
            })),
            now);
    await open(tester);
    expect(inGroup('ts-work', find.text('未命名来源')), findsOneWidget);
    expect(find.text('ts-work'), findsNothing);
  });

  testWidgets('R26：在线状态照 Tailscale 写、带缓存时间和多久前；不提「控制面」；打开列表不发请求',
      (tester) async {
    await open(tester);
    String status(String k) => tester
        .widget<Text>(find.descendant(
            of: key(k), matching: find.byType(Text), matchRoot: true))
        .data!;
    expect(status('vault-catalog-status-a-nas'), '在线');
    expect(status('vault-catalog-status-b-nas'), '3 天前：离线',
        reason: '同一个设备 ID，另一个来源说的是另一回事；3 天前读的要写明');
    expect(status('vault-catalog-status-a-pc'), '在线状态不明');
    expect(status('vault-catalog-device-status-ts-home-2'), '离线');
    expect(status('vault-catalog-device-status-ts-work-4'), '最近的设备列表里没有它了',
        reason: '不见了的设备不再拿上次的「在线」说事');
    expect(inGroup('ts-home', key('presence-online')), findsOneWidget);
    expect(inGroup('ts-work', key('presence-online')), findsNothing,
        reason: '不见了的设备不画点');
    expect(inGroup('ts-work', key('presence-offline')), findsOneWidget,
        reason: '3 天前读的也画点，旧不旧看文字；所有者 11-01：绿点要留着');
    expect(status('vault-catalog-age-ts-home'), endsWith('5 分钟前'));
    expect(status('vault-catalog-age-ts-work'), endsWith('3 天前'));
    expect(
        inGroup('ts-work', find.textContaining('最近一次读取失败：')), findsOneWidget);
    expect(inGroup('ts-home', find.textContaining('最近一次读取失败')), findsNothing);
    expect(find.textContaining('控制面'), findsNothing);
    expect(requests, isEmpty);
  });

  testWidgets('R26：没导入的设备点了按默认值导入，连接前问登录；取消就只留下主机、不连接', (tester) async {
    await open(tester);
    await tester.tap(key('vault-catalog-device-ts-home-2'));
    await tester.pumpAndSettle();
    expect(find.byType(CatalogImportPage), findsNothing, reason: '不再弹批量设置页');
    expect(key('first-login-dialog'), findsOneWidget);
    // 测试里不点「连接」：设备地址是 100.x，真拨出去会碰到本机所在的真实 tailnet。
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(key('vault-catalog-device-ts-home-2'), findsNothing);
    final added = container
        .read(vaultControllerProvider)
        .data!
        .hosts
        .where((h) => CatalogBinding.of(h)?.deviceId == '2')
        .single;
    expect(CatalogBinding.of(added)!.catalogId, 'ts-home');
    expect(added.username, isEmpty, reason: '没设默认用户名就空着，不默认 root');
    await tester.tap(key('vault-catalog-host-${added.id}'));
    await tester.pumpAndSettle();
    expect(key('first-login-dialog'), findsOneWidget);
    await tester.tap(key('first-login-cancel'));
    await tester.pumpAndSettle();
    expect(inGroup('ts-home', key('vault-catalog-host-${added.id}')),
        findsOneWidget);
    expect(container.read(sessionControllerProvider).sessions, isEmpty);
    expect(
        container.read(sessionControllerProvider).pendingConnections, isEmpty);
    expect(requests, isEmpty);
  });

  testWidgets('UXR05：没有「全部导入」；设备 ⋮ 隐藏后不显示，连接页不留入口，能撤销；不连接、不建主机',
      (tester) async {
    await open(tester);
    expect(key('vault-catalog-import-all-ts-home'), findsNothing);
    expect(find.textContaining('还没导入'), findsNothing);
    final hostsBefore =
        container.read(vaultControllerProvider).data!.hosts.length;
    final row = key('vault-catalog-device-ts-home-2');
    await tester.tap(key('vault-catalog-device-menu-ts-home-2'));
    await tester.pumpAndSettle();
    await tester.tap(key('vault-catalog-device-hide-ts-home-2'));
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    expect(key('first-login-dialog'), findsNothing);
    expect(find.textContaining('设置 → 安全 → 隐藏的主机'), findsOneWidget);
    expect(key('vault-show-hidden'), findsNothing);

    await tester.tap(find.widgetWithText(SnackBarAction, '撤销'));
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);
    expect(container.read(vaultControllerProvider).data!.hosts,
        hasLength(hostsBefore));
    expect(requests, isEmpty);
  });

  testWidgets('R26：登录成功过的主机标「登录过」', (tester) async {
    await open(tester, extraHosts: [
      bound('h-lap', 'laptop', 'ts-home', '2', extra: {'lastConnectedAt': 1}),
    ]);
    expect(
        find.descendant(
            of: key('vault-catalog-host-h-lap'),
            matching: key('logged-in-mark')),
        findsOneWidget);
    expect(
        find.descendant(
            of: key('vault-catalog-host-a-nas'),
            matching: key('logged-in-mark')),
        findsNothing);
  });

  testWidgets('刷新：点了才发；刷着的时候不能再点；只改跟随目录的地址，别名、账号、端口、另一来源都不动', (tester) async {
    await open(tester);
    final work = fields('b-nas');
    final pc = fields('a-pc');
    gate = Completer<void>();
    await tester.tap(key('vault-catalog-refresh-ts-home'));
    await tester.pump();
    await tester.pump();
    expect(key('vault-catalog-refresh-ts-home'), findsNothing,
        reason: '正在刷的来源只显示进度，不能再发一次');
    expect(inGroup('ts-home', find.byType(CircularProgressIndicator)),
        findsOneWidget);
    gate!.complete();
    await tester.pumpAndSettle();
    expect(
        requests.where((r) => r.url.path.contains('/devices')), hasLength(1));

    final nas = saved('a-nas');
    expect(nas.hostname, '100.64.0.50', reason: '地址还跟随目录：跟着改');
    expect(nas.label, '家里 NAS');
    expect(nas.username, 'admin');
    expect(nas.port, 2222);
    expect(fields('a-pc'), pc, reason: '用户改过地址：一个字段都不动');
    expect(fields('b-nas'), work, reason: '另一个来源的同名同 IP 主机不动');
    String status(String k) => tester
        .widget<Text>(find.descendant(
            of: key(k), matching: find.byType(Text), matchRoot: true))
        .data!;
    expect(status('vault-catalog-status-a-nas'), '离线');
    expect(status('vault-catalog-age-ts-home'), endsWith('刚刚'));
    expect(status('vault-catalog-age-ts-work'), endsWith('3 天前'));
    expect(find.textContaining('读取成功，设备数：3'), findsOneWidget);
  });

  testWidgets('没存 key 的来源：刷新打开 Tailscale 设置，不发请求', (tester) async {
    await open(tester);
    await tester.tap(key('vault-catalog-refresh-ts-work'));
    await tester.pumpAndSettle();
    expect(find.byType(TailscaleSettingsScreen), findsOneWidget);
    expect(requests, isEmpty);
  });

  testWidgets('收起只管显示；移除来源后它的主机回到普通列表，主机和关联都不动', (tester) async {
    await open(tester);
    final before = fields('b-nas');
    await tester.tap(key('vault-catalog-toggle-ts-home'));
    await tester.pumpAndSettle();
    expect(key('vault-catalog-host-a-nas'), findsNothing);
    expect(key('vault-catalog-device-ts-home-2'), findsNothing);
    expect(key('vault-catalog-host-b-nas'), findsOneWidget);
    await tester.tap(key('vault-catalog-toggle-ts-home'));
    await tester.pumpAndSettle();
    expect(key('vault-catalog-host-a-nas'), findsOneWidget);

    await tester.tap(key('vault-catalog-settings-ts-work'));
    await tester.pumpAndSettle();
    await tester.tap(key('ts-settings-remove'));
    await tester.pumpAndSettle();
    await tester.tap(key('ts-settings-remove-confirm'));
    await tester.pumpAndSettle();

    expect(find.byType(TailscaleSettingsScreen), findsNothing);
    expect(key('vault-catalog-ts-work'), findsNothing);
    expect(key('vault-catalog-ts-home'), findsOneWidget);
    expect(key('vault-host-menu-b-nas'), findsOneWidget);
    expect(
        find.descendant(of: sections, matching: key('vault-host-menu-b-nas')),
        findsNothing,
        reason: '来源不在本机了，主机回到普通列表');
    expect(fields('b-nas'), before, reason: '主机和它上面的关联都留着');
    expect(repo.caches.keys, ['ts-home']);
    expect(requests, isEmpty);
  });

  testWidgets('隐藏的设备到「隐藏的主机」页恢复，回列表又在', (tester) async {
    await open(tester);
    final row = key('vault-catalog-device-ts-home-2');
    await tester.tap(key('vault-catalog-device-menu-ts-home-2'));
    await tester.pumpAndSettle();
    await tester.tap(key('vault-catalog-device-hide-ts-home-2'));
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => const HiddenHostsScreen(),
    )));
    await tester.pumpAndSettle();
    expect(key('hidden-device-ts-home-2'), findsOneWidget);
    await tester.tap(key('hidden-restore-ts-home-2'));
    await tester.pumpAndSettle();
    expect(find.text('没有隐藏的主机'), findsOneWidget);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(row, findsOneWidget);
    expect(requests, isEmpty);
  });

  testWidgets('藏起来的已导入主机：行不见了，对应设备也不变成「没导入」', (tester) async {
    await open(tester, extraHosts: [
      bound('h-nas', '藏起来的', 'ts-home', '2',
          hostname: '100.64.0.2',
          applied: '100.64.0.2',
          extra: {hiddenHostKey: true}),
    ]);
    expect(key('vault-catalog-host-h-nas'), findsNothing);
    expect(key('vault-catalog-device-ts-home-2'), findsNothing);
    expect(find.textContaining('藏起来的'), findsNothing);
  });

  testWidgets('搜索只留命中的组；选了自定义分组就不分节', (tester) async {
    await open(tester, extraHosts: [
      {
        'id': 'grouped',
        'label': 'grouped',
        'hostname': '192.0.2.20',
        'username': 'root',
        'protocol': 'ssh',
        'group': 'NAS',
      },
      bound('g-nas', '分组里的 NAS', 'ts-home', '9', extra: {'group': 'NAS'}),
    ], groups: [
      'NAS'
    ]);
    await tester.enterText(key('vault-search'), '100.64.0.2');
    await tester.pumpAndSettle();
    expect(key('vault-catalog-device-ts-home-2'), findsOneWidget);
    expect(key('vault-catalog-ts-work'), findsNothing);
    expect(key('vault-catalog-host-a-nas'), findsNothing);

    await tester.enterText(key('vault-search'), '');
    await tester.tap(key('vault-group-chip-NAS'));
    await tester.pumpAndSettle();
    expect(sections, findsNothing);
    expect(key('vault-host-menu-g-nas'), findsOneWidget,
        reason: '选了分组：那一组的主机都在普通列表里，包括目录导入的');
    expect(key('vault-host-menu-grouped'), findsOneWidget);
    expect(key('vault-host-menu-a-nas'), findsNothing);
  });

  group('UIM08（R87 迁移连接首页）', () {
    for (final view in const ['list', 'grid', 'tree']) {
      testWidgets('迁移前首页的入口一项不少、顺序不变；装页面不发请求、不连接（$view）', (tester) async {
        await open(tester,
            extraHosts: _uim08Hosts, groups: ['prod'], view: view);
        final keys = [
          for (final element in find
              .descendant(
                  of: find.byType(VaultScreen),
                  matching:
                      find.byWidgetPredicate((w) => w.key is ValueKey<String>))
              .evaluate())
            (element.widget.key! as ValueKey<String>).value,
        ];
        expect(_inOrder(_uim08KeysBefore, keys), isTrue,
            reason: '现在的 key：\n${keys.join('\n')}');
        expect(requests, isEmpty);
        expect(container.read(sessionControllerProvider).sessions, isEmpty);
        expect(container.read(sessionControllerProvider).pendingConnections,
            isEmpty);
      });
    }

    testWidgets('视图菜单是 Prism 弹出菜单，当前视图打勾；选了就存、换布局', (tester) async {
      final handle = tester.ensureSemantics();
      await open(tester, extraHosts: _uim08Hosts, groups: ['prod']);
      expect(find.byType(VaultHostTile), findsWidgets);
      await tester.tap(key('vault-view-mode'));
      await tester.pumpAndSettle();
      expect(tester.getSemantics(find.text('列表视图')),
          isSemantics(isChecked: true, hasCheckedState: true));
      expect(tester.getSemantics(find.text('树形视图')),
          isSemantics(isChecked: false, hasCheckedState: true));
      await tester.tap(find.text('树形视图'));
      await tester.pumpAndSettle();
      expect(container.read(settingsControllerProvider).serverViewMode, 'tree');
      expect(key('vault-tree-group-prod'), findsOneWidget);

      await tester.tap(key('vault-view-mode'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('网格视图'));
      await tester.pumpAndSettle();
      expect(container.read(settingsControllerProvider).serverViewMode, 'grid');
      // 绑定到本机来源的三台在 Tailscale 分节里，不在网格里重复。
      expect(find.byType(VaultHostCard), findsNWidgets(5));
      handle.dispose();
    });

    for (final view in const ['list', 'grid', 'tree']) {
      testWidgets('长按出和 ⋮ 一样的菜单；一台一个按钮节点，念出协议角标、名字、地址（$view）', (tester) async {
        final handle = tester.ensureSemantics();
        await open(tester,
            extraHosts: _uim08Hosts, groups: ['prod'], view: view);
        final row = find.bySemanticsLabel(RegExp(r'Mosh 连接\s+roam\s+ops@'));
        expect(row, findsOneWidget);
        expect(
            tester.getSemantics(row),
            isSemantics(
                isButton: true, hasTapAction: true, hasLongPressAction: true));
        await tester.longPress(row);
        await tester.pumpAndSettle();
        expect(find.byType(HostActionsSheet), findsOneWidget);
        expect(key('host-menu-edit'), findsOneWidget);
        expect(container.read(sessionControllerProvider).pendingConnections,
            isEmpty);
        handle.dispose();
      });
    }

    testWidgets('Tailscale 分节里的主机也能长按出菜单', (tester) async {
      final handle = tester.ensureSemantics();
      await open(tester);
      expect(
          tester.getSemantics(
              find.bySemanticsLabel(RegExp(r'家里 NAS\s+admin@100\.64\.0\.1'))),
          isSemantics(hasLongPressAction: true, hasTapAction: true));
      await tester.longPress(key('vault-catalog-host-a-nas'));
      await tester.pumpAndSettle();
      expect(find.byType(HostActionsSheet), findsOneWidget);
      expect(requests, isEmpty);
      handle.dispose();
    });

    testWidgets('树形视图的分组和 Tailscale 来源能收起，读屏报展开状态', (tester) async {
      final handle = tester.ensureSemantics();
      await open(tester,
          extraHosts: _uim08Hosts, groups: ['prod'], view: 'tree');
      SemanticsNode node(String label) =>
          tester.getSemantics(find.bySemanticsLabel(RegExp(label)));
      expect(node(r'^prod\s+2 台服务器'),
          isSemantics(hasExpandedState: true, isExpanded: true));
      expect(node(r'^Home\s+状态截至'),
          isSemantics(hasExpandedState: true, isExpanded: true));
      await tester.tap(key('vault-tree-group-prod'));
      await tester.pumpAndSettle();
      expect(key('vault-host-menu-web'), findsNothing);
      expect(key('vault-host-menu-old'), findsOneWidget, reason: '只收起这一组');
      expect(node(r'^prod\s+2 台服务器'),
          isSemantics(hasExpandedState: true, isExpanded: false));
      await tester.tap(key('vault-tree-group-prod'));
      await tester.pumpAndSettle();
      expect(key('vault-host-menu-web'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('分组 chip：选中、没选中都报选中状态，一个 chip 一个节点', (tester) async {
      final handle = tester.ensureSemantics();
      await open(tester, extraHosts: _uim08Hosts, groups: ['prod']);
      expect(
          tester.getSemantics(find.bySemanticsLabel('全部')),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: true));
      expect(
          tester.getSemantics(find.bySemanticsLabel('prod')),
          isSemantics(
              isButton: true, hasSelectedState: true, isSelected: false));
      await tester.tap(key('vault-group-chip-prod'));
      await tester.pumpAndSettle();
      expect(tester.getSemantics(find.bySemanticsLabel('全部')),
          isSemantics(hasSelectedState: true, isSelected: false));
      expect(tester.getSemantics(find.bySemanticsLabel('prod')),
          isSemantics(hasSelectedState: true, isSelected: true));
      handle.dispose();
    });

    testWidgets('有 Tailscale 来源时搜不到：说「没有匹配的主机」，不是一片空白', (tester) async {
      await open(tester);
      await tester.enterText(key('vault-search'), 'nothing-like-this');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的主机'), findsOneWidget);
      expect(sections, findsNothing);
      expect(key('vault-empty-add-host'), findsNothing,
          reason: '搜不到不是没有，不摆新建按钮');
      await tester.enterText(key('vault-search'), '');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的主机'), findsNothing);
      expect(sections, findsOneWidget);
    });

    testWidgets('手动刷新失败：提示一次，组头写最近一次读取失败；不弹框、不连接、不自己重试', (tester) async {
      await open(tester);
      failDevices = true;
      await tester.tap(key('vault-catalog-refresh-ts-home'));
      await tester.pumpAndSettle();
      Iterable<http.Request> reads() =>
          requests.where((r) => r.url.path.contains('/devices'));
      expect(reads(), hasLength(1));
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.byType(ShunAlertDialog), findsNothing);
      expect(
          inGroup('ts-home', find.textContaining('最近一次读取失败：')), findsOneWidget);
      expect(container.read(sessionControllerProvider).sessions, isEmpty);
      expect(container.read(sessionControllerProvider).pendingConnections,
          isEmpty);
      // 底栏停在设置页（连接页不在前台）：过 15 分钟也不自己再读、不再提示。
      await tester.pump(const Duration(minutes: 15));
      await tester.pumpAndSettle();
      expect(reads(), hasLength(1));
      expect(find.byType(SnackBar), findsNothing);
      expect(find.byType(ShunAlertDialog), findsNothing);
    });
  });
}

/// UIM08 用的普通主机：置顶、分组、Telnet、Mosh 各一台。
const _uim08Hosts = <Map<String, Object?>>[
  {
    'id': 'web',
    'label': 'web',
    'hostname': '192.0.2.10',
    'username': 'ops',
    'protocol': 'ssh',
    'group': 'prod',
    'pinned': true,
  },
  {
    'id': 'db',
    'label': 'db',
    'hostname': '192.0.2.10',
    'username': 'ops',
    'protocol': 'ssh',
    'group': 'prod',
  },
  {
    'id': 'old',
    'label': 'old',
    'hostname': '192.0.2.10',
    'username': 'ops',
    'port': 23,
    'protocol': 'telnet',
  },
  {
    'id': 'roam',
    'label': 'roam',
    'hostname': '192.0.2.10',
    'username': 'ops',
    'protocol': 'mosh',
  },
];

/// 迁移前（R86 验收后的 8406c8d，lib 未改）同一份数据、列表视图下首页的 key，按出现顺序。
/// 网格、树形视图在迁移前也是这一串。R87 换了控件，这些 key 都要还在、先后不变（可以多出新的）。
const _uim08KeysBefore = <String>[
  'vault-group-chip-all',
  'vault-group-chip-prod',
  'vault-host-menu-web',
  'vault-host-menu-db',
  'host-type-telnet',
  'vault-host-menu-old',
  'vault-host-menu-plain',
  'host-type-mosh',
  'vault-host-menu-roam',
  'vault-catalog-sections',
  'vault-catalog-ts-home',
  'vault-catalog-toggle-ts-home',
  'vault-catalog-age-ts-home',
  'vault-catalog-refresh-ts-home',
  'vault-catalog-settings-ts-home',
  'vault-catalog-host-a-pc',
  'vault-catalog-status-a-pc',
  'vault-host-menu-a-pc',
  'vault-catalog-host-a-nas',
  'presence-online',
  'vault-catalog-status-a-nas',
  'vault-host-menu-a-nas',
  'vault-catalog-device-ts-home-2',
  'presence-offline',
  'vault-catalog-device-status-ts-home-2',
  'vault-catalog-device-menu-ts-home-2',
  'vault-catalog-ts-work',
  'vault-catalog-toggle-ts-work',
  'vault-catalog-age-ts-work',
  'vault-catalog-refresh-ts-work',
  'vault-catalog-settings-ts-work',
  'vault-catalog-host-b-nas',
  'presence-offline',
  'vault-catalog-status-b-nas',
  'vault-host-menu-b-nas',
  'vault-catalog-device-ts-work-4',
  'vault-catalog-device-status-ts-work-4',
  'vault-catalog-device-menu-ts-work-4',
];

/// [expected] 按顺序出现在 [actual] 里（中间可以夹别的）。
bool _inOrder(List<String> expected, List<String> actual) {
  var at = 0;
  for (final key in actual) {
    if (at < expected.length && expected[at] == key) at++;
  }
  return at == expected.length;
}
