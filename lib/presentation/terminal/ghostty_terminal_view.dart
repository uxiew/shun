import 'dart:async';

import 'package:flterm/flterm.dart' hide Key;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../domain/terminal/terminal_link.dart';
import '../../infrastructure/terminal/ghostty_terminal_adapter.dart';
import '../../infrastructure/terminal/terminal_session_adapter.dart';
import '../localization/localized_widgets.dart';
import '../ui/components.dart';
import 'terminal_link_sheet.dart';
import 'terminal_minimap.dart';
import 'terminal_view.dart';

/// 终端跟着 App 主题用的颜色。视图里再按选项配字号、透明度；没挂视图的终端用它回答远端的颜色查询。
TerminalTheme terminalColorsFor(ColorScheme scheme) => TerminalTheme(
      palette: ColorPalette(
        ansiColors: scheme.brightness == Brightness.light
            ? terminalAnsiColorsLight
            : terminalAnsiColors,
        background: scheme.surface,
        foreground: scheme.onSurface,
      ),
      cursor: CursorTheme(color: DynamicColor.fixed(scheme.primary)),
      selection: SelectionTheme(
        background: DynamicColor.fixed(scheme.primary.withValues(alpha: 0.35)),
      ),
      fontFamily: 'monospace',
      minimumContrast: terminalMinimumContrast,
    );

/// 把 App 当前主题交给还没显示过的终端（后台标签等）；位于 ShunUiHost 的 Material Theme 下。
/// 不放的话它们在挂视图之前一直按深色回答，浅色主题下远端的 vim 会选深色配色。
class GhosttyDetachedThemeSync extends StatefulWidget {
  const GhosttyDetachedThemeSync({super.key, required this.child});

  final Widget child;

  @override
  State<GhosttyDetachedThemeSync> createState() =>
      _GhosttyDetachedThemeSyncState();
}

class _GhosttyDetachedThemeSyncState extends State<GhosttyDetachedThemeSync> {
  ColorScheme? _scheme;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scheme = Theme.of(context).colorScheme;
    if (scheme == _scheme) return;
    _scheme = scheme;
    // 传「怎么算」不传算好的：这里在 App 最外层，原生库坏了也会走到，见 useDetachedTheme。
    GhosttyTerminalAdapter.useDetachedTheme(() => terminalColorsFor(scheme));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Ghostty 引擎的终端视图（R17）。除了测试，App 里只有这个文件和适配器认识 flterm。
///
/// 视图只借用终端：挂载时占用显示权，销毁时释放（GST02）。
/// 麻烦在 flterm 一个控制器同一时刻只能挂一个 flterm 视图，第二个来挂直接抛 StateError，
/// 而 R16 的显示权换手时旧视图不会立刻重建。所以这里多一步交接：旧视图还挂着 flterm 视图时，
/// 新视图先空一帧、下一帧再挂；旧视图丢了显示权就尽快重建，把 flterm 视图卸下。
class GhosttyTerminalView extends StatefulWidget {
  const GhosttyTerminalView({
    super.key,
    required this.adapter,
    required this.options,
  });

  final GhosttyTerminalAdapter adapter;
  final TerminalViewOptions options;

  @override
  State<GhosttyTerminalView> createState() => _GhosttyTerminalViewState();
}

class _GhosttyTerminalViewState extends State<GhosttyTerminalView> {
  static const _minimapMaxSampledRows = 240;
  static const _minimapSampleInterval = Duration(milliseconds: 100);

  late TerminalViewLease _lease;
  var _showingEngine = false;
  var _rebuildScheduled = false;
  late bool _hasSelection;

  /// 这次长按落在的链接（flterm 报的，OSC 8 链接的地址可能和屏幕上的字不一样）。
  /// 选区还在就在选字菜单里给「打开链接」，选区没了就忘掉。
  ActivatedLink? _longPressLink;

  /// 选中的字整段是网址时就是它。不在每次 build 里算：远端一直出字时 build 很勤，选区大的时候每次都要把整段格式化一遍。
  /// 选区只在手指操作（长按、拖、拖手柄、双击）和全选时变，所以在选区出现、消失和手指抬起后各算一次。
  String? _selectionUrl;
  var _selectionUrlScheduled = false;

  /// 交给 flterm 的焦点：从按键面板换回系统键盘时（[TerminalViewOptions.keyboardRequest]）要能让终端拿焦点。
  final _focusNode = FocusNode(debugLabel: 'ghostty-terminal');

  /// 交给 flterm 的滚动控制器（R50 小地图点击/拖动快速翻看回滚历史用）。
  final _scrollController = TerminalScrollController();
  Timer? _minimapSampleTimer;
  var _minimapLines = const <String>[];

  GhosttyTerminalAdapter get _adapter => widget.adapter;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScrollChanged);
    _attach();
  }

  void _attach() {
    _lease = _adapter.attachView();
    _hasSelection = false;
    _adapter.setFullscreenSwipe(widget.options.fullscreenSwipe);
    _adapter.addListener(_onTerminalChanged);
    if (widget.options.showMinimap) {
      _sampleMinimapLinesNow();
    } else {
      _minimapLines = const [];
    }
  }

  @override
  void didUpdateWidget(covariant GhosttyTerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.adapter, widget.adapter)) {
      oldWidget.adapter.removeListener(_onTerminalChanged);
      _minimapSampleTimer?.cancel();
      _minimapSampleTimer = null;
      _lease.release();
      _attach();
    } else {
      if (oldWidget.options.fullscreenSwipe != widget.options.fullscreenSwipe) {
        // 设置改了，开着的终端马上生效（不像引擎那样只管新开的）。
        _adapter.setFullscreenSwipe(widget.options.fullscreenSwipe);
      }
      if (!oldWidget.options.showMinimap && widget.options.showMinimap) {
        _sampleMinimapLinesNow();
      } else if (oldWidget.options.showMinimap && !widget.options.showMinimap) {
        _minimapSampleTimer?.cancel();
        _minimapSampleTimer = null;
        _minimapLines = const [];
      }
    }
    final request = widget.options.keyboardRequest;
    if (request != 0 &&
        request != oldWidget.options.keyboardRequest &&
        widget.options.interactive) {
      _showSoftKeyboard();
    }
  }

  /// 拿焦点、叫出系统键盘。焦点原来在别处（大输入框）时 flterm 拿到焦点自己会叫；已经有焦点时
  /// 拿焦点什么都不变，要直接让输入法显示出来。这一帧画完再做：flterm 那时已经拿到 showKeyboard = true。
  void _showSoftKeyboard() {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_lease.isActive) return;
      _focusNode.requestFocus();
      if (_focusNode.hasFocus) {
        unawaited(
            SystemChannels.textInput.invokeMethod<void>('TextInput.show'));
      }
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _minimapSampleTimer?.cancel();
    _scrollController
      ..removeListener(_onScrollChanged)
      ..dispose();
    _adapter.removeListener(_onTerminalChanged);
    // 只释放自己这一次占用：新视图已经接手时（旧视图晚一步销毁）不影响它。
    _lease.release();
    _focusNode.dispose();
    super.dispose();
  }

  void _onScrollChanged() {
    if (!mounted || !_lease.isActive || !widget.options.showMinimap) return;
    _rebuildSoon();
  }

  void _sampleMinimapLinesNow() {
    if (!mounted ||
        !_lease.isActive ||
        _adapter.isDisposed ||
        !widget.options.showMinimap) {
      return;
    }
    _minimapLines = [
      for (final row in _adapter.controller.tailRows(_minimapMaxSampledRows))
        row.text,
    ];
  }

  void _scheduleMinimapSample() {
    if (!widget.options.showMinimap || _minimapSampleTimer != null) return;
    _minimapSampleTimer = Timer(_minimapSampleInterval, () {
      _minimapSampleTimer = null;
      if (!mounted || !_lease.isActive || !widget.options.showMinimap) return;
      _sampleMinimapLinesNow();
      _rebuildSoon();
    });
  }

  TerminalMinimapSnapshot _buildMinimapSnapshot() {
    if (_adapter.isDisposed) return TerminalMinimapSnapshot.empty;
    final bar = _adapter.controller.scrollbar;
    if (_minimapLines.isEmpty && bar.total > 0) {
      _sampleMinimapLinesNow();
    }
    return buildTerminalMinimapSnapshot(
      sampleTexts: _minimapLines,
      totalRows: bar.total,
      visibleRows: bar.visible,
      viewportTopRow: bar.offset,
      isAlternateScreen: _adapter.isAlternateScreen,
    );
  }

  void _jumpMinimapToFraction(double fraction) {
    if (!_lease.isActive || _adapter.isDisposed || _adapter.isAlternateScreen) {
      return;
    }
    final clamped = fraction.clamp(0.0, 1.0);
    if (_scrollController.hasClients) {
      final position = _scrollController.position;
      if (position.hasContentDimensions && position.maxScrollExtent > 0) {
        _scrollController.jumpTo(position.maxScrollExtent * clamped);
        return;
      }
    }
    if (clamped <= 0.02) {
      _adapter.controller.scrollToTop();
    } else if (clamped >= 0.98) {
      _adapter.controller.scrollToBottom();
    }
  }

  void _onTerminalChanged() {
    if (!mounted) return;
    // 终端被释放、显示权被别的视图拿走：重建，把 flterm 视图卸下。
    if (_showingEngine && !_lease.isActive) return _rebuildSoon();
    if (!_lease.isActive) return;
    if (widget.options.showMinimap) {
      _scheduleMinimapSample();
    }
    final selection = _adapter.controller.hasSelection;
    if (selection != _hasSelection) {
      // 只在选区「有变没」时忘掉链接：长按开始时报链接，选区要等松手或拖动才出现。
      if (_hasSelection && !selection) _longPressLink = null;
      _hasSelection = selection;
      _refreshSelectionUrlSoon();
      _rebuildSoon();
    }
  }

  void _onLongPress(ActivatedLink? link) {
    if (!mounted || !_lease.isActive) return;
    _longPressLink = link;
    _rebuildSoon();
  }

  /// 手指抬起时 App 先收到，flterm 的手势识别器后收到、那时才定下选区：等这一帧画完再算。
  void _refreshSelectionUrlSoon() {
    if (_selectionUrlScheduled) return;
    _selectionUrlScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _selectionUrlScheduled = false;
      if (!mounted || !_lease.isActive || _adapter.isDisposed) return;
      final url = _adapter.controller.hasSelection
          ? webLinkIn(_adapter.controller.selectedText())
          : null;
      if (url != _selectionUrl) setState(() => _selectionUrl = url);
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  /// 选字菜单里「打开链接」打开的是什么：长按落在链接上就是那个链接（整段都算，拖出链接以外也算）；
  /// 否则选中的字整段是一个网址时就是它。都不是返回 null，不给这个按钮。
  ({String shown, String address})? _selectionLink() {
    if (!_hasSelection) return null;
    if (_longPressLink case final link?) {
      return (
        shown: link.text,
        // OSC 8 的地址解析不了时为空，确认框里会说看不懂、不给打开；不拿屏幕上的文字顶替地址。
        address:
            link.type == LinkType.osc8 ? link.uri?.toString() ?? '' : link.text,
      );
    }
    final url = _selectionUrl;
    return url == null ? null : (shown: url, address: url);
  }

  /// 通知可能在构建阶段到达（新视图在 initState 里拿走显示权），这时不能 setState，等这一帧画完。
  void _rebuildSoon() {
    if (_rebuildScheduled) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _rebuildScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _rebuildScheduled = false;
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    _showingEngine = false;
    if (!_lease.isActive) {
      // 终端已被别的视图接走或已释放：不再碰它，等自己被销毁。
      return const SizedBox.expand();
    }
    if (_adapter.engineViewHeldByOther(this)) {
      // 上一个视图的 flterm 视图还没卸下，这一帧先空着。
      _rebuildSoon();
      return const SizedBox.expand();
    }
    _showingEngine = true;
    final options = widget.options;
    final interactive = options.interactive;
    final theme = terminalColorsFor(Theme.of(context).colorScheme).copyWith(
      fontSize: options.fontSize,
      backgroundOpacity: options.transparentBackground ? 0 : 1,
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        // 画中画小窗只看不操作：不抢焦点、不接手势。结构保持不变，进出画中画不重新挂 flterm 视图。
        IgnorePointer(
          ignoring: !interactive,
          child: ExcludeFocus(
            excluding: !interactive,
            child: _EngineViewMount(
              key: ObjectKey(_adapter),
              adapter: _adapter,
              owner: this,
              child: Listener(
                onPointerUp: (_) => _refreshSelectionUrlSoon(),
                child: _engineView(theme, options),
              ),
            ),
          ),
        ),
        if (interactive && options.showMinimap)
          Positioned(
            top: _hasSelection ? 58 : 6,
            right: 2,
            bottom: 6,
            child: TerminalMinimap(
              snapshot: _buildMinimapSnapshot(),
              onJumpToFraction: _jumpMinimapToFraction,
            ),
          ),
        // 只在有选区时浮出来。以前全屏程序（vim、tmux、less）里一直挂着「复制」（点了弹整屏快照），
        // 盖住右上角几个字（tmux 状态栏、vim 的行尾）；R25 把快照挪到标签条和「更多」里的「复制屏幕文字」。
        if (interactive && _hasSelection)
          Positioned(
            top: 10,
            right: 10,
            child: _selectionMenu(),
          ),
      ],
    );
  }

  Widget _engineView(TerminalTheme theme, TerminalViewOptions options) {
    final interactive = options.interactive;
    final controller = _adapter.controller;
    // Ctrl+Shift+A / Ctrl+Shift+K / Ctrl+Shift+C（见 terminalKeyShortcuts）。flterm 的清屏会给服务器发一个 Ctrl+L
    // 让 shell 重画提示符（上游 Ctrl+K 就是这样），全屏程序里什么都不做。
    return Actions(
      actions: {
        TerminalCopyIntent: CallbackAction<TerminalCopyIntent>(
          onInvoke: (_) {
            unawaited(_copySelection());
            return null;
          },
        ),
        TerminalSelectAllIntent: CallbackAction<TerminalSelectAllIntent>(
          onInvoke: (_) {
            if (_lease.isActive) controller.selectAll();
            return null;
          },
        ),
        TerminalClearScrollbackIntent:
            CallbackAction<TerminalClearScrollbackIntent>(
          onInvoke: (_) {
            if (_lease.isActive) controller.clear();
            return null;
          },
        ),
      },
      child: RepaintBoundary(
        child: _terminalView(controller, theme, options, interactive),
      ),
    );
  }

  Widget _terminalView(
    TerminalController controller,
    TerminalTheme theme,
    TerminalViewOptions options,
    bool interactive,
  ) {
    return TerminalView(
      controller: controller,
      theme: theme,
      focusNode: _focusNode,
      scrollController: _scrollController,
      autofocus: interactive,
      // 用按键面板、大输入框时点终端不叫系统键盘（R25）：面板占着键盘的位置。
      showKeyboard: interactive && options.softKeyboard,
      // 设置里的「安全键盘」：输入法按可见密码框处理，不联想、不学习。
      secureTextInput: options.secureKeyboard,
      // 远端开着鼠标报告（tmux mouse on、htop）时，手指只有滑动发成滚轮；点按照样叫键盘，
      // 长按照样在本地选字，都不发鼠标点击（TER07，和原版 xterm2 一样）。
      gestureSettings: const TerminalGestureSettings(touchMouseClicks: false),
      // 粘贴换成 App 的（先预览），盖掉 flterm 在 Android 上直接粘贴的 Ctrl+V；
      // Ctrl+K、Ctrl+A、Ctrl+C 发给服务器，清屏、全选、复制挪到 Ctrl+Shift+K/A/C（10-07）。
      shortcuts: terminalKeyShortcuts,
      // 链接（R19）：远端用 OSC 8 标的链接，和文字里的 http/https 网址。不认文件路径
      // （flterm 的 LinkType.text 会认）：远端的路径在手机上打不开。
      // 不给 onActivate：点一下终端只叫键盘，点在链接上也一样（所有者 10-07 定）。
      // 长按落在链接上由 onLongPress 报出来，选字菜单里多一项「打开链接」，点了仍只弹确认框（SEC08、TER08）。
      linkSettings: LinkSettings(
        types: const {LinkType.osc8, LinkType.custom},
        rules: _webLinkRules,
        onLongPress: _onLongPress,
      ),
    );
  }

  Widget _selectionMenu() {
    final link = _selectionLink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (link != null) ...[
          ShunButton(
            key: const ValueKey('open-terminal-link'),
            kind: ShunButtonKind.tonal,
            onPressed: () => unawaited(showTerminalLinkSheet(
              context,
              shownText: link.shown,
              address: link.address,
            )),
            icon: Icons.open_in_new,
            label: '打开链接',
          ),
          const SizedBox(width: 8),
        ],
        ShunButton(
          key: const ValueKey('copy-terminal-selection'),
          kind: ShunButtonKind.tonal,
          onPressed: _copySelection,
          icon: Icons.copy_outlined,
          label: '复制',
        ),
      ],
    );
  }

  Future<void> _copySelection() async {
    final controller = _adapter.controller;
    if (!_lease.isActive || !controller.hasSelection) return;
    final text = controller.selectedText();
    controller.clearSelection();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: LText('已复制终端文本'),
        duration: Duration(seconds: 1),
      ),
    );
  }
}

final _webLinkRules = [
  LinkRule.regex(id: 'web', pattern: terminalWebLinkPattern),
];

/// 在适配器那里登记「有 flterm 视图挂着」，和 flterm 自己的挂、卸时机一致：
/// flterm 视图在 deactivate 时解绑控制器，这里也在 deactivate 时注销。
class _EngineViewMount extends StatefulWidget {
  const _EngineViewMount({
    super.key,
    required this.adapter,
    required this.owner,
    required this.child,
  });

  final GhosttyTerminalAdapter adapter;

  /// 挂着它的 Ghostty 视图。同一个视图重建时认得出是自己挂的，不会自己给自己让路。
  final Object owner;
  final Widget child;

  @override
  State<_EngineViewMount> createState() => _EngineViewMountState();
}

class _EngineViewMountState extends State<_EngineViewMount> {
  @override
  void initState() {
    super.initState();
    widget.adapter.retainEngineView(widget.owner);
  }

  @override
  void activate() {
    super.activate();
    widget.adapter.retainEngineView(widget.owner);
  }

  @override
  void deactivate() {
    widget.adapter.releaseEngineView(widget.owner);
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
