import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:prism_ui/prism_ui.dart' as prism;
import 'package:shun/presentation/localization/localized_widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/connection/connection_announcements.dart';
import '../../application/connection/connection_diagnosis.dart';
import '../../application/app/fork_features.dart';
import '../../application/connection/session_controller.dart';
import '../../application/app/home_navigation.dart';
import '../../application/app/settings_controller.dart';
import '../../application/terminal/terminal_compose.dart';
import '../../application/terminal/terminal_engine.dart';
import '../../application/app/app_lock.dart';
import '../../application/vault/vault_controller.dart';
import '../../domain/vault/credential_identity.dart';
import '../../domain/vault/host_identity.dart';
import '../../domain/terminal/terminal_paste.dart';
import '../../domain/models/host.dart';
import '../../domain/models/settings.dart';
import '../../domain/plugins/mosh_install_hint.dart';
import '../../domain/connection/route_description.dart';
import '../../domain/vault/vault_secrets.dart';
import '../../infrastructure/platform/device_auth.dart';
import '../../infrastructure/ai/ai_service.dart';
import '../ui/components.dart';
import '../ui/prism_theme.dart';
import '../ai/ai_panel.dart';
import '../ai/ai_cli_tools_sheet.dart';
import '../ai/ai_providers_page.dart';
import '../../infrastructure/ssh/ssh_service.dart';
import '../../infrastructure/ssh/terminal_picture_in_picture_service.dart';
import '../../infrastructure/tailscale/tailscale_app.dart';
import '../../infrastructure/terminal/terminal_session_adapter.dart';
import '../../infrastructure/terminal/terminal_text.dart';
import '../../infrastructure/storage/vault_repository.dart';
import '../vault/connect_host.dart';
import '../ui/empty_state.dart';
import '../ui/custom_background.dart';
import '../ai/ai_chat_sheet.dart';
import '../vault/connection_prompts.dart';
import 'connection_transport_sheet.dart';
import '../vault/host_address_line.dart';
import '../vault/host_system_icon.dart';
import '../vault/host_type_icon.dart';
import '../sftp/port_forward_sheet.dart';
import '../vault/route_legs_view.dart';
import 'terminal_input_panel.dart';
import 'terminal_key_button.dart';
import 'terminal_paste_sheet.dart';
import 'session_tab_actions.dart';
import 'terminal_special_keys.dart';
import 'tmux_quick_bar.dart';
import 'two_finger_swipe.dart';
import '../server/server_panel_sheet.dart';
import '../tailscale/tailscale_check_card.dart';
import '../web/host_services_sheet.dart';
import 'terminal_view.dart';
import '../settings/app_log_screen.dart';

part 'terminal_screen_input.dart';
part 'terminal_screen_pane.dart';

final terminalFullscreenProvider = StateProvider<bool>((ref) => false);
final terminalPictureInPictureProvider = StateProvider<bool>((ref) => false);

class TerminalScreen extends ConsumerStatefulWidget {
  const TerminalScreen({super.key});

  @override
  ConsumerState<TerminalScreen> createState() => _TerminalScreenState();
}

/// 终端页的高度（键盘弹出后剩下的）低于这个就把快捷键栏收成一行（TER05、TER06）。
/// 竖屏弹着键盘的普通手机（914dp 高、键盘 336dp）剩 550dp，不收；横屏 411dp 高，收。
const _compactTerminalHeight = 480.0;

/// 低于这个连标签条也收起来，只留终端和一行快捷键：横屏弹键盘时只剩 120dp 左右，
/// 标签条 52dp 加两行快捷键会把终端挤成 0 行，远端还停在旧尺寸（R17 发现的问题 1）。
const _tightTerminalHeight = 260.0;

/// 以工具按钮占位后的真实宽度为准。给状态图标、两侧间距和关闭按钮的点击区留位，
/// 不把 × 裁在可滚区域外；读屏仍念全名。
Widget _tabLabel(String text, double stripWidth) => ConstrainedBox(
      constraints:
          BoxConstraints(maxWidth: (stripWidth - 104).clamp(16.0, 140.0)),
      child: LText(text, maxLines: 1, overflow: TextOverflow.ellipsis),
    );

/// 连着、断开的小圆点和叹号。状态色只落在图标上，标签和横幅的底不染色。
Color _linkColor(bool connected) => ShunStatusColors.link(connected: connected);

/// 标签条上的一个标签：没有描边的 Prism 超椭圆，底是卡片那一层，当前标签的底和字带主色；
/// 看着 38dp，切标签和 × 关闭的点按范围都不小于 48dp（UX02）。
class TerminalTabChip extends StatelessWidget {
  const TerminalTabChip({
    super.key,
    required this.selected,
    required this.fillColor,
    required this.labelStyle,
    required this.deleteIconColor,
    required this.avatar,
    required this.label,
    required this.onPressed,
    required this.closeTooltip,
    required this.onDeleted,
    this.shape = prism.AppShape.md,
    this.side = BorderSide.none,
  });

  final bool selected;
  final Color fillColor;
  final TextStyle labelStyle;
  final Color deleteIconColor;
  final Widget avatar;
  final Widget label;
  final VoidCallback onPressed;
  final String closeTooltip;
  final VoidCallback? onDeleted;
  final OutlinedBorder shape;
  final BorderSide side;

  @override
  Widget build(BuildContext context) {
    final hasClose = onDeleted != null;
    return Stack(
      alignment: Alignment.centerLeft,
      children: [
        Positioned(
          left: 0,
          right: hasClose ? 6 : 0,
          top: 5,
          bottom: 5,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: fillColor,
                shape: shape.copyWith(side: side),
              ),
            ),
          ),
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            MergeSemantics(
              child: Semantics(
                button: true,
                selected: selected,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onPressed,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: kMinInteractiveDimension,
                      minHeight: kMinInteractiveDimension,
                    ),
                    child: Padding(
                      padding: EdgeInsets.only(
                        left: 10,
                        right: hasClose ? 2 : 12,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          avatar,
                          const SizedBox(width: 6),
                          DefaultTextStyle.merge(
                            style: labelStyle,
                            child: label,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (hasClose)
              SizedBox(
                width: kMinInteractiveDimension,
                height: kMinInteractiveDimension,
                child: IconButton(
                  padding: const EdgeInsets.only(right: 6),
                  tooltip: closeTooltip,
                  onPressed: onDeleted,
                  icon: Icon(
                    Icons.close,
                    size: 17,
                    color: deleteIconColor,
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

Widget _tabChip(
  BuildContext context, {
  required double stripWidth,
  required bool selected,
  required Widget avatar,
  required String label,
  required VoidCallback onPressed,
  required String closeTooltip,
  required VoidCallback? onDeleted,
}) {
  final colors = prism.Theme.of(context).colorScheme;
  final card = prism.SurfaceContext(context).raisedSurfaceLevel.colorOf(colors);
  final tint = selected ? colors.primary : colors.onSurfaceVariant;
  return TerminalTabChip(
    selected: selected,
    // 不透明：自定义背景铺到终端页时标签名仍读得清。
    fillColor: selected
        ? Color.alphaBlend(colors.primary.withValues(alpha: .16), card)
        : card,
    labelStyle: prism.AppTextStyle.subheadline
        .of(context, emphasized: selected)
        .copyWith(color: tint),
    deleteIconColor: tint,
    avatar: avatar,
    label: _tabLabel(label, stripWidth),
    onPressed: onPressed,
    closeTooltip: closeTooltip,
    onDeleted: onDeleted,
  );
}

class _TerminalScreenState extends ConsumerState<TerminalScreen>
    with _TerminalInputHost {
  var _split = false;

  /// 分屏时用户点过、正拿着焦点的那一格。快捷键栏的键和修饰键发给它，不是固定发给当前标签；
  /// 不然在第二格打字、在快捷键栏按 Ctrl，Ctrl 会挂到第一格上（TER05「不将输入送往错误标签」）。
  String? _inputSessionId;
  StreamSubscription<bool>? _pictureInPictureSubscription;

  /// 上次念完时各标签的连接状态，用来看出「刚断了」「刚连上」（见 [tabLinkStates]）。
  late Map<String, TabLinkState> _linkStates;

  @override
  void initState() {
    super.initState();
    _linkStates = tabLinkStates(ref.read(sessionControllerProvider));
    initInputHost();
    _pictureInPictureSubscription =
        TerminalPictureInPictureService.stateChanges.listen((active) {
      if (!mounted) return;
      ref.read(terminalPictureInPictureProvider.notifier).state = active;
    });
  }

  @override
  void dispose() {
    _pictureInPictureSubscription?.cancel();
    disposeInputHost();
    _tabStrip.dispose();
    super.dispose();
  }

  final _tabStrip = ScrollController();
  String? _followedTab;
  var _tabStripShown = false;

  /// 当前标签和它在标签条里的 context。不用 GlobalKey：拖动标签时列表会把同一项再建一遍当拖影，
  /// GlobalKey 就重复了。
  (String, BuildContext)? _activeTab;

  Widget _tabAnchor(String id, bool active, Widget chip) => Builder(
        builder: (context) {
          if (active) _activeTab = (id, context);
          return chip;
        },
      );

  /// 当前标签换了就把它滚出来：从会话总览、主机列表切过来时，它可能在标签条外面，看着像没切过去。
  /// [stripRebuilt]：全屏、画中画、横屏弹键盘回来时标签条是新建的，偏移归零，标签没换也要滚。
  void _followActiveTab(SessionState state, {bool stripRebuilt = false}) {
    final pending = state.pendingConnections
        .indexWhere((value) => value.id == state.activePendingId);
    final index =
        pending >= 0 ? state.sessions.length + pending : state.activeIndex;
    final id = pending >= 0
        ? state.activePendingId
        : state.sessions.elementAtOrNull(index)?.id;
    if (id == null || (id == _followedTab && !stripRebuilt)) return;
    _followedTab = id;
    _revealTab(id, index, state.tabCount);
  }

  void _revealTab(String id, int index, int count, {int tries = 3}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || id != _followedTab || !_tabStrip.hasClients) return;
      if (_activeTab case (final built, final context)
          when built == id && context.mounted) {
        unawaited(Scrollable.ensureVisible(
          context,
          alignment: .5,
          duration: const Duration(milliseconds: 200),
        ));
        return;
      }
      final position = _tabStrip.position;
      if (tries == 0 || !position.hasContentDimensions) return;
      // 列表是懒加载的，条外面的标签还没建：先按位置估着滚过去，等它建出来再对齐。
      position
          .jumpTo(position.maxScrollExtent * index / math.max(count - 1, 1));
      WidgetsBinding.instance.ensureVisualUpdate();
      _revealTab(id, index, count, tries: tries - 1);
    });
  }

  /// 现在打字发往的那一格。build 时记下来：键盘收起不走 build 的流程。
  ActiveTerminalSession? _currentInput;

  /// 输入换了一格：上一格快捷键栏挂着的修饰键清掉，免得回去时第一个字成了控制键（TER04）。
  /// 切标签也走这里：新标签的终端一挂上就自动拿焦点。
  void _focusPane(String sessionId) {
    if (_inputSessionId == sessionId) return;
    _sessionById(_inputSessionId)?.terminal.input.clearModifiers();
    setState(() => _inputSessionId = sessionId);
  }

  @override
  void _clearInputModifiers() => _currentInput?.terminal.input.clearModifiers();

  /// 硬件键盘在某一格里按了粘贴快捷键：发给那一格，走和快捷键栏一样的预览（R19）。
  void _pasteInto(ActiveTerminalSession session) =>
      unawaited(pasteClipboardInto(context, ref, session));

  ActiveTerminalSession? _sessionById(String? id) => id == null
      ? null
      : ref
          .read(sessionControllerProvider)
          .sessions
          .where((session) => session.id == id)
          .firstOrNull;

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(sessionControllerProvider);
    final settings = ref.watch(settingsControllerProvider);
    final snippets =
        ref.watch(vaultControllerProvider).data?.snippets ?? const [];
    final selectedPending = state.selectedPending;
    final visibleSession = selectedPending == null ? state.active : null;
    final fullscreen = ref.watch(terminalFullscreenProvider);
    final pictureInPicture = ref.watch(terminalPictureInPictureProvider);
    final customBackground = hasCustomBackground(settings);
    if ((fullscreen || pictureInPicture) && visibleSession == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (ref.read(terminalFullscreenProvider)) {
          ref.read(terminalFullscreenProvider.notifier).state = false;
        }
        if (ref.read(terminalPictureInPictureProvider)) {
          ref.read(terminalPictureInPictureProvider.notifier).state = false;
          unawaited(TerminalPictureInPictureService.stop());
        }
      });
    }
    final tabHosts = [
      ...state.sessions.map((value) => value.host),
      ...state.pendingConnections.map((value) => value.host),
    ];
    final splitShown =
        _split && !pictureInPicture && state.sessions.length >= 2;
    final paneIds = visibleSession == null
        ? const <String>{}
        : {
            visibleSession.id,
            if (splitShown)
              state
                  .sessions[(state.activeIndex + 1) % state.sessions.length].id,
          };
    final inputSession = visibleSession == null
        ? null
        : state.sessions
                .where(
                  (session) =>
                      session.id == _inputSessionId &&
                      paneIds.contains(session.id),
                )
                .firstOrNull ??
            visibleSession;
    _currentInput = inputSession;
    // 关掉的标签留下的大输入框草稿挪到一边，不跟着标签丢（R25）。
    ref.listen(sessionControllerProvider, (_, next) {
      _drafts.forgetClosedTabs(next.sessions.map((session) => session.id));
      _announceConnectionChanges(next);
      _followActiveTab(next);
    });
    _visibleTerminals = [
      for (final session in state.sessions)
        if (paneIds.contains(session.id)) session.terminal,
    ];
    final mode = _inputModeOf(settings);
    final panelVisible = mode != terminalInputSystem &&
        _panelOpen &&
        inputSession != null &&
        !pictureInPicture;
    final terminalTab = ref.watch(homeTabProvider) == 1;
    return PopScope(
      // 面板开着时返回键先把面板收起来，和收系统键盘一样（只在终端这一页上管）。
      canPop: !(panelVisible && terminalTab),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && panelVisible && terminalTab) _hideInput();
      },
      child: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final layout = _measureInput(
              context,
              constraints,
              panelVisible: panelVisible,
              fullscreen: fullscreen,
            );
            return TerminalKeyFeel(
              // 横屏弹键盘时终端本来只剩一百多 dp，键再高就没地方了。
              height: layout.tight
                  ? defaultTerminalKeyHeight
                  : settings.terminalKeyHeight,
              haptics: settings.terminalKeyHaptics,
              repeatInterval:
                  Duration(milliseconds: settings.terminalKeyRepeatMs),
              child: _buildPage(
                context,
                state: state,
                settings: settings,
                snippets: snippets,
                selectedPending: selectedPending,
                visibleSession: visibleSession,
                inputSession: inputSession,
                splitShown: splitShown,
                fullscreen: fullscreen,
                pictureInPicture: pictureInPicture,
                customBackground: customBackground,
                tabHosts: tabHosts,
                inputMode: mode,
                panelVisible: panelVisible,
                layout: layout,
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildPage(
    BuildContext context, {
    required SessionState state,
    required AppSettings settings,
    required List<CommandSnippet> snippets,
    required PendingTerminalConnection? selectedPending,
    required ActiveTerminalSession? visibleSession,
    required ActiveTerminalSession? inputSession,
    required bool splitShown,
    required bool fullscreen,
    required bool pictureInPicture,
    required bool customBackground,
    required List<HostProfile> tabHosts,
    required String inputMode,
    required bool panelVisible,
    required _InputLayout layout,
  }) {
    final tight = layout.tight;
    final tabStripShown = !fullscreen && !pictureInPicture && !tight;
    if (tabStripShown && !_tabStripShown) {
      _followActiveTab(state, stripRebuilt: true);
    }
    _tabStripShown = tabStripShown;
    final keysHost = inputSession == null ? null : _vaultHostOf(inputSession);
    // 用按键面板、大输入框时点终端不叫系统键盘；从面板换回系统键盘那一下让输入那一格叫出键盘。
    final softKeyboard = inputMode == terminalInputSystem;
    int keyboardRequestFor(ActiveTerminalSession session) =>
        _keyboardRequest?.sessionId == session.id
            ? _keyboardRequest!.serial
            : 0;
    return Stack(
      children: [
        Positioned.fill(
          child: Column(
            children: [
              if (tabStripShown && state.tabCount == 0)
                // 没有标签时和别的根页面一样是一条页头；这时没有终端，换高度不牵动远端窗口尺寸。
                SizedBox(
                  key: const ValueKey('terminal-tab-strip'),
                  height: ShunPageHeader.height,
                  child: ShunPageHeader(title: localized('终端')),
                )
              else if (tabStripShown)
                SizedBox(
                  key: const ValueKey('terminal-tab-strip'),
                  height: 52,
                  child: Row(
                    children: [
                      Badge.count(
                          count: state.tabCount,
                          offset: const Offset(-4, 2),
                          child: ShunBarButton(
                            key: const ValueKey('terminal-overview'),
                            icon: Icons.layers_outlined,
                            tooltip: localized('会话总览'),
                            onPressed: () => ref
                                .read(sessionOverviewRequestProvider.notifier)
                                .state++,
                          )),
                      Expanded(
                        child: LayoutBuilder(
                            builder: (context, strip) =>
                                ReorderableListView.builder(
                                  scrollController: _tabStrip,
                                  scrollDirection: Axis.horizontal,
                                  // 标签 × 的 48dp 点击区比标签本体往右多伸出几 dp。最后一个标签贴着右边时，
                                  // 那几 dp 被这里的可视区域裁掉，真机上只剩 43dp（UX02）。末尾留出来。
                                  padding:
                                      const EdgeInsets.only(left: 14, right: 8),
                                  buildDefaultDragHandles: false,
                                  itemCount: state.tabCount,
                                  onReorderItem: ref
                                      .read(sessionControllerProvider.notifier)
                                      .reorderSessionTab,
                                  itemBuilder: (context, index) {
                                    final host = tabHosts[index];
                                    final occurrence = tabHosts
                                        .take(index + 1)
                                        .where((value) => value.id == host.id)
                                        .length;
                                    final duplicateCount = tabHosts
                                        .where((value) => value.id == host.id)
                                        .length;
                                    if (index >= state.sessions.length) {
                                      final pending = state.pendingConnections[
                                          index - state.sessions.length];
                                      final failed = pending.phase ==
                                          PendingConnectionPhase.failed;
                                      final selected =
                                          state.activePendingId == pending.id;
                                      return Padding(
                                        key: ValueKey(
                                          'pending-terminal-tab-${pending.id}',
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 2,
                                          horizontal: 2,
                                        ),
                                        child: _tabAnchor(
                                          pending.id,
                                          selected,
                                          _tabChip(
                                            context,
                                            stripWidth: strip.maxWidth,
                                            selected: selected,
                                            avatar: failed
                                                ? Icon(
                                                    Icons.error_outline,
                                                    size: 17,
                                                    color:
                                                        prism.Theme.of(context)
                                                            .colorScheme
                                                            .error,
                                                  )
                                                : const SizedBox.square(
                                                    dimension: 14,
                                                    child:
                                                        CircularProgressIndicator(
                                                      strokeWidth: 2,
                                                    ),
                                                  ),
                                            label: duplicateCount > 1
                                                ? '${host.label} #$occurrence'
                                                : host.label,
                                            onPressed: () => ref
                                                .read(
                                                  sessionControllerProvider
                                                      .notifier,
                                                )
                                                .activate(index),
                                            // 默认读「删除」，读屏用户会以为要删主机（UX02 真机上查出来的）。
                                            closeTooltip: localized(
                                              '关闭标签“${host.label}”',
                                            ),
                                            onDeleted: failed
                                                ? () => ref
                                                    .read(
                                                      sessionControllerProvider
                                                          .notifier,
                                                    )
                                                    .dismissPending(pending.id)
                                                : null,
                                          ),
                                        ),
                                      );
                                    }
                                    final session = state.sessions[index];
                                    final selected =
                                        state.activePendingId == null &&
                                            state.activeIndex == index;
                                    return ReorderableDelayedDragStartListener(
                                      key: ValueKey(
                                          'terminal-tab-${session.id}'),
                                      index: index,
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 2,
                                          horizontal: 2,
                                        ),
                                        child: _tabAnchor(
                                          session.id,
                                          selected,
                                          _tabChip(
                                            context,
                                            stripWidth: strip.maxWidth,
                                            selected: selected,
                                            // 读屏也要知道断没断：绿点、橙色叹号只靠眼睛看（UX02）。
                                            avatar: Icon(
                                              session.connected
                                                  ? Icons.circle
                                                  : Icons.error_outline,
                                              size: session.connected ? 10 : 16,
                                              color:
                                                  _linkColor(session.connected),
                                              semanticLabel: session.connected
                                                  ? null
                                                  : localized('已断开'),
                                            ),
                                            // 默认引擎不标；用设置里选的实验引擎开的标签标出来，
                                            // 改了设置以后哪个标签用的是哪个引擎一眼能看出来。
                                            // 插件主机的标签标出插件名（X12）：一眼看出这个标签由哪个插件承载。
                                            label:
                                                '${duplicateCount > 1 ? '${session.host.label} #$occurrence' : session.host.label}'
                                                '${session.host.protocol == HostProtocol.plugin && session.plugin != null ? ' · ${session.plugin!.protocol}' : ''}'
                                                '${session.terminal.engine == terminalEngineName ? '' : ' · ${session.terminal.engine}'}',
                                            onPressed: () => ref
                                                .read(
                                                  sessionControllerProvider
                                                      .notifier,
                                                )
                                                .activate(index),
                                            closeTooltip: localized(
                                              '关闭标签“${session.host.label}”',
                                            ),
                                            onDeleted: () =>
                                                _confirmClose(index, session),
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                )),
                      ),
                      ShunBarButton(
                          key: const ValueKey('terminal-new-tab'),
                          icon: Icons.add,
                          tooltip: localized('新建会话'),
                          onPressed: () => _newTab(visibleSession)),
                      if (visibleSession != null)
                        TransportBadge(session: visibleSession),
                      if (inputSession != null)
                        IconButton(
                          key: const ValueKey(
                            'terminal-performance-monitor',
                          ),
                          tooltip: localized('服务器面板 · 概览 · tmux · Docker · 服务'),
                          style: ShunBarButton.styleOf(context),
                          onPressed: _performanceMonitorFor(inputSession),
                          icon: const Icon(Icons.dashboard_customize_outlined),
                        ),
                      const SizedBox(width: 4),
                    ],
                  ),
                ),
              if (pictureInPicture && visibleSession != null)
                _TerminalPictureInPictureHeader(session: visibleSession),
              // 带 key：上面的标签条、下面的快捷键栏和面板会随布局出现、消失，同一帧里头尾都变时，
              // 不带 key 的子组件会被当成新的重建，终端视图重新挂上、自己拿焦点，把刚收起的键盘又叫出来
              //（模拟器横屏收键盘时撞上）。
              Expanded(
                key: const ValueKey('terminal-area'),
                // 会话总览的手势（所有者 11-01）。屏幕其余地方归首页外壳那一层，这里单独抢先，
                // 不然手指快时终端先滚起来。别的底栏页看不到这里。
                child: TwoFingerSwipeUp(
                  eager: true,
                  enabled: () => !ref.read(terminalPictureInPictureProvider),
                  child: selectedPending != null
                      ? _ConnectionStatusPane(
                          pending: selectedPending,
                          onEditHost: switch (
                              _savedHostOf(selectedPending.host)) {
                            null => null,
                            final saved => () =>
                                unawaited(editSavedHost(context, ref, saved)),
                          },
                          onReturn: state.sessions.isEmpty
                              ? null
                              : () => ref
                                  .read(sessionControllerProvider.notifier)
                                  .activate(state.activeIndex),
                          onClose: selectedPending.phase ==
                                  PendingConnectionPhase.failed
                              ? () => ref
                                  .read(sessionControllerProvider.notifier)
                                  .dismissPending(selectedPending.id)
                              : null,
                          onRetry: selectedPending.phase ==
                                      PendingConnectionPhase.failed &&
                                  selectedPending.retryable
                              ? () => unawaited(_retry(selectedPending))
                              : null,
                          onCancel: selectedPending.phase ==
                                  PendingConnectionPhase.connecting
                              ? () => ref
                                  .read(sessionControllerProvider.notifier)
                                  .cancelPendingConnection(selectedPending.id)
                              : null,
                        )
                      : state.sessions.isEmpty
                          ? _emptyTerminal()
                          : LayoutBuilder(
                              builder: (context, constraints) {
                                if (pictureInPicture ||
                                    !_split ||
                                    state.sessions.length < 2) {
                                  return _TerminalPane(
                                    key: ValueKey(state.active!.id),
                                    session: state.active!,
                                    fontSize: settings.terminalFontSize,
                                    secureKeyboard:
                                        settings.terminalSecureKeyboard,
                                    fullscreenSwipe:
                                        settings.terminalFullscreenSwipe,
                                    showMinimap: settings.terminalShowMinimap,
                                    softKeyboard: softKeyboard,
                                    keyboardRequest:
                                        keyboardRequestFor(state.active!),
                                    pictureInPicture: pictureInPicture,
                                    transparentBackground:
                                        customBackground && !pictureInPicture,
                                    onFocused: _focusPane,
                                    onPaste: _pasteInto,
                                    onTap: _onTerminalTap,
                                    banner: pictureInPicture
                                        ? null
                                        : _connectionBanner(
                                            state.active!, state),
                                  );
                                }
                                final secondIndex = (state.activeIndex + 1) %
                                    state.sessions.length;
                                final children = [
                                  Expanded(
                                    child: _TerminalPane(
                                      key: ValueKey(state.active!.id),
                                      session: state.active!,
                                      fontSize: settings.terminalFontSize,
                                      secureKeyboard:
                                          settings.terminalSecureKeyboard,
                                      fullscreenSwipe:
                                          settings.terminalFullscreenSwipe,
                                      showMinimap: settings.terminalShowMinimap,
                                      softKeyboard: softKeyboard,
                                      keyboardRequest:
                                          keyboardRequestFor(state.active!),
                                      pictureInPicture: false,
                                      transparentBackground: customBackground,
                                      onFocused: _focusPane,
                                      onPaste: _pasteInto,
                                      onTap: _onTerminalTap,
                                      inputTarget:
                                          inputSession?.id == state.active!.id,
                                      banner: _connectionBanner(
                                          state.active!, state),
                                    ),
                                  ),
                                  const Divider(height: 1, thickness: 1),
                                  Expanded(
                                    child: _TerminalPane(
                                      key: ValueKey(
                                          state.sessions[secondIndex].id),
                                      session: state.sessions[secondIndex],
                                      fontSize: settings.terminalFontSize,
                                      secureKeyboard:
                                          settings.terminalSecureKeyboard,
                                      fullscreenSwipe:
                                          settings.terminalFullscreenSwipe,
                                      showMinimap: settings.terminalShowMinimap,
                                      softKeyboard: softKeyboard,
                                      keyboardRequest: keyboardRequestFor(
                                          state.sessions[secondIndex]),
                                      pictureInPicture: false,
                                      transparentBackground: customBackground,
                                      onFocused: _focusPane,
                                      onPaste: _pasteInto,
                                      onTap: _onTerminalTap,
                                      inputTarget: inputSession?.id ==
                                          state.sessions[secondIndex].id,
                                      banner: _connectionBanner(
                                          state.sessions[secondIndex], state),
                                    ),
                                  ),
                                ];
                                return constraints.maxWidth >
                                        constraints.maxHeight
                                    ? Row(children: children)
                                    : Column(children: children);
                              },
                            ),
                ),
              ),
              if (visibleSession != null &&
                  inputSession != null &&
                  inputSession.tmux != null &&
                  !pictureInPicture &&
                  !layout.tight &&
                  !layout.hideQuickBar)
                TmuxQuickBar(
                  session: inputSession,
                  transparentBackground: customBackground,
                ),
              if (visibleSession != null &&
                  inputSession != null &&
                  !pictureInPicture &&
                  !layout.hideQuickBar)
                TerminalSpecialKeys(
                  key: const ValueKey('terminal-quick-keys'),
                  order: settings.terminalQuickKeys,
                  exactOrder: settings.terminalQuickKeysExact,
                  hostOrder: keysHost?.terminalKeys,
                  hostLabel: keysHost?.label,
                  onSaveHostOrder: keysHost == null
                      ? null
                      : (order) => _saveHostKeys(inputSession, order),
                  customKeys: settings.terminalCustomKeys,
                  inputController: inputSession.input,
                  onSend: (text, {bool enter = false}) => ref
                      .read(sessionControllerProvider.notifier)
                      .typeInto(inputSession.id, enter ? '$text\r' : text),
                  onKey: (key) => ref
                      .read(sessionControllerProvider.notifier)
                      .pressKey(inputSession.id, key),
                  onPaste: () => pasteClipboardInto(context, ref, inputSession),
                  onCompose: () =>
                      showTerminalPasteSheet(context, target: inputSession),
                  onSnippets: () => _chooseSnippet(inputSession, snippets),
                  onCopyScreen: () => _copyScreen(inputSession),
                  onPerformanceMonitor: _performanceMonitorFor(inputSession),
                  onSessionOverview: () =>
                      ref.read(sessionOverviewRequestProvider.notifier).state++,
                  onHostPassword: _hostPasswordFor(inputSession),
                  compact: layout.compact,
                  showQuickKeys: layout.showQuickKeys,
                  inputPanel: panelVisible,
                  onInputPanel: () => _toggleInputPanel(inputSession),
                  onHideKeyboard: _hideInput,
                  onAi: ref.watch(forkFeaturesProvider).ai
                      ? () => _openAi(inputSession)
                      : null,
                  // 断开的标签不给这个入口（按钮变灰）：它只借这一代连接，点开也做不了事（R24）。
                  // 对的是正在打字的那一格，和快捷键、粘贴、AI 工具一样：分屏时以前对的是上面那格，
                  // 在下面那格打完字点开会是另一台主机（里面能停服务）。
                  onPortForward: inputSession.isSsh && inputSession.connected
                      ? () => showShunSheet<void>(
                            context: context,
                            builder: (_) =>
                                PortForwardSheet(session: inputSession),
                          )
                      : null,
                  onServiceBookmarks:
                      inputSession.isSsh && inputSession.connected
                          ? () => showHostServicesSheet(
                                context,
                                host: inputSession.host,
                                session: inputSession,
                              )
                          : null,
                  onAiCli: inputSession.connected && inputSession.isSsh
                      ? () => showShunSheet<void>(
                            context: context,
                            expanded: true,
                            builder: (_) => AiCliToolsSheet(
                              host: inputSession.host,
                              session: inputSession,
                            ),
                          )
                      : null,
                  pictureInPicture: pictureInPicture,
                  onPictureInPicture: () =>
                      _togglePictureInPicture(visibleSession),
                  fullscreen: fullscreen,
                  onFullscreen: () => ref
                      .read(terminalFullscreenProvider.notifier)
                      .state = !fullscreen,
                  split: _split,
                  onSplit: state.sessions.length > 1
                      ? () => setState(() => _split = !_split)
                      : null,
                  transparentBackground: customBackground,
                ),
              if (panelVisible && inputSession != null)
                SizedBox(
                  key: const ValueKey('terminal-input-panel-area'),
                  height: layout.panelHeight,
                  child: ClipRect(
                    child: OverflowBox(
                      alignment: Alignment.topCenter,
                      minHeight: layout.panelLayoutHeight,
                      maxHeight: layout.panelLayoutHeight,
                      child: TerminalInputPanel(
                        session: inputSession,
                        mode: inputMode,
                        onModeChanged: _onPanelModeChanged,
                        keyActions: TerminalKeyActions(
                          input: inputSession.input,
                          onKey: (key) => ref
                              .read(sessionControllerProvider.notifier)
                              .pressKey(inputSession.id, key),
                          onText: (text) => ref
                              .read(sessionControllerProvider.notifier)
                              .typeInto(inputSession.id, text),
                          onPaste: () =>
                              pasteClipboardInto(context, ref, inputSession),
                        ),
                        customKeys: settings.terminalCustomKeys,
                        drafts: _drafts,
                        composeFocus: _composeFocus,
                        onSystemKeyboard: () =>
                            _useSystemKeyboard(inputSession),
                        onHide: _hideInput,
                        onCompose: () => showTerminalPasteSheet(context,
                            target: inputSession),
                        secureKeyboard: settings.terminalSecureKeyboard,
                        dense: layout.dense,
                        showHeader: layout.showPanelHeader,
                        transparentBackground: customBackground,
                      ),
                    ),
                  ),
                ),
              SizedBox(
                key: const ValueKey('terminal-input-reserve'),
                height: layout.reserve,
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 弹出整屏文字的快照、在里面选了复制。快照打开后不再变：tmux 状态栏的钟、vim 重画不会把选到一半的
  /// 字弄丢。分屏时复制正在打字的那一格，和粘贴进的是同一个。
  List<HostProfile> _recentHosts({String? except}) {
    final hosts =
        ref.read(vaultControllerProvider).data?.hosts ?? const <HostProfile>[];
    return hosts
        .where((h) =>
            !h.hidden &&
            h.protocol != HostProtocol.unknown &&
            h.id != except &&
            h.lastConnectedAt > 0)
        .toList()
      ..sort((a, b) => b.lastConnectedAt.compareTo(a.lastConnectedAt));
  }

  Widget _hostRow(HostProfile host, VoidCallback onTap) => ShunListRow(
        key: ValueKey('terminal-recent-${host.id}'),
        title: host.label,
        localizeTitle: false,
        leading: HostLeadingIcon(host: host, size: 32),
        details: HostAddressLine(host),
        onTap: onTap,
      );

  Widget _emptyTerminal() {
    final recent = _recentHosts().take(3);
    return Center(
        child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
                16, 0, 16, prism.BottomInsetScope.of(context)),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                EmptyState(
                    icon: Icons.terminal_outlined,
                    title: '没有活动会话',
                    action: ShunButton(
                      key: const ValueKey('terminal-choose-host'),
                      label: '选择主机连接',
                      onPressed: () =>
                          ref.read(homeTabProvider.notifier).state = 0,
                    )),
                if (recent.isNotEmpty)
                  ShunSection(title: '最近连接', children: [
                    for (final host in recent)
                      _hostRow(host, () => connectHostFromList(context, host)),
                  ]),
              ],
            )));
  }

  Future<void> _newTab(ActiveTerminalSession? active) async {
    final current = active == null ? null : _vaultHostOf(active);
    final recent = _recentHosts(except: current?.id).take(5);
    final host = await showShunSheet<HostProfile>(
      context: context,
      builder: (sheet) => Consumer(builder: (context, ref, _) {
        final via = active == null
            ? null
            : sshTabOnSameHost(ref.watch(sessionControllerProvider), active);
        return ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              ShunSection(title: '新建会话', children: [
                if (current != null && current.protocol != HostProtocol.unknown)
                  ShunListRow(
                      key: const ValueKey('terminal-duplicate'),
                      title: '当前主机再开一个标签',
                      subtitle: current.label,
                      leading: const Icon(Icons.add),
                      onTap: () => Navigator.pop(sheet, current)),
                if (via != null)
                  ShunListRow(
                    key: const ValueKey('terminal-new-tab-tmux'),
                    title: '选 tmux 会话…',
                    leading: const Icon(Icons.view_quilt_outlined),
                    onTap: () => openTmuxPickerFromSheet(sheet, via),
                  ),
                ShunListRow(
                    title: '选择主机连接',
                    leading: const Icon(Icons.dns_outlined),
                    onTap: () {
                      Navigator.pop(sheet);
                      ref.read(homeTabProvider.notifier).state = 0;
                    }),
              ]),
              if (recent.isNotEmpty)
                ShunSection(title: '最近连接', children: [
                  for (final host in recent)
                    _hostRow(host, () => Navigator.pop(sheet, host)),
                ]),
            ]);
      }),
    );
    if (mounted && host != null) await connectHostFromList(context, host);
  }

  Future<void> _chooseSnippet(
      ActiveTerminalSession target, List<CommandSnippet> snippets) async {
    final choice = await showShunSheet<(CommandSnippet, bool)>(
      context: context,
      builder: (sheet) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: ShunSection(title: '命令片段', children: [
          if (snippets.isEmpty)
            ShunListRow(
                title: '还没有命令片段',
                subtitle: '新建片段',
                leading: const Icon(Icons.add),
                onTap: () {
                  Navigator.pop(sheet);
                  ref.read(homeTabProvider.notifier).state = 3;
                }),
          for (final snippet in snippets)
            ShunSectionItem(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  Text(snippet.label),
                  const SizedBox(height: 6),
                  Text(PasteReview.of(snippet.command).text,
                      style: const TextStyle(fontFamily: 'monospace')),
                  const SizedBox(height: 8),
                  Wrap(spacing: 8, children: [
                    ShunButton(
                        key: ValueKey('terminal-fill-${snippet.id}'),
                        label: '填入不回车',
                        kind: ShunButtonKind.tonal,
                        onPressed: () =>
                            Navigator.pop(sheet, (snippet, false))),
                    ShunButton(
                        key: ValueKey('terminal-run-${snippet.id}'),
                        label: '发送并执行',
                        onPressed: () => Navigator.pop(sheet, (snippet, true))),
                  ]),
                ])),
        ]),
      ),
    );
    if (!mounted || choice == null) return;
    final (snippet, enter) = choice;
    if (!identical(_currentInput, target)) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: LText('目标终端已变化')));
      return;
    }
    await sendTerminalSnippet(context, ref, target, snippet.command,
        enter: enter);
  }

  Future<void> _copyScreen(ActiveTerminalSession session) =>
      showTerminalCopySheet(context, session.terminal.allText());

  Future<void> _togglePictureInPicture(
    ActiveTerminalSession session,
  ) async {
    if (ref.read(terminalPictureInPictureProvider)) {
      await TerminalPictureInPictureService.stop();
      return;
    }
    final supported = await TerminalPictureInPictureService.isSupported();
    if (!supported) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: LText('当前设备或系统版本不支持终端画中画')),
      );
      return;
    }
    ref.read(terminalPictureInPictureProvider.notifier).state = true;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final scheme = Theme.of(context).colorScheme;
    final entered = await TerminalPictureInPictureService.enter(
      title: session.host.label,
      text: terminalPictureInPictureText(session.terminal),
      connected: session.connected,
      backgroundColor: scheme.surface.toARGB32(),
      foregroundColor: scheme.onSurface.toARGB32(),
      accentColor: scheme.primary.toARGB32(),
    );
    if (entered || !mounted) return;
    ref.read(terminalPictureInPictureProvider.notifier).state = false;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: LText('画中画初始化失败，请稍后重试')),
    );
  }

  /// 断线、重新连上、自动恢复没成功时让读屏念出来（UX02，真机 TalkBack 上拔线一声不吐）。
  /// 终端页在首页的 IndexedStack 里一直挂着，用户停在保险库页也能听到。
  /// 几条放在一次里念：连着发的播报，TalkBack 只念最后一条。
  void _announceConnectionChanges(SessionState next) {
    final before = _linkStates;
    _linkStates = tabLinkStates(next);
    if (!(MediaQuery.maybeOf(context)?.accessibleNavigation ?? false)) return;
    final messages = connectionAnnouncements(before, next);
    if (messages.isEmpty) return;
    SemanticsService.sendAnnouncement(
      View.of(context),
      messages.map(localized).join(' '),
      Directionality.of(context),
    );
  }

  /// 这一格顶上要不要挂状态条、挂什么（R22）。连着而且没什么要提醒的就不挂。
  Widget? _connectionBanner(ActiveTerminalSession session, SessionState state) {
    if (session.closedByUser) return null;
    if (session.connected) {
      // 原地切换中（R42）：旧的一边还连着、照常能打字，新的一边核对过了才换。
      if (state.switching[session.id] case final progress?) {
        final usable = localized('切完之前这个标签照常能用。');
        return _ConnectionBanner(
          key: const ValueKey('terminal-connection-banner'),
          message: '${progress.describe()} $usable',
          recovering: true,
          onCancel: () => ref
              .read(sessionControllerProvider.notifier)
              .cancelSwitch(session.id),
        );
      }
      if (session.inputResultUnknown) {
        return _ConnectionBanner(
          key: const ValueKey('terminal-connection-banner'),
          message: '断线前输入的结果未知。先核查远端再决定是否重试，应用不会自动重发。',
          warning: true,
          onAcknowledge: () => ref
              .read(sessionControllerProvider.notifier)
              .acknowledgeInputOutcome(session.id),
        );
      }
      final problem = state.keepAliveProblem;
      if (problem == null || !identical(session, state.active)) return null;
      return _ConnectionBanner(
        key: const ValueKey('terminal-connection-banner'),
        message: problem,
        warning: true,
      );
    }
    final recovering = state.recovering.contains(session.id);
    final message = recovering
        ? state.networkAvailable
            ? '连接断了，正在自动恢复…'
            : '连接断了。手机现在没有网络，网络回来后自动恢复。'
        : session.restoreHold?.message ?? '连接已断开。';
    final unknown = localized('断线前输入的结果未知，请核查远端。');
    return _ConnectionBanner(
      key: const ValueKey('terminal-connection-banner'),
      message: session.inputResultUnknown ? '$message $unknown' : message,
      recovering: recovering,
      onReconnect: () => unawaited(_reconnect(session)),
      // 断开的标签关掉只是把它移走（同标签条上的 ×），不再弹确认。以前只给「重新连接」，
      // 不想连了得去标签条上找 ×（R26）。输了 exit 的不走这里：标签自己就关了。
      onClose: () {
        final index =
            ref.read(sessionControllerProvider).sessions.indexOf(session);
        if (index < 0) return;
        unawaited(ref.read(sessionControllerProvider.notifier).close(index));
      },
    );
  }

  /// 失败页的「重试」。又失败了新的失败页会自己出来，这里不再弹一条重复的报错；
  /// 只有服务器缺 mosh-server 时和「重新连接」一样给安装命令。
  Future<void> _retry(PendingTerminalConnection pending) async {
    try {
      await ref.read(sessionControllerProvider.notifier).retryPending(
            pending.id,
            hostKeyVerifier(context),
            keyboardInteractive: keyboardInteractivePrompt(context),
          );
    } on MoshServerMissing catch (error) {
      if (!mounted) return;
      await showMoshInstallHint(
        context,
        hint: error.hint,
        hostId: sourceHostIdOf(pending.host),
      );
    } catch (_) {
      // 失败页已经写了原因。
    }
  }

  Future<void> _reconnect(ActiveTerminalSession session) => reconnectSession(
        context,
        ref.read(sessionControllerProvider.notifier),
        session,
      );

  /// 只给连着的 SSH 标签：监控只借这一代连接（R24），断了点开也只有一句「已断开」。
  /// 和主机 ⋮ 菜单、快捷栏的端口转发一个规矩；以前标签条上只看是不是 SSH。
  VoidCallback? _performanceMonitorFor(ActiveTerminalSession session) =>
      session.isSsh && session.connected
          ? () => _openPerformanceMonitor(session)
          : null;

  /// 这个标签对应的保险库主机（临时标签按来源找）。没进保险库的临时连接是 null。
  HostProfile? _vaultHostOf(ActiveTerminalSession session) {
    final id = sourceHostIdOf(session.host);
    return ref
        .read(vaultControllerProvider)
        .data
        ?.hosts
        .where((host) => host.id == id)
        .firstOrNull;
  }

  Future<void> _saveHostKeys(
    ActiveTerminalSession session,
    List<String>? order,
  ) =>
      ref.read(vaultControllerProvider.notifier).updateHost(
            sourceHostIdOf(session.host),
            (current) => current.withTerminalKeys(order),
          );

  /// sudo 键（R66）：连着的 SSH 标签，这台主机存了密码才有。只有 Android 有系统验证的通道。
  VoidCallback? _hostPasswordFor(ActiveTerminalSession session) {
    if (!Platform.isAndroid || !session.isSsh || !session.connected) {
      return null;
    }
    final vault = ref.read(vaultControllerProvider).data;
    if (vault == null) return null;
    final stored = storedHostPassword(
      session.host,
      hosts: vault.hosts,
      identities: vaultIdentityMaps(vault),
    );
    return stored == null ? null : () => unawaited(_sendHostPassword(session));
  }

  /// 每次都要过验证，刚解过应用锁也一样：按错了密码会明文显示在屏幕上，所以框上写清楚。
  Future<void> _sendHostPassword(ActiveTerminalSession target) async {
    final title = localized('发送密码');
    final outcome = await ref.read(appLockControllerProvider.notifier).confirm(
          '$title：${target.host.label}',
          description: localized('把这台主机存的密码打进终端，不回车。不在密码提示符时按，密码会明文显示在屏幕上。'),
        );
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    switch (outcome.result) {
      case DeviceAuthResult.success:
        break;
      case DeviceAuthResult.canceled:
        return;
      case DeviceAuthResult.unavailable:
        messenger.showSnackBar(
          const SnackBar(content: LText('手机没设屏幕锁，不能发密码。先到系统设置里设一个。')),
        );
        return;
      case DeviceAuthResult.failed:
        final message = outcome.message;
        if (message != null) {
          messenger.showSnackBar(SnackBar(content: Text(message)));
        }
        return;
    }
    try {
      await ref
          .read(sessionControllerProvider.notifier)
          .sendStoredPassword(target);
    } on TerminalTargetChangedException catch (error) {
      messenger.showSnackBar(SnackBar(content: LText(error.toString())));
    } on StoredPasswordException catch (error) {
      messenger.showSnackBar(SnackBar(content: LText(error.message)));
    }
  }

  /// 保险库里的那一份：连接用的可能是临时拷贝（tmux、AI 工具的标签）。
  HostProfile? _savedHostOf(HostProfile from) {
    final id = sourceHostIdOf(from);
    return ref
        .read(vaultControllerProvider)
        .data
        ?.hosts
        .where((host) => host.id == id)
        .firstOrNull;
  }

  void _openPerformanceMonitor(ActiveTerminalSession session) =>
      unawaited(showServerPanel(context, ref, session));

  /// 关插件标签前说清楚：本 App 只管自己这一端，插件那边连着的东西怎么收尾由插件决定。
  Future<void> _confirmClose(
    int index,
    ActiveTerminalSession session,
  ) async {
    if (!await confirmCloseSession(context, session) || !mounted) return;
    await ref.read(sessionControllerProvider.notifier).close(index);
  }

  bool _openingAi = false;

  Future<void> _openAi(ActiveTerminalSession session) async {
    if (_openingAi) return;
    _openingAi = true;
    // Chat needs its own idle/connect timeouts; the shared sync HTTP client
    // intentionally imposes a shorter header timeout.
    final service = AiService();
    try {
      final repository = ref.read(vaultRepositoryProvider);
      final settings = await repository.loadSettings();
      final apiKey = await repository.readAiApiKey() ?? '';
      final workspace = repository.aiWorkspace;
      if (!mounted || !await confirmAiRisk(context, workspace)) return;
      await workspace.migrateLegacyProvider(settings, apiKey);
      var profiles = await workspace.profiles();
      if (profiles.isEmpty) {
        if (!mounted) return;
        await pushShunPage<void>(
          context,
          (_) => AiProvidersPage(workspace: workspace),
        );
        profiles = await workspace.profiles();
        if (profiles.isEmpty) return;
      }
      final savedProfile = await workspace.activeProfile();
      final activeProfile = profiles.any((p) => p.id == savedProfile)
          ? savedProfile
          : profiles.first.id;
      final preferredModel = activeProfile == null
          ? null
          : await workspace.preferredModel(activeProfile);
      final remember = await workspace.remembersHistory(session.host.id);
      final history = await workspace.conversation(session.host.id);
      if (!mounted) return;
      await showShunResizableSheet<void>(
        context: context,
        builder: (context) => ResizableAiPanel(
          builder: (onResize) => AiChatSheet(
            onResize: onResize,
            handleKeyboardInsets: false,
            host: session.host,
            settings: settings,
            apiKey: apiKey,
            service: service,
            initialMessages: remember ? history.messages : const [],
            initialSummary: remember ? history.summary : '',
            workspace: workspace,
            profiles: profiles,
            initialProfileId: activeProfile,
            initialProfileModel: preferredModel,
            rememberHistory: remember,
            onMessagesChanged: (_) {},
            onTerminalContextChanged: (enabled) async {
              final current = await repository.loadSettings();
              await ref
                  .read(settingsControllerProvider.notifier)
                  .update(current.copyWith(aiIncludeTerminalContext: enabled));
            },
            terminalContext: () => terminalAiContextText(session.terminal),
            onModelChanged: (model) async {
              final current = await repository.loadSettings();
              await ref.read(settingsControllerProvider.notifier).update(
                    current.copyWith(aiModel: model),
                  );
            },
            onReasoningEffortChanged: (effort) async {
              final current = await repository.loadSettings();
              await ref.read(settingsControllerProvider.notifier).update(
                    current.copyWith(aiReasoningEffort: effort),
                  );
            },
            // 只发给打开助手时的那条连接：期间断线恢复成了新 shell，命令就不发（R19，按粘贴发）。
            onCommand: (command, execute) async {
              ref.read(sessionControllerProvider.notifier).pasteInto(
                    session,
                    command,
                    enter: execute,
                  );
            },
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: LText('$error')));
      }
    } finally {
      service.close();
      _openingAi = false;
    }
  }
}
