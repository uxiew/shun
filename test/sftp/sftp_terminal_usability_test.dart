import 'dart:typed_data';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shun/application/app/settings_controller.dart';
import 'package:shun/domain/models/settings.dart';
import 'package:shun/infrastructure/storage/vault_repository.dart';
import 'package:shun/infrastructure/ssh/sftp_service.dart';
import 'package:shun/infrastructure/ssh/file_selection.dart';
import 'package:shun/infrastructure/ssh/zip_selection.dart';
import 'package:shun/presentation/home_shell.dart';
import 'package:shun/presentation/sftp/sftp_screen.dart';
import 'package:shun/presentation/ui/components.dart';
import 'package:shun/presentation/terminal/terminal_key_button.dart';
import 'package:shun/presentation/terminal/terminal_special_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shun/infrastructure/terminal/ghostty_terminal_adapter.dart';
import 'package:shun/infrastructure/terminal/terminal_text.dart';
import 'package:shun/infrastructure/terminal/terminal_input_controller.dart';
import 'package:shun/infrastructure/terminal/terminal_session_adapter.dart';

import '../support/prism_test_host.dart';

void main() {
  testWidgets('599dp 单栏、600dp 双栏，手动切换后旋转不重置', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repo = await VaultRepository.open();
    final view = tester.view;
    view.devicePixelRatio = 1;
    addTearDown(view.resetDevicePixelRatio);
    addTearDown(view.resetPhysicalSize);
    view.physicalSize = const Size(599, 800);
    await tester.pumpWidget(ProviderScope(
        overrides: [vaultRepositoryProvider.overrideWithValue(repo)],
        child: MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: Scaffold(
                body: SftpScreen(
                    localService:
                        Future.value(_ArchiveTransferService('local')))))));
    await tester.pumpAndSettle();
    final right = find.byKey(const ValueKey('sftp-right-pane'));
    expect(right, findsNothing);
    expect(
        tester.getSize(find.byTooltip('刷新')).width, greaterThanOrEqualTo(48));
    await tester.tap(find.byKey(const ValueKey('sftp-connect')));
    await tester.pumpAndSettle();
    expect(find.text('添加连接'), findsOneWidget);
    await tester.tapAt(const Offset(1, 1));
    await tester.pumpAndSettle();
    view.physicalSize = const Size(600, 800);
    await tester.pumpAndSettle();
    expect(right, findsOneWidget);
    view.physicalSize = const Size(390, 800);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-pane-mode-toggle')));
    await tester.pumpAndSettle();
    expect(right, findsOneWidget);
    expect(find.byTooltip('更多操作'), findsNWidgets(2));
    view.physicalSize = const Size(360, 800);
    await tester.pumpAndSettle();
    expect(right, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unavailable server copy requires explicit phone-relay consent',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    final source = _ArchiveTransferService('local')
      ..files['/a.txt'] = Uint8List.fromList([1, 2])
      ..directories.add('/target');
    await tester.pumpWidget(ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: SftpScreen(localService: Future.value(source)))),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-pane-mode-toggle')));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('a.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('复制'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('target'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-paste')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('改用手机中转？'), findsOneWidget);
    expect(source.files.containsKey('/target/a.txt'), isFalse);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(source.files.containsKey('/target/a.txt'), isFalse);
    await tester.tap(find.byKey(const ValueKey('sftp-paste')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('使用手机中转'));
    await tester.pumpAndSettle();
    expect(source.files['/target/a.txt'], [1, 2]);
    expect(source.files['/a.txt'], [1, 2]);
    expect(source.activeOperations, 0);
  });
  testWidgets(
      'another pane cannot remount a phone source with active operations',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    final source = _RemountableService('local')..activeOperations = 1;
    await tester.pumpWidget(ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: SftpScreen(localService: Future.value(source)))),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更换挂载目录').last);
    await tester.pumpAndSettle();
    expect(source.mountCalls, 0);
    source.activeOperations = 0;
    await tester.tap(find.byTooltip('更换挂载目录').last);
    await tester.pumpAndSettle();
    expect(source.mountCalls, 1);
  });
  testWidgets('late folder listing cannot replace the current directory',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    final source = _DelayedListingService('local')..directories.add('/slow');
    await tester.pumpWidget(ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: SftpScreen(localService: Future.value(source)))),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-pane-mode-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('slow'));
    await tester.pump();
    await tester.tap(find.byTooltip('上级'));
    await tester.pumpAndSettle();
    source.pending.complete([
      const RemoteEntry(
          name: 'stale.txt',
          path: '/slow/stale.txt',
          isDirectory: false,
          size: 1)
    ]);
    await tester.pumpAndSettle();
    expect(find.text('stale.txt'), findsNothing);
    expect(find.text('slow'), findsOneWidget);
  });
  testWidgets('multi-selection copies two files then pastes into a directory',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    final source = _MemoryMountableTransferService('local')
      ..files['/a.txt'] = Uint8List.fromList([1])
      ..files['/b.txt'] = Uint8List.fromList([2])
      ..directories.add('/target');
    await tester.pumpWidget(ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: SftpScreen(localService: Future.value(source)))),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-pane-mode-toggle')));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('a.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widgetList<ShunCheckbox>(find.byType(ShunCheckbox))
            .where((c) => c.value == true),
        hasLength(2));
    await tester.tap(find.byTooltip('复制'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('target'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-paste')));
    await tester.pumpAndSettle();
    expect(source.files['/target/a.txt'], [1]);
    expect(source.files['/target/b.txt'], [2]);
    expect(source.files['/a.txt'], [1]);
    expect(source.activeOperations, 0);
    expect(find.text('批量操作完成'), findsOneWidget);
  });
  test('batch move verifies target and deletes sources only after transfer',
      () async {
    final source = _MemoryTransferService('source')
      ..files['/a.txt'] = Uint8List.fromList([1, 2, 3]);
    final target = _MemoryTransferService('target');
    await transferSelection(
        FileSelection(source, await source.list('/'), move: true), target, '/');
    expect(source.files, isEmpty);
    expect(target.files['/a.txt'], [1, 2, 3]);
  });
  test('batch conflict and cancellation keep originals', () async {
    final source = _MemoryTransferService('source')
      ..files['/a.txt'] = Uint8List.fromList([1, 2, 3]);
    final target = _MemoryTransferService('target')
      ..files['/a.txt'] = Uint8List.fromList([4]);
    final selection = FileSelection(source, await source.list('/'), move: true);
    await expectLater(
        transferSelection(selection, target, '/'), throwsStateError);
    expect(source.files['/a.txt'], [1, 2, 3]);
    expect(target.files['/a.txt'], [4]);
    target.files.clear();
    await expectLater(
        transferSelection(selection, target, '/',
            cancellationToken: TransferCancellationToken()..cancel()),
        throwsA(isA<TransferCancelledException>()));
    expect(source.files['/a.txt'], [1, 2, 3]);
  });
  test('same-server cut moves without downloading file bytes', () async {
    final source = _MemoryTransferService('source')
      ..files['/a.txt'] = Uint8List.fromList([1, 2, 3])
      ..directories.add('/folder');
    await transferSelection(
        FileSelection(
            source, (await source.list('/')).where((e) => !e.isDirectory),
            move: true),
        source,
        '/folder');
    expect(source.files.containsKey('/a.txt'), isFalse);
    expect(source.files['/folder/a.txt'], [1, 2, 3]);
  });
  test('corrupt target never causes source deletion', () async {
    final source = _MemoryTransferService('source')
      ..files['/a.txt'] = Uint8List.fromList([1, 2, 3]);
    final target = _CorruptTransferService('target');
    await expectLater(
        transferSelection(
            FileSelection(source, await source.list('/'), move: true),
            target,
            '/'),
        // 这个目标对任何路径都报大小 0：要么换名前就认出「已有同名」，要么校验大小失败。哪种都不能删源文件。
        throwsA(anyOf(isStateError, isA<TargetExists>())));
    expect(source.files['/a.txt'], [1, 2, 3]);
  });
  test('batch move does not reuse an unrelated partial file', () async {
    final source = _MemoryTransferService('source')
      ..files['/a.txt'] = Uint8List.fromList([1, 2, 3]);
    final target = _MemoryTransferService('target')
      ..files['/.a.txt.shun-part'] = Uint8List.fromList([9, 9]);
    await transferSelection(
        FileSelection(source, await source.list('/'), move: true), target, '/');
    expect(target.files['/a.txt'], [1, 2, 3]);
    expect(source.files, isEmpty);
  });
  test('streamed phone ZIP has valid Deflate, CRC and central directory',
      () async {
    final source = _MemoryMountableTransferService('local')
      ..files['/number.txt'] = Uint8List.fromList(utf8.encode('123456789'));
    await zipSelection(source, await source.list('/'), '/archive.zip');
    final bytes = source.files['/archive.zip']!;
    final data = ByteData.sublistView(bytes);
    final end = bytes.length - 22;
    expect(data.getUint32(end, Endian.little), 0x06054b50);
    final central = data.getUint32(end + 16, Endian.little);
    expect(data.getUint32(central, Endian.little), 0x02014b50);
    expect(data.getUint32(central + 16, Endian.little), 0xcbf43926);
    final size = data.getUint32(central + 20, Endian.little);
    final start = 30 + data.getUint16(26, Endian.little);
    expect(
        utf8.decode(
            ZLibCodec(raw: true).decode(bytes.sublist(start, start + size))),
        '123456789');
    expect(source.files['/number.txt'], utf8.encode('123456789'));
  });
  testWidgets('remote archives extract to the confirmed directory and refresh',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    final remote = _ArchiveTransferService('local');
    remote.files['/backup.zip'] = Uint8List(1);
    await tester.pumpWidget(ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: SftpScreen(localService: Future.value(remote)))),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-pane-mode-toggle')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('文件操作').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('解压缩'));
    await tester.pumpAndSettle();
    expect(find.text('/backup-extracted'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(remote.extractedArchive, '/backup.zip');
    expect(remote.extractedDestination, '/backup-extracted');
    expect(find.text('backup-extracted'), findsOneWidget);
    expect(find.text('解压完成'), findsOneWidget);
  });

  test('home navigation only hides for a fullscreen terminal', () {
    expect(shouldHideHomeNavigation(1, true), isTrue);
    expect(shouldHideHomeNavigation(1, false), isFalse);
    expect(shouldHideHomeNavigation(2, true), isFalse);
  });

  test('legacy default quick keys migrate to the new mobile defaults', () {
    final settings = AppSettings.fromJson({
      'terminalQuickKeys': legacyDefaultTerminalQuickKeys,
    });

    expect(settings.terminalQuickKeys, defaultTerminalQuickKeys);
    expect(settings.terminalQuickKeys, containsAll(['alt', 'ctrl', 'shift']));
    expect(settings.terminalQuickKeys, containsAll(['home', 'end', 'ctrlC']));
    expect(settings.terminalQuickKeys, isNot(contains('paste')),
        reason: 'R26：粘贴挪到了按键面板顶上');
  });

  test('R26：10-07 的默认（含粘贴）换成新默认；自己排过的顺序里的粘贴拿掉，别的不动', () {
    expect(
      AppSettings.fromJson({
        'terminalQuickKeys': r25DefaultTerminalQuickKeys,
      }).terminalQuickKeys,
      defaultTerminalQuickKeys,
    );
    expect(
      AppSettings.fromJson({
        'terminalQuickKeys': ['tab', 'paste', 'escape'],
      }).terminalQuickKeys,
      ['tab', 'escape'],
    );
  });

  test('previous mobile defaults migrate to the screenshot ordering', () {
    final settings = AppSettings.fromJson({
      'terminalQuickKeys': previousMobileDefaultTerminalQuickKeys,
    });

    expect(settings.terminalQuickKeys, defaultTerminalQuickKeys);
    // 10-07 起每行 7 个：PgUp/PgDn 插在方向键和 Ctrl+C/Shift 之间（10-30 前那个位置是粘贴）。
    expect(settings.terminalQuickKeys, [
      'escape',
      'alt',
      'home',
      'arrowUp',
      'end',
      'pageUp',
      'ctrlC',
      'tab',
      'ctrl',
      'arrowLeft',
      'arrowDown',
      'arrowRight',
      'pageDown',
      'shift',
    ]);
  });

  test('terminal font size supports 6 and clamps invalid stored values', () {
    expect(minTerminalFontSize, 6);
    expect(
      AppSettings.fromJson({'terminalFontSize': 6}).terminalFontSize,
      6,
    );
    expect(
      AppSettings.fromJson({'terminalFontSize': 2}).terminalFontSize,
      6,
    );
    expect(
      AppSettings.fromJson({'terminalFontSize': 30}).terminalFontSize,
      24,
    );
  });

  test('custom terminal keys and their ordering round-trip', () {
    final settings = AppSettings.fromJson({
      'terminalQuickKeys': ['escape', 'custom-clear'],
      'terminalCustomKeys': [
        {
          'id': 'custom-clear',
          'label': '清屏',
          'value': r'clear\n',
        },
      ],
    });

    expect(settings.terminalQuickKeys, ['escape', 'custom-clear']);
    expect(settings.terminalCustomKeys.single.label, '清屏');
    expect(
      (settings.toJson()['terminalCustomKeys'] as List).single,
      {'id': 'custom-clear', 'label': '清屏', 'value': r'clear\n'},
    );
  });

  test('custom key escape sequences decode before sending', () {
    expect(decodeTerminalKeyEscapes(r'clear\n'), 'clear\n');
    expect(decodeTerminalKeyEscapes(r'\e[A'), '\x1b[A');
    expect(decodeTerminalKeyEscapes(r'\x03'), '\x03');
  });

  test('files and folders stream between independent services', () async {
    final source = _MemoryTransferService('source')
      ..directories.add('/logs')
      ..files['/logs/app.log'] = Uint8List.fromList([1, 2, 3, 4]);
    final target = _MemoryTransferService('target')
      ..directories.add('/incoming');
    const entry = RemoteEntry(
      name: 'logs',
      path: '/logs',
      isDirectory: true,
      size: 0,
    );

    final progress = <int>[];
    expect(await calculateTransferSize(source, entry), 4);
    final transferred = await transferEntry(
      source,
      entry,
      target,
      '/incoming',
      onProgress: progress.add,
    );

    expect(target.directories, contains('/incoming/logs'));
    expect(target.files['/incoming/logs/app.log'], [1, 2, 3, 4]);
    expect(transferred, 4);
    expect(progress, isNotEmpty);
    expect(progress.last, 4);
  });

  test('typed file chunks are reused without an extra memory copy', () async {
    final chunk = Uint8List.fromList([1, 2, 3]);

    final normalized = await asUint8ListStream(
      Stream<List<int>>.value(chunk),
    ).single;

    expect(identical(normalized, chunk), isTrue);
  });

  test('SFTP Unix permissions parse, format, and reject invalid values', () {
    expect(parseUnixPermissions('644'), 0x1a4);
    expect(parseUnixPermissions('0755'), 0x1ed);
    expect(parseUnixPermissions(' 700 '), 0x1c0);
    expect(parseUnixPermissions('888'), isNull);
    expect(parseUnixPermissions('64'), isNull);
    expect(parseUnixPermissions('07555'), isNull);
    expect(formatUnixPermissions(0x81a4), '644');
    expect(formatUnixPermissions(0x1ed), '755');
  });

  test('SFTP terminal directory path is safely quoted for POSIX shells', () {
    expect(sftpTerminalCdCommand('/srv/My Files'), "cd '/srv/My Files'");
    expect(
      sftpTerminalCdCommand("/srv/user's files"),
      "cd '/srv/user'\\''s files'",
    );
    expect(sftpTerminalCdCommand('/srv/中文 目录'), "cd '/srv/中文 目录'");
  });

  // 终端和 readline 先于 shell 看到这些字：Ctrl-C 取消前半截，后半截就成了一条新命令。
  test('SFTP terminal cd refuses folder names with control characters', () {
    for (final name in [
      '/tmp/a\x03touch pwned\r',
      '/tmp/a\ntouch pwned',
      '/tmp/a\tb',
      '/tmp/a\x1b[200~b',
      '/tmp/a\x7fb',
      '/tmp/a\u009bb',
      '/tmp/a\x15b',
    ]) {
      expect(sftpTerminalCdCommand(name), isNull, reason: name);
    }
  });

  testWidgets(
    'SFTP uses a transparent title bar and switches between two and one pane',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final repository = await VaultRepository.open();
      final settingsController = _SeededSettingsController(
        repository,
        const AppSettings(
          customBackgroundEnabled: true,
          customBackgroundPath: '/app/background.jpg',
          customBackgroundScope: 'global',
        ),
      );
      final localService = _MemoryMountableTransferService('local');
      localService.files['/backup.zip'] = Uint8List(1);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            vaultRepositoryProvider.overrideWithValue(repository),
            settingsControllerProvider.overrideWith(
              (ref) => settingsController,
            ),
          ],
          child: MaterialApp(
            localizationsDelegates: prismTestDelegates,
            builder: prismTestBuilder,
            home: Scaffold(
              body: SftpScreen(localService: Future.value(localService)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('文件操作').first);
      await tester.pumpAndSettle();
      expect(find.text('解压缩'), findsNothing);
      await tester.tapAt(const Offset(1, 1));
      await tester.pumpAndSettle();

      expect(find.text('SFTP文件管理'), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-left-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-right-pane')), findsOneWidget);
      expect(
        tester
            .widget<Material>(find.byKey(const ValueKey('sftp-title-bar')))
            .color,
        Colors.transparent,
      );

      await tester.tap(find.byKey(const ValueKey('sftp-pane-mode-toggle')));
      await tester.pump();

      expect(find.byKey(const ValueKey('sftp-left-pane')), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-right-pane')), findsNothing);
      expect(find.text('当前'), findsOneWidget);
    },
  );

  Future<void> pumpQuickKeys(WidgetTester tester, double width) =>
      tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: TerminalSpecialKeys(
                    order: defaultTerminalQuickKeys,
                    customKeys: [],
                    inputController: TerminalInputController(),
                    onSend: _ignoreSend,
                    onKey: (_) {},
                    onAi: _ignore,
                    onPaste: _ignore,
                    onSnippets: _ignore,
                    onPortForward: null,
                    pictureInPicture: false,
                    onPictureInPicture: _ignore,
                    fullscreen: false,
                    onFullscreen: _ignore,
                    split: false,
                    onSplit: null,
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  // 10-07 起快捷键栏默认 14 个键（加了 PgUp/PgDn）：够宽时每行 7 个、两行放完，方向键上下对齐；
  // 每格放不下 48dp（触控目标）时回到每行 6 个，多一行。
  testWidgets('R26：手机目录没挂载时那一栏里就有「选择手机目录」；没选上写明系统的限制，选上了列出文件', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final repository = await VaultRepository.open();
    final phone = _UnmountedService('local')
      ..files['/notes.txt'] = Uint8List.fromList([1]);
    await tester.pumpWidget(ProviderScope(
      overrides: [vaultRepositoryProvider.overrideWithValue(repository)],
      child: MaterialApp(
          localizationsDelegates: prismTestDelegates,
          builder: prismTestBuilder,
          home: Scaffold(body: SftpScreen(localService: Future.value(phone)))),
    ));
    await tester.pumpAndSettle();
    final button = find.byKey(const ValueKey('sftp-mount-phone-directory'));
    expect(button, findsWidgets);
    expect(find.textContaining('Download'), findsWidgets);

    await tester.tap(button.first);
    await tester.pumpAndSettle();
    expect(phone.mountCalls, 1);
    expect(find.textContaining('没有选上目录'), findsOneWidget, reason: '以前不声不响');

    phone.pick = true;
    await tester.tap(button.first);
    await tester.pumpAndSettle();
    expect(find.text('notes.txt'), findsWidgets);
  });

  testWidgets('quick key region: two rows of seven on a 411dp phone, ↑ over ↓',
      (tester) async {
    await pumpQuickKeys(tester, 411);
    double y(String label) => tester.getCenter(find.text(label)).dy;
    double x(String label) => tester.getCenter(find.text(label)).dx;
    final firstRowY = [
      for (final label in ['Esc', 'Alt', 'Home', '↑', 'End', 'PgUp', 'Ctrl+C'])
        y(label),
    ];
    expect(find.byTooltip('粘贴'), findsOneWidget);
    expect(firstRowY.every((v) => (v - firstRowY.first).abs() < 1), isTrue);
    final secondRowY =
        ['Tab', 'Ctrl', '←', '↓', '→', 'PgDn', 'Shift'].map(y).toList();
    expect(secondRowY.every((v) => (v - secondRowY.first).abs() < 1), isTrue);
    expect(secondRowY.first, greaterThan(firstRowY.first));
    expect(x('↑'), closeTo(x('↓'), 1));
    expect(x('PgUp'), closeTo(x('PgDn'), 1));
    for (final label in ['Esc', 'PgUp', 'Shift']) {
      final button = find.ancestor(
        of: find.text(label),
        matching: find.byType(TerminalKeyButton),
      );
      expect(tester.getSize(button).width, greaterThanOrEqualTo(48));
    }
  });

  testWidgets(
      'quick key region keeps six adaptive columns when seven would be narrower than 48dp',
      (tester) async {
    await pumpQuickKeys(tester, 320);

    final firstRow = ['Esc', 'Alt', 'Home', '↑', 'End', 'PgUp'];
    final firstRowY = [
      for (final label in firstRow) tester.getCenter(find.text(label)).dy,
    ];
    expect(
      firstRowY.every((y) => (y - firstRowY.first).abs() < 1),
      isTrue,
    );
    final secondRowY = ['Tab', 'Ctrl', '←', '↓', '→']
        .map((label) => tester.getCenter(find.text(label)).dy)
        .toList();
    expect(
      secondRowY.every((y) => (y - secondRowY.first).abs() < 1),
      isTrue,
    );
    expect(secondRowY.first, greaterThan(firstRowY.first));
    for (final label in ['PgDn', 'Shift']) {
      expect(
        tester.getCenter(find.text(label)).dy,
        greaterThan(secondRowY.first),
        reason: '第三行',
      );
    }
    final escButton = find.ancestor(
      of: find.text('Esc'),
      matching: find.byType(TerminalKeyButton),
    );
    final homeButton = find.ancestor(
      of: find.text('Home'),
      matching: find.byType(TerminalKeyButton),
    );
    expect(
      tester.getSize(escButton).width,
      closeTo(tester.getSize(homeButton).width, .01),
    );
    final actionKeys = [
      'terminal-action-paste',
      'terminal-action-snippets',
      'terminal-action-more',
      'terminal-action-hide-keyboard',
    ];
    final actionCenters = actionKeys
        .map((key) => tester.getCenter(find.byKey(ValueKey(key))).dx)
        .toList();
    final actionGaps = [
      for (var index = 1; index < actionCenters.length; index++)
        actionCenters[index] - actionCenters[index - 1],
    ];
    expect(
      actionGaps.every((gap) => (gap - actionGaps.first).abs() < .01),
      isTrue,
    );
    expect(
      actionCenters[actionKeys.indexOf('terminal-action-more')],
      lessThan(
        actionCenters[actionKeys.indexOf('terminal-action-hide-keyboard')],
      ),
    );
    expect(
      find.descendant(
        of: find.byType(TerminalSpecialKeys),
        matching: find.byType(Scrollable),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
    expect(find.byTooltip('全屏'), findsNothing);
    expect(find.byTooltip('画中画'), findsNothing);
  });

  testWidgets(
      'direction keys repeat while held and stop immediately on release',
      (tester) async {
    // R18 起方向键按功能键发（由引擎按远端键盘模式编码），这里记下按的是哪个键。
    final sent = <TerminalSpecialKey>[];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: TerminalSpecialKeys(
              order: defaultTerminalQuickKeys,
              customKeys: const [],
              inputController: TerminalInputController(),
              onSend: (value, {bool enter = false}) => fail('方向键不该按文字发'),
              onKey: sent.add,
              onAi: _ignore,
              onPortForward: null,
              pictureInPicture: false,
              onPictureInPicture: _ignore,
              fullscreen: false,
              onFullscreen: _ignore,
              split: false,
              onSplit: null,
            ),
          ),
        ),
      ),
    );

    final up = find.text('↑');
    final gesture = await tester.startGesture(tester.getCenter(up));
    await tester.pump(const Duration(milliseconds: 399));
    expect(sent, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(sent, [TerminalSpecialKey.arrowUp]);
    await tester.pump(const Duration(milliseconds: 210));
    expect(sent.length, greaterThanOrEqualTo(4));

    final repeatedCount = sent.length;
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 210));
    expect(sent.length, repeatedCount);

    await tester.tap(up);
    await tester.pump();
    expect(sent.length, repeatedCount + 1);
  });

  test('terminal PiP text keeps only the most recent visible lines', () {
    final terminal = GhosttyTerminalAdapter();
    terminal.feed(utf8.encode('one\r\ntwo\r\nthree\r\nfour'));

    expect(
      terminalPictureInPictureText(terminal, maxLines: 3),
      'two\nthree\nfour',
    );
  });
}

void _ignore() {}
void _ignoreSend(String value, {bool enter = false}) {}

class _MemoryTransferService extends FileTransferService {
  _MemoryTransferService(this.name) {
    directories.add('/');
  }

  final String name;
  final Map<String, Uint8List> files = {};
  final Set<String> directories = {};

  @override
  String get id => name;
  @override
  String get displayName => name;
  @override
  String get rootPath => '/';
  @override
  bool get isLocal => false;

  @override
  String displayPath(String path) => path;

  @override
  String joinPath(String path, String name) =>
      path == '/' ? '/$name' : '$path/$name';

  @override
  String parentPath(String path) {
    final separator = path.lastIndexOf('/');
    return separator <= 0 ? '/' : path.substring(0, separator);
  }

  @override
  Future<List<RemoteEntry>> list(String path) async {
    final prefix = path == '/' ? '/' : '$path/';
    final result = <RemoteEntry>[];
    for (final directory in directories) {
      if (directory == path ||
          !directory.startsWith(prefix) ||
          directory.substring(prefix.length).contains('/')) {
        continue;
      }
      result.add(RemoteEntry(
        name: directory.substring(prefix.length),
        path: directory,
        isDirectory: true,
        size: 0,
      ));
    }
    for (final file in files.entries) {
      if (!file.key.startsWith(prefix) ||
          file.key.substring(prefix.length).contains('/')) {
        continue;
      }
      result.add(RemoteEntry(
        name: file.key.substring(prefix.length),
        path: file.key,
        isDirectory: false,
        size: file.value.length,
      ));
    }
    return result;
  }

  @override
  Stream<Uint8List> readStream(
    String path, {
    int startOffset = 0,
    TransferProgressCallback? onProgress,
  }) {
    final value = files[path]!;
    final stream = Stream.value(
      Uint8List.sublistView(
        value,
        startOffset.clamp(0, value.length),
      ),
    );
    return onProgress == null
        ? stream
        : trackTransferProgress(stream, onProgress);
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<Uint8List> stream, {
    int startOffset = 0,
    bool truncate = true,
    TransferProgressCallback? onProgress,
  }) async {
    final builder = BytesBuilder(copy: false);
    if (!truncate && startOffset > 0 && files[path] != null) {
      builder.add(Uint8List.sublistView(files[path]!, 0, startOffset));
    }
    await for (final chunk in stream) {
      builder.add(chunk);
      onProgress?.call(builder.length);
    }
    files[path] = builder.takeBytes();
  }

  @override
  Future<int?> fileSize(String path) async => files[path]?.length;

  @override
  Future<void> mkdir(String path) async => directories.add(path);

  @override
  Future<void> ensureDirectory(String path) async => directories.add(path);

  @override
  Future<void> rename(String from, String to) async {
    final file = files.remove(from);
    if (file != null) files[to] = file;
  }

  @override
  Future<void> delete(RemoteEntry entry) async {
    files.remove(entry.path);
    directories.remove(entry.path);
  }
}

class _MemoryMountableTransferService extends _MemoryTransferService
    implements MountableFileTransferService {
  _MemoryMountableTransferService(super.name);

  @override
  bool get isLocal => true;

  @override
  bool get isMounted => true;

  @override
  String? get mountedDirectoryName => name;

  @override
  bool get usesAppDocuments => true;

  @override
  Future<bool> mount() async => true;
}

class _DelayedListingService extends _MemoryMountableTransferService {
  _DelayedListingService(super.name);
  final pending = Completer<List<RemoteEntry>>();
  @override
  Future<List<RemoteEntry>> list(String path) =>
      path == '/slow' ? pending.future : super.list(path);
}

/// 还没挂载的手机目录（Android 的目录选择器）。[pick] 为 false 时像用户没选成（取消，或选了 Download 被系统拦下）。
class _UnmountedService extends _MemoryMountableTransferService {
  _UnmountedService(super.name);
  var mounted = false;
  var pick = false;
  var mountCalls = 0;
  @override
  bool get usesAppDocuments => false;
  @override
  bool get isMounted => mounted;
  @override
  Future<List<RemoteEntry>> list(String path) async =>
      mounted ? super.list(path) : const [];
  @override
  Future<bool> mount() async {
    mountCalls++;
    mounted = mounted || pick;
    return pick;
  }
}

class _RemountableService extends _MemoryMountableTransferService {
  _RemountableService(super.name);
  int mountCalls = 0;
  @override
  bool get usesAppDocuments => false;
  @override
  Future<bool> mount() async {
    mountCalls++;
    return true;
  }
}

class _SeededSettingsController extends SettingsController {
  _SeededSettingsController(super.repository, AppSettings initialState) {
    state = initialState;
  }
}

class _ArchiveTransferService extends _MemoryMountableTransferService {
  _ArchiveTransferService(super.name);

  String? extractedArchive;
  String? extractedDestination;

  @override
  bool get isLocal => false;

  @override
  bool get supportsArchiveExtraction => true;

  @override
  Future<void> extractArchive(String archive, String destination) async {
    extractedArchive = archive;
    extractedDestination = destination;
    directories.add(destination);
  }
}

class _CorruptTransferService extends _MemoryTransferService {
  _CorruptTransferService(super.name);
  @override
  Future<int?> fileSize(String path) async =>
      path.endsWith('.shun-part') ? null : 0;
}
